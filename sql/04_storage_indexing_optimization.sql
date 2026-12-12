-- ============================================================================
-- BLOCK 4: NORMALIZATION AUDIT, STORAGE/INDEXING/TUNING & QUERY OPTIMIZATION (Weeks 10-12)
-- Database : ecommerce_adbms          Requires: MySQL 8.0.18+ (EXPLAIN ANALYZE)
-- Depends  : sql/01, sql/02, sql/03 already executed.
-- Run with : mysql -u root -p < sql/04_storage_indexing_optimization.sql
--            (use the mysql CLI or MySQL Workbench; the script uses DELIMITER)
--
-- Layout
--   0. Session setup
--   1. Helper procedures (re-run safety, storage snapshots)
--   2. Reset to the un-indexed baseline (safe on first run)
--   3. Bulk data generation (deterministic, ~100k orders / ~200k line items)
--   4. WEEK 10  Normalization audit: functional-dependency checks on the loaded data
--   4B. WEEK 11 Storage profile (baseline): pages, row length, data vs index bytes
--   5. WEEK 12  Workload definition, baseline plans, baseline timings
--   6. WEEK 11  Indexing strategy (B-tree, covering, prefix, fulltext, hash,
--               histograms, partitioning, invisible/functional index experiments)
--   7. WEEK 12  Post-index plans and timings (index only, index + rewrite)
--   8. Before-vs-after report, storage overhead, write cost, index hygiene,
--      WEEK 11 database tuning and monitoring (digest, full-scan finder, slow-log settings)
-- ============================================================================

USE ecommerce_adbms;

-- 0. Session setup ----------------------------------------------------------
SET SESSION information_schema_stats_expiry = 0;   -- always read fresh table statistics
SET SESSION cte_max_recursion_depth = 200000;      -- needed by the number generator

-- ============================================================================
-- 1. HELPER PROCEDURES
-- ============================================================================
DELIMITER $$

-- DROP INDEX only when it exists (MySQL has no DROP INDEX IF EXISTS)
DROP PROCEDURE IF EXISTS sp_drop_index_if_exists$$
CREATE PROCEDURE sp_drop_index_if_exists(IN p_table VARCHAR(64), IN p_index VARCHAR(64))
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.STATISTICS
               WHERE TABLE_SCHEMA = DATABASE()
                 AND TABLE_NAME = p_table
                 AND INDEX_NAME = p_index) THEN
        SET @ddl = CONCAT('ALTER TABLE `', p_table, '` DROP INDEX `', p_index, '`');
        PREPARE ddl_stmt FROM @ddl;
        EXECUTE ddl_stmt;
        DEALLOCATE PREPARE ddl_stmt;
    END IF;
END$$

-- Return the database to the "no Block 4 indexes" state so the baseline is reproducible.
-- NOTE: idx_orders_user_created silently replaces the implicit FK index fk_orders_user,
--       so it must be swapped back in ONE statement (a FK needs a usable index at all times).
DROP PROCEDURE IF EXISTS sp_b4_reset_indexes$$
CREATE PROCEDURE sp_b4_reset_indexes()
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.STATISTICS
               WHERE TABLE_SCHEMA = DATABASE()
                 AND TABLE_NAME = 'orders'
                 AND INDEX_NAME = 'idx_orders_user_created') THEN
        ALTER TABLE orders
            DROP INDEX idx_orders_user_created,
            ADD INDEX fk_orders_user (user_id);
    END IF;
    CALL sp_drop_index_if_exists('orders',              'idx_orders_status_created');
    CALL sp_drop_index_if_exists('orders',              'idx_orders_created_cover');
    CALL sp_drop_index_if_exists('order_items',         'idx_oi_order_cover');
    CALL sp_drop_index_if_exists('payments',            'idx_payments_status_paid_cover');
    CALL sp_drop_index_if_exists('inventory',           'idx_inventory_stock');
    CALL sp_drop_index_if_exists('products',            'ft_products_name');
    CALL sp_drop_index_if_exists('users',               'idx_users_fullname_prefix');
    CALL sp_drop_index_if_exists('inventory_audit_log', 'idx_audit_product_time');
END$$

-- Capture data/index footprint of every base table under a label
DROP PROCEDURE IF EXISTS sp_take_storage_snapshot$$
CREATE PROCEDURE sp_take_storage_snapshot(IN p_label VARCHAR(30))
BEGIN
    DELETE FROM storage_snapshot WHERE snapshot_label = p_label;
    INSERT INTO storage_snapshot
        (snapshot_label, table_name, table_rows, avg_row_length,
         data_bytes, index_bytes, data_free_bytes, row_format)
    SELECT p_label, TABLE_NAME, TABLE_ROWS, AVG_ROW_LENGTH,
           DATA_LENGTH, INDEX_LENGTH, DATA_FREE, ROW_FORMAT
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE';
END$$

DELIMITER ;

CREATE TABLE IF NOT EXISTS storage_snapshot (
    snapshot_label  VARCHAR(30) NOT NULL,
    table_name      VARCHAR(64) NOT NULL,
    table_rows      BIGINT      NULL,
    avg_row_length  BIGINT      NULL,
    data_bytes      BIGINT      NULL,
    index_bytes     BIGINT      NULL,
    data_free_bytes BIGINT      NULL,
    row_format      VARCHAR(20) NULL,
    taken_at        TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (snapshot_label, table_name)
) ENGINE=InnoDB;

-- ============================================================================
-- 2. RESET TO BASELINE (no-ops on a first run)
-- ============================================================================
CALL sp_b4_reset_indexes();

-- Remove any previously generated benchmark rows (cascades do not fire triggers)
DELETE p FROM payments p
JOIN orders o ON o.order_id = p.order_id
JOIN users  u ON u.user_id  = o.user_id
WHERE u.email LIKE 'bench.user%';

DELETE o FROM orders o
JOIN users u ON u.user_id = o.user_id
WHERE u.email LIKE 'bench.user%';

DELETE FROM users    WHERE email LIKE 'bench.user%';   -- cascades to addresses
DELETE FROM products WHERE sku   LIKE 'BNCH-%';        -- cascades to inventory
DELETE FROM inventory_audit_log WHERE changed_by = 'bench-seed@localhost';

DROP TABLE IF EXISTS sku_lookup_hash;
DROP TABLE IF EXISTS sku_lookup_btree;

