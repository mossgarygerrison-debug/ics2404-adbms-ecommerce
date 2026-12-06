-- ============================================================================
-- BLOCK 5: TRANSACTIONS, CONCURRENCY CONTROL & SYSTEM RELIABILITY  (Week 13)
-- Database : ecommerce_adbms          Requires: MySQL 8.0.18+ (InnoDB)
-- Depends  : sql/01, sql/02, sql/03 (Block 4 is optional and independent)
-- Run with : mysql -u root -p < sql/05_transactions_concurrency_recovery.sql
--
-- Layout
--   0. Session setup and idempotent schema-change helper
--   1. Schema extensions (optimistic-lock versions, fulfilment warehouse, journal)
--   2. Demo fixtures (second warehouse + stock) - needed by the concurrency demos
--   3. Transactional stored procedures (ACID units of work)
--        sp_place_order            all-or-nothing / partial order, ordered row locking, SAVEPOINT
--        sp_cancel_order           compensating transaction (restock + refund)
--        sp_transfer_stock         deadlock-FREE (canonical lock order)
--        sp_transfer_stock_naive   deadlock-PRONE (teaching/test only)
--        sp_update_order_status    optimistic concurrency control (version check)
--   4. Consistency / recovery verification view
--   5. Observability: locks, waits, deadlocks
--   6. Durability configuration and recovery runbook (backup, point-in-time recovery)
--   7. Isolation-level scripts (two sessions) - reference
--   8. Smoke test (place an order, cancel it, verify integrity)
-- ============================================================================

USE ecommerce_adbms;

-- ============================================================================
-- 0. HELPER: add a column / constraint only when the column is missing
-- ============================================================================
DELIMITER $$

DROP PROCEDURE IF EXISTS sp_add_column_if_missing$$
CREATE PROCEDURE sp_add_column_if_missing(
    IN p_table  VARCHAR(64),
    IN p_column VARCHAR(64),
    IN p_alter_clause TEXT
)
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.COLUMNS
                   WHERE TABLE_SCHEMA = DATABASE()
                     AND TABLE_NAME = p_table
                     AND COLUMN_NAME = p_column) THEN
        SET @ddl = CONCAT('ALTER TABLE `', p_table, '` ', p_alter_clause);
        PREPARE ddl_stmt FROM @ddl;
        EXECUTE ddl_stmt;
        DEALLOCATE PREPARE ddl_stmt;
    END IF;
END$$

DELIMITER ;

-- ============================================================================
-- 1. SCHEMA EXTENSIONS
-- ============================================================================
-- 1.1 Version counters for optimistic concurrency control (OCC).
--     MySQL 8.0.12+ adds trailing columns with ALGORITHM=INSTANT (metadata-only, no table rebuild).
CALL sp_add_column_if_missing('orders',    'row_version',
     'ADD COLUMN row_version INT UNSIGNED NOT NULL DEFAULT 1');
CALL sp_add_column_if_missing('inventory', 'row_version',
     'ADD COLUMN row_version INT UNSIGNED NOT NULL DEFAULT 1');

