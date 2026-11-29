# E-Commerce Store & Inventory ADBMS (`ecommerce_adbms`)

Relational database implementation and Python CLI client for an e-commerce store and multi-warehouse inventory system, covering **Blocks 1 through 3** (Weeks 1–9).

## Project Scope (Blocks 1–3)

- **Block 1 — Schema, Seed & Integrity Constraints (`sql/01_schema_and_seed.sql`):**
  - Core entities: `users`, `categories`, `products`, `inventory`, `orders`, `order_items`, `payments`.
  - Strict SQL mode (`STRICT_TRANS_TABLES`), primary/foreign keys, `UNIQUE` constraints, and `CHECK` constraints (`price >= 0`, `stock_qty >= 0`, `quantity > 0`).
  - Baseline seed data and 7 constraint verification tests (negative values, duplicate keys, invalid foreign keys).
- **Block 2 — Analytical Queries, Views & Triggers (`sql/02_queries_views_triggers.sql`):**
  - Multi-table revenue joins, `WITH ROLLUP` category summaries, window functions (`SUM() OVER`, `RANK() OVER`), recursive CTE category paths, and `EXPLAIN` plan inspections.
  - Reporting views: `vw_address_full`, `vw_customer_order_summary`, `vw_product_sales`, `vw_warehouse_stock_status`.
  - Audit and business-rule triggers (`trg_inventory_au`, `trg_order_items_bi/ai/au/ad`, `trg_payments_ai/au`) with rollback verification.
- **Block 3 — BCNF Normalization & Lossless Verification (`sql/03_bcnf_normalization.sql`):**
  - Eliminates transitive and partial functional dependencies by decomposing location and fulfillment attributes into `countries`, `cities`, `addresses` (with a virtual generated column `default_owner_id` enforcing at most one default address per user), and `warehouses`.
  - Enforces cross-user shipping address integrity and verifies lossless join reconstruction (`mismatched_rows_expect_0 = 0`).
- **Python Application Layer (`app/`):**
  - `app/db.py`: Environment-configured MySQL connection (`DB_HOST`, `DB_PORT`, `DB_USER`, `DB_PASSWORD`, `DB_NAME`), ASCII table formatter, and retry helper with exponential backoff + jitter for deadlocks (`1213`) and lock wait timeouts (`1205`).
  - `app/cli.py`: Parameterized CLI for inspecting users, products, warehouse stock, customer orders, category revenue, and views.

## Repository Structure

```text
ecommerce_adbms/
├── .gitignore
├── README.md
├── requirements.txt
├── sql/
│   ├── 01_schema_and_seed.sql
│   ├── 02_queries_views_triggers.sql
│   └── 03_bcnf_normalization.sql
└── app/
    ├── __init__.py
    ├── db.py
    └── cli.py
```

## Setup & Execution

### 1. Create the Database and Run SQL Scripts (Blocks 1–3)

```powershell
mysql -u root -p -e "CREATE DATABASE IF NOT EXISTS ecommerce_adbms CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
mysql -u root -p ecommerce_adbms < sql/01_schema_and_seed.sql
mysql -u root -p ecommerce_adbms < sql/02_queries_views_triggers.sql
mysql -u root -p ecommerce_adbms < sql/03_bcnf_normalization.sql
```

### 2. Configure & Run the Python CLI

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt

$env:DB_HOST = "127.0.0.1"
$env:DB_PORT = "3306"
$env:DB_USER = "root"
$env:DB_PASSWORD = "your_mysql_password"
$env:DB_NAME = "ecommerce_adbms"

python -m app.cli products
python -m app.cli stock --warehouse 1
python -m app.cli orders --user-id 1
python -m app.cli revenue
```