-- ============================================================================
-- 3. BULK DATA GENERATION (deterministic: no RAND(), so every run is identical)
-- ============================================================================
-- Target volumes:  20,000 users | 2,000 products | 100,000 orders
--                  ~200,000 order_items | ~80,000 completed payments | 3 warehouses
-- Distribution:    order status  pending 10% | paid 30% | shipped 20% | delivered 30% | cancelled 10%
--                  created_at    uniform over 700 days starting 2025-01-01

DROP TABLE IF EXISTS seq_numbers;
CREATE TABLE seq_numbers (n INT UNSIGNED NOT NULL PRIMARY KEY) ENGINE=InnoDB;

INSERT INTO seq_numbers (n)
WITH RECURSIVE gen (n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM gen WHERE n < 100000
)
SELECT n FROM gen;

-- 3.1 Extra geography and warehouses (Block 3 tables)
INSERT IGNORE INTO cities (city_name, country_id)
SELECT x.city_name, co.country_id
FROM countries co
JOIN (SELECT 'Nakuru' AS city_name UNION ALL SELECT 'Eldoret' UNION ALL SELECT 'Thika') x
WHERE co.country_code = 'KE';

INSERT INTO warehouses (warehouse_id, warehouse_code, warehouse_name, city_id)
SELECT 2, 'WH-MSA-01', 'Mombasa Coastal Depot', city_id
FROM cities WHERE city_name = 'Mombasa' LIMIT 1
ON DUPLICATE KEY UPDATE warehouse_name = VALUES(warehouse_name);

INSERT INTO warehouses (warehouse_id, warehouse_code, warehouse_name, city_id)
SELECT 3, 'WH-KSM-01', 'Kisumu Lakeside Depot', city_id
FROM cities WHERE city_name = 'Kisumu' LIMIT 1
ON DUPLICATE KEY UPDATE warehouse_name = VALUES(warehouse_name);

-- 3.2 Users and one default address each
INSERT INTO users (full_name, email, phone)
SELECT CONCAT('Bench User ', s.n),
       CONCAT('bench.user', s.n, '@example.com'),
       CONCAT('+2547', LPAD(s.n, 8, '0'))
FROM seq_numbers s
WHERE s.n <= 20000;

SET @city_count = (SELECT COUNT(*) FROM cities);

INSERT INTO addresses (user_id, street_line, city_id, is_default)
SELECT u.user_id,
       CONCAT(1 + (u.user_id % 200), ' Bench Street'),
       c.city_id,
       1
FROM users u
JOIN (SELECT city_id, ROW_NUMBER() OVER (ORDER BY city_id) - 1 AS rn FROM cities) c
  ON c.rn = u.user_id % @city_count
WHERE u.email LIKE 'bench.user%';

-- 3.3 Products and stock in all three warehouses
INSERT INTO products (sku, name, category_id, unit_price)
SELECT CONCAT('BNCH-', LPAD(s.n, 5, '0')),
       CONCAT('Bench Product ', s.n, ' ', ELT(1 + s.n % 5, 'Pro', 'Lite', 'Max', 'Mini', 'Ultra')),
       2 + (s.n % 3),
       500 + ((s.n * 37) % 90000) + 0.50
FROM seq_numbers s
WHERE s.n <= 2000;

INSERT INTO inventory (warehouse_id, product_id, stock_qty)
SELECT w.warehouse_id, p.product_id, (p.product_id * w.warehouse_id * 7) % 200
FROM products p
CROSS JOIN warehouses w
WHERE p.sku LIKE 'BNCH-%';

-- 3.4 Orders: every bench user receives exactly 5 orders (7919 is coprime with 20000)
SET @bench_first_user = (SELECT MIN(user_id) FROM users WHERE email LIKE 'bench.user%');

INSERT INTO orders (user_id, shipping_address_id, order_status, total_amount, created_at)
SELECT ua.user_id,
       ua.address_id,
       ELT(1 + (s.n % 10), 'pending', 'paid', 'paid', 'paid', 'shipped', 'shipped',
                           'delivered', 'delivered', 'delivered', 'cancelled'),
       0.00,
       TIMESTAMPADD(SECOND, (s.n * 7919) % 86400,
           TIMESTAMPADD(DAY, (s.n * 13) % 700, '2025-01-01 00:00:00'))
FROM seq_numbers s
JOIN (SELECT user_id, address_id,
             ROW_NUMBER() OVER (ORDER BY user_id) - 1 AS idx
      FROM addresses
      WHERE is_default = 1 AND user_id >= @bench_first_user) ua
  ON ua.idx = (s.n * 7919) % 20000
WHERE s.n <= 100000;

-- 3.5 Line items. The per-row total trigger is dropped during the bulk load (200k
--     recalculations of the same header would dominate load time) and recreated
--     below; header totals are then reconciled with ONE set-based UPDATE.
DROP TRIGGER IF EXISTS trg_order_items_ai;

INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT o.order_id,
       p.product_id,
       1 + ((o.rn + k.k) % 5),
       p.unit_price
FROM (SELECT order_id, ROW_NUMBER() OVER (ORDER BY order_id) AS rn
      FROM orders WHERE user_id >= @bench_first_user) o
JOIN (SELECT 1 AS k UNION ALL SELECT 2 UNION ALL SELECT 3) k
  ON k.k <= 1 + (o.rn % 3)
JOIN (SELECT product_id, unit_price,
             ROW_NUMBER() OVER (ORDER BY product_id) - 1 AS pidx
      FROM products WHERE sku LIKE 'BNCH-%') p
  ON p.pidx = (o.rn * 17 + k.k * 101) % 2000;

UPDATE orders o
JOIN (SELECT order_id, SUM(quantity * unit_price) AS item_total
      FROM order_items GROUP BY order_id) x ON x.order_id = o.order_id
SET o.total_amount = x.item_total
WHERE o.user_id >= @bench_first_user;

DELIMITER $$
CREATE TRIGGER trg_order_items_ai
AFTER INSERT ON order_items
FOR EACH ROW
BEGIN
    UPDATE orders
    SET total_amount = (
        SELECT COALESCE(SUM(quantity * unit_price), 0.00)
        FROM order_items
        WHERE order_id = NEW.order_id
    )
    WHERE order_id = NEW.order_id;
END$$
DELIMITER ;

-- 3.6 Payments: completed for confirmed orders, failed attempt for half the pending ones
INSERT INTO payments (order_id, payment_method, amount, payment_status, paid_at)
SELECT o.order_id,
       ELT(1 + (o.order_id % 4), 'card', 'mpesa', 'bank_transfer', 'wallet'),
       o.total_amount,
       'completed',
       o.created_at