-- 1.2 Which warehouse fulfilled a line item (needed to restock on cancellation)
CALL sp_add_column_if_missing('order_items', 'fulfil_warehouse_id',
     'ADD COLUMN fulfil_warehouse_id INT NULL,
      ADD CONSTRAINT fk_oi_fulfil_warehouse FOREIGN KEY (fulfil_warehouse_id)
          REFERENCES warehouses(warehouse_id) ON UPDATE CASCADE ON DELETE RESTRICT');

-- 1.3 Transaction journal: one row per business transaction outcome.
--     COMMITTED rows are written INSIDE the business transaction (atomic with the data).
--     ROLLED_BACK rows are written AFTER the rollback, in a short follow-up transaction,
--     so the evidence of a failure survives the failure itself.
CREATE TABLE IF NOT EXISTS txn_journal (
    journal_id     BIGINT        NOT NULL AUTO_INCREMENT PRIMARY KEY,
    procedure_name VARCHAR(64)   NOT NULL,
    status         ENUM('COMMITTED', 'ROLLED_BACK') NOT NULL,
    order_id       INT           NULL,
    error_no       INT           NULL,
    error_message  VARCHAR(500)  NULL,
    details        JSON          NULL,
    started_at     DATETIME(6)   NOT NULL,
    finished_at    DATETIME(6)   NOT NULL,
    KEY idx_journal_status_time (status, finished_at),
    KEY idx_journal_proc_time   (procedure_name, finished_at)
) ENGINE=InnoDB;

-- ============================================================================
-- 2. DEMO FIXTURES (idempotent)
-- ============================================================================
INSERT INTO warehouses (warehouse_id, warehouse_code, warehouse_name, city_id)
SELECT 2, 'WH-MSA-01', 'Mombasa Coastal Depot', city_id
FROM cities WHERE city_name = 'Mombasa' LIMIT 1
ON DUPLICATE KEY UPDATE warehouse_name = VALUES(warehouse_name);

INSERT IGNORE INTO inventory (warehouse_id, product_id, stock_qty)
SELECT 2, product_id, 40 FROM products WHERE product_id BETWEEN 1 AND 4;

-- ============================================================================
-- 3. TRANSACTIONAL STORED PROCEDURES
-- ----------------------------------------------------------------------------
-- Conventions shared by every procedure below
--   * The procedure OWNS its transaction: it issues START TRANSACTION / COMMIT itself.
--     Call it OUTSIDE another transaction (an open caller transaction is committed by START TRANSACTION).
--   * Any error -> EXIT HANDLER: capture diagnostics, ROLLBACK, journal the failure,
--     COMMIT the journal row, then RESIGNAL so the client sees the ORIGINAL error number
--     (1213 deadlock / 1205 lock-wait timeout are retryable; 1644 business rule is not).
--   * Locks are always acquired in the global order  (warehouse_id, product_id)  -> no cycles.
--   * A SELECT ... INTO that finds no row raises NOT FOUND; each such lookup is wrapped in its
--     own BEGIN..END block with a local CONTINUE handler so it cannot terminate the item loop.
-- ============================================================================
DELIMITER $$

-- ---------------------------------------------------------------------------
-- sp_place_order
--   p_items JSON example: [{"product_id":1,"qty":1},{"product_id":2,"qty":3}]
--   p_allow_partial = 0 : any shortage aborts the whole order (atomicity)
--   p_allow_partial = 1 : items that cannot be fulfilled are skipped via SAVEPOINT rollback
--   p_debug_pause   : seconds to SLEEP just before COMMIT (fault-injection hook for tests; use 0)
-- ---------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_place_order$$
CREATE PROCEDURE sp_place_order(
    IN  p_user_id       INT,
    IN  p_address_id    INT,
    IN  p_warehouse_id  INT,
    IN  p_items         JSON,
    IN  p_allow_partial TINYINT,
    IN  p_debug_pause   DECIMAL(5,2),
    OUT p_order_id      INT
)
BEGIN
    DECLARE v_done      TINYINT DEFAULT 0;
    DECLARE v_product   INT;
    DECLARE v_qty       INT;
    DECLARE v_stock     INT;
    DECLARE v_price     DECIMAL(10,2);
    DECLARE v_fulfilled INT DEFAULT 0;
    DECLARE v_errno     INT DEFAULT 0;
    DECLARE v_msg       TEXT;
    DECLARE v_started   DATETIME(6) DEFAULT SYSDATE(6);

    -- Items are consumed in ascending product_id order = canonical lock order.
    DECLARE cur_items CURSOR FOR
        SELECT jt.product_id, SUM(jt.qty)
        FROM JSON_TABLE(p_items, '$[*]' COLUMNS (
                 product_id INT PATH '$.product_id',
                 qty        INT PATH '$.qty')) AS jt
        GROUP BY jt.product_id
        ORDER BY jt.product_id;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO txn_journal
            (procedure_name, status, order_id, error_no, error_message, details, started_at, finished_at)
        VALUES
            ('sp_place_order', 'ROLLED_BACK', NULL, v_errno, LEFT(v_msg, 500),
             JSON_OBJECT('user_id', p_user_id, 'warehouse_id', p_warehouse_id),
             v_started, SYSDATE(6));
        COMMIT;
        RESIGNAL;
    END;

    SET p_order_id = NULL;

    IF p_items IS NULL OR JSON_LENGTH(p_items) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order must contain at least one item';
    END IF;

    START TRANSACTION;

    INSERT INTO orders (user_id, shipping_address_id, order_status, total_amount)
    VALUES (p_user_id, p_address_id, 'pending', 0.00);
    SET p_order_id = LAST_INSERT_ID();

    OPEN cur_items;
    item_loop: LOOP
        FETCH cur_items INTO v_product, v_qty;
        IF v_done = 1 THEN LEAVE item_loop; END IF;

        SAVEPOINT sp_item;

        -- Pessimistic lock on the stock row (X lock, held until COMMIT/ROLLBACK)
        SET v_stock = NULL;
        BEGIN
            DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_stock = NULL;
            SELECT stock_qty INTO v_stock
            FROM inventory
            WHERE warehouse_id = p_warehouse_id AND product_id = v_product
            FOR UPDATE;
        END;

        IF v_stock IS NULL OR v_qty IS NULL OR v_qty <= 0 OR v_stock < v_qty THEN
            IF p_allow_partial = 1 THEN
                ROLLBACK TO SAVEPOINT sp_item;       -- undo only this item's work
                ITERATE item_loop;
            END IF;
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Insufficient stock or invalid quantity for a requested product';
        END IF;

        SET v_price = NULL;
        BEGIN
            DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_price = NULL;
            SELECT unit_price INTO v_price
            FROM products
            WHERE product_id = v_product AND is_active = 1;
        END;

        IF v_price IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown or inactive product in order';
        END IF;

        UPDATE inventory
        SET stock_qty = stock_qty - v_qty,
            row_version = row_version + 1
        WHERE warehouse_id = p_warehouse_id AND product_id = v_product;

        INSERT INTO order_items (order_id, product_id, quantity, unit_price, fulfil_warehouse_id)
        VALUES (p_order_id, v_product, v_qty, v_price, p_warehouse_id);

        SET v_fulfilled = v_fulfilled + 1;
    END LOOP;
    CLOSE cur_items;

    IF v_fulfilled = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No item of the order could be fulfilled';
    END IF;

    -- Fault-injection hook: widens the window between the last write and COMMIT so tests can
    -- KILL the connection, or time out a competing transaction, deterministically.
    IF p_debug_pause > 0 THEN
        DO SLEEP(p_debug_pause);
    END IF;

    INSERT INTO txn_journal
        (procedure_name, status, order_id, details, started_at, finished_at)
    VALUES
        ('sp_place_order', 'COMMITTED', p_order_id,
         JSON_OBJECT('user_id', p_user_id, 'warehouse_id', p_warehouse_id,
                     'items_fulfilled', v_fulfilled,
                     'items_requested', JSON_LENGTH(p_items)),
         v_started, SYSDATE(6));

    COMMIT;
END$$

-- ---------------------------------------------------------------------------
-- sp_cancel_order  -  compensating transaction
--   p_expected_version NULL  -> no optimistic check
--   p_expected_version = n   -> fail if the order changed since the caller read version n
-- ---------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_cancel_order$$
CREATE PROCEDURE sp_cancel_order(IN p_order_id INT, IN p_expected_version INT)
BEGIN
    DECLARE v_done     TINYINT DEFAULT 0;
    DECLARE v_status   VARCHAR(20);
    DECLARE v_version  INT UNSIGNED;
    DECLARE v_wh       INT;
    DECLARE v_product  INT;
    DECLARE v_qty      INT;
    DECLARE v_restocked INT DEFAULT 0;
    DECLARE v_errno    INT DEFAULT 0;
    DECLARE v_msg      TEXT;
    DECLARE v_started  DATETIME(6) DEFAULT SYSDATE(6);

    DECLARE cur_items CURSOR FOR
        SELECT fulfil_warehouse_id, product_id, quantity
        FROM order_items
        WHERE order_id = p_order_id AND fulfil_warehouse_id IS NOT NULL
        ORDER BY fulfil_warehouse_id, product_id;           -- canonical lock order

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO txn_journal
            (procedure_name, status, order_id, error_no, error_message, details, started_at, finished_at)
        VALUES
            ('sp_cancel_order', 'ROLLED_BACK', p_order_id, v_errno, LEFT(v_msg, 500),
             JSON_OBJECT('expected_version', p_expected_version), v_started, SYSDATE(6));
        COMMIT;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- Lock the header first: nobody can pay, ship or cancel it concurrently.
    SET v_status = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_status = NULL;
        SELECT order_status, row_version INTO v_status, v_version
        FROM orders WHERE order_id = p_order_id FOR UPDATE;
    END;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
    END IF;
    IF p_expected_version IS NOT NULL AND v_version <> p_expected_version THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Stale order version: order was modified concurrently';
    END IF;
    IF v_status NOT IN ('pending', 'paid') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only pending or paid orders can be cancelled';
    END IF;

    OPEN cur_items;
    restock_loop: LOOP
        FETCH cur_items INTO v_wh, v_product, v_qty;
        IF v_done = 1 THEN LEAVE restock_loop; END IF;
        UPDATE inventory
        SET stock_qty = stock_qty + v_qty,
            row_version = row_version + 1
        WHERE warehouse_id = v_wh AND product_id = v_product;
        SET v_restocked = v_restocked + 1;
    END LOOP;
    CLOSE cur_items;

    UPDATE payments SET payment_status = 'refunded'
    WHERE order_id = p_order_id AND payment_status = 'completed';

    UPDATE orders
    SET order_status = 'cancelled',
        row_version  = row_version + 1
    WHERE order_id = p_order_id;

    INSERT INTO txn_journal
        (procedure_name, status, order_id, details, started_at, finished_at)
    VALUES
        ('sp_cancel_order', 'COMMITTED', p_order_id,
         JSON_OBJECT('previous_status', v_status, 'lines_restocked', v_restocked),
         v_started, SYSDATE(6));

    COMMIT;
END$$

-- ---------------------------------------------------------------------------
-- sp_transfer_stock  -  deadlock-FREE: rows are locked in ascending warehouse_id order
-- regardless of transfer direction.
-- ---------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_transfer_stock$$
CREATE PROCEDURE sp_transfer_stock(
    IN p_from_wh    INT,
    IN p_to_wh      INT,
    IN p_product_id INT,
    IN p_qty        INT
)
BEGIN
    DECLARE v_lo        INT;
    DECLARE v_hi        INT;
    DECLARE v_lo_qty    INT;
    DECLARE v_hi_qty    INT;
    DECLARE v_src_qty   INT;
    DECLARE v_errno     INT DEFAULT 0;
    DECLARE v_msg       TEXT;
    DECLARE v_started   DATETIME(6) DEFAULT SYSDATE(6);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO txn_journal
            (procedure_name, status, error_no, error_message, details, started_at, finished_at)
        VALUES
            ('sp_transfer_stock', 'ROLLED_BACK', v_errno, LEFT(v_msg, 500),
             JSON_OBJECT('from', p_from_wh, 'to', p_to_wh, 'product_id', p_product_id, 'qty', p_qty),
             v_started, SYSDATE(6));
        COMMIT;
        RESIGNAL;
    END;

    IF p_qty IS NULL OR p_qty <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer quantity must be positive';
    END IF;
    IF p_from_wh = p_to_wh THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Source and destination warehouse must differ';
    END IF;

    SET v_lo = LEAST(p_from_wh, p_to_wh);
    SET v_hi = GREATEST(p_from_wh, p_to_wh);

    START TRANSACTION;

    SET v_lo_qty = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_lo_qty = NULL;
        SELECT stock_qty INTO v_lo_qty FROM inventory
        WHERE warehouse_id = v_lo AND product_id = p_product_id FOR UPDATE;
    END;

    SET v_hi_qty = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_hi_qty = NULL;
        SELECT stock_qty INTO v_hi_qty FROM inventory
        WHERE warehouse_id = v_hi AND product_id = p_product_id FOR UPDATE;
    END;

    IF v_lo_qty IS NULL OR v_hi_qty IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Inventory row missing in source or destination warehouse';
    END IF;

    SET v_src_qty = IF(p_from_wh = v_lo, v_lo_qty, v_hi_qty);
    IF v_src_qty < p_qty THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Insufficient stock in source warehouse';
    END IF;

    UPDATE inventory SET stock_qty = stock_qty - p_qty, row_version = row_version + 1
    WHERE warehouse_id = p_from_wh AND product_id = p_product_id;

    UPDATE inventory SET stock_qty = stock_qty + p_qty, row_version = row_version + 1
    WHERE warehouse_id = p_to_wh AND product_id = p_product_id;

    INSERT INTO txn_journal (procedure_name, status, details, started_at, finished_at)
    VALUES ('sp_transfer_stock', 'COMMITTED',
            JSON_OBJECT('from', p_from_wh, 'to', p_to_wh, 'product_id', p_product_id, 'qty', p_qty),
            v_started, SYSDATE(6));

    COMMIT;
END$$

-- ---------------------------------------------------------------------------
-- sp_transfer_stock_naive  -  deadlock-PRONE on purpose (locks SOURCE then DESTINATION).
-- Two opposite transfers (A->B and B->A) form a wait-for cycle once each holds its first row.
-- p_pause widens the window between the two lock acquisitions so the cycle is reproducible.
-- ---------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_transfer_stock_naive$$
CREATE PROCEDURE sp_transfer_stock_naive(
    IN p_from_wh    INT,
    IN p_to_wh      INT,
    IN p_product_id INT,
    IN p_qty        INT,
    IN p_pause      DECIMAL(4,2)
)
BEGIN
    DECLARE v_src_qty INT;
    DECLARE v_dst_qty INT;
    DECLARE v_errno   INT DEFAULT 0;
    DECLARE v_msg     TEXT;
    DECLARE v_started DATETIME(6) DEFAULT SYSDATE(6);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO txn_journal
            (procedure_name, status, error_no, error_message, details, started_at, finished_at)
        VALUES
            ('sp_transfer_stock_naive', 'ROLLED_BACK', v_errno, LEFT(v_msg, 500),
             JSON_OBJECT('from', p_from_wh, 'to', p_to_wh, 'product_id', p_product_id, 'qty', p_qty),
             v_started, SYSDATE(6));
        COMMIT;
        RESIGNAL;
    END;

    START TRANSACTION;

    SET v_src_qty = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_src_qty = NULL;
        SELECT stock_qty INTO v_src_qty FROM inventory
        WHERE warehouse_id = p_from_wh AND product_id = p_product_id FOR UPDATE;   -- lock #1
    END;

    IF p_pause > 0 THEN
        DO SLEEP(p_pause);
    END IF;

    SET v_dst_qty = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_dst_qty = NULL;
        SELECT stock_qty INTO v_dst_qty FROM inventory
        WHERE warehouse_id = p_to_wh AND product_id = p_product_id FOR UPDATE;     -- lock #2
    END;

    IF v_src_qty IS NULL OR v_dst_qty IS NULL OR v_src_qty < p_qty THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Missing inventory row or insufficient stock';
    END IF;

    UPDATE inventory SET stock_qty = stock_qty - p_qty, row_version = row_version + 1
    WHERE warehouse_id = p_from_wh AND product_id = p_product_id;
    UPDATE inventory SET stock_qty = stock_qty + p_qty, row_version = row_version + 1
    WHERE warehouse_id = p_to_wh AND product_id = p_product_id;

    INSERT INTO txn_journal (procedure_name, status, details, started_at, finished_at)
    VALUES ('sp_transfer_stock_naive', 'COMMITTED',
            JSON_OBJECT('from', p_from_wh, 'to', p_to_wh, 'product_id', p_product_id, 'qty', p_qty),
            v_started, SYSDATE(6));
    COMMIT;
END$$

-- ---------------------------------------------------------------------------
-- sp_update_order_status  -  optimistic concurrency control.
-- The caller reads (status, row_version), decides, and sends the version back. The UPDATE only
-- succeeds if nobody changed the row in between (compare-and-swap on row_version).
-- Allowed transitions: pending->paid, paid->shipped, shipped->delivered.
-- Cancellation goes through sp_cancel_order because it must also restock and refund.
-- ---------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS sp_update_order_status$$
CREATE PROCEDURE sp_update_order_status(
    IN p_order_id         INT,
    IN p_expected_version INT,
    IN p_new_status       VARCHAR(20)
)
BEGIN
    DECLARE v_current  VARCHAR(20);
    DECLARE v_ok       TINYINT DEFAULT 0;
    DECLARE v_errno    INT DEFAULT 0;
    DECLARE v_msg      TEXT;
    DECLARE v_started  DATETIME(6) DEFAULT SYSDATE(6);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        INSERT INTO txn_journal
            (procedure_name, status, order_id, error_no, error_message, details, started_at, finished_at)
        VALUES
            ('sp_update_order_status', 'ROLLED_BACK', p_order_id, v_errno, LEFT(v_msg, 500),
             JSON_OBJECT('expected_version', p_expected_version, 'new_status', p_new_status),
             v_started, SYSDATE(6));
        COMMIT;
        RESIGNAL;
    END;

    START TRANSACTION;

    SET v_current = NULL;
    BEGIN
        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_current = NULL;
        SELECT order_status INTO v_current FROM orders WHERE order_id = p_order_id;   -- plain read, no lock
    END;

    IF v_current IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
    END IF;

    SET v_ok = CASE v_current
                   WHEN 'pending' THEN (p_new_status = 'paid')
                   WHEN 'paid'    THEN (p_new_status = 'shipped')
                   WHEN 'shipped' THEN (p_new_status = 'delivered')
                   ELSE 0
               END;
    IF v_ok = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Illegal order status transition';
    END IF;

    UPDATE orders
    SET order_status = p_new_status,
        row_version  = row_version + 1
    WHERE order_id = p_order_id
      AND row_version = p_expected_version;                  -- the compare-and-swap

    IF ROW_COUNT() = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Optimistic lock failure: order was modified by another transaction';
    END IF;

    INSERT INTO txn_journal (procedure_name, status, order_id, details, started_at, finished_at)
    VALUES ('sp_update_order_status', 'COMMITTED', p_order_id,
            JSON_OBJECT('from', v_current, 'to', p_new_status), v_started, SYSDATE(6));
    COMMIT;
END$$

DELIMITER ;

-- ============================================================================
-- 4. CONSISTENCY / RECOVERY VERIFICATION VIEW
-- ============================================================================
-- After any crash, kill or failed deployment the system is "recovered" when this view
-- returns ZERO rows. It encodes the cross-table invariants that no single constraint can.
CREATE OR REPLACE VIEW vw_integrity_violations AS
SELECT 'ORDER_TOTAL_MISMATCH' AS violation,
       o.order_id             AS entity_id,
       CONCAT('header=', o.total_amount, ' items=', COALESCE(s.item_total, 0)) AS detail
FROM orders o
LEFT JOIN (SELECT order_id, SUM(quantity * unit_price) AS item_total
           FROM order_items GROUP BY order_id) s ON s.order_id = o.order_id
WHERE o.total_amount <> COALESCE(s.item_total, 0)
UNION ALL
SELECT 'ORDER_WITHOUT_ITEMS', o.order_id, o.order_status
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM order_items i WHERE i.order_id = o.order_id)
UNION ALL
SELECT 'CONFIRMED_ORDER_WITHOUT_COMPLETED_PAYMENT', o.order_id, o.order_status
FROM orders o
WHERE o.order_status IN ('paid', 'shipped', 'delivered')
  AND NOT EXISTS (SELECT 1 FROM payments p
                  WHERE p.order_id = o.order_id AND p.payment_status = 'completed')
