"""Block 5 - transaction management, concurrency control and failure handling (Week 13).

Two layers live here:

1. A thin service API (place_order, cancel_order, transfer_stock, update_order_status)
   over the stored procedures in sql/05_transactions_concurrency_recovery.sql. Each call
   opens its own connection and is wrapped in ``run_with_retry`` so that deadlocks (1213)
   and lock-wait timeouts (1205) are retried with exponential backoff and jitter.

2. Reproducible experiments (``txn-demo``) that run several concurrent sessions and print
   a timeline: isolation anomalies, lost updates and four ways to prevent them, deadlock
   creation / detection / avoidance, lock-wait timeouts, SKIP LOCKED work queues, SAVEPOINT
   partial orders, optimistic locking, and crash (KILL) recovery. ``stress`` is a
   multi-threaded load test that verifies conservation of stock.

Usage (PowerShell):
    $env:DB_PASSWORD = 'your_password'
    python -m app.cli txn-demo all
    python -m app.cli txn-demo deadlock
    python -m app.cli stress --workers 8 --orders 25 --cancel-after
    python -m app.cli verify
"""
from __future__ import annotations

import argparse
import json
import random
import threading
import time
from dataclasses import dataclass
from typing import Any, Callable

import mysql.connector
from mysql.connector import Error

from app.db import format_ascii_table, get_connection, get_db_config, run_with_retry

ISOLATION_LEVELS = {"READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SERIALIZABLE"}
DEMO_WAREHOUSE = 2           # created by the Block 5 fixtures; has stock for products 1-4
HOME_WAREHOUSE = 1           # Block 1 seed warehouse


# ============================================================================
# 1. SERVICE API
# ============================================================================
@dataclass
class Attempts:
    """Counts how many times a unit of work was executed (1 = no retry needed)."""
    attempts: int = 0

    @property
    def retries(self) -> int:
        return max(0, self.attempts - 1)


def _call(sql: str, params: tuple, *, retry: bool, stats: Attempts, out_var: str | None = None) -> Any:
    def _exec() -> Any:
        stats.attempts += 1
        with get_connection(autocommit=False) as conn:
            cur = conn.cursor()
            cur.execute(sql, params)
            result = None
            if out_var is not None:
                cur.execute(f"SELECT {out_var}")
                result = cur.fetchone()[0]
            cur.close()
            return result

    return run_with_retry(_exec, max_attempts=6) if retry else _exec()


def place_order(user_id: int, address_id: int | None, warehouse_id: int, items: list[dict[str, int]],
                *, allow_partial: bool = False, debug_pause: float = 0.0,
                retry: bool = True, stats: Attempts | None = None) -> int:
    """Atomically create an order and reserve stock. items = [{"product_id": 1, "qty": 2}, ...]"""
    return _call(
        "CALL sp_place_order(%s, %s, %s, CAST(%s AS JSON), %s, %s, @new_order_id)",
        (user_id, address_id, warehouse_id, json.dumps(items), 1 if allow_partial else 0, debug_pause),
        retry=retry, stats=stats or Attempts(), out_var="@new_order_id",
    )


def cancel_order(order_id: int, expected_version: int | None = None,
                 *, retry: bool = True, stats: Attempts | None = None) -> None:
    _call("CALL sp_cancel_order(%s, %s)", (order_id, expected_version),
          retry=retry, stats=stats or Attempts())


def transfer_stock(from_wh: int, to_wh: int, product_id: int, qty: int, *, naive: bool = False,
                   pause: float = 0.0, retry: bool = True, stats: Attempts | None = None) -> None:
    if naive:
        _call("CALL sp_transfer_stock_naive(%s, %s, %s, %s, %s)",
              (from_wh, to_wh, product_id, qty, pause), retry=retry, stats=stats or Attempts())
    else:
        _call("CALL sp_transfer_stock(%s, %s, %s, %s)",
              (from_wh, to_wh, product_id, qty), retry=retry, stats=stats or Attempts())


