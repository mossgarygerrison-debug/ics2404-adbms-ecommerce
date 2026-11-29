-- ============================================================================
-- BLOCK 1: SCHEMA, SEED DATA & INTEGRITY CONSTRAINT TESTS
-- Database: ecommerce_adbms
-- ============================================================================

SET SESSION sql_mode = 'STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION';

DROP DATABASE IF EXISTS ecommerce_adbms;
CREATE DATABASE ecommerce_adbms CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE ecommerce_adbms;

-- 1. Core Tables
CREATE TABLE users (
    user_id       INT AUTO_INCREMENT PRIMARY KEY,
    full_name     VARCHAR(120) NOT NULL,
    email         VARCHAR(190) NOT NULL,
    phone         VARCHAR(30)  NULL,
    created_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_users_email UNIQUE (email)
) ENGINE=InnoDB;

CREATE TABLE categories (
    category_id   INT AUTO_INCREMENT PRIMARY KEY,
    name          VARCHAR(100) NOT NULL,
    parent_id     INT          NULL,
    CONSTRAINT uq_categories_name UNIQUE (name),
    CONSTRAINT fk_categories_parent
        FOREIGN KEY (parent_id) REFERENCES categories(category_id)
        ON UPDATE CASCADE ON DELETE SET NULL
) ENGINE=InnoDB;

CREATE TABLE products (
    product_id    INT AUTO_INCREMENT PRIMARY KEY,
    sku           VARCHAR(64)    NOT NULL,
    name          VARCHAR(160)   NOT NULL,
    category_id   INT            NOT NULL,
    unit_price    DECIMAL(10, 2) NOT NULL,
    is_active     TINYINT(1)     NOT NULL DEFAULT 1,
    created_at    TIMESTAMP      NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_products_sku UNIQUE (sku),
    CONSTRAINT chk_products_price CHECK (unit_price >= 0),
    CONSTRAINT fk_products_category
        FOREIGN KEY (category_id) REFERENCES categories(category_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE inventory (
    inventory_id  INT AUTO_INCREMENT PRIMARY KEY,
    warehouse_id  INT       NOT NULL,
    product_id    INT       NOT NULL,
    stock_qty     INT       NOT NULL DEFAULT 0,
    updated_at    TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT uq_inventory_wh_prod UNIQUE (warehouse_id, product_id),
    CONSTRAINT chk_inventory_stock CHECK (stock_qty >= 0),
    CONSTRAINT fk_inventory_product
        FOREIGN KEY (product_id) REFERENCES products(product_id)
        ON UPDATE CASCADE ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE orders (
    order_id      INT AUTO_INCREMENT PRIMARY KEY,
    user_id       INT            NOT NULL,
    order_status  ENUM('pending', 'paid', 'shipped', 'delivered', 'cancelled') NOT NULL DEFAULT 'pending',
    total_amount  DECIMAL(12, 2) NOT NULL DEFAULT 0.00,
    ship_street   VARCHAR(200)   NULL,
    ship_city     VARCHAR(100)   NULL,
    ship_country  VARCHAR(100)   NULL,
    created_at    TIMESTAMP      NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_orders_total CHECK (total_amount >= 0),
    CONSTRAINT fk_orders_user
        FOREIGN KEY (user_id) REFERENCES users(user_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE order_items (
    order_item_id INT AUTO_INCREMENT PRIMARY KEY,
    order_id      INT            NOT NULL,
    product_id    INT            NOT NULL,
    quantity      INT            NOT NULL,
    unit_price    DECIMAL(10, 2) NOT NULL,
    CONSTRAINT uq_order_items_order_prod UNIQUE (order_id, product_id),
    CONSTRAINT chk_oi_quantity CHECK (quantity > 0),
    CONSTRAINT chk_oi_price CHECK (unit_price >= 0),
    CONSTRAINT fk_oi_order
        FOREIGN KEY (order_id) REFERENCES orders(order_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_oi_product
        FOREIGN KEY (product_id) REFERENCES products(product_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE payments (
    payment_id     INT AUTO_INCREMENT PRIMARY KEY,
    order_id       INT            NOT NULL,
    payment_method ENUM('card', 'mpesa', 'bank_transfer', 'wallet') NOT NULL,
    amount         DECIMAL(12, 2) NOT NULL,
    payment_status ENUM('initiated', 'completed', 'failed', 'refunded') NOT NULL DEFAULT 'initiated',
    paid_at        TIMESTAMP      NULL,
    CONSTRAINT chk_payments_amount CHECK (amount > 0),
    CONSTRAINT fk_payments_order
        FOREIGN KEY (order_id) REFERENCES orders(order_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

-- 2. Baseline Seed Data
INSERT INTO categories (category_id, name, parent_id) VALUES
(1, 'Electronics', NULL),
(2, 'Laptops & Computers', 1),
(3, 'Accessories', 1),
(4, 'Home & Office', NULL);

INSERT INTO users (user_id, full_name, email, phone) VALUES
(1, 'Amina Wanjiku', 'amina.wanjiku@example.com', '+254700111001'),
(2, 'David Otieno',  'david.otieno@example.com',  '+254700111002'),
(3, 'Grace Mutua',   'grace.mutua@example.com',   '+254700111003'),
(4, 'Samuel Kamau',  'samuel.kamau@example.com',  '+254700111004');

INSERT INTO products (product_id, sku, name, category_id, unit_price) VALUES
(1, 'SKU-LAP-001', 'ProBook 14 Laptop',       2, 65000.00),
(2, 'SKU-ACC-001', 'Mechanical Keyboard RGB', 3,  6500.00),
(3, 'SKU-ACC-002', 'USB-C Docking Station',   3,  4900.00),
(4, 'SKU-OFF-001', 'Ergonomic Mesh Chair',    4, 18500.00);

INSERT INTO inventory (warehouse_id, product_id, stock_qty) VALUES
(1, 1, 25),
(1, 2, 80),
(1, 3, 60),
(1, 4, 15);

INSERT INTO orders (order_id, user_id, order_status, total_amount, ship_street, ship_city, ship_country) VALUES
(1, 1, 'paid',      71500.00, '14 Kimathi Street',   'Nairobi', 'Kenya'),
(2, 2, 'delivered',  9800.00, '22 Moi Avenue',       'Mombasa', 'Kenya'),
(3, 1, 'pending',   18500.00, '14 Kimathi Street',   'Nairobi', 'Kenya'),
(4, 3, 'paid',       6500.00, '8 Oginga Odinga Rd',  'Kisumu',  'Kenya');

INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES
(1, 1, 1, 65000.00),
(1, 2, 1,  6500.00),
(2, 3, 2,  4900.00),
(3, 4, 1, 18500.00),
(4, 2, 1,  6500.00);

INSERT INTO payments (order_id, payment_method, amount, payment_status, paid_at) VALUES
(1, 'mpesa', 71500.00, 'completed', NOW()),
(2, 'card',   9800.00, 'completed', NOW()),
(4, 'mpesa',  6500.00, 'completed', NOW());

-- 3. Verification Summary
SELECT
    (SELECT COUNT(*) FROM users)       AS users_cnt,
    (SELECT COUNT(*) FROM categories)  AS categories_cnt,
    (SELECT COUNT(*) FROM products)    AS products_cnt,
    (SELECT COUNT(*) FROM inventory)   AS inventory_cnt,
    (SELECT COUNT(*) FROM orders)      AS orders_cnt,
    (SELECT COUNT(*) FROM order_items) AS order_items_cnt,
    (SELECT COUNT(*) FROM payments)    AS payments_cnt;
