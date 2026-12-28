.bail on
PRAGMA foreign_keys = ON;
BEGIN;
DROP VIEW IF EXISTS paid_orders;
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS customers;

CREATE TABLE customers (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    city TEXT NOT NULL,
    plan TEXT NOT NULL CHECK (plan IN ('free', 'pro', 'team'))
);

CREATE TABLE orders (
    id INTEGER PRIMARY KEY,
    customer_id INTEGER NOT NULL REFERENCES customers(id),
    item TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('paid', 'pending', 'refunded')),
    total_usd INTEGER NOT NULL CHECK (total_usd > 0),
    created_at TEXT NOT NULL,
    quantity INTEGER NOT NULL CHECK (quantity > 0),
    payment_method TEXT NOT NULL,
    ship_to TEXT NOT NULL,
    shipping_method TEXT NOT NULL,
    tracking_code TEXT UNIQUE,
    delivered_at TEXT
);

CREATE INDEX idx_orders_customer_status ON orders(customer_id, status);

CREATE VIEW paid_orders AS
SELECT o.id, c.name AS customer, o.item, o.total_usd, o.created_at
FROM orders o
JOIN customers c ON c.id = o.customer_id
WHERE o.status = 'paid';

WITH RECURSIVE
    seq(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM seq WHERE n < 119),
    first_names(first) AS (VALUES ('Maya'), ('Ethan'), ('Sofia'), ('Leo'), ('Ava'),
        ('Noah'), ('Chloe'), ('Owen'), ('Zoe'), ('Lucas'), ('Grace'), ('Theo')),
    last_names(last) AS (VALUES ('Chen'), ('Brooks'), ('Kim'), ('Rivera'), ('Patel'),
        ('Morgan'), ('Walker'), ('Nguyen'), ('Silva'), ('Reed')),
    names AS (SELECT row_number() OVER (ORDER BY last, first) - 1 AS n, first, last
              FROM first_names CROSS JOIN last_names)
INSERT INTO customers
SELECT 1001 + n, first || ' ' || last, lower(first || '.' || last) || '@example.com',
       CASE n % 7 WHEN 0 THEN 'Seattle' WHEN 1 THEN 'Denver' WHEN 2 THEN 'Boston'
           WHEN 3 THEN 'Austin' WHEN 4 THEN 'Chicago' WHEN 5 THEN 'Portland' ELSE 'Atlanta' END,
       CASE n % 5 WHEN 0 THEN 'team' WHEN 1 THEN 'pro' WHEN 2 THEN 'pro' ELSE 'free' END
FROM names JOIN seq USING (n);

WITH RECURSIVE
    seq(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM seq WHERE n < 359),
    products(slot, item, price) AS (VALUES
        (0, 'Studio headphones', 189), (1, 'USB-C hub', 69), (2, 'Monitor arm', 115),
        (3, 'Desk mat', 35), (4, 'Laptop stand', 79), (5, 'Wireless mouse', 59),
        (6, '4K webcam', 149), (7, 'USB-C cable', 19), (8, 'Desk lamp', 89),
        (9, 'Mechanical keyboard', 159), (10, 'Portable SSD', 129)),
    sales AS (
        SELECT 81001 + n AS id, 1001 + (n * 47 + 32) % 120 AS buyer, item, price,
               CASE n % 9 WHEN 1 THEN 'pending' WHEN 5 THEN 'pending'
                   WHEN 7 THEN 'refunded' ELSE 'paid' END AS status,
               datetime('2026-11-02 08:15', (n * 137 + n % 7 * 13) || ' minutes') AS placed,
               CASE n % 8 WHEN 2 THEN 2 WHEN 5 THEN 3 ELSE 1 END AS qty,
               CASE n % 4 WHEN 0 THEN 'Visa' WHEN 1 THEN 'PayPal'
                   WHEN 2 THEN 'Mastercard' ELSE 'Apple Pay' END AS payment,
               CASE WHEN n % 5 = 0 THEN 'Express' ELSE 'Standard' END AS shipping
        FROM seq JOIN products ON slot = (n * 7) % 11
    )
INSERT INTO orders
SELECT s.id, buyer, item, status, price * qty, placed, qty, payment, city, shipping,
       CASE WHEN status <> 'pending' THEN 'ZP' || (s.id * 7349) END,
       CASE WHEN status <> 'pending' THEN datetime(placed,
           CASE shipping WHEN 'Express' THEN '+1 day' ELSE '+4 days' END) END
FROM sales s JOIN customers c ON c.id = buyer;
COMMIT;
