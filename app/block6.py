"""Block 6: replication worker, ETL, XML export, rebalancing and a small web API."""
import argparse
import json
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from app import txn
from app.db import format_ascii_table, get_connection

NODES = {1: "ecom_node_nbo", 2: "ecom_node_msa"}


def query(sql, params=()):
    with get_connection(autocommit=True) as conn, conn.cursor(dictionary=True) as cur:
        cur.execute(sql, params)
        return cur.fetchall() if cur.with_rows else []


def cmd_sync(args):
    down = {"NBO": 1, "MSA": 2}.get(args.fail_node)
    with get_connection() as conn, conn.cursor(dictionary=True) as cur:
        if down is not None:
            cur.execute(
                "SELECT event_id, warehouse_id, product_id, stock_qty FROM replication_outbox "
                "WHERE applied_at IS NULL AND warehouse_id <> %s "
                "ORDER BY event_id LIMIT 1000 FOR UPDATE SKIP LOCKED",
                (down,),
            )
        else:
            cur.execute(
                "SELECT event_id, warehouse_id, product_id, stock_qty FROM replication_outbox "
                "WHERE applied_at IS NULL "
                "ORDER BY event_id LIMIT 1000 FOR UPDATE SKIP LOCKED"
            )
        events = cur.fetchall()
        for ev in events:
            wh = ev["warehouse_id"]
            if wh in NODES:  # apply only if newer, so a replay is harmless
                cur.execute(
                    f"INSERT INTO {NODES[wh]}.inventory VALUES (%s,%s,%s) AS n ON DUPLICATE KEY UPDATE "
                    "stock_qty=IF(n.last_event_id > inventory.last_event_id, n.stock_qty, inventory.stock_qty), "
                    "last_event_id=GREATEST(inventory.last_event_id, n.last_event_id)",
                    (ev["product_id"], ev["stock_qty"], ev["event_id"]),
                )
            cur.execute("UPDATE replication_outbox SET applied_at=NOW(6) WHERE event_id=%s", (ev["event_id"],))
    left = query("SELECT COUNT(*) n FROM replication_outbox WHERE applied_at IS NULL")[0]["n"]
    print(f"applied={len(events)} pending={left}")


def cmd_etl(_args):
    query("CALL ecom_dw.sp_etl()")
    rows = query(
        "SELECT d.year_no, p.category, SUM(f.revenue) revenue FROM ecom_dw.fact_sales f "
        "JOIN ecom_dw.dim_date d USING (date_key) JOIN ecom_dw.dim_product p USING (product_id) "
        "GROUP BY d.year_no, p.category WITH ROLLUP"
    )
    if rows:
        print(format_ascii_table(list(rows[0]), [r.values() for r in rows]))


def cmd_xml(args):
    root = ET.Element("catalogue")
    for r in query(
        "SELECT p.product_id, p.sku, p.name, p.unit_price, s.attrs FROM products p "
        "LEFT JOIN product_specs s USING (product_id) WHERE p.is_active=1"
    ):
        item = ET.SubElement(root, "product", id=str(r["product_id"]), sku=r["sku"])
        ET.SubElement(item, "name").text = r["name"]
        ET.SubElement(item, "price", currency="KES").text = str(r["unit_price"])
        for key, value in json.loads(r["attrs"] or "{}").items():
            ET.SubElement(item, "attribute", name=key).text = str(value)
    ET.ElementTree(root).write(args.out, encoding="utf-8", xml_declaration=True)
    print("wrote", args.out)


def cmd_rebalance(args):
    for r in query("SELECT * FROM vw_rebalance_advice"):
        print(r)
        if args.apply:
            txn.transfer_stock(r["from_wh"], r["to_wh"], r["product_id"], int(r["move_qty"]))


class Api(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        try:
            if url.path == "/top-products":
                data = query(
                    "SELECT p.name, SUM(f.revenue) revenue FROM ecom_dw.fact_sales f "
                    "JOIN ecom_dw.dim_product p USING (product_id) "
                    "GROUP BY p.product_id, p.name ORDER BY revenue DESC LIMIT 10"
                )
            elif url.path == "/recommend":
                pid = parse_qs(url.query).get("product_id", [""])[0]
                if not pid.isdecimal():
                    return self.send_error(400, "product_id must be a number")
                data = query(
                    "SELECT p.name, m.confidence_pct, m.lift FROM ecom_dw.mart_basket m "
                    "JOIN ecom_dw.dim_product p ON p.product_id=m.product_b "
                    "WHERE m.product_a=%s ORDER BY m.lift DESC LIMIT 5",
                    (int(pid),),
                )
            else:
                return self.send_error(404)
        except Exception as exc:
            return self.send_error(500, str(exc))
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(data, default=str).encode())


def register(sub: argparse._SubParsersAction) -> None:
    p = sub.add_parser("sync", help="Copy pending stock changes to the nodes")
    p.add_argument("--fail-node", choices=["NBO", "MSA"], help="Pretend a node is down")
    p.set_defaults(func=cmd_sync)
    sub.add_parser("etl", help="Refresh the warehouse").set_defaults(func=cmd_etl)
    p = sub.add_parser("export-xml", help="Export the catalogue as XML")
    p.add_argument("--out", default="catalogue.xml")
    p.set_defaults(func=cmd_xml)
    p = sub.add_parser("rebalance", help="Suggest or apply stock transfers")
    p.add_argument("--apply", action="store_true")
    p.set_defaults(func=cmd_rebalance)
    sub.add_parser("serve", help="Web API on 127.0.0.1:8000").set_defaults(
        func=lambda _a: ThreadingHTTPServer(("127.0.0.1", 8000), Api).serve_forever()
    )
