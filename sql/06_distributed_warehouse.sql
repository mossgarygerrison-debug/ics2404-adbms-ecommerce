-- BLOCK 6: fragmentation, replication, JSON attributes, warehouse, mining
-- Run after 01-05, inside the mysql prompt:  source sql/06_distributed_warehouse.sql
USE ecommerce_adbms;

-- 1. Object-relational: flexible JSON attributes with an indexed generated column
CREATE TABLE IF NOT EXISTS product_specs (
  product_id INT PRIMARY KEY,
  attrs JSON NOT NULL,
  brand VARCHAR(60) AS (attrs->>'$.brand') STORED,
  KEY idx_specs_brand (brand),
  FOREIGN KEY (product_id) REFERENCES products(product_id) ON DELETE CASCADE);
INSERT IGNORE INTO product_specs (product_id, attrs) VALUES
  (1,'{"brand":"ProBook","ram_gb":16}'), (2,'{"brand":"KeyCo","switch":"blue"}');

-- 2. Two simulated nodes, each holding one warehouse's rows (horizontal fragmentation)
CREATE DATABASE IF NOT EXISTS ecom_node_nbo;
CREATE DATABASE IF NOT EXISTS ecom_node_msa;
CREATE TABLE IF NOT EXISTS ecom_node_nbo.inventory (
  product_id INT PRIMARY KEY, stock_qty INT NOT NULL, last_event_id BIGINT NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS ecom_node_msa.inventory LIKE ecom_node_nbo.inventory;

-- 3. Outbox: changes are recorded in the same transaction, copied to nodes later
CREATE TABLE IF NOT EXISTS replication_outbox (
  event_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  warehouse_id INT NOT NULL, product_id INT NOT NULL, stock_qty INT NOT NULL,
  applied_at DATETIME(6) NULL,
  KEY idx_outbox_pending (applied_at, event_id));
DROP TRIGGER IF EXISTS trg_inventory_outbox_ai;
DROP TRIGGER IF EXISTS trg_inventory_outbox_au;
CREATE TRIGGER trg_inventory_outbox_ai AFTER INSERT ON inventory FOR EACH ROW
  INSERT INTO replication_outbox (warehouse_id, product_id, stock_qty)
  VALUES (NEW.warehouse_id, NEW.product_id, NEW.stock_qty);
CREATE TRIGGER trg_inventory_outbox_au AFTER UPDATE ON inventory FOR EACH ROW
  INSERT INTO replication_outbox (warehouse_id, product_id, stock_qty)
  VALUES (NEW.warehouse_id, NEW.product_id, NEW.stock_qty);
-- initial snapshot
REPLACE INTO ecom_node_nbo.inventory
  SELECT product_id, stock_qty, 0 FROM inventory WHERE warehouse_id = 1;
REPLACE INTO ecom_node_msa.inventory
  SELECT product_id, stock_qty, 0 FROM inventory WHERE warehouse_id = 2;

CREATE OR REPLACE VIEW vw_replica_mismatch AS
SELECT i.warehouse_id, i.product_id, i.stock_qty AS central_qty,
       COALESCE(n.stock_qty, m.stock_qty) AS node_qty
FROM inventory i
LEFT JOIN ecom_node_nbo.inventory n ON i.warehouse_id = 1 AND n.product_id = i.product_id
LEFT JOIN ecom_node_msa.inventory m ON i.warehouse_id = 2 AND m.product_id = i.product_id
WHERE i.warehouse_id IN (1,2) AND NOT (i.stock_qty <=> COALESCE(n.stock_qty, m.stock_qty));

-- 4. Data warehouse (star schema); fact table partitioned by year
CREATE DATABASE IF NOT EXISTS ecom_dw;
CREATE TABLE IF NOT EXISTS ecom_dw.dim_date (
  date_key INT PRIMARY KEY, full_date DATE, year_no INT, month_no INT);
CREATE TABLE IF NOT EXISTS ecom_dw.dim_product (
  product_id INT PRIMARY KEY, name VARCHAR(160), category VARCHAR(100));
CREATE TABLE IF NOT EXISTS ecom_dw.dim_customer (
  user_id INT PRIMARY KEY, email_hash CHAR(64));
CREATE TABLE IF NOT EXISTS ecom_dw.fact_sales (
  order_item_id INT, date_key INT, order_id INT, product_id INT, user_id INT,
  warehouse_id INT, quantity INT, revenue DECIMAL(12,2),
  PRIMARY KEY (order_item_id, date_key),
  KEY (order_id, product_id))
PARTITION BY RANGE (date_key) (
  PARTITION p2025 VALUES LESS THAN (20260101),
  PARTITION p2026 VALUES LESS THAN (20270101),
  PARTITION pmax VALUES LESS THAN MAXVALUE);
CREATE TABLE IF NOT EXISTS ecom_dw.mart_basket (
  product_a INT, product_b INT, orders_together INT,
  support_pct DECIMAL(9,4), confidence_pct DECIMAL(7,2), lift DECIMAL(12,3),
  PRIMARY KEY (product_a, product_b));

-- 5. ETL: full refresh in ONE transaction, so readers never see a half-load
DROP PROCEDURE IF EXISTS ecom_dw.sp_etl;
DELIMITER $$
CREATE PROCEDURE ecom_dw.sp_etl()
BEGIN
  DECLARE v_total INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  DELETE FROM mart_basket; DELETE FROM fact_sales;
  DELETE FROM dim_date; DELETE FROM dim_product; DELETE FROM dim_customer;
  INSERT INTO dim_product
    SELECT p.product_id, p.name, c.name FROM ecommerce_adbms.products p
    JOIN ecommerce_adbms.categories c USING (category_id);
  INSERT INTO dim_customer
    SELECT user_id, SHA2(LOWER(email), 256) FROM ecommerce_adbms.users;
  INSERT INTO dim_date
    SELECT DISTINCT DATE_FORMAT(created_at,'%Y%m%d'), DATE(created_at),
           YEAR(created_at), MONTH(created_at) FROM ecommerce_adbms.orders;
  INSERT INTO fact_sales
    SELECT i.order_item_id, DATE_FORMAT(o.created_at,'%Y%m%d'), o.order_id, i.product_id,
           o.user_id, COALESCE(i.fulfil_warehouse_id, 0), i.quantity, i.quantity * i.unit_price
    FROM ecommerce_adbms.orders o JOIN ecommerce_adbms.order_items i USING (order_id)
    WHERE o.order_status IN ('paid','shipped','delivered');
  -- market-basket association rules (distinct orders per item/pair)
  SELECT COUNT(DISTINCT order_id) INTO v_total FROM fact_sales;
  INSERT INTO mart_basket
    WITH item AS (SELECT product_id, COUNT(DISTINCT order_id) n FROM fact_sales GROUP BY product_id),
    pair AS (SELECT a.product_id pa, b.product_id pb, COUNT(DISTINCT a.order_id) n
             FROM fact_sales a JOIN fact_sales b
               ON a.order_id = b.order_id AND a.product_id <> b.product_id
             GROUP BY a.product_id, b.product_id)
    SELECT pa, pb, pair.n, 100*pair.n/v_total, 100*pair.n/x.n, (pair.n/x.n)/(y.n/v_total)
    FROM pair JOIN item x ON x.product_id = pa JOIN item y ON y.product_id = pb;
  COMMIT;
END$$
DELIMITER ;

-- 6. Innovation: stock rebalancing advisor (executed through Block 5 sp_transfer_stock)
CREATE OR REPLACE VIEW vw_rebalance_advice AS
SELECT low.product_id, high.warehouse_id AS from_wh, low.warehouse_id AS to_wh,
       (high.stock_qty - low.stock_qty) DIV 2 AS move_qty
FROM inventory low JOIN inventory high
  ON high.product_id = low.product_id AND high.warehouse_id <> low.warehouse_id
WHERE low.stock_qty < 20 AND high.stock_qty > 2 * low.stock_qty + 1
  AND high.warehouse_id = (SELECT warehouse_id FROM inventory z
      WHERE z.product_id = low.product_id ORDER BY stock_qty DESC, warehouse_id LIMIT 1);

-- 7. Security: analysts may read the warehouse only
CREATE ROLE IF NOT EXISTS dw_analyst;
GRANT SELECT ON ecom_dw.* TO dw_analyst;

CALL ecom_dw.sp_etl();
SELECT COUNT(*) AS mismatches_expect_0 FROM vw_replica_mismatch;