FROM orders o
WHERE o.user_id >= @bench_first_user
  AND o.order_status IN ('paid', 'shipped', 'delivered');

INSERT INTO payments (order_id, payment_method, amount, payment_status, paid_at)
SELECT o.order_id, 'mpesa', o.total_amount, 'failed', NULL
FROM orders o
WHERE o.user_id >= @bench_first_user
  AND o.order_status = 'pending'
  AND o.order_id % 2 = 0;

ANALYZE TABLE users, addresses, products, inventory, orders, order_items, payments;

SELECT
    (SELECT COUNT(*) FROM users)       AS users_cnt,
    (SELECT COUNT(*) FROM products)    AS products_cnt,
    (SELECT COUNT(*) FROM inventory)   AS inventory_cnt,
    (SELECT COUNT(*) FROM orders)      AS orders_cnt,
    (SELECT COUNT(*) FROM order_items) AS order_items_cnt,
    (SELECT COUNT(*) FROM payments)    AS payments_cnt;

-- Sanity: no header/line-item drift after the bulk load (expect 0)
SELECT COUNT(*) AS total_mismatch_expect_0
FROM orders o
LEFT JOIN (SELECT order_id, SUM(quantity * unit_price) AS t FROM order_items GROUP BY order_id) s
       ON s.order_id = o.order_id
WHERE o.total_amount <> COALESCE(s.t, 0);

-- ============================================================================
-- 4. WEEK 10 - DATABASE DESIGN THEORY & NORMALIZATION: FUNCTIONAL-DEPENDENCY AUDIT
-- ============================================================================
-- Normalization claims are statements about functional dependencies (FDs). A schema
-- declares them through keys, but data can only be trusted if the FDs actually hold.
-- Each query below tests one FD  X -> Y : it lists every X value that maps to MORE THAN
-- ONE Y value. An FD holds in the data when its query returns ZERO rows.
-- (Data can only refute an FD, never prove it: the FDs come from business rules, the
--  queries are a regression test that the loaded data respects them.)

-- FD catalogue (determinant -> dependent), and why each relation is in BCNF:
--   users       user_id -> full_name, email, phone       | email -> user_id            (both determinants are keys)
--   categories  category_id -> name, parent_id           | name -> category_id         (keys)
--   products    product_id -> sku, name, category_id, unit_price | sku -> product_id   (keys)
--   countries   country_id -> code, name | code -> name | name -> code                 (all keys)
--   cities      city_id -> city_name, country_id | (city_name, country_id) -> city_id  (keys)  [city -> country moved out of orders in Block 3]
--   addresses   address_id -> user_id, street_line, city_id, postal_code               (key)
--   warehouses  warehouse_id -> code, name, city_id | code -> warehouse_id             (keys)
--   inventory   (warehouse_id, product_id) -> stock_qty                                (composite key)
--   orders      order_id -> user_id, shipping_address_id, status, total, created_at    (key)
--   order_items (order_id, product_id) -> quantity, unit_price                         (composite key)
--   payments    payment_id -> order_id, method, amount, status, paid_at                (key)
-- DELIBERATE, CONTROLLED REDUNDANCY (not a normal-form violation by accident):
--   * order_items.unit_price is a price SNAPSHOT: product_id -> unit_price is intentionally NOT an FD
--     across time (a later catalogue change must not rewrite old invoices).
--   * orders.total_amount = SUM(quantity * unit_price) is derived data kept by triggers for fast
--     reads; section 4.3 verifies it never drifts.

-- 4.1 FDs that must hold (expect 0 rows from each)
SELECT 'city_id -> country_id' AS fd, COUNT(*) AS violating_determinants_expect_0 FROM (
    SELECT city_id FROM cities GROUP BY city_id HAVING COUNT(DISTINCT country_id) > 1) v
UNION ALL
SELECT 'city_name -> country (via cities, per country_id)', COUNT(*) FROM (
    SELECT city_name, country_id FROM cities GROUP BY city_name, country_id HAVING COUNT(*) > 1) v
UNION ALL
SELECT 'country_code -> country_name', COUNT(*) FROM (
    SELECT country_code FROM countries GROUP BY country_code HAVING COUNT(DISTINCT country_name) > 1) v
UNION ALL
SELECT 'sku -> product_id', COUNT(*) FROM (
    SELECT sku FROM products GROUP BY sku HAVING COUNT(DISTINCT product_id) > 1) v
UNION ALL
SELECT 'email -> user_id', COUNT(*) FROM (
    SELECT email FROM users GROUP BY email HAVING COUNT(DISTINCT user_id) > 1) v
UNION ALL
SELECT 'address_id -> user_id (an address has one owner)', COUNT(*) FROM (
    SELECT address_id FROM addresses GROUP BY address_id HAVING COUNT(DISTINCT user_id) > 1) v
UNION ALL
SELECT 'orders.shipping_address_id -> orders.user_id (composite FK effect)', COUNT(*) FROM (
    SELECT shipping_address_id FROM orders WHERE shipping_address_id IS NOT NULL
    GROUP BY shipping_address_id HAVING COUNT(DISTINCT user_id) > 1) v
UNION ALL
SELECT '(warehouse_id, product_id) -> stock_qty', COUNT(*) FROM (
    SELECT warehouse_id, product_id FROM inventory GROUP BY warehouse_id, product_id HAVING COUNT(*) > 1) v
UNION ALL
SELECT '(order_id, product_id) -> quantity, unit_price', COUNT(*) FROM (
    SELECT order_id, product_id FROM order_items GROUP BY order_id, product_id HAVING COUNT(*) > 1) v;

-- 4.2 Redundancy that normalization removed: how often would the denormalized city/country
--     text have been repeated? (Block 1 stored it on every order row.)
SELECT COUNT(*)                                   AS orders_total,
       COUNT(DISTINCT shipping_address_id)        AS distinct_addresses,
       COUNT(*) - COUNT(DISTINCT shipping_address_id) AS repeated_address_copies_avoided
FROM orders;

-- 4.3 Controlled redundancy check: header total must equal the sum of its lines (expect 0)
SELECT COUNT(*) AS total_drift_expect_0
FROM orders o
LEFT JOIN (SELECT order_id, SUM(quantity * unit_price) AS t FROM order_items GROUP BY order_id) s
       ON s.order_id = o.order_id
WHERE o.total_amount <> COALESCE(s.t, 0);

