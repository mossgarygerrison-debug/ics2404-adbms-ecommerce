-- ============================================================================
-- BLOCK 3: BCNF NORMALIZATION & LOSSLESS DECOMPOSITION VERIFICATION
-- Database: ecommerce_adbms
-- ============================================================================

USE ecommerce_adbms;

-- 1. Decompose Geographic Dependencies (city -> country) into BCNF Tables
CREATE TABLE IF NOT EXISTS countries (
    country_id   INT AUTO_INCREMENT PRIMARY KEY,
    country_code CHAR(2)      NOT NULL,
    country_name VARCHAR(100) NOT NULL,
    CONSTRAINT uq_countries_code UNIQUE (country_code),
    CONSTRAINT uq_countries_name UNIQUE (country_name)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS cities (
    city_id      INT AUTO_INCREMENT PRIMARY KEY,
    city_name    VARCHAR(100) NOT NULL,
    country_id   INT          NOT NULL,
    CONSTRAINT uq_cities_name_country UNIQUE (city_name, country_id),
    CONSTRAINT fk_cities_country
        FOREIGN KEY (country_id) REFERENCES countries(country_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS addresses (
    address_id       INT AUTO_INCREMENT PRIMARY KEY,
    user_id          INT          NOT NULL,
    street_line      VARCHAR(200) NOT NULL,
    city_id          INT          NOT NULL,
    postal_code      VARCHAR(20)  NULL,
    is_default       TINYINT(1)   NOT NULL DEFAULT 0,
    -- Virtual generated column enforcing at most ONE default address per user
    default_owner_id INT GENERATED ALWAYS AS (CASE WHEN is_default = 1 THEN user_id ELSE NULL END) VIRTUAL,
    created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_addresses_one_default_per_user UNIQUE (default_owner_id),
    CONSTRAINT uq_addresses_user_unique_key UNIQUE (address_id, user_id),
    CONSTRAINT fk_addresses_user
        FOREIGN KEY (user_id) REFERENCES users(user_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_addresses_city
        FOREIGN KEY (city_id) REFERENCES cities(city_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS warehouses (
    warehouse_id   INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_code VARCHAR(32)  NOT NULL,
    warehouse_name VARCHAR(120) NOT NULL,
    city_id        INT          NOT NULL,
    CONSTRAINT uq_warehouses_code UNIQUE (warehouse_code),
    CONSTRAINT fk_warehouses_city
        FOREIGN KEY (city_id) REFERENCES cities(city_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

-- 2. Populate Normalized Reference Tables from Existing Data
INSERT IGNORE INTO countries (country_code, country_name)
VALUES ('KE', 'Kenya');

INSERT IGNORE INTO cities (city_name, country_id)
SELECT DISTINCT o.ship_city, c.country_id
FROM orders o
JOIN countries c ON c.country_name = o.ship_country
WHERE o.ship_city IS NOT NULL;

INSERT IGNORE INTO cities (city_name, country_id)
SELECT 'Nairobi', country_id FROM countries WHERE country_code = 'KE';

INSERT INTO warehouses (warehouse_id, warehouse_code, warehouse_name, city_id)
SELECT 1, 'WH-NBO-01', 'Nairobi Central Fulfillment Hub', city_id
FROM cities
WHERE city_name = 'Nairobi'
LIMIT 1
ON DUPLICATE KEY UPDATE warehouse_name = VALUES(warehouse_name);

-- Link inventory.warehouse_id to normalized warehouses table
ALTER TABLE inventory
    ADD CONSTRAINT fk_inventory_warehouse
    FOREIGN KEY (warehouse_id) REFERENCES warehouses(warehouse_id)
    ON UPDATE CASCADE ON DELETE RESTRICT;

-- Migrate existing order shipping strings into normalized addresses
INSERT INTO addresses (user_id, street_line, city_id, is_default)
SELECT
    sub.user_id,
    sub.ship_street,
    sub.city_id,
    CASE WHEN ROW_NUMBER() OVER (PARTITION BY sub.user_id ORDER BY sub.min_order_id) = 1 THEN 1 ELSE 0 END AS is_default
FROM (
    SELECT
        o.user_id,
        o.ship_street,
        ci.city_id,
        MIN(o.order_id) AS min_order_id
    FROM orders o
    JOIN countries co ON co.country_name = o.ship_country
    JOIN cities ci    ON ci.city_name = o.ship_city AND ci.country_id = co.country_id
    WHERE o.ship_street IS NOT NULL
    GROUP BY o.user_id, o.ship_street, ci.city_id
) sub;

-- 3. Refactor orders to Reference Normalized address_id with Cross-User Protection
ALTER TABLE orders
    ADD COLUMN shipping_address_id INT NULL AFTER user_id;

UPDATE orders o
JOIN countries co ON co.country_name = o.ship_country
JOIN cities ci    ON ci.city_name = o.ship_city AND ci.country_id = co.country_id
JOIN addresses a  ON a.user_id = o.user_id
                 AND a.street_line = o.ship_street
                 AND a.city_id = ci.city_id
SET o.shipping_address_id = a.address_id;

-- Composite FK (shipping_address_id, user_id) -> addresses(address_id, user_id)
-- guarantees a user cannot attach another user's address to their order
ALTER TABLE orders
    ADD CONSTRAINT fk_orders_shipping_address_owner
    FOREIGN KEY (shipping_address_id, user_id)
    REFERENCES addresses(address_id, user_id)
    ON UPDATE CASCADE ON DELETE RESTRICT;

-- 4. Full Address Reporting View
CREATE OR REPLACE VIEW vw_address_full AS
SELECT
    a.address_id,
    a.user_id,
    u.full_name,
    a.street_line,
    ci.city_name,
    co.country_code,
    co.country_name,
    a.postal_code,
    a.is_default
FROM addresses a
JOIN users u      ON u.user_id = a.user_id
JOIN cities ci    ON ci.city_id = a.city_id
JOIN countries co ON co.country_id = ci.country_id;

-- 5. Lossless Join & Cross-User Integrity Verification
SELECT COUNT(*) AS mismatched_rows_expect_0
FROM orders o
LEFT JOIN vw_address_full v ON v.address_id = o.shipping_address_id
WHERE COALESCE(o.ship_street, '')  <> COALESCE(v.street_line, '')
   OR COALESCE(o.ship_city, '')    <> COALESCE(v.city_name, '')
   OR COALESCE(o.ship_country, '') <> COALESCE(v.country_name, '');

SELECT COUNT(*) AS cross_user_shipments_expect_0
FROM orders o
JOIN addresses a ON a.address_id = o.shipping_address_id
WHERE o.user_id <> a.user_id;

-- Drop redundant denormalized columns from orders now that lossless join is verified
ALTER TABLE orders
    DROP COLUMN ship_street,
    DROP COLUMN ship_city,
    DROP COLUMN ship_country;
