"""Automated end-to-end verification suite for ICS 2404 ADBMS (Blocks 1-6)."""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import xml.etree.ElementTree as ET
from http.server import ThreadingHTTPServer

import mysql.connector

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
from app import block6
from app.db import get_connection


def run_cli(*args: str) -> str:
    res = subprocess.run(
        [sys.executable, "-m", "app.cli", *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout


def test_block_1_constraints():
    with get_connection(autocommit=True) as conn, conn.cursor() as cur:
        cur.execute("SHOW TABLES")
        tables = {row[0] for row in cur.fetchall()}
        for required in ("users", "categories", "products", "warehouses", "inventory", "orders", "order_items"):
            assert required in tables, f"Missing Block 1 table: {required}"

        failed = False
        try:
            cur.execute("INSERT INTO inventory (warehouse_id, product_id, stock_qty) VALUES (1, 1, -10)")
        except mysql.connector.Error:
            failed = True
        assert failed, "Negative stock_qty should be rejected by constraint/PK"


def test_block_2_views_and_cli():
    out_users = run_cli("users")
    out_rev = run_cli("revenue")
    assert "ALL CATEGORIES" in out_rev or "(0 rows returned)" in out_rev
    assert len(out_users.strip()) > 0


def test_block_3_bcnf_lossless():
    with get_connection(autocommit=True) as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM addresses")
        raw_count = cur.fetchone()[0]
        cur.execute("SELECT COUNT(*) FROM vw_address_full")
        view_count = cur.fetchone()[0]
        assert raw_count == view_count, f"BCNF lossless check failed: {raw_count} != {view_count}"


def test_block_4_indexes_and_perf():
    with get_connection(autocommit=True) as conn, conn.cursor() as cur:
        cur.execute("SHOW INDEX FROM orders")
        indexes = {row[2] for row in cur.fetchall()}
        assert len(indexes) >= 2, "Expected secondary indexes from Block 4 on orders"
    explain_out = run_cli("perf-explain", "W03")
    assert len(explain_out.strip()) > 0

def test_block_5_transactions_and_verify():
    verify_out = run_cli("verify")
    assert "ERROR" not in verify_out.upper()
    journal_out = run_cli("journal")
    assert len(journal_out.strip()) > 0


def test_block_6_distributed_dw_and_api():
    sync_out = run_cli("sync")
    assert "pending=0" in sync_out, f"Expected pending=0 after sync, got: {sync_out}"

    with get_connection(autocommit=True) as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM vw_replica_mismatch")
        mismatches = cur.fetchone()[0]
        assert mismatches == 0, f"Replica mismatch count expected 0, got {mismatches}"

        cur.execute("SELECT brand FROM product_specs WHERE product_id = 1")
        row = cur.fetchone()
        assert row is not None and row[0] == "ProBook", f"Unexpected JSON generated brand: {row}"

        cur.execute("EXPLAIN SELECT SUM(revenue) FROM ecom_dw.fact_sales WHERE date_key = 20260501")
        plan = cur.fetchone()
        assert "p2026" in str(plan), f"Expected partition p2026 in EXPLAIN plan, got: {plan}"

    etl_out = run_cli("etl")
    assert len(etl_out.strip()) > 0

    with tempfile.NamedTemporaryFile(suffix=".xml", delete=False) as tmp:
        xml_path = tmp.name
    try:
        run_cli("export-xml", "--out", xml_path)
        tree = ET.parse(xml_path)
        root = tree.getroot()
        assert root.tag == "catalogue"
        assert len(root.findall("product")) >= 1
    finally:
        if os.path.exists(xml_path):
            os.remove(xml_path)

    run_cli("rebalance")

    server = ThreadingHTTPServer(("127.0.0.1", 0), block6.Api)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    time.sleep(0.1)
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/top-products") as resp:
            assert resp.status == 200
            top = json.loads(resp.read().decode())
            assert isinstance(top, list)
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/recommend?product_id=1") as resp:
            assert resp.status == 200
            rec = json.loads(resp.read().decode())
            assert isinstance(rec, list)
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    tests = [
        ("Block 1: Schema & Integrity Constraints", test_block_1_constraints),
        ("Block 2: Views, Rollup & CLI Queries", test_block_2_views_and_cli),
        ("Block 3: BCNF Lossless Verification", test_block_3_bcnf_lossless),
        ("Block 4: Indexes & EXPLAIN Harness", test_block_4_indexes_and_perf),
        ("Block 5: ACID Consistency & Journal", test_block_5_transactions_and_verify),
        ("Block 6: Sync, DW Partitioning, XML & API", test_block_6_distributed_dw_and_api),
    ]
    passed = 0
    for name, fn in tests:
        try:
            fn()
            print(f"[PASS] {name}")
            passed += 1
        except Exception as exc:
            print(f"[FAIL] {name} -> {exc}")
    print(f"\nSummary: {passed}/{len(tests)} blocks passed.")
    sys.exit(0 if passed == len(tests) else 1)