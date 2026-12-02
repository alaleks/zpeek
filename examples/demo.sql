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
    created_at TEXT NOT NULL
);

CREATE INDEX idx_orders_customer_status ON orders(customer_id, status);

CREATE VIEW paid_orders AS
SELECT o.id, c.name AS customer, o.item, o.total_usd, o.created_at
FROM orders o
JOIN customers c ON c.id = o.customer_id
WHERE o.status = 'paid';

INSERT INTO customers VALUES
    (1, 'Ada Lovelace', 'ada@analytical.io', 'London', 'pro'),
    (2, 'Grace Hopper', 'grace@compiler.dev', 'New York', 'team'),
    (3, 'Linus Torvalds', 'linus@kernel.org', 'Helsinki', 'pro'),
    (4, 'Margaret Hamilton', 'margaret@apollo.dev', 'Boston', 'team');

INSERT INTO orders VALUES
    (101, 1, 'Mechanical Keyboard', 'paid', 149, '2026-11-18'),
    (102, 2, '4K Monitor', 'paid', 429, '2026-11-19'),
    (103, 1, 'Trackball Mouse', 'paid', 69, '2026-11-20'),
    (104, 3, 'Laptop Stand', 'pending', 119, '2026-11-21'),
    (105, 2, 'Thunderbolt Dock', 'paid', 219, '2026-11-22'),
    (106, 4, 'Noise-Canceling Headset', 'paid', 299, '2026-11-24'),
    (107, 3, 'USB-C Hub', 'refunded', 59, '2026-11-25');
