"""Block 4 - client-side performance harness (Weeks 10-12).

Reads the workload stored in ``perf_workload`` (created by sql/04_*.sql) so the
Python client and the SQL harness always execute exactly the same statements.

Typical session (PowerShell):

    $env:DB_PASSWORD = 'your_password'
    python -m app.cli perf-run     --label baseline --variant original
    #   ... apply the indexes from section 6 of sql/04_storage_indexing_optimization.sql ...
    python -m app.cli perf-run     --label indexed  --variant original  --analyze
    python -m app.cli perf-run     --label indexed  --variant optimized --analyze
    python -m app.cli perf-compare perf_results/baseline__original.json \
                                   perf_results/indexed__original.json \
                                   perf_results/indexed__optimized.json

Unlike the in-database harness (sp_run_benchmark) this client measures the
full round trip including result transfer, and reports median / p95 rather
than a mean, which is far less sensitive to a single cold-cache outlier.
"""
from __future__ import annotations

import argparse
import json
import statistics
import time
from pathlib import Path
from typing import Any

from mysql.connector import Error

from app.db import format_ascii_table, get_connection

DEFAULT_OUT_DIR = Path("perf_results")


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
def _load_workload(cur) -> list[dict[str, str]]:
    cur.execute(
        "SELECT query_id, description, technique, sql_original, sql_optimized "
        "FROM perf_workload ORDER BY query_id"
    )
    return [
        {
            "query_id": r[0],
            "description": r[1],
            "technique": r[2],
            "original": r[3],
            "optimized": r[4],
        }
        for r in cur.fetchall()
    ]


def _percentile(sorted_values: list[float], pct: float) -> float:
    if not sorted_values:
        return float("nan")
    k = (len(sorted_values) - 1) * pct
    lo, hi = int(k), min(int(k) + 1, len(sorted_values) - 1)
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (k - lo)


def _optimizer_cost(cur, sql: str) -> float | None:
    """Optimizer's estimated query cost from EXPLAIN FORMAT=JSON (None if unavailable)."""
    try:
        cur.execute("EXPLAIN FORMAT=JSON " + sql)
        plan = json.loads(cur.fetchone()[0])
        cost = plan.get("query_block", {}).get("cost_info", {}).get("query_cost")
        return float(cost) if cost is not None else None
    except (Error, ValueError, TypeError):
        return None


def _explain_analyze(cur, sql: str) -> str:
    try:
        cur.execute("EXPLAIN ANALYZE " + sql)
        rows = cur.fetchall()
        return "\n".join(str(r[0]) for r in rows)
    except Error as exc:  # pre-8.0.18 servers
        return f"(EXPLAIN ANALYZE unavailable: {exc})"


# ---------------------------------------------------------------------------
# commands
# ---------------------------------------------------------------------------
def cmd_perf_run(args: argparse.Namespace) -> None:
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    results: list[dict[str, Any]] = []

    with get_connection(autocommit=True) as conn:
        cur = conn.cursor()
        workload = _load_workload(cur)
        if args.only:
            wanted = {q.upper() for q in args.only}
            workload = [w for w in workload if w["query_id"] in wanted]

        for item in workload:
            sql = item[args.variant]
            record: dict[str, Any] = {
                "query_id": item["query_id"],
                "description": item["description"],
                "technique": item["technique"],
                "variant": args.variant,
                "label": args.label,
            }
            try:
                cur.execute(sql)           # warm-up: loads pages into the buffer pool
                cur.fetchall()

                timings_ms: list[float] = []
                rows_returned = 0
                for _ in range(args.reps):
                    t0 = time.perf_counter()
                    cur.execute(sql)
                    rows = cur.fetchall()
                    timings_ms.append((time.perf_counter() - t0) * 1000.0)
                    rows_returned = len(rows)

                ordered = sorted(timings_ms)
                record.update(
                    rows_returned=rows_returned,
                    median_ms=round(statistics.median(ordered), 3),
                    mean_ms=round(statistics.fmean(ordered), 3),
                    min_ms=round(ordered[0], 3),
                    p95_ms=round(_percentile(ordered, 0.95), 3),
                    optimizer_cost=_optimizer_cost(cur, sql),
                )
                if args.analyze:
                    record["explain_analyze"] = _explain_analyze(cur, sql)
            except Error as exc:
                record["error"] = f"{exc.errno}: {exc.msg}"
            results.append(record)

    out_file = out_dir / f"{args.label}__{args.variant}.json"
    out_file.write_text(json.dumps(results, indent=2), encoding="utf-8")

    headers = ["query", "rows", "median_ms", "mean_ms", "min_ms", "p95_ms", "opt_cost", "technique"]
    table_rows = [
        [
            r["query_id"],
            r.get("rows_returned", "ERR"),
            r.get("median_ms", r.get("error", "")),
            r.get("mean_ms", ""),
            r.get("min_ms", ""),
            r.get("p95_ms", ""),
            r.get("optimizer_cost", ""),
            r["technique"][:46],
        ]
        for r in results
    ]
    print(f"Run '{args.label}' / variant '{args.variant}' ({args.reps} timed reps + 1 warm-up)")
    print(format_ascii_table(headers, table_rows))
    print(f"Saved -> {out_file}")