-- 4.4 Lossless-join test for the Block 3 decomposition at scale: rejoining orders to
--     addresses/cities/countries must reproduce every order exactly once (expect 0 and 0).
SELECT (SELECT COUNT(*) FROM orders)
     - (SELECT COUNT(*) FROM orders o
        JOIN vw_address_full v ON v.address_id = o.shipping_address_id) AS orders_lost_or_duplicated_expect_0;

SELECT COUNT(*) AS orders_with_foreign_owner_expect_0
FROM orders o JOIN addresses a ON a.address_id = o.shipping_address_id
WHERE a.user_id <> o.user_id;

-- 4.5 Cost of normalization: the price of the 4-table join that BCNF introduced.
--     Compare plans/time of the normalized lookup (3 joins) with the user's stored address row.
EXPLAIN FORMAT=TREE
SELECT o.order_id, v.street_line, v.city_name, v.country_name
FROM orders o JOIN vw_address_full v ON v.address_id = o.shipping_address_id
WHERE o.user_id = 100;

-- ============================================================================
-- 4B. WEEK 11 - STORAGE PROFILE (baseline, before any Block 4 index)
-- ============================================================================
-- 4B.1 Engine parameters that govern physical layout and durability
SELECT @@version                          AS mysql_version,
       @@innodb_page_size                 AS page_size_bytes,
       ROUND(@@innodb_buffer_pool_size / 1024 / 1024) AS buffer_pool_mb,
       @@innodb_file_per_table            AS file_per_table,
       @@innodb_adaptive_hash_index       AS adaptive_hash_index,
       @@innodb_flush_log_at_trx_commit   AS flush_log_at_commit,
       @@default_storage_engine           AS default_engine;

CALL sp_take_storage_snapshot('1_loaded_baseline');

-- 4B.2 Footprint per table: rows, average row length, data vs index bytes
SELECT table_name,
       table_rows,
       avg_row_length,
       ROUND(data_bytes  / 1024 / 1024, 2) AS data_mb,
       ROUND(index_bytes / 1024 / 1024, 2) AS index_mb,
       ROUND(data_free_bytes / 1024 / 1024, 2) AS free_mb,
       row_format
FROM storage_snapshot
WHERE snapshot_label = '1_loaded_baseline'
ORDER BY data_bytes DESC;

-- 4B.3 Per-index size from InnoDB persistent statistics (pages * page size)
SELECT table_name, index_name,
       ROUND(stat_value * @@innodb_page_size / 1024 / 1024, 2) AS size_mb
FROM mysql.innodb_index_stats
WHERE database_name = DATABASE() AND stat_name = 'size'
ORDER BY table_name, size_mb DESC;

-- 4B.4 Rows per page and B+tree height estimate for the two largest tables
--     rows_per_page ~ page_size / avg_row_length (before fill factor / page header overhead)
SELECT table_name,
       table_rows,
       avg_row_length,
       FLOOR(@@innodb_page_size / NULLIF(avg_row_length, 0)) AS approx_rows_per_leaf_page,
       CEILING(table_rows / FLOOR(@@innodb_page_size / NULLIF(avg_row_length, 0))) AS approx_leaf_pages
FROM storage_snapshot
WHERE snapshot_label = '1_loaded_baseline'
  AND table_name IN ('orders', 'order_items', 'payments');

-- ============================================================================
-- 5. WEEK 12 - WORKLOAD, BASELINE PLANS AND BASELINE TIMINGS
-- ============================================================================
-- The workload is stored in a table so the SQL harness (below) and the Python
-- client (app/perf.py) execute exactly the same statements.
-- Convention: string literals inside the stored query text use DOUBLE quotes so
-- the text can be wrapped in single quotes here without escaping.

DROP TABLE IF EXISTS perf_results;
DROP TABLE IF EXISTS perf_workload;
DROP TABLE IF EXISTS perf_write_cost;

CREATE TABLE perf_workload (
    query_id      VARCHAR(8)   NOT NULL PRIMARY KEY,
    description   VARCHAR(200) NOT NULL,
    technique     VARCHAR(120) NOT NULL,
    sql_original  TEXT         NOT NULL,
    sql_optimized TEXT         NOT NULL
) ENGINE=InnoDB;

CREATE TABLE perf_results (
    result_id  BIGINT AUTO_INCREMENT PRIMARY KEY,
    query_id   VARCHAR(8)  NOT NULL,
    run_label  VARCHAR(20) NOT NULL,                       -- baseline | indexed
    variant    VARCHAR(10) NOT NULL,                       -- original | optimized
    rep        INT         NOT NULL,                       -- 0 = warm-up (ignored in averages)
    elapsed_us BIGINT      NOT NULL,
    KEY idx_perf_lookup (query_id, run_label, variant, rep)
) ENGINE=InnoDB;

