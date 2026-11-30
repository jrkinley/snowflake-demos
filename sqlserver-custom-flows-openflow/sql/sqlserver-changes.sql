-- =============================================================================
-- SQL Server custom flows for Openflow: source changes
-- Run one section at a time after the flows have done their first load, then
-- check Snowflake (see README). Each UPDATE moves modified_at, which is what
-- the incremental flows watch.
-- =============================================================================
USE SALES_DEMO;
GO

-- -----------------------------------------------------------------------------
-- Join flow
-- -----------------------------------------------------------------------------
-- A new order
INSERT INTO sales.orders (order_id, customer_id, order_status, amount)
VALUES (105, 2, 'NEW', 410.00);

-- An order update
UPDATE sales.orders
SET order_status = 'SHIPPED', modified_at = SYSUTCDATETIME()
WHERE order_id = 101;

-- A customer-only update: no order row changes, but orders 101 and 102
-- must reach Snowflake with the new name
UPDATE sales.customers
SET customer_name = 'Northwind Traders Group', modified_at = SYSUTCDATETIME()
WHERE customer_id = 1;
GO

-- -----------------------------------------------------------------------------
-- View flow
-- -----------------------------------------------------------------------------
INSERT INTO sales.products (product_id, product_name, category, list_price)
VALUES (4, 'Sprocket', 'Hardware', 4.75);

UPDATE sales.products
SET list_price = 26.00, modified_at = SYSUTCDATETIME()
WHERE product_id = 2;

-- Soft delete: shows up as is_active = 0
UPDATE sales.products
SET discontinued = 1, modified_at = SYSUTCDATETIME()
WHERE product_id = 3;
GO

-- -----------------------------------------------------------------------------
-- Keyless reload flow: no key, no watermark. The next reload replaces the
-- whole Snowflake copy, so the delete disappears and the duplicate appears.
-- -----------------------------------------------------------------------------
INSERT INTO sales.fx_rates (currency_pair, rate_date, rate)
VALUES ('GBPUSD', '2026-11-04', 1.264400),
       ('GBPUSD', '2026-11-04', 1.264400);  -- an exact duplicate row

DELETE FROM sales.fx_rates
WHERE currency_pair = 'USDJPY' AND rate_date = '2026-11-02';

UPDATE sales.fx_rates
SET rate = 1.080100
WHERE currency_pair = 'EURUSD' AND rate_date = '2026-11-03';
GO
