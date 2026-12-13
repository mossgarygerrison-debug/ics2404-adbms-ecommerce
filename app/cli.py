import argparse
import sys
from typing import Any, Sequence

from app import block6, perf, txn
from app.db import format_ascii_table, get_connection, run_with_retry


def fetch_and_print(query: str, params: Sequence[Any] = ()) -> None:
    def _exec():
        with get_connection(autocommit=True) as conn:
            with conn.cursor() as cur:
                cur.execute(query, params)
                headers = [col[0] for col in cur.description] if cur.description else []
                rows = cur.fetchall()
                return headers, rows

    headers, rows = run_with_retry(_exec)
    if not rows:
        print("(0 rows returned)")
        return
    print(format_ascii_table(headers, rows))
    print(f"({len(rows)} row(s))")


def cmd_users(_args: argparse.Namespace) -> None:
    fetch_and_print(
        """
        SELECT user_id, full_name, email, order_count, confirmed_spend
        FROM vw_customer_order_summary
        ORDER BY confirmed_spend DESC, user_id ASC
        """
    )


def cmd_products(_args: argparse.Namespace) -> None:
    fetch_and_print(
        """
        SELECT product_id, sku, product_name, category_name, total_units_sold, total_revenue
        FROM vw_product_sales
        ORDER BY product_id ASC
        """
    )


def cmd_stock(args: argparse.Namespace) -> None:
    if args.warehouse is not None:
        fetch_and_print(
            """
            SELECT warehouse_id, product_id, sku, product_name, stock_qty, stock_status
            FROM vw_warehouse_stock_status
            WHERE warehouse_id = %s
            ORDER BY product_id ASC
            """,
            (args.warehouse,),
        )
    else:
        fetch_and_print(
            """
            SELECT warehouse_id, product_id, sku, product_name, stock_qty, stock_status
            FROM vw_warehouse_stock_status
            ORDER BY warehouse_id ASC, product_id ASC
            """
        )


def cmd_orders(args: argparse.Namespace) -> None:
    query = """
        SELECT
            o.order_id,
            u.full_name AS customer,
            o.order_status,
            o.total_amount,
            CONCAT(v.street_line, ', ', v.city_name, ', ', v.country_name) AS shipping_address,
            o.created_at
        FROM orders o
        JOIN users u ON u.user_id = o.user_id
        LEFT JOIN vw_address_full v ON v.address_id = o.shipping_address_id
    """
    params: list[Any] = []
    if args.user_id is not None:
        query += " WHERE o.user_id = %s"
        params.append(args.user_id)
    query += " ORDER BY o.order_id ASC"
    fetch_and_print(query, params)


def cmd_revenue(_args: argparse.Namespace) -> None:
    fetch_and_print(
        """
        SELECT
            COALESCE(c.name, 'ALL CATEGORIES') AS category_name,
            SUM(oi.quantity) AS units_sold,
            SUM(oi.quantity * oi.unit_price) AS gross_revenue
        FROM order_items oi
        JOIN orders o     ON o.order_id = oi.order_id
        JOIN products p   ON p.product_id = oi.product_id
        JOIN categories c ON c.category_id = p.category_id
        WHERE o.order_status IN ('paid', 'shipped', 'delivered')
        GROUP BY c.name WITH ROLLUP
        """
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="ecommerce-cli",
        description="CLI client for the E-Commerce Store & Inventory ADBMS (Blocks 1-6).",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_users = sub.add_parser("users", help="List customer order summaries")
    p_users.set_defaults(func=cmd_users)

    p_products = sub.add_parser("products", help="List products and sales performance")
    p_products.set_defaults(func=cmd_products)

    p_stock = sub.add_parser("stock", help="Inspect warehouse inventory status")
    p_stock.add_argument("--warehouse", type=int, default=None, help="Filter by warehouse ID")
    p_stock.set_defaults(func=cmd_stock)

    p_orders = sub.add_parser("orders", help="List orders with normalized BCNF shipping addresses")
    p_orders.add_argument("--user-id", type=int, default=None, help="Filter by user ID")
    p_orders.set_defaults(func=cmd_orders)

    p_rev = sub.add_parser("revenue", help="Show category revenue rollup")
    p_rev.set_defaults(func=cmd_revenue)

    # Block 4: performance harness (perf-run, perf-compare, perf-explain)
    perf.register(sub)
    # Block 5: transactions & concurrency (txn-demo, stress, verify, journal,
    #          place-order, cancel-order, transfer)
    txn.register(sub)
    # Block 6: distributed replication, warehouse ETL, XML export, rebalancing & API
    block6.register(sub)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    args.func(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