def update_order_status(order_id: int, expected_version: int, new_status: str,
                        *, retry: bool = True, stats: Attempts | None = None) -> None:
    _call("CALL sp_update_order_status(%s, %s, %s)", (order_id, expected_version, new_status),
          retry=retry, stats=stats or Attempts())


# ============================================================================
# 2. SMALL HELPERS
# ============================================================================
def _connect(isolation: str | None = None, autocommit: bool = False, lock_wait_s: int | None = None):
    cfg = get_db_config()
    cfg["autocommit"] = autocommit
    conn = mysql.connector.connect(**cfg)
    cur = conn.cursor()
    if isolation:
        if isolation not in ISOLATION_LEVELS:
            raise ValueError(f"unknown isolation level {isolation!r}")
        cur.execute(f"SET SESSION TRANSACTION ISOLATION LEVEL {isolation}")
    if lock_wait_s is not None:
        cur.execute("SET SESSION innodb_lock_wait_timeout = %s", (int(lock_wait_s),))
    cur.close()
    return conn


def _scalar(cur, sql: str, params: tuple = ()) -> Any:
    cur.execute(sql, params)
    row = cur.fetchone()
    return row[0] if row else None


def _stock(cur, wh: int, product: int) -> int | None:
    return _scalar(cur, "SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s",
                   (wh, product))


def _set_stock(cur, wh: int, product: int, qty: int) -> None:
    cur.execute("UPDATE inventory SET stock_qty=%s WHERE warehouse_id=%s AND product_id=%s",
                (qty, wh, product))


