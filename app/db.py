import os
import random
import time
from contextlib import contextmanager
from typing import Any, Callable, Iterable, Sequence, TypeVar

import mysql.connector
from mysql.connector import Error, errorcode

T = TypeVar("T")

RETRYABLE_ERRNOS = {
    errorcode.ER_LOCK_DEADLOCK,      # 1213
    errorcode.ER_LOCK_WAIT_TIMEOUT,  # 1205
}


def get_db_config() -> dict[str, Any]:
    """Build MySQL connection configuration from environment variables."""
    password = os.getenv("DB_PASSWORD")
    if password is None:
        raise RuntimeError(
            "DB_PASSWORD environment variable is not set. "
            "Set it before running (e.g., $env:DB_PASSWORD='your_password')."
        )
    return {
        "host": os.getenv("DB_HOST", "127.0.0.1"),
        "port": int(os.getenv("DB_PORT", "3306")),
        "user": os.getenv("DB_USER", "root"),
        "password": password,
        "database": os.getenv("DB_NAME", "ecommerce_adbms"),
        "autocommit": False,
        "charset": "utf8mb4",
    }


@contextmanager
def get_connection(autocommit: bool = False):
    """Context manager yielding a MySQL connection with safe cleanup."""
    cfg = get_db_config()
    cfg["autocommit"] = autocommit
    conn = mysql.connector.connect(**cfg)
    try:
        yield conn
        if not autocommit:
            conn.commit()
    except Exception:
        if not autocommit and conn.is_connected():
            conn.rollback()
        raise
    finally:
        if conn.is_connected():
            conn.close()


def run_with_retry(
    fn: Callable[[], T],
    max_attempts: int = 4,
    base_delay: float = 0.05,
) -> T:
    """Execute a database callable with exponential backoff and jitter on deadlocks."""
    for attempt in range(1, max_attempts + 1):
        try:
            return fn()
        except Error as exc:
            if exc.errno in RETRYABLE_ERRNOS and attempt < max_attempts:
                sleep_s = base_delay * (2 ** (attempt - 1)) + random.uniform(0, base_delay)
                time.sleep(sleep_s)
                continue
            raise
    raise RuntimeError("Unreachable retry loop exit")


def format_ascii_table(headers: Sequence[str], rows: Iterable[Sequence[Any]]) -> str:
    """Render query results as a clean ASCII table."""
    str_rows = [[("NULL" if val is None else str(val)) for val in row] for row in rows]
    widths = [len(h) for h in headers]
    for row in str_rows:
        for idx, cell in enumerate(row):
            if len(cell) > widths[idx]:
                widths[idx] = len(cell)

    sep = "+-" + "-+-".join("-" * w for w in widths) + "-+"
    header_line = "| " + " | ".join(h.ljust(widths[i]) for i, h in enumerate(headers)) + " |"
    lines = [sep, header_line, sep]
    for row in str_rows:
        lines.append("| " + " | ".join(row[i].ljust(widths[i]) for i in range(len(headers))) + " |")
    lines.append(sep)
    return "\n".join(lines)