UNION ALL
SELECT 'CANCELLED_ORDER_WITH_COMPLETED_PAYMENT', o.order_id, o.order_status
FROM orders o
WHERE o.order_status = 'cancelled'
  AND EXISTS (SELECT 1 FROM payments p
              WHERE p.order_id = o.order_id AND p.payment_status = 'completed')
UNION ALL
SELECT 'NEGATIVE_STOCK', i.inventory_id,
       CONCAT('wh=', i.warehouse_id, ' product=', i.product_id, ' qty=', i.stock_qty)
FROM inventory i
WHERE i.stock_qty < 0;

-- ============================================================================
-- 5. OBSERVABILITY: LOCKS, WAITS AND DEADLOCKS
-- ============================================================================
-- Run these from a SECOND session while a transaction is open or blocked.

-- 5.1 Every lock currently held or requested (record / gap / next-key / table intention locks)
SELECT thread_id, object_name, index_name, lock_type, lock_mode, lock_status, lock_data
FROM performance_schema.data_locks
WHERE object_schema = DATABASE()
ORDER BY thread_id, object_name, index_name;

-- 5.2 Who is blocking whom (sys view over data_lock_waits)
SELECT waiting_pid, waiting_query, blocking_pid, blocking_query, wait_age_secs
FROM sys.innodb_lock_waits;