def cmd_perf_compare(args: argparse.Namespace) -> None:
    runs: list[tuple[str, dict[str, dict[str, Any]]]] = []
    for path in args.files:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        name = Path(path).stem.replace("__", "/")
        runs.append((name, {r["query_id"]: r for r in data}))

    base_name, base = runs[0]
    headers = ["query"] + [f"{n} (ms)" for n, _ in runs]
    headers += [f"speedup {n}" for n, _ in runs[1:]]

    rows = []
    for qid in sorted(base):
        row: list[Any] = [qid]
        base_ms = base[qid].get("median_ms")
        for _, run in runs:
            row.append(run.get(qid, {}).get("median_ms", "-"))
        for _, run in runs[1:]:
            cur_ms = run.get(qid, {}).get("median_ms")
            if base_ms and cur_ms:
                row.append(f"{base_ms / cur_ms:.1f}x")
            else:
                row.append("-")
        rows.append(row)

    print(format_ascii_table(headers, rows))
    print("(median of the timed repetitions; speedup = baseline median / run median)")


def cmd_perf_explain(args: argparse.Namespace) -> None:
    with get_connection(autocommit=True) as conn:
        cur = conn.cursor()
        workload = {w["query_id"]: w for w in _load_workload(cur)}
        qid = args.query.upper()
        if qid not in workload:
            raise SystemExit(f"Unknown query id {qid}. Known: {', '.join(sorted(workload))}")
        sql = workload[qid][args.variant]
        print(f"-- {qid} [{args.variant}] {workload[qid]['description']}\n{sql}\n")
        cur.execute("EXPLAIN " + sql)
        headers = [c[0] for c in cur.description]
        print(format_ascii_table(headers, cur.fetchall()))
        print()
        cur.execute("EXPLAIN FORMAT=TREE " + sql)
        print(cur.fetchone()[0])
        if args.analyze:
            print()
            print(_explain_analyze(cur, sql))


# ---------------------------------------------------------------------------
# CLI registration (called from app/cli.py)
# ---------------------------------------------------------------------------
def register(sub: argparse._SubParsersAction) -> None:
    p_run = sub.add_parser("perf-run", help="Benchmark the stored workload (Block 4)")
    p_run.add_argument("--label", required=True, help="Run label, e.g. baseline or indexed")
    p_run.add_argument("--variant", choices=["original", "optimized"], default="original")
    p_run.add_argument("--reps", type=int, default=7, help="Timed repetitions per query")
    p_run.add_argument("--only", nargs="*", help="Restrict to query ids, e.g. W03 W04")
    p_run.add_argument("--analyze", action="store_true", help="Also capture EXPLAIN ANALYZE text")
    p_run.add_argument("--out", default=str(DEFAULT_OUT_DIR), help="Output directory for JSON")
    p_run.set_defaults(func=cmd_perf_run)

    p_cmp = sub.add_parser("perf-compare", help="Compare saved perf-run JSON files")
    p_cmp.add_argument("files", nargs="+", help="First file is the baseline")
    p_cmp.set_defaults(func=cmd_perf_compare)

    p_exp = sub.add_parser("perf-explain", help="Show the execution plan of one workload query")
    p_exp.add_argument("query", help="Query id, e.g. W03")
    p_exp.add_argument("--variant", choices=["original", "optimized"], default="original")
    p_exp.add_argument("--analyze", action="store_true")
    p_exp.set_defaults(func=cmd_perf_explain)
