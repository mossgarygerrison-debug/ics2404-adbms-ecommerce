-- ============================================================================
-- BLOCK 2: ANALYTICAL QUERIES, REPORTING VIEWS & AUDIT/BUSINESS TRIGGERS
-- Database: ecommerce_adbms
-- ============================================================================

USE ecommerce_adbms;

-- 1. Analytical Queries
-- Q1: Customer order totals and spend
SELECT
    u.user_id,
    u.full_name,
    COUNT(o.order_id) AS total_orders,
    COALESCE(SUM(o.total_amount), 0.00) AS total_spend
FROM users u
LEFT JOIN orders o ON o.user_id = u.user_id
GROUP BY u.user_id, u.full_name
ORDER BY total_spend DESC;

-- Q2: Category revenue rollup
SELECT
    COALESCE(c.name, 'ALL CATEGORIES') AS category_name,
    SUM(oi.quantity) AS units_sold,
    SUM(oi.quantity * oi.unit_price) AS gross_revenue
FROM order_items oi
JOIN orders o     ON o.order_id = oi.order_id
JOIN products p   ON p.product_id = oi.product_id
JOIN categories c ON c.category_id = p.category_id
WHERE o.order_status IN ('paid', 'shipped', 'delivered')
GROUP BY c.name WITH ROLLUP;

-- Q3: Window functions — running customer spend and order rank
SELECT
    o.user_id,
    o.order_id,
    o.created_at,
    o.total_amount,
    SUM(o.total_amount) OVER (
        PARTITION BY o.user_id
        ORDER BY o.created_at, o.order_id
    ) AS running_total,
    RANK() OVER (
        PARTITION BY o.user_id
        ORDER BY o.total_amount DESC
    ) AS rank_in_customer
FROM orders o;

-- Q4: Recursive CTE for category hierarchy path
WITH RECURSIVE category_tree AS (
    SELECT category_id, name, parent_id, CAST(name AS CHAR(500)) AS full_path, 0 AS depth
    FROM categories
    WHERE parent_id IS NULL
    UNION ALL
    SELECT c.category_id, c.name, c.parent_id, CONCAT(ct.full_path, ' > ', c.name), ct.depth + 1
    FROM categories c
    JOIN category_tree ct ON c.parent_id = ct.category_id
)
SELECT category_id, full_path, depth
FROM category_tree
ORDER BY full_path;

-- 2. Reporting Views
CREATE OR REPLACE VIEW vw_customer_order_summary AS
SELECT
    u.user_id,
    u.full_name,
    u.email,
    COUNT(o.order_id) AS order_count,
    COALESCE(SUM(CASE WHEN o.order_status IN ('paid', 'shipped', 'delivered') THEN o.total_amount ELSE 0 END), 0.00) AS confirmed_spend
FROM users u
LEFT JOIN orders o ON o.user_id = u.user_id
GROUP BY u.user_id, u.full_name, u.email;

CREATE OR REPLACE VIEW vw_product_sales AS
SELECT
    p.product_id,
    p.sku,
    p.name AS product_name,
    c.name AS category_name,
    COALESCE(SUM(oi.quantity), 0) AS total_units_sold,
    COALESCE(SUM(oi.quantity * oi.unit_price), 0.00) AS total_revenue
FROM products p
JOIN categories c ON c.category_id = p.category_id
LEFT JOIN order_items oi ON oi.product_id = p.product_id
LEFT JOIN orders o ON o.order_id = oi.order_id AND o.order_status IN ('paid', 'shipped', 'delivered')
GROUP BY p.product_id, p.sku, p.name, c.name;

CREATE OR REPLACE VIEW vw_warehouse_stock_status AS
SELECT
    i.warehouse_id,
    p.product_id,
    p.sku,
    p.name AS product_name,
    i.stock_qty,
    CASE
        WHEN i.stock_qty = 0 THEN 'OUT_OF_STOCK'
        WHEN i.stock_qty < 20 THEN 'LOW_STOCK'
        ELSE 'IN_STOCK'
    END AS stock_status,
    i.updated_at
FROM inventory i
JOIN products p ON p.product_id = i.product_id;

-- 3. Audit Log Table & Triggers
CREATE TABLE IF NOT EXISTS inventory_audit_log (
    audit_id     INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_id INT          NOT NULL,
    product_id   INT          NOT NULL,
    old_qty      INT          NOT NULL,
    new_qty      INT          NOT NULL,
    changed_by   VARCHAR(100) NOT NULL,
    changed_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

DELIMITER $$

DROP TRIGGER IF EXISTS trg_inventory_au$$
CREATE TRIGGER trg_inventory_au
AFTER UPDATE ON inventory
FOR EACH ROW
BEGIN
    IF OLD.stock_qty <> NEW.stock_qty THEN
        INSERT INTO inventory_audit_log (warehouse_id, product_id, old_qty, new_qty, changed_by)
        VALUES (NEW.warehouse_id, NEW.product_id, OLD.stock_qty, NEW.stock_qty, CURRENT_USER());
    END IF;
END$$

DROP TRIGGER IF EXISTS trg_order_items_bi$$
CREATE TRIGGER trg_order_items_bi
BEFORE INSERT ON order_items
FOR EACH ROW
BEGIN
    IF NEW.unit_price <= 0 THEN
        SELECT unit_price INTO NEW.unit_price
        FROM products
        WHERE product_id = NEW.product_id;
    END IF;
END$$

DROP TRIGGER IF EXISTS trg_order_items_ai$$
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

DROP TRIGGER IF EXISTS trg_order_items_au$$
CREATE TRIGGER trg_order_items_au
AFTER UPDATE ON order_items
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

DROP TRIGGER IF EXISTS trg_order_items_ad$$
CREATE TRIGGER trg_order_items_ad
AFTER DELETE ON order_items
FOR EACH ROW
BEGIN
    UPDATE orders
    SET total_amount = (
        SELECT COALESCE(SUM(quantity * unit_price), 0.00)
        FROM order_items
        WHERE order_id = OLD.order_id
    )
    WHERE order_id = OLD.order_id;
END$$

DROP TRIGGER IF EXISTS trg_payments_ai$$
CREATE TRIGGER trg_payments_ai
AFTER INSERT ON payments
FOR EACH ROW
BEGIN
    IF NEW.payment_status = 'completed' THEN
        UPDATE orders
        SET order_status = 'paid'
        WHERE order_id = NEW.order_id
          AND order_status = 'pending';
    END IF;
END$$

DROP TRIGGER IF EXISTS trg_payments_au$$
CREATE TRIGGER trg_payments_au
AFTER UPDATE ON payments
FOR EACH ROW
BEGIN
    IF NEW.payment_status = 'completed' AND OLD.payment_status <> 'completed' THEN
        UPDATE orders
        SET order_status = 'paid'
        WHERE order_id = NEW.order_id
          AND order_status = 'pending';
    END IF;
END$$

DELIMITER ;

-- 4. Rollback Verification for Inventory Audit Trigger
START TRANSACTION;
UPDATE inventory SET stock_qty = stock_qty - 1 WHERE warehouse_id = 1 AND product_id = 1;
ROLLBACK;

SELECT COUNT(*) AS audit_rows_after_rollback FROM inventory_audit_log;