-- 5.3 Open transactions and how much they have modified
SELECT trx_id, trx_state, trx_started, trx_mysql_thread_id, trx_rows_locked, trx_rows_modified
FROM information_schema.INNODB_TRX;

-- 5.4 The most recent deadlock (look for "LATEST DETECTED DEADLOCK"; the victim is named)
SHOW ENGINE INNODB STATUS;

-- 5.5 Deadlock-related settings
SELECT @@innodb_deadlock_detect   AS deadlock_detect,
       @@innodb_lock_wait_timeout AS lock_wait_timeout_s,
       @@transaction_isolation    AS isolation_level,
       @@autocommit               AS autocommit;
-- Persist every deadlock in the error log (optional, needs SUPER/SYSTEM_VARIABLES_ADMIN):
--   SET GLOBAL innodb_print_all_deadlocks = ON;

-- 5.6 Deadlocks and rollbacks recorded by our own journal
SELECT procedure_name, status, error_no, COUNT(*) AS occurrences
FROM txn_journal
GROUP BY procedure_name, status, error_no
ORDER BY procedure_name, status, error_no;

-- ============================================================================
-- 6. DURABILITY CONFIGURATION AND RECOVERY RUNBOOK
-- ============================================================================
-- 6.1 Settings that decide whether a COMMIT survives power loss ("D" in ACID)
SELECT @@innodb_flush_log_at_trx_commit AS redo_flush_policy,      -- 1 = fsync redo log at every commit
       @@sync_binlog                    AS binlog_sync,            -- 1 = fsync binlog at every commit
       @@log_bin                        AS binlog_enabled,         -- required for point-in-time recovery
       @@binlog_format                  AS binlog_format,          -- ROW recommended
       @@innodb_doublewrite             AS doublewrite,            -- protects against torn pages
       @@innodb_flush_method            AS flush_method;