def _identity() -> tuple[int, int]:
    """A (user_id, address_id) pair that satisfies the composite ownership FK."""
    with get_connection(autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT user_id, address_id FROM addresses ORDER BY user_id, address_id LIMIT 1")
        row = cur.fetchone()
    if not row:
        raise SystemExit("No addresses found - run sql/03_bcnf_normalization.sql first.")
    return int(row[0]), int(row[1])


def _violations(cur) -> int:
    return int(_scalar(cur, "SELECT COUNT(*) FROM vw_integrity_violations"))


def _fmt_err(exc: BaseException) -> str:
    if isinstance(exc, Error):
        return f"ERROR {exc.errno}: {exc.msg}"
    return f"{type(exc).__name__}: {exc}"


class Timeline:
    def __init__(self) -> None:
        self._t0 = time.perf_counter()
        self._lock = threading.Lock()

    def log(self, who: str, msg: str) -> None:
        with self._lock:
            print(f"  [{time.perf_counter() - self._t0:5.2f}s] {who:<8} {msg}")


def _banner(title: str) -> None:
    print("\n" + "=" * 78 + f"\n{title}\n" + "=" * 78)


# ============================================================================
# 3. EXPERIMENTS
# ============================================================================
def demo_isolation(_args: argparse.Namespace) -> None:
    """Dirty read, non-repeatable read and phantom behaviour per isolation level."""
    _banner("ISOLATION LEVELS - which anomalies are visible?")
    wh, prod = HOME_WAREHOUSE, 1
    user_id, _addr = _identity()
    admin = _connect(autocommit=True)
    ac = admin.cursor()
    base = _stock(ac, wh, prod)
    rows = []

    for level in ("READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ"):
        # --- dirty read: B changes the row but has NOT committed -----------------------------
        a, b = _connect(isolation=level), _connect()
        ca, cb = a.cursor(), b.cursor()
        ca.execute("START TRANSACTION")
        cb.execute("UPDATE inventory SET stock_qty = stock_qty - 5 WHERE warehouse_id=%s AND product_id=%s",
                   (wh, prod))
        seen_uncommitted = _stock(ca, wh, prod)
        b.rollback()
        a.commit()
        dirty = seen_uncommitted != base
        a.close(); b.close()

        # --- non-repeatable read: B commits between A's two reads ------------------------------
        a, b = _connect(isolation=level), _connect()
        ca, cb = a.cursor(), b.cursor()
        ca.execute("START TRANSACTION")
        first = _stock(ca, wh, prod)
        cb.execute("UPDATE inventory SET stock_qty = stock_qty - 5 WHERE warehouse_id=%s AND product_id=%s",
                   (wh, prod))
        b.commit()
        second = _stock(ca, wh, prod)
        a.commit()
        non_repeatable = first != second
        a.close(); b.close()
        ac.execute("UPDATE inventory SET stock_qty = stock_qty + 5 WHERE warehouse_id=%s AND product_id=%s",
                   (wh, prod))

        # --- phantom: B inserts a matching row between A's reads -------------------------------
        a, b = _connect(isolation=level), _connect()
        ca, cb = a.cursor(), b.cursor()
        ca.execute("START TRANSACTION")
        count1 = _scalar(ca, "SELECT COUNT(*) FROM orders WHERE user_id=%s", (user_id,))
        cb.execute("INSERT INTO orders (user_id, order_status, total_amount) VALUES (%s,'pending',0)",
                   (user_id,))
        new_id = cb.lastrowid
        b.commit()
        count2 = _scalar(ca, "SELECT COUNT(*) FROM orders WHERE user_id=%s", (user_id,))
        count3 = _scalar(ca, "SELECT COUNT(*) FROM orders WHERE user_id=%s FOR UPDATE", (user_id,))
        a.commit()
        ac.execute("DELETE FROM orders WHERE order_id=%s", (new_id,))
        a.close(); b.close()

        rows.append([level, "YES" if dirty else "no", "YES" if non_repeatable else "no",
                     "YES" if count2 != count1 else "no", "YES" if count3 != count1 else "no"])

    print(format_ascii_table(
        ["isolation level", "dirty read", "non-repeatable read", "phantom (plain SELECT)",
         "phantom (SELECT .. FOR UPDATE)"], rows))
    print("Expected: RU shows all three; RC removes dirty reads; RR (InnoDB default) also removes\n"
          "non-repeatable reads and plain-SELECT phantoms via the MVCC snapshot, but a locking\n"
          "read is a 'current read' and still sees committed rows.")
    print(f"Stock restored to {_stock(ac, wh, prod)} (started at {base}); audit rows were written by the trigger.")
    admin.close()


def _lu_worker(mode: str, idx: int, barrier: threading.Barrier, retries: list[int], wh: int, prod: int) -> None:
    conn = _connect()
    cur = conn.cursor()
    key = (wh, prod)
    try:
        if mode == "naive":                       # read-modify-write with no protection
            cur.execute("SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s", key)
            qty = cur.fetchone()[0]
            barrier.wait(timeout=15)              # everybody has read the same old value
            cur.execute("UPDATE inventory SET stock_qty=%s WHERE warehouse_id=%s AND product_id=%s",
                        (qty - 1, *key))
            conn.commit()
        elif mode == "for_update":                # pessimistic: lock before reading
            cur.execute("SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s FOR UPDATE", key)
            qty = cur.fetchone()[0]
            time.sleep(0.05)
            cur.execute("UPDATE inventory SET stock_qty=%s WHERE warehouse_id=%s AND product_id=%s",
                        (qty - 1, *key))
            conn.commit()
        elif mode == "atomic":                    # single-statement arithmetic
            cur.execute("UPDATE inventory SET stock_qty = stock_qty - 1 WHERE warehouse_id=%s AND product_id=%s", key)
            conn.commit()
        else:                                     # optimistic: compare-and-swap on row_version
            while True:
                cur.execute("SELECT stock_qty, row_version FROM inventory WHERE warehouse_id=%s AND product_id=%s", key)
                qty, ver = cur.fetchone()
                conn.commit()                     # end the snapshot so a retry reads fresh data
                time.sleep(random.uniform(0, 0.05))
                cur.execute("UPDATE inventory SET stock_qty=%s, row_version=row_version+1 "
                            "WHERE warehouse_id=%s AND product_id=%s AND row_version=%s",
                            (qty - 1, *key, ver))
                if cur.rowcount == 1:
                    conn.commit()
                    break
                conn.rollback()
                retries[idx] += 1
    finally:
        cur.close()
        conn.close()


def demo_lost_update(_args: argparse.Namespace) -> None:
    """Five concurrent 'decrement stock by 1' operations; which strategies lose updates?"""
    _banner("LOST UPDATE - 5 concurrent decrements of one stock row (start 100, expect 95)")
    wh, prod, workers = HOME_WAREHOUSE, 1, 5
    admin = _connect(autocommit=True)
    ac = admin.cursor()
    original = _stock(ac, wh, prod)
    rows = []
    try:
        for mode, label in (("naive", "read, then write (no protection)"),
                            ("for_update", "SELECT ... FOR UPDATE (pessimistic)"),
                            ("atomic", "UPDATE stock = stock - 1 (atomic)"),
                            ("optimistic", "row_version compare-and-swap + retry")):
            _set_stock(ac, wh, prod, 100)
            barrier = threading.Barrier(workers)
            retries = [0] * workers
            threads = [threading.Thread(target=_lu_worker, args=(mode, i, barrier, retries, wh, prod))
                       for i in range(workers)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            final = _stock(ac, wh, prod)
            rows.append([label, 95, final, 95 - final if final < 95 else final - 95, sum(retries)])
    finally:
        _set_stock(ac, wh, prod, original)
        admin.close()
    print(format_ascii_table(["strategy", "expected", "actual", "lost updates", "retries"], rows))
    print(f"Stock restored to {original}. Only the naive strategy may lose updates.")


def demo_deadlock(_args: argparse.Namespace) -> None:
    """Opposite-direction transfers: deadlock, detection, retry, and prevention by lock ordering."""
    _banner("DEADLOCK - transfer product 1 between warehouse 1 and 2 in opposite directions")
    prod = 1
    admin = _connect(autocommit=True)
    ac = admin.cursor()
    originals = {wh: _stock(ac, wh, prod) for wh in (1, 2)}
    if None in originals.values():
        raise SystemExit("Inventory rows for product 1 in warehouses 1 and 2 are required "
                         "(run sql/05_transactions_concurrency_recovery.sql).")

    scenarios = [
        ("A. naive lock order, NO retry", True, False),
        ("B. naive lock order, WITH retry", True, True),
        ("C. canonical lock order (sp_transfer_stock)", False, True),
    ]
    for title, naive, retry in scenarios:
        print(f"\n--- {title}")
        last_id = _scalar(ac, "SELECT COALESCE(MAX(journal_id), 0) FROM txn_journal")
        tl = Timeline()
        outcome: dict[str, str] = {}
        stats = {"T1": Attempts(), "T2": Attempts()}

        def run(name: str, src: int, dst: int) -> None:
            tl.log(name, f"transfer 1 unit warehouse {src} -> {dst}")
            try:
                transfer_stock(src, dst, prod, 1, naive=naive, pause=1.0, retry=retry, stats=stats[name])
                outcome[name] = f"COMMITTED after {stats[name].attempts} attempt(s)"
            except Exception as exc:  # noqa: BLE001 - demo prints every failure
                outcome[name] = _fmt_err(exc)
            tl.log(name, outcome[name])

        t1 = threading.Thread(target=run, args=("T1", 1, 2))
        t2 = threading.Thread(target=run, args=("T2", 2, 1))
        t1.start(); t2.start(); t1.join(); t2.join()

        ac.execute("SELECT journal_id, procedure_name, status, COALESCE(error_no,''), "
                   "COALESCE(LEFT(error_message,46),'') FROM txn_journal WHERE journal_id > %s "
                   "ORDER BY journal_id", (last_id,))
        print(format_ascii_table(["journal", "procedure", "status", "errno", "message"], ac.fetchall()))
        for wh, qty in originals.items():
            _set_stock(ac, wh, prod, qty)

    print("\nExpected: A -> one thread fails with 1213 (victim chosen by InnoDB, journaled ROLLED_BACK);\n"
          "          B -> the victim is retried and both commit;\n"
          "          C -> no deadlock at all because both threads lock warehouse 1 first.")
    admin.close()


def demo_lock_wait(_args: argparse.Namespace) -> None:
    """Lock-wait timeout, NOWAIT and SKIP LOCKED against a row held by another session."""
    _banner("LOCK WAITS - one session holds a row lock; another tries to use it")
    wh, prod = HOME_WAREHOUSE, 1
    holder, waiter = _connect(), _connect(lock_wait_s=2)
    h, w = holder.cursor(), waiter.cursor()
    h.execute("SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s FOR UPDATE", (wh, prod))
    print("  holder   : took an exclusive lock on the row and is idle")

    t0 = time.perf_counter()
    try:
        w.execute("UPDATE inventory SET stock_qty = stock_qty WHERE warehouse_id=%s AND product_id=%s", (wh, prod))
        print("  waiter   : UPDATE unexpectedly succeeded")
    except Error as exc:
        print(f"  waiter   : plain UPDATE waited {time.perf_counter() - t0:.1f}s -> {_fmt_err(exc)}")
    waiter.rollback()

    try:
        w.execute("SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s FOR UPDATE NOWAIT", (wh, prod))
        print("  waiter   : NOWAIT unexpectedly succeeded")
    except Error as exc:
        print(f"  waiter   : FOR UPDATE NOWAIT failed immediately -> {_fmt_err(exc)}")
    waiter.rollback()

    w.execute("SELECT stock_qty FROM inventory WHERE warehouse_id=%s AND product_id=%s FOR UPDATE SKIP LOCKED", (wh, prod))
    print(f"  waiter   : FOR UPDATE SKIP LOCKED returned {len(w.fetchall())} row(s) (locked row skipped)")
    waiter.rollback()
    holder.rollback()
    holder.close(); waiter.close()


def demo_skip_locked(_args: argparse.Namespace) -> None:
    """Two fulfilment workers claim DIFFERENT paid orders without blocking each other."""
    _banner("SKIP LOCKED - concurrent work-queue claims")
    sql = ("SELECT order_id FROM orders WHERE order_status = 'paid' "
           "ORDER BY created_at, order_id LIMIT 1 FOR UPDATE SKIP LOCKED")
    a, b = _connect(), _connect()
    ca, cb = a.cursor(), b.cursor()
    ca.execute(sql); got_a = ca.fetchall()
    cb.execute(sql); got_b = cb.fetchall()
    print(f"  worker A claimed order(s): {[r[0] for r in got_a]}")
    print(f"  worker B claimed order(s): {[r[0] for r in got_b]}   (B did not wait for A)")
    a.rollback(); b.rollback()
    a.close(); b.close()


def demo_partial(_args: argparse.Namespace) -> None:
    """SAVEPOINT: skip an unfulfillable item inside one transaction; compare with all-or-nothing."""
    _banner("SAVEPOINT - partial fulfilment vs all-or-nothing")
    user_id, addr = _identity()
    items = [{"product_id": 2, "qty": 1}, {"product_id": 3, "qty": 1_000_000}, {"product_id": 4, "qty": 1}]
    admin = _connect(autocommit=True)
    ac = admin.cursor()

    order_id = place_order(user_id, addr, DEMO_WAREHOUSE, items, allow_partial=True)
    ac.execute("SELECT product_id, quantity FROM order_items WHERE order_id=%s ORDER BY product_id", (order_id,))
    print(f"  allow_partial=1 -> order {order_id} created with lines (product, qty): {ac.fetchall()}")
    print("  product 3 (qty 1,000,000) was rolled back to the savepoint and skipped.")

    before = _scalar(ac, "SELECT COUNT(*) FROM orders")
    try:
        place_order(user_id, addr, DEMO_WAREHOUSE, items, allow_partial=False)
    except Error as exc:
        print(f"  allow_partial=0 -> {_fmt_err(exc)}")
    after = _scalar(ac, "SELECT COUNT(*) FROM orders")
    print(f"  orders before/after the failed all-or-nothing attempt: {before} / {after}  (atomicity)")

    cancel_order(order_id)
    print(f"  order {order_id} cancelled; its stock was returned by the compensating transaction.")
    admin.close()


def demo_optimistic(_args: argparse.Namespace) -> None:
    """Two users edit the same order from the same version: first wins, second is rejected."""
    _banner("OPTIMISTIC LOCKING - stale version is rejected")
    user_id, addr = _identity()
    order_id = place_order(user_id, addr, DEMO_WAREHOUSE, [{"product_id": 2, "qty": 1}])
    admin = _connect(autocommit=True)
    ac = admin.cursor()
    version = _scalar(ac, "SELECT row_version FROM orders WHERE order_id=%s", (order_id,))
    print(f"  order {order_id} created; both users read row_version={version}")

    update_order_status(order_id, version, "paid")
    print("  user 1: pending -> paid        OK")
    try:
        update_order_status(order_id, version, "paid", retry=False)
    except Error as exc:
        print(f"  user 2: stale version {version}   {_fmt_err(exc)}")
    new_version = _scalar(ac, "SELECT row_version FROM orders WHERE order_id=%s", (order_id,))
    try:
        cancel_order(order_id, expected_version=version, retry=False)
    except Error as exc:
        print(f"  cancel with stale version {version}: {_fmt_err(exc)}")
    cancel_order(order_id, expected_version=new_version)
    print(f"  cancel with fresh version {new_version}: OK (stock restored, order closed)")
    admin.close()


def demo_crash(_args: argparse.Namespace) -> None:
    """Kill a session in the middle of a transaction; prove nothing partial survives."""
    _banner("CRASH / KILL - atomicity and recovery after a session dies before COMMIT")
    user_id, addr = _identity()
    admin = _connect(autocommit=True)
    ac = admin.cursor()

    def snapshot() -> dict[str, Any]:
        return {
            "orders": _scalar(ac, "SELECT COUNT(*) FROM orders"),
            "order_items": _scalar(ac, "SELECT COUNT(*) FROM order_items"),
            "stock wh2 (p1-4)": _scalar(ac, "SELECT SUM(stock_qty) FROM inventory "
                                            "WHERE warehouse_id=%s AND product_id BETWEEN 1 AND 4", (DEMO_WAREHOUSE,)),
            "journal COMMITTED": _scalar(ac, "SELECT COUNT(*) FROM txn_journal WHERE status='COMMITTED'"),
            "integrity violations": _violations(ac),
        }

    before = snapshot()
    holder: dict[str, Any] = {}

    def victim() -> None:
        conn = _connect()
        cur = conn.cursor()
        cur.execute("SELECT CONNECTION_ID()")
        holder["id"] = cur.fetchone()[0]
        try:
            cur.execute("CALL sp_place_order(%s, %s, %s, CAST(%s AS JSON), 0, 8.0, @oid)",
                        (user_id, addr, DEMO_WAREHOUSE,
                         json.dumps([{"product_id": 1, "qty": 2}, {"product_id": 2, "qty": 2}])))
            holder["result"] = "completed (unexpected)"
        except Exception as exc:  # noqa: BLE001
            holder["result"] = _fmt_err(exc)

    t = threading.Thread(target=victim)
    t.start()
    while "id" not in holder:
        time.sleep(0.05)
    time.sleep(1.5)                                   # the procedure is now sleeping before COMMIT

    ac.execute("SELECT trx_rows_modified, trx_rows_locked FROM information_schema.INNODB_TRX "
               "WHERE trx_mysql_thread_id=%s", (holder["id"],))
    inflight = ac.fetchone()
    print(f"  in-flight transaction of connection {holder['id']}: rows_modified/rows_locked = {inflight}")
    ac.execute(f"KILL CONNECTION {int(holder['id'])}")
    print("  KILL CONNECTION issued (simulates client crash / network loss before COMMIT)")
    t.join(timeout=20)
    time.sleep(0.5)                                   # let InnoDB finish the rollback
    after = snapshot()

    print(f"  victim session outcome: {holder.get('result')}")
    print(format_ascii_table(["measure", "before", "after", "unchanged?"],
                             [[k, before[k], after[k], "yes" if before[k] == after[k] else "NO"] for k in before]))
    print("Expected: every row unchanged - InnoDB rolled the orphaned transaction back using the UNDO log.")
    admin.close()


def cmd_stress(args: argparse.Namespace) -> None:
    """Multi-threaded order placement on a hot set of rows with conservation-of-stock check."""
    _banner(f"STRESS - {args.workers} workers x {args.orders} orders on 4 hot inventory rows")
    user_id, addr = _identity()
    products = [1, 2, 3, 4]
    admin = _connect(autocommit=True)
    ac = admin.cursor()
    originals = {p: _stock(ac, DEMO_WAREHOUSE, p) for p in products}
    start_stock = 100_000
    for p in products:
        _set_stock(ac, DEMO_WAREHOUSE, p, start_stock)

    lock = threading.Lock()
    created: list[int] = []
    sold = {p: 0 for p in products}
    failures: list[str] = []
    total_attempts = [0]

    def worker(widx: int) -> None:
        rng = random.Random(1000 + widx)
        for _ in range(args.orders):
            chosen = rng.sample(products, rng.randint(1, 3))
            items = [{"product_id": p, "qty": rng.randint(1, 3)} for p in chosen]
            stats = Attempts()
            try:
                oid = place_order(user_id, addr, DEMO_WAREHOUSE, items, stats=stats)
                with lock:
                    created.append(oid)
                    for it in items:
                        sold[it["product_id"]] += it["qty"]
            except Exception as exc:  # noqa: BLE001
                with lock:
                    failures.append(_fmt_err(exc))
            with lock:
                total_attempts[0] += stats.attempts

    t0 = time.perf_counter()
    threads = [threading.Thread(target=worker, args=(i,)) for i in range(args.workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    elapsed = time.perf_counter() - t0

    rows = []
    ok = True
    for p in products:
        actual = _stock(ac, DEMO_WAREHOUSE, p)
        expected = start_stock - sold[p]
        ok &= actual == expected
        rows.append([p, start_stock, sold[p], expected, actual, "OK" if actual == expected else "MISMATCH"])
    print(format_ascii_table(["product", "start", "sold", "expected", "actual", "check"], rows))
    print(f"orders committed : {len(created)} in {elapsed:.2f}s  ({len(created) / elapsed:.1f} orders/s)")
    print(f"failed orders    : {len(failures)}")
    print(f"retried attempts : {total_attempts[0] - len(created) - len(failures)} (deadlock / lock-timeout retries)")
    print(f"integrity        : {_violations(ac)} violation(s) in vw_integrity_violations")
    print(f"conservation     : {'PASS' if ok else 'FAIL'} (stock = start - units sold, no lost updates)")

    if args.cancel_after:
        t0 = time.perf_counter()
        for oid in created:
            cancel_order(oid)
        back = all(_stock(ac, DEMO_WAREHOUSE, p) == start_stock for p in products)
        print(f"compensation     : cancelled {len(created)} orders in {time.perf_counter() - t0:.2f}s; "
              f"stock fully restored: {'PASS' if back else 'FAIL'}")

    for p in products:
        _set_stock(ac, DEMO_WAREHOUSE, p, originals[p])
    admin.close()


DEMOS: dict[str, Callable[[argparse.Namespace], None]] = {
    "isolation": demo_isolation,
    "lost-update": demo_lost_update,
    "deadlock": demo_deadlock,
    "lock-wait": demo_lock_wait,
    "skip-locked": demo_skip_locked,
    "partial": demo_partial,
    "optimistic": demo_optimistic,
    "crash": demo_crash,
}


def cmd_txn_demo(args: argparse.Namespace) -> None:
    names = list(DEMOS) if args.scenario == "all" else [args.scenario]
    for name in names:
        DEMOS[name](args)


# ============================================================================
# 4. OPERATIONAL COMMANDS
# ============================================================================
def cmd_verify(_args: argparse.Namespace) -> None:
    with get_connection(autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT violation, entity_id, detail FROM vw_integrity_violations LIMIT 200")
        rows = cur.fetchall()
    if not rows:
        print("Integrity check PASSED: vw_integrity_violations returned 0 rows.")
        return
    print(format_ascii_table(["violation", "entity_id", "detail"], rows))
    print(f"Integrity check FAILED: {len(rows)} violation(s) shown (max 200).")


def cmd_journal(args: argparse.Namespace) -> None:
    with get_connection(autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT journal_id, procedure_name, status, order_id, error_no, "
                    "LEFT(COALESCE(error_message,''), 50), finished_at "
                    "FROM txn_journal ORDER BY journal_id DESC LIMIT %s", (args.limit,))
        rows = cur.fetchall()
    print(format_ascii_table(["id", "procedure", "status", "order", "errno", "message", "finished_at"], rows))


def _parse_items(spec: str) -> list[dict[str, int]]:
    items = []
    for part in spec.split(","):
        pid, qty = part.split(":")
        items.append({"product_id": int(pid), "qty": int(qty)})
    return items


def cmd_place_order(args: argparse.Namespace) -> None:
    oid = place_order(args.user_id, args.address_id, args.warehouse, _parse_items(args.items),
                      allow_partial=args.partial)
    print(f"Order {oid} committed.")


def cmd_cancel_order(args: argparse.Namespace) -> None:
    cancel_order(args.order_id, args.expected_version)
    print(f"Order {args.order_id} cancelled and stock restored.")


def cmd_transfer(args: argparse.Namespace) -> None:
    transfer_stock(args.from_wh, args.to_wh, args.product, args.qty)
    print("Transfer committed.")


def register(sub: argparse._SubParsersAction) -> None:
    p = sub.add_parser("txn-demo", help="Run a concurrency / failure experiment (Block 5)")
    p.add_argument("scenario", choices=[*DEMOS, "all"])
    p.set_defaults(func=cmd_txn_demo)

    p = sub.add_parser("stress", help="Concurrent order-placement load test with stock-conservation check")
    p.add_argument("--workers", type=int, default=8)
    p.add_argument("--orders", type=int, default=25, help="orders per worker")
    p.add_argument("--cancel-after", action="store_true", help="cancel every order afterwards (compensation test)")
    p.set_defaults(func=cmd_stress)

    p = sub.add_parser("verify", help="Run the cross-table integrity checks (expects 0 violations)")
    p.set_defaults(func=cmd_verify)

    p = sub.add_parser("journal", help="Show the most recent transaction journal entries")
    p.add_argument("--limit", type=int, default=15)
    p.set_defaults(func=cmd_journal)

    p = sub.add_parser("place-order", help="Place an order transactionally")
    p.add_argument("--user-id", type=int, required=True)
    p.add_argument("--address-id", type=int, required=True)
    p.add_argument("--warehouse", type=int, default=DEMO_WAREHOUSE)
    p.add_argument("--items", required=True, help="product:qty pairs, e.g. 1:2,3:1")
    p.add_argument("--partial", action="store_true", help="skip unfulfillable items instead of failing")
    p.set_defaults(func=cmd_place_order)

    p = sub.add_parser("cancel-order", help="Cancel an order; restock inventory and refund payments")
    p.add_argument("order_id", type=int)
    p.add_argument("--expected-version", type=int, default=None)
    p.set_defaults(func=cmd_cancel_order)

    p = sub.add_parser("transfer", help="Move stock between warehouses (deadlock-free lock order)")
    p.add_argument("--from-wh", type=int, required=True)
    p.add_argument("--to-wh", type=int, required=True)
    p.add_argument("--product", type=int, required=True)
    p.add_argument("--qty", type=int, required=True)
    p.set_defaults(func=cmd_transfer)
