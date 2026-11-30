-- =============================================================================
-- SQL Server custom flows for Openflow: source changes
-- Run after the flows have done their first load, then check Snowflake (see
-- README). Each UPDATE moves modified_at, which is what the incremental flows
-- watch. Keys come from the TPC-H subset loaded by sql/tpch-data.sql.
-- =============================================================================
USE TPCH_DEMO;
GO

-- -----------------------------------------------------------------------------
-- Join flow
-- -----------------------------------------------------------------------------
-- A new order for customer 2
INSERT INTO tpch.orders (order_key, cust_key, order_status, total_price, order_date, order_priority)
VALUES (9000001, 2, 'O', 1234.56, '1998-08-01', N'1-URGENT');

-- An order update
UPDATE tpch.orders
SET order_status = 'F', modified_at = SYSUTCDATETIME()
WHERE order_key = 579908;

-- A customer-only update: no order row changes, but all six of customer 1's
-- orders must reach Snowflake with the new name (order 3868359 is the one to watch)
UPDATE tpch.customer
SET customer_name = N'Customer 1 renamed', modified_at = SYSUTCDATETIME()
WHERE cust_key = 1;
GO

-- -----------------------------------------------------------------------------
-- View flow
-- -----------------------------------------------------------------------------
INSERT INTO tpch.part (part_key, part_name, brand, part_type, retail_price)
VALUES (201, N'demo new part', N'Brand#11', N'STANDARD POLISHED TIN', 99.99);

UPDATE tpch.part
SET retail_price = retail_price + 100, modified_at = SYSUTCDATETIME()
WHERE part_key = 2;

-- Soft delete: shows up as is_active = 0
UPDATE tpch.part
SET discontinued = 1, modified_at = SYSUTCDATETIME()
WHERE part_key = 3;
GO

-- -----------------------------------------------------------------------------
-- Keyless reload flow: no key, no watermark. The next reload replaces the
-- whole Snowflake copy, so the delete disappears and the duplicate appears.
-- -----------------------------------------------------------------------------
-- A line for the new order, and an exact duplicate of an existing line
INSERT INTO tpch.lineitem (order_key, line_number, part_key, quantity, extended_price, discount, ship_date)
VALUES (9000001, 1, 201, 12.00, 1199.88, 0.00, '1998-08-05');
INSERT INTO tpch.lineitem (order_key, line_number, part_key, quantity, extended_price, discount, ship_date)
SELECT TOP 1 order_key, line_number, part_key, quantity, extended_price, discount, ship_date
FROM tpch.lineitem WHERE order_key = 454791 AND line_number = 1;

DELETE FROM tpch.lineitem
WHERE order_key = 4273923 AND line_number = 2;

UPDATE tpch.lineitem
SET quantity = quantity + 1
WHERE order_key = 3868359 AND line_number = 1;
GO