-- 6.2 Backup (run in a shell, not in SQL). --single-transaction takes a consistent InnoDB
--     snapshot (REPEATABLE READ) without blocking writers; --source-data=2 records the binlog
--     coordinates as a comment so replay can start exactly where the dump ended.
--
--   mysqldump -u root -p --single-transaction --routines --triggers --events \
--             --source-data=2 --databases ecommerce_adbms > backup_full.sql
--   (MySQL < 8.0.26 uses --master-data=2)
--
-- 6.3 Disaster: e.g. an accidental  DELETE FROM orders;  at 14:07:31
--   1) Restore the last full backup into the server:      mysql -u root -p < backup_full.sql
--   2) Find the coordinates in the dump header:           grep "CHANGE" backup_full.sql
--   3) Replay the binary log up to the instant BEFORE the mistake:
--        mysqlbinlog --start-position=<pos_from_dump> --stop-datetime="2026-12-05 14:07:30" \
--                    binlog.000012 | mysql -u root -p
--   4) Validate:  SELECT * FROM vw_integrity_violations;   -- must return 0 rows
--
-- 6.4 Crash recovery happens automatically at server start: InnoDB (a) replays the REDO log
--     forward to re-apply committed changes not yet flushed to data pages, then (b) uses the
--     UNDO log to roll back every transaction that had not committed (ARIES redo/undo phases).