CREATE TABLE perf_write_cost (
    run_label     VARCHAR(20) NOT NULL PRIMARY KEY,
    rows_written  INT         NOT NULL,
    insert_ms     DECIMAL(12,3) NOT NULL,
    delete_ms     DECIMAL(12,3) NOT NULL,
    recorded_at   TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

INSERT INTO perf_workload (query_id, description, technique, sql_original, sql_optimized) VALUES
('W01', 'Customer order history inside a date window',
 'Composite index: equality + range + sort order',
 'SELECT order_id, order_status, total_amount, created_at FROM orders WHERE user_id = 100 AND created_at >= "2026-01-01" ORDER BY created_at DESC',
 'SELECT order_id, order_status, total_amount, created_at FROM orders WHERE user_id = 100 AND created_at >= "2026-01-01" ORDER BY created_at DESC'),

('W02', 'Monthly revenue by order status',
 'Covering range index (index-only scan)',
 'SELECT order_status, COUNT(*) AS orders_n, SUM(total_amount) AS revenue FROM orders WHERE created_at >= "2026-03-01" AND created_at < "2026-04-01" GROUP BY order_status',
 'SELECT order_status, COUNT(*) AS orders_n, SUM(total_amount) AS revenue FROM orders WHERE created_at >= "2026-03-01" AND created_at < "2026-04-01" GROUP BY order_status'),

('W03', 'Oldest 50 pending orders (fulfilment work queue)',
 'Composite index removes filesort (equality + ORDER BY)',
 'SELECT order_id, user_id, created_at FROM orders WHERE order_status = "pending" ORDER BY created_at LIMIT 50',
 'SELECT order_id, user_id, created_at FROM orders WHERE order_status = "pending" ORDER BY created_at LIMIT 50'),

('W04', 'Revenue for March 2026 using YEAR()/MONTH()',
 'Rewrite: make the predicate sargable (function on column -> range)',
 'SELECT COUNT(*) AS n, SUM(total_amount) AS revenue FROM orders WHERE YEAR(created_at) = 2026 AND MONTH(created_at) = 3',
 'SELECT COUNT(*) AS n, SUM(total_amount) AS revenue FROM orders WHERE created_at >= "2026-03-01" AND created_at < "2026-04-01"'),

('W05', 'Top 10 products by confirmed revenue in 2026 (3-table join)',
 'Covering index on order_items + range on orders',
 'SELECT p.product_id, p.name, SUM(oi.quantity * oi.unit_price) AS revenue FROM orders o JOIN order_items oi ON oi.order_id = o.order_id JOIN products p ON p.product_id = oi.product_id WHERE o.created_at >= "2026-01-01" AND o.order_status IN ("paid","shipped","delivered") GROUP BY p.product_id, p.name ORDER BY revenue DESC LIMIT 10',
 'SELECT p.product_id, p.name, SUM(oi.quantity * oi.unit_price) AS revenue FROM orders o JOIN order_items oi ON oi.order_id = o.order_id JOIN products p ON p.product_id = oi.product_id WHERE o.created_at >= "2026-01-01" AND o.order_status IN ("paid","shipped","delivered") GROUP BY p.product_id, p.name ORDER BY revenue DESC LIMIT 10'),

('W06', 'Low-stock report through vw_warehouse_stock_status',
 'Rewrite: filter on the raw column instead of a CASE-derived label',
 'SELECT warehouse_id, product_id, stock_qty FROM vw_warehouse_stock_status WHERE stock_status = "LOW_STOCK"',
 'SELECT warehouse_id, product_id, stock_qty FROM inventory WHERE stock_qty > 0 AND stock_qty < 20'),

('W07', 'Completed-payment reconciliation by method (2026)',
 'Covering composite index (equality + range + group)',
 'SELECT payment_method, COUNT(*) AS n, SUM(amount) AS total FROM payments WHERE payment_status = "completed" AND paid_at >= "2026-01-01" GROUP BY payment_method',
 'SELECT payment_method, COUNT(*) AS n, SUM(amount) AS total FROM payments WHERE payment_status = "completed" AND paid_at >= "2026-01-01" GROUP BY payment_method'),

('W08', 'Login lookup by e-mail',
 'Rewrite: remove LOWER() (collation is already case-insensitive)',
 'SELECT user_id, full_name FROM users WHERE LOWER(email) = "bench.user777@example.com"',
 'SELECT user_id, full_name FROM users WHERE email = "bench.user777@example.com"'),

('W09', 'Deep pagination of the order list (page 4001, 20 rows/page)',
 'Rewrite: keyset (seek) pagination instead of OFFSET',
 'SELECT order_id, user_id, total_amount FROM orders ORDER BY order_id LIMIT 20 OFFSET 80000',
 'SELECT order_id, user_id, total_amount FROM orders WHERE order_id > 80004 ORDER BY order_id LIMIT 20'),

('W10', 'Catalog keyword search for "Ultra"',
 'Rewrite: LIKE %x% -> FULLTEXT inverted index',
 'SELECT product_id, name FROM products WHERE name LIKE "%Ultra%"',
 'SELECT product_id, name FROM products WHERE MATCH(name) AGAINST("Ultra" IN BOOLEAN MODE)');

DELIMITER $$

-- Time every workload statement. COUNT(*) over a derived table forces full
-- execution while avoiding the cost of shipping rows to the client.
-- SYSDATE(6) (not NOW) is required: NOW() is frozen for the whole routine call.
DROP PROCEDURE IF EXISTS sp_run_benchmark$$
CREATE PROCEDURE sp_run_benchmark(
    IN p_run_label VARCHAR(20),
    IN p_variant   VARCHAR(10),
    IN p_reps      INT
)
BEGIN
    DECLARE v_done TINYINT DEFAULT 0;
    DECLARE v_id   VARCHAR(8);
    DECLARE v_orig TEXT;
    DECLARE v_opt  TEXT;
    DECLARE v_i    INT;
    DECLARE v_t0   DATETIME(6);
    DECLARE v_us   BIGINT;
    DECLARE cur CURSOR FOR
        SELECT query_id, sql_original, sql_optimized FROM perf_workload ORDER BY query_id;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DELETE FROM perf_results WHERE run_label = p_run_label AND variant = p_variant;

    OPEN cur;
    query_loop: LOOP
        FETCH cur INTO v_id, v_orig, v_opt;
        IF v_done = 1 THEN LEAVE query_loop; END IF;

        SET @bench_sql = CONCAT('SELECT COUNT(*) INTO @bench_sink FROM (',
                                IF(p_variant = 'optimized', v_opt, v_orig),
                                ') AS bench_q');
        PREPARE bench_stmt FROM @bench_sql;

        SET v_i = 0;                                   -- rep 0 is the warm-up run
        WHILE v_i <= p_reps DO
            SET v_t0 = SYSDATE(6);
            EXECUTE bench_stmt;
            SET v_us = TIMESTAMPDIFF(MICROSECOND, v_t0, SYSDATE(6));
            INSERT INTO perf_results (query_id, run_label, variant, rep, elapsed_us)
            VALUES (v_id, p_run_label, p_variant, v_i, v_us);
            SET v_i = v_i + 1;
        END WHILE;

        DEALLOCATE PREPARE bench_stmt;
    END LOOP;
    CLOSE cur;
END$$

-- EXPLAIN FORMAT=TREE for every workload statement
DROP PROCEDURE IF EXISTS sp_explain_workload$$
CREATE PROCEDURE sp_explain_workload(IN p_variant VARCHAR(10))
BEGIN
    DECLARE v_done TINYINT DEFAULT 0;
    DECLARE v_id   VARCHAR(8);
    DECLARE v_orig TEXT;
    DECLARE v_opt  TEXT;
    DECLARE cur CURSOR FOR
        SELECT query_id, sql_original, sql_optimized FROM perf_workload ORDER BY query_id;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    OPEN cur;
    explain_loop: LOOP
        FETCH cur INTO v_id, v_orig, v_opt;
        IF v_done = 1 THEN LEAVE explain_loop; END IF;
        SELECT v_id AS query_id, p_variant AS variant;
        SET @explain_sql = CONCAT('EXPLAIN FORMAT=TREE ',
                                  IF(p_variant = 'optimized', v_opt, v_orig));
        PREPARE explain_stmt FROM @explain_sql;
        EXECUTE explain_stmt;
        DEALLOCATE PREPARE explain_stmt;
    END LOOP;
    CLOSE cur;
END$$

-- Write amplification probe: insert p_rows order headers, then delete them again.
DROP PROCEDURE IF EXISTS sp_write_cost_test$$
CREATE PROCEDURE sp_write_cost_test(IN p_label VARCHAR(20), IN p_rows INT)
BEGIN
    DECLARE v_i      INT DEFAULT 0;
    DECLARE v_user   INT;
    DECLARE v_addr   INT;
    DECLARE v_maxid  INT;
    DECLARE v_t0     DATETIME(6);
    DECLARE v_ins_ms DECIMAL(12,3);
    DECLARE v_del_ms DECIMAL(12,3);

    SELECT a.user_id, a.address_id INTO v_user, v_addr
    FROM addresses a JOIN users u ON u.user_id = a.user_id
    WHERE u.email LIKE 'bench.user%'
    ORDER BY a.user_id LIMIT 1;

    SELECT MAX(order_id) INTO v_maxid FROM orders;

    SET v_t0 = SYSDATE(6);
    START TRANSACTION;
    WHILE v_i < p_rows DO
        INSERT INTO orders (user_id, shipping_address_id, order_status, total_amount, created_at)
        VALUES (v_user, v_addr, 'pending', 0.00,
                TIMESTAMPADD(SECOND, v_i, '2026-06-01 00:00:00'));
        SET v_i = v_i + 1;
    END WHILE;
    COMMIT;
    SET v_ins_ms = TIMESTAMPDIFF(MICROSECOND, v_t0, SYSDATE(6)) / 1000;

    SET v_t0 = SYSDATE(6);
    DELETE FROM orders WHERE order_id > v_maxid AND user_id = v_user;
    SET v_del_ms = TIMESTAMPDIFF(MICROSECOND, v_t0, SYSDATE(6)) / 1000;

    REPLACE INTO perf_write_cost (run_label, rows_written, insert_ms, delete_ms)
    VALUES (p_label, p_rows, v_ins_ms, v_del_ms);
END$$

DELIMITER ;

-- 5.1 Baseline execution plans (no Block 4 indexes yet)
CALL sp_explain_workload('original');

-- Operator-level actuals for two representative queries (EXPLAIN ANALYZE executes them)
EXPLAIN ANALYZE
SELECT order_id, user_id, created_at
FROM orders WHERE order_status = 'pending' ORDER BY created_at LIMIT 50;

EXPLAIN ANALYZE
SELECT p.product_id, p.name, SUM(oi.quantity * oi.unit_price) AS revenue
FROM orders o
JOIN order_items oi ON oi.order_id = o.order_id
JOIN products p     ON p.product_id = oi.product_id
WHERE o.created_at >= '2026-01-01' AND o.order_status IN ('paid','shipped','delivered')
GROUP BY p.product_id, p.name ORDER BY revenue DESC LIMIT 10;

-- 5.2 Baseline timings (1 warm-up + 5 measured repetitions per statement)
CALL sp_run_benchmark('baseline', 'original', 5);
CALL sp_write_cost_test('baseline', 5000);

-- ============================================================================
-- 6. WEEK 11 - INDEXING STRATEGY
-- ============================================================================
-- 6.1 B+tree indexes designed from the workload (see report for the E-S-R reasoning:
--     Equality columns first, then Sort columns, then Range columns).

-- W01: equality on user_id, range + order on created_at.
--      Also supersedes the implicit FK index fk_orders_user (user_id) - MySQL drops it silently.
CREATE INDEX idx_orders_user_created ON orders (user_id, created_at);

-- W03: equality on order_status then rows already sorted by created_at.
CREATE INDEX idx_orders_status_created ON orders (order_status, created_at);

-- W02/W04/W05: range on created_at; order_status and total_amount ride along so the
--              query is answered from the index alone ("Using index").
CREATE INDEX idx_orders_created_cover ON orders (created_at, order_status, total_amount);

-- W05: join probe on order_id that also returns quantity and unit_price without
--      touching the clustered index.
CREATE INDEX idx_oi_order_cover ON order_items (order_id, product_id, quantity, unit_price);

-- W07: equality, range, then grouping/aggregate columns.
CREATE INDEX idx_payments_status_paid_cover
    ON payments (payment_status, paid_at, payment_method, amount);

-- W06: range on stock_qty with the identifying columns included.
CREATE INDEX idx_inventory_stock ON inventory (stock_qty, warehouse_id, product_id);

-- W10: inverted index for word search (InnoDB FULLTEXT).
CREATE FULLTEXT INDEX ft_products_name ON products (name);

-- 6.2 Prefix index: choose the shortest prefix that keeps selectivity.
--     full_name is VARCHAR(120) = up to 480 bytes of key under utf8mb4.
SELECT COUNT(DISTINCT LEFT(full_name, 8))  / COUNT(*) AS sel_prefix_8,
       COUNT(DISTINCT LEFT(full_name, 12)) / COUNT(*) AS sel_prefix_12,
       COUNT(DISTINCT LEFT(full_name, 16)) / COUNT(*) AS sel_prefix_16,
       COUNT(DISTINCT full_name)           / COUNT(*) AS sel_full_value
FROM users;

CREATE INDEX idx_users_fullname_prefix ON users (full_name(16));

-- 6.3 Hash index (MEMORY engine). Equality only: a hash index cannot serve range scans
--     or ORDER BY, which is why InnoDB keeps B+trees on disk and builds its own
--     adaptive hash index in RAM for hot pages.
CREATE TABLE sku_lookup_hash (
    sku        VARCHAR(64)   NOT NULL,
    product_id INT           NOT NULL,
    unit_price DECIMAL(10,2) NOT NULL,
    PRIMARY KEY (sku) USING HASH
) ENGINE=MEMORY;

CREATE TABLE sku_lookup_btree (
    sku        VARCHAR(64)   NOT NULL,
    product_id INT           NOT NULL,
    unit_price DECIMAL(10,2) NOT NULL,
    PRIMARY KEY (sku) USING BTREE
) ENGINE=MEMORY;

INSERT INTO sku_lookup_hash  SELECT sku, product_id, unit_price FROM products;
INSERT INTO sku_lookup_btree SELECT sku, product_id, unit_price FROM products;

EXPLAIN SELECT * FROM sku_lookup_hash  WHERE sku = 'BNCH-00500';                       -- const: hash probe
EXPLAIN SELECT * FROM sku_lookup_hash  WHERE sku BETWEEN 'BNCH-00100' AND 'BNCH-00200'; -- ALL: hash cannot range
EXPLAIN SELECT * FROM sku_lookup_btree WHERE sku BETWEEN 'BNCH-00100' AND 'BNCH-00200'; -- range: B-tree can

-- 6.4 Optimizer statistics: histograms on non-indexed / skewed columns
ANALYZE TABLE orders UPDATE HISTOGRAM ON order_status, total_amount WITH 32 BUCKETS;

SELECT column_name,
       JSON_UNQUOTE(JSON_EXTRACT(histogram, '$."histogram-type"'))             AS histogram_type,
       JSON_EXTRACT(histogram, '$."number-of-buckets-specified"')              AS buckets,
       JSON_EXTRACT(histogram, '$."sampling-rate"')                            AS sampling_rate
FROM information_schema.COLUMN_STATISTICS
WHERE schema_name = DATABASE() AND table_name = 'orders';

-- 6.5 Storage design: range-partition the append-only audit log by quarter.
--     (orders cannot be partitioned: MySQL forbids partitioned tables from having or being
--      referenced by foreign keys.) The partitioning column must belong to every unique key.
ALTER TABLE inventory_audit_log
    DROP PRIMARY KEY,
    ADD PRIMARY KEY (audit_id, changed_at)
PARTITION BY RANGE (UNIX_TIMESTAMP(changed_at)) (
    PARTITION p2026q1 VALUES LESS THAN (UNIX_TIMESTAMP('2026-04-01 00:00:00')),
    PARTITION p2026q2 VALUES LESS THAN (UNIX_TIMESTAMP('2026-07-01 00:00:00')),
    PARTITION p2026q3 VALUES LESS THAN (UNIX_TIMESTAMP('2026-10-01 00:00:00')),
    PARTITION p2026q4 VALUES LESS THAN (UNIX_TIMESTAMP('2027-01-01 00:00:00')),
    PARTITION pmax    VALUES LESS THAN MAXVALUE
);

CREATE INDEX idx_audit_product_time ON inventory_audit_log (product_id, warehouse_id, changed_at);

-- Synthetic history so partition pruning is measurable (clearly labelled, easy to delete)
INSERT INTO inventory_audit_log (warehouse_id, product_id, old_qty, new_qty, changed_by, changed_at)
SELECT i.warehouse_id, i.product_id,
       (s.n * 3) % 150, (s.n * 5) % 150,
       'bench-seed@localhost',
       TIMESTAMPADD(SECOND, (s.n * 101) % 86400,
           TIMESTAMPADD(DAY, (s.n * 37) % 340, '2026-01-01 00:00:00'))
FROM seq_numbers s
JOIN (SELECT warehouse_id, product_id,
             ROW_NUMBER() OVER (ORDER BY inventory_id) - 1 AS rn
      FROM inventory) i
  ON i.rn = s.n % (SELECT COUNT(*) FROM inventory)
WHERE s.n <= 30000;

-- Partition pruning: the "partitions" column of EXPLAIN should list only p2026q4
EXPLAIN SELECT COUNT(*) FROM inventory_audit_log
WHERE changed_at >= '2026-10-01' AND changed_at < '2026-11-01';

-- Row distribution per partition
SELECT PARTITION_NAME, TABLE_ROWS
FROM information_schema.PARTITIONS
WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'inventory_audit_log'
ORDER BY PARTITION_ORDINAL_POSITION;

-- Archiving is a metadata operation instead of millions of DELETEs (left commented: destructive)
-- ALTER TABLE inventory_audit_log DROP PARTITION p2026q1;
-- or move it out: CREATE TABLE audit_2026q1 LIKE inventory_audit_log (un-partitioned copy) then
-- ALTER TABLE inventory_audit_log EXCHANGE PARTITION p2026q1 WITH TABLE audit_2026q1;

-- Refresh statistics so the optimizer sees the new indexes
ANALYZE TABLE users, products, inventory, orders, order_items, payments, inventory_audit_log;
CALL sp_take_storage_snapshot('2_indexed');

-- ============================================================================
-- 7. WEEK 12 - POST-INDEX PLANS AND TIMINGS
-- ============================================================================
-- 7.1 New plans: expect ALL -> ref/range, "Using filesort" gone, "Using index" on covered queries
CALL sp_explain_workload('original');
CALL sp_explain_workload('optimized');

EXPLAIN ANALYZE
SELECT order_id, user_id, created_at
FROM orders WHERE order_status = 'pending' ORDER BY created_at LIMIT 50;

EXPLAIN ANALYZE
SELECT p.product_id, p.name, SUM(oi.quantity * oi.unit_price) AS revenue
FROM orders o
JOIN order_items oi ON oi.order_id = o.order_id
JOIN products p     ON p.product_id = oi.product_id
WHERE o.created_at >= '2026-01-01' AND o.order_status IN ('paid','shipped','delivered')
GROUP BY p.product_id, p.name ORDER BY revenue DESC LIMIT 10;

-- 7.2 Timings: index effect alone, then index + query rewrite
CALL sp_run_benchmark('indexed', 'original',  5);
CALL sp_run_benchmark('indexed', 'optimized', 5);
CALL sp_write_cost_test('indexed', 5000);

-- 7.3 Plan-stability and misuse experiments ------------------------------------
-- (a) Invisible index: test whether an index is needed WITHOUT dropping it.
ALTER TABLE orders ALTER INDEX idx_orders_status_created INVISIBLE;
EXPLAIN SELECT order_id, user_id, created_at
FROM orders WHERE order_status = 'pending' ORDER BY created_at LIMIT 50;   -- expect scan + filesort again
ALTER TABLE orders ALTER INDEX idx_orders_status_created VISIBLE;

-- (b) Functional index (8.0.13+): lets the ORIGINAL W04 text use an index on YEAR(created_at),
--     but only for the YEAR predicate; the rewrite in W04 is still better.
CREATE INDEX idx_tmp_orders_year ON orders ((YEAR(created_at)));
EXPLAIN SELECT COUNT(*) AS n, SUM(total_amount) AS revenue
FROM orders WHERE YEAR(created_at) = 2026 AND MONTH(created_at) = 3;
DROP INDEX idx_tmp_orders_year ON orders;

-- (c) Low selectivity: ~30% of rows are 'paid'. Even with an index on order_status the
--     optimizer should prefer a table scan (random PK look-ups would cost more than reading
--     the table sequentially). Compare "rows" and "key" in the plan.
EXPLAIN SELECT order_id, user_id, total_amount FROM orders WHERE order_status = 'paid';

-- (d) Histogram effect on a non-indexed predicate: "filtered" should now be realistic.
EXPLAIN SELECT order_id FROM orders WHERE total_amount > 60000;

-- (e) Join algorithms: no index on the join keys -> hash join (8.0.18+)
EXPLAIN FORMAT=TREE
SELECT COUNT(*) FROM orders o JOIN payments p ON p.amount = o.total_amount
WHERE o.order_status = 'delivered' AND p.payment_status = 'completed';

-- (f) Optimizer hints: force a join order / index and compare against the default choice
EXPLAIN SELECT /*+ NO_INDEX(orders idx_orders_created_cover) */
       COUNT(*) FROM orders WHERE created_at >= '2026-03-01' AND created_at < '2026-04-01';

-- ============================================================================
-- 8. BEFORE-VS-AFTER REPORT
-- ============================================================================
CREATE OR REPLACE VIEW vw_perf_comparison AS
SELECT t.query_id,
       t.description,
       t.technique,
       t.baseline_ms,
       t.indexed_ms,
       t.indexed_rewritten_ms,
       ROUND(t.baseline_ms / NULLIF(t.indexed_rewritten_ms, 0), 1) AS speedup_x
FROM (
    SELECT w.query_id, w.description, w.technique,
           ROUND(AVG(CASE WHEN r.run_label = 'baseline' AND r.variant = 'original'
                          THEN r.elapsed_us END) / 1000, 3) AS baseline_ms,
           ROUND(AVG(CASE WHEN r.run_label = 'indexed'  AND r.variant = 'original'
                          THEN r.elapsed_us END) / 1000, 3) AS indexed_ms,
           ROUND(AVG(CASE WHEN r.run_label = 'indexed'  AND r.variant = 'optimized'
                          THEN r.elapsed_us END) / 1000, 3) AS indexed_rewritten_ms
    FROM perf_workload w
    LEFT JOIN perf_results r ON r.query_id = w.query_id AND r.rep > 0
    GROUP BY w.query_id, w.description, w.technique
) t;

-- 8.1 Latency: baseline vs index-only vs index+rewrite (milliseconds, mean of 5 runs)
SELECT * FROM vw_perf_comparison ORDER BY query_id;

-- 8.2 Write cost of the extra indexes (5,000 order inserts + deletes)
SELECT run_label, rows_written, insert_ms, delete_ms,
       ROUND(insert_ms / rows_written, 4) AS insert_ms_per_row
FROM perf_write_cost ORDER BY run_label;

-- 8.3 Space cost: data vs index bytes before and after
SELECT a.table_name,
       ROUND(a.data_bytes  / 1048576, 2) AS data_mb,
       ROUND(a.index_bytes / 1048576, 2) AS index_mb_before,
       ROUND(b.index_bytes / 1048576, 2) AS index_mb_after,
       ROUND((b.index_bytes - a.index_bytes) / 1048576, 2) AS index_mb_added
FROM storage_snapshot a
JOIN storage_snapshot b ON b.table_name = a.table_name AND b.snapshot_label = '2_indexed'
WHERE a.snapshot_label = '1_loaded_baseline'
ORDER BY index_mb_added DESC;

-- 8.4 Index hygiene (sys schema): redundant indexes and indexes never read since restart
SELECT table_name, redundant_index_name, dominant_index_name
FROM sys.schema_redundant_indexes
WHERE table_schema = DATABASE();

SELECT object_name AS table_name, index_name
FROM sys.schema_unused_indexes
WHERE object_schema = DATABASE();

-- 8.5 Buffer-pool efficiency since server start (hit ratio should be > 99% on a warm cache)
SELECT ROUND(100 * (1 - reads.v / NULLIF(requests.v, 0)), 3) AS buffer_pool_hit_pct
FROM (SELECT VARIABLE_VALUE + 0 AS v FROM performance_schema.global_status
      WHERE VARIABLE_NAME = 'Innodb_buffer_pool_reads') `reads`,
     (SELECT VARIABLE_VALUE + 0 AS v FROM performance_schema.global_status
      WHERE VARIABLE_NAME = 'Innodb_buffer_pool_read_requests') requests;


-- 8.6 WEEK 11 - DATABASE TUNING AND MONITORING
-- (a) Settings that control what the server records about slow / index-less statements
SELECT @@slow_query_log                AS slow_query_log,
       @@long_query_time               AS long_query_time_s,
       @@log_queries_not_using_indexes AS log_queries_not_using_indexes;
--   Enable temporarily on a dev server:
--     SET GLOBAL slow_query_log = ON;  SET GLOBAL long_query_time = 0.2;

-- (b) Statements ranked by total time (performance_schema digest = normalised SQL text)
SELECT LEFT(DIGEST_TEXT, 90)                           AS statement_pattern,
       COUNT_STAR                                      AS executions,
       ROUND(SUM_TIMER_WAIT / 1000000000000, 3)        AS total_latency_s,
       ROUND(AVG_TIMER_WAIT / 1000000000, 2)           AS avg_latency_ms,
       SUM_ROWS_EXAMINED                               AS rows_examined,
       SUM_ROWS_SENT                                   AS rows_sent,
       SUM_NO_INDEX_USED                               AS no_index_used
FROM performance_schema.events_statements_summary_by_digest
WHERE SCHEMA_NAME = DATABASE()
ORDER BY SUM_TIMER_WAIT DESC
LIMIT 10;
--   rows_examined >> rows_sent is the signature of a missing index or a non-sargable predicate.

-- (c) Statements that performed full table scans (sys schema)
SELECT LEFT(query, 90) AS statement, exec_count, no_index_used_count, rows_examined_avg
FROM sys.statements_with_full_table_scans
WHERE db = DATABASE()
ORDER BY total_latency DESC
LIMIT 10;

-- (d) Index usage actually observed per index (reads) - candidates for removal show 0
SELECT object_name AS table_name, index_name, count_read, count_write
FROM performance_schema.table_io_waits_summary_by_index_usage
WHERE object_schema = DATABASE() AND object_name IN ('orders', 'order_items', 'payments', 'inventory', 'users', 'products')
ORDER BY object_name, count_read DESC;

-- (e) Tuning loop: monitor -> find top rows_examined/rows_sent ratio -> EXPLAIN -> index or rewrite
--     -> ANALYZE TABLE -> re-measure (sp_run_benchmark) -> keep only changes that move the numbers.

-- Optional clean-up of generated benchmark data (kept by default so Block 5 demos can reuse it):
--   re-running this script restores the baseline automatically (section 2).
