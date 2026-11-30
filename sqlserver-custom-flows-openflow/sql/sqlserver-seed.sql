-- =============================================================================
-- SQL Server custom flows for Openflow: source seed
-- Runs on SQL Server 2016 and later. Run as an admin login with go-sqlcmd:
--   sqlcmd -S "tcp:$SQLSERVER_HOST,1433" -U "$SQLSERVER_ADMIN_USER" -N true -C \
--     -v OPENFLOW_PASSWORD="$OPENFLOW_PASSWORD" -i sql/sqlserver-seed.sql
-- (-C skips certificate validation for this one-off admin step only; the
-- flows validate the server certificate against a truststore.)
-- Set SQLCMDPASSWORD for the admin password rather than passing -P.
-- Creates database SALES_DEMO, three source shapes and a read-only login.
-- =============================================================================

IF DB_ID('SALES_DEMO') IS NULL CREATE DATABASE SALES_DEMO;
GO
USE SALES_DEMO;
GO
IF SCHEMA_ID('sales') IS NULL EXEC('CREATE SCHEMA sales');
GO

-- -----------------------------------------------------------------------------
-- Join flow: orders joined to customers. Both carry modified_at, so the flow's
-- watermark is the later of the two and a customer-only change is picked up.
-- -----------------------------------------------------------------------------
CREATE TABLE sales.customers (
  customer_id   INT           NOT NULL PRIMARY KEY,
  customer_name NVARCHAR(100) NOT NULL,
  country       NVARCHAR(50)  NOT NULL,
  modified_at   DATETIME2(3)  NOT NULL DEFAULT SYSUTCDATETIME()
);

CREATE TABLE sales.orders (
  order_id     INT           NOT NULL PRIMARY KEY,
  customer_id  INT           NOT NULL REFERENCES sales.customers (customer_id),
  order_status NVARCHAR(20)  NOT NULL,
  amount       DECIMAL(12,2) NOT NULL,
  modified_at  DATETIME2(3)  NOT NULL DEFAULT SYSUTCDATETIME()
);

INSERT INTO sales.customers (customer_id, customer_name, country) VALUES
  (1, 'Northwind Traders', 'UK'),
  (2, 'Contoso Ltd', 'US'),
  (3, 'Fabrikam Inc', 'DE');

INSERT INTO sales.orders (order_id, customer_id, order_status, amount) VALUES
  (101, 1, 'NEW', 250.00),
  (102, 1, 'SHIPPED', 1200.50),
  (103, 2, 'NEW', 75.25),
  (104, 3, 'NEW', 980.00);
GO

-- -----------------------------------------------------------------------------
-- View flow: a view with a last-modified column over a base table.
-- -----------------------------------------------------------------------------
CREATE TABLE sales.products (
  product_id   INT           NOT NULL PRIMARY KEY,
  product_name NVARCHAR(100) NOT NULL,
  category     NVARCHAR(50)  NOT NULL,
  list_price   DECIMAL(12,2) NOT NULL,
  discontinued BIT           NOT NULL DEFAULT 0,
  modified_at  DATETIME2(3)  NOT NULL DEFAULT SYSUTCDATETIME()
);

INSERT INTO sales.products (product_id, product_name, category, list_price) VALUES
  (1, 'Widget', 'Hardware', 9.99),
  (2, 'Gadget', 'Hardware', 24.50),
  (3, 'Support plan', 'Services', 199.00);
GO

CREATE VIEW sales.v_product_catalog AS
SELECT product_id,
       product_name,
       category,
       list_price,
       CAST(CASE WHEN discontinued = 0 THEN 1 ELSE 0 END AS BIT) AS is_active,
       modified_at
FROM sales.products;
GO

-- -----------------------------------------------------------------------------
-- Keyless reload flow: a heap with no primary key and duplicate rows allowed.
-- -----------------------------------------------------------------------------
CREATE TABLE sales.fx_rates (
  currency_pair CHAR(6)       NOT NULL,
  rate_date     DATE          NOT NULL,
  rate          DECIMAL(18,6) NOT NULL
);

INSERT INTO sales.fx_rates (currency_pair, rate_date, rate) VALUES
  ('GBPUSD', '2026-11-02', 1.262100),
  ('EURUSD', '2026-11-02', 1.081500),
  ('USDJPY', '2026-11-02', 151.420000),
  ('GBPUSD', '2026-11-03', 1.259800),
  ('EURUSD', '2026-11-03', 1.079900),
  ('USDJPY', '2026-11-03', 151.880000);
GO

-- -----------------------------------------------------------------------------
-- Read-only login for Openflow
-- -----------------------------------------------------------------------------
USE master;
GO
IF SUSER_ID('openflow_reader') IS NULL
  CREATE LOGIN openflow_reader WITH PASSWORD = '$(OPENFLOW_PASSWORD)', CHECK_POLICY = ON;
GO
USE SALES_DEMO;
GO
IF USER_ID('openflow_reader') IS NULL CREATE USER openflow_reader FOR LOGIN openflow_reader;
GRANT SELECT ON SCHEMA::sales TO openflow_reader;
GO