-- ============================================================================
-- 7. ISOLATION-LEVEL SCRIPTS (reference; automated version: python -m app.cli txn-demo isolation)
-- ============================================================================
-- Use two sessions, A and B. Product 1 / warehouse 1 is the shared row.
--
-- 7.1 DIRTY READ (only READ UNCOMMITTED allows it)
--   A: SET SESSION TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;  START TRANSACTION;
--   B: START TRANSACTION;  UPDATE inventory SET stock_qty = stock_qty - 5 WHERE warehouse_id=1 AND product_id=1;
--   A: SELECT stock_qty FROM inventory WHERE warehouse_id=1 AND product_id=1;   -- sees B's UNCOMMITTED value
--   B: ROLLBACK;                                                              -- the value A saw never existed
--
-- 7.2 NON-REPEATABLE READ (READ COMMITTED allows it, REPEATABLE READ prevents it via MVCC snapshot)
--   A: SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;  START TRANSACTION;
--      SELECT stock_qty ...;                                                  -- e.g. 25
--   B: UPDATE inventory SET stock_qty = stock_qty - 5 WHERE ...;  COMMIT;
--   A: SELECT stock_qty ...;                                                  -- 20: same query, new answer
--
-- 7.3 PHANTOM / CURRENT READ (REPEATABLE READ)
--   A: START TRANSACTION;  SELECT COUNT(*) FROM orders WHERE user_id = 1;     -- plain read: snapshot
--   B: INSERT INTO orders (user_id, order_status, total_amount) VALUES (1,'pending',0); COMMIT;
--   A: SELECT COUNT(*) FROM orders WHERE user_id = 1;                         -- unchanged (snapshot)
--   A: SELECT COUNT(*) FROM orders WHERE user_id = 1 FOR UPDATE;              -- sees the new row (current read)
--
-- 7.4 LOCK PATTERNS
--   SELECT ... FOR UPDATE            exclusive row locks (read-modify-write)
--   SELECT ... FOR SHARE             shared locks (protect a row you only read)
--   SELECT ... FOR UPDATE NOWAIT     error 3572 instead of waiting
--   SELECT ... FOR UPDATE SKIP LOCKED  work-queue pattern: workers claim DIFFERENT rows

-- ============================================================================
-- 8. SMOKE TEST (net stock is unchanged; leaves one CANCELLED order and its journal rows)
-- ============================================================================
SET @smoke_user = (SELECT user_id FROM addresses ORDER BY user_id, address_id LIMIT 1);
SET @smoke_addr = (SELECT address_id FROM addresses ORDER BY user_id, address_id LIMIT 1);

CALL sp_place_order(@smoke_user, @smoke_addr, 2,
                    CAST('[{"product_id":2,"qty":1},{"product_id":3,"qty":2}]' AS JSON),
                    0, 0, @smoke_order);
SELECT @smoke_order AS new_order_id;

SELECT o.order_id, o.order_status, o.total_amount, o.row_version
FROM orders o WHERE o.order_id = @smoke_order;

SELECT order_item_id, product_id, quantity, unit_price, fulfil_warehouse_id
FROM order_items WHERE order_id = @smoke_order;

CALL sp_cancel_order(@smoke_order, NULL);                  -- compensating transaction: stock returns

SELECT order_id, order_status FROM orders WHERE order_id = @smoke_order;

SELECT journal_id, procedure_name, status, order_id, error_no
FROM txn_journal ORDER BY journal_id DESC LIMIT 5;

SELECT * FROM vw_integrity_violations;                      -- expect 0 rows
