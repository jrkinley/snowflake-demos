-- =============================================================================
-- SQL Server custom flows for Openflow: Snowflake setup
--
-- Replace these placeholders before running:
--   <OPENFLOW_ADMIN_ROLE>   role that owns your Openflow deployment and creates runtimes
--   <SQLSERVER_HOST>        SQL Server hostname reachable from Snowflake (no port)
--   <DEPLOYMENT_NAME>       gen 2 Openflow deployment
--   <RUNTIME_DB>.<RUNTIME_SCHEMA>  schema your Openflow admin role creates runtimes in
--
-- Sections:
--   1. Roles, database, warehouse (ACCOUNTADMIN)
--   2. Network rule and external access integration (ACCOUNTADMIN)
--   3. Openflow runtime (<OPENFLOW_ADMIN_ROLE>)
--   4. Join flow objects
--   5. View flow objects
--   6. Keyless reload flow objects
--   7. Grants to the execute-as role
--
-- Sections 4 to 6 match the TPC-H source in sql/sqlserver-seed.sql. For your
-- own source, change the landing columns to match your query or table; the
-- metadata columns and the reload pattern stay the same.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Roles, database, warehouse (ACCOUNTADMIN)
-- -----------------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

-- Owns the demo database, Dynamic Tables and the apply task
CREATE ROLE IF NOT EXISTS SQLSERVER_FLOWS_ROLE;
GRANT ROLE SQLSERVER_FLOWS_ROLE TO ROLE SYSADMIN;
GRANT CREATE DATABASE ON ACCOUNT TO ROLE SQLSERVER_FLOWS_ROLE;
GRANT CREATE WAREHOUSE ON ACCOUNT TO ROLE SQLSERVER_FLOWS_ROLE;
GRANT EXECUTE TASK, EXECUTE MANAGED TASK ON ACCOUNT TO ROLE SQLSERVER_FLOWS_ROLE;

-- Execute-as role for the Openflow runtime: write to landing tables only
CREATE ROLE IF NOT EXISTS SQLSERVER_FLOWS_RUNTIME_RL;
GRANT ROLE SQLSERVER_FLOWS_RUNTIME_RL TO ROLE <OPENFLOW_ADMIN_ROLE>;

USE ROLE SQLSERVER_FLOWS_ROLE;

CREATE WAREHOUSE IF NOT EXISTS SQLSERVER_FLOWS_WH
  WAREHOUSE_SIZE = XSMALL
  AUTO_SUSPEND = 60
  AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE;

CREATE DATABASE IF NOT EXISTS SQLSERVER_FLOWS_DB;
CREATE SCHEMA IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW;      -- landing and control tables
CREATE SCHEMA IF NOT EXISTS SQLSERVER_FLOWS_DB.CURATED;  -- current state

-- -----------------------------------------------------------------------------
-- 2. Network rule and external access integration (ACCOUNTADMIN)
--    Never CREATE OR REPLACE these: it silently detaches them from runtimes.
-- -----------------------------------------------------------------------------
USE ROLE ACCOUNTADMIN;

CREATE NETWORK RULE IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW.SQLSERVER_FLOWS_NETWORK_RULE
  MODE = EGRESS
  TYPE = HOST_PORT
  VALUE_LIST = ('<SQLSERVER_HOST>:1433');

CREATE EXTERNAL ACCESS INTEGRATION IF NOT EXISTS SQLSERVER_FLOWS_EAI
  ALLOWED_NETWORK_RULES = (SQLSERVER_FLOWS_DB.RAW.SQLSERVER_FLOWS_NETWORK_RULE)
  ENABLED = TRUE;

GRANT USAGE ON INTEGRATION SQLSERVER_FLOWS_EAI TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;

-- -----------------------------------------------------------------------------
-- 3. Openflow runtime (<OPENFLOW_ADMIN_ROLE>)
--    Returns at once; provisioning takes 3 to 5 minutes.
-- -----------------------------------------------------------------------------
USE ROLE <OPENFLOW_ADMIN_ROLE>;

CREATE OPENFLOW RUNTIME IF NOT EXISTS <RUNTIME_DB>.<RUNTIME_SCHEMA>.SQLSERVER_FLOWS
  IN DEPLOYMENT <DEPLOYMENT_NAME>
  NODE_TYPE = SMALL
  MIN_NODES = 1
  MAX_NODES = 1
  EXECUTE_AS_ROLE = SQLSERVER_FLOWS_RUNTIME_RL
  EXTERNAL_ACCESS_INTEGRATIONS = (SQLSERVER_FLOWS_EAI)
  COMMENT = 'SQL Server custom flows demo';

-- -----------------------------------------------------------------------------
-- 4. Join flow: tpch.orders joined to tpch.customer and tpch.nation
--    Rows land append-only; the Dynamic Table keeps the latest per order.
-- -----------------------------------------------------------------------------
USE ROLE SQLSERVER_FLOWS_ROLE;
USE WAREHOUSE SQLSERVER_FLOWS_WH;

CREATE TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW.ORDERS_ENRICHED_LANDING (
  ORDER_KEY              NUMBER(18,0),
  CUST_KEY               NUMBER(10,0),
  CUSTOMER_NAME          VARCHAR,
  MARKET_SEGMENT         VARCHAR,
  NATION_NAME            VARCHAR,
  ORDER_STATUS           VARCHAR,
  TOTAL_PRICE            NUMBER(12,2),
  ORDER_DATE             DATE,
  CHANGE_TS              TIMESTAMP_NTZ,
  _SNOWFLAKE_INSERTED_AT TIMESTAMP_NTZ,
  _SNOWFLAKE_UPDATED_AT  TIMESTAMP_NTZ,
  _SNOWFLAKE_DELETED     BOOLEAN
);

CREATE DYNAMIC TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.CURATED.ORDERS_ENRICHED
  TARGET_LAG = '1 minute'
  WAREHOUSE = SQLSERVER_FLOWS_WH
  REFRESH_MODE = INCREMENTAL
AS
SELECT *
FROM SQLSERVER_FLOWS_DB.RAW.ORDERS_ENRICHED_LANDING
QUALIFY ROW_NUMBER() OVER (
  PARTITION BY ORDER_KEY
  ORDER BY CHANGE_TS DESC, _SNOWFLAKE_INSERTED_AT DESC
) = 1;

-- -----------------------------------------------------------------------------
-- 5. View flow: tpch.v_part_catalog
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW.PART_CATALOG_LANDING (
  PART_KEY               NUMBER(10,0),
  PART_NAME              VARCHAR,
  BRAND                  VARCHAR,
  PART_TYPE              VARCHAR,
  RETAIL_PRICE           NUMBER(12,2),
  IS_ACTIVE              BOOLEAN,
  MODIFIED_AT            TIMESTAMP_NTZ,
  _SNOWFLAKE_INSERTED_AT TIMESTAMP_NTZ,
  _SNOWFLAKE_UPDATED_AT  TIMESTAMP_NTZ,
  _SNOWFLAKE_DELETED     BOOLEAN
);

CREATE DYNAMIC TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.CURATED.PART_CATALOG
  TARGET_LAG = '1 minute'
  WAREHOUSE = SQLSERVER_FLOWS_WH
  REFRESH_MODE = INCREMENTAL
AS
SELECT *
FROM SQLSERVER_FLOWS_DB.RAW.PART_CATALOG_LANDING
QUALIFY ROW_NUMBER() OVER (
  PARTITION BY PART_KEY
  ORDER BY MODIFIED_AT DESC, _SNOWFLAKE_INSERTED_AT DESC
) = 1;

-- -----------------------------------------------------------------------------
-- 6. Keyless reload flow: tpch.lineitem (no primary key)
--    Each run streams a whole copy tagged with LOAD_ID, then writes a control
--    row once every row is committed. The task swaps in the newest complete
--    load with INSERT OVERWRITE, so readers never see an empty or partial copy.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW.LINEITEM_LANDING (
  LOAD_ID                VARCHAR,
  SRC_ROW_NUM            NUMBER(18,0),
  ORDER_KEY              NUMBER(18,0),
  LINE_NUMBER            NUMBER(10,0),
  PART_KEY               NUMBER(10,0),
  QUANTITY               NUMBER(12,2),
  EXTENDED_PRICE         NUMBER(12,2),
  DISCOUNT               NUMBER(12,2),
  SHIP_DATE              DATE,
  _SNOWFLAKE_INSERTED_AT TIMESTAMP_NTZ,
  _SNOWFLAKE_UPDATED_AT  TIMESTAMP_NTZ,
  _SNOWFLAKE_DELETED     BOOLEAN
);

CREATE TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS (
  LOAD_ID    VARCHAR,
  ROW_COUNT  NUMBER(18,0),
  LOADED_AT  TIMESTAMP_NTZ DEFAULT SYSDATE(),  -- UTC, like the _SNOWFLAKE_ columns
  APPLIED_AT TIMESTAMP_NTZ
);

CREATE TABLE IF NOT EXISTS SQLSERVER_FLOWS_DB.CURATED.LINEITEM (
  ORDER_KEY              NUMBER(18,0),
  LINE_NUMBER            NUMBER(10,0),
  PART_KEY               NUMBER(10,0),
  QUANTITY               NUMBER(12,2),
  EXTENDED_PRICE         NUMBER(12,2),
  DISCOUNT               NUMBER(12,2),
  SHIP_DATE              DATE,
  LOAD_ID                VARCHAR,
  _SNOWFLAKE_INSERTED_AT TIMESTAMP_NTZ,
  _SNOWFLAKE_UPDATED_AT  TIMESTAMP_NTZ,
  _SNOWFLAKE_DELETED     BOOLEAN
);

CREATE OR REPLACE PROCEDURE SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD()
  RETURNS VARCHAR
  LANGUAGE SQL
  EXECUTE AS OWNER
AS
$$
DECLARE
  latest_load VARCHAR DEFAULT NULL;
BEGIN
  -- Newest load whose distinct row numbers match its control row count.
  -- Counting distinct SRC_ROW_NUM means a retried batch can't inflate it.
  SELECT MAX_BY(l.LOAD_ID, l.LOADED_AT) INTO :latest_load
  FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS l
  LEFT JOIN (
    SELECT LOAD_ID, COUNT(DISTINCT SRC_ROW_NUM) AS LANDED
    FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LANDING
    GROUP BY LOAD_ID
  ) r ON r.LOAD_ID = l.LOAD_ID
  WHERE l.APPLIED_AT IS NULL
    AND l.ROW_COUNT = COALESCE(r.LANDED, 0);

  IF (latest_load IS NULL) THEN
    RETURN 'No complete load to apply';
  END IF;

  BEGIN TRANSACTION;

  INSERT OVERWRITE INTO SQLSERVER_FLOWS_DB.CURATED.LINEITEM
  SELECT ORDER_KEY, LINE_NUMBER, PART_KEY, QUANTITY, EXTENDED_PRICE, DISCOUNT, SHIP_DATE, LOAD_ID,
         _SNOWFLAKE_INSERTED_AT, _SNOWFLAKE_UPDATED_AT, _SNOWFLAKE_DELETED
  FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LANDING
  WHERE LOAD_ID = :latest_load
  QUALIFY ROW_NUMBER() OVER (PARTITION BY SRC_ROW_NUM ORDER BY _SNOWFLAKE_INSERTED_AT) = 1;

  -- Mark this load and any older unapplied ones as done
  UPDATE SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS
  SET APPLIED_AT = SYSDATE()
  WHERE APPLIED_AT IS NULL
    AND LOADED_AT <= (SELECT LOADED_AT FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS WHERE LOAD_ID = :latest_load);

  -- Housekeeping: drop landed rows of loads already applied or superseded
  DELETE FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LANDING
  WHERE LOAD_ID IN (SELECT LOAD_ID FROM SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS WHERE APPLIED_AT IS NOT NULL);

  COMMIT;
  RETURN 'Applied load ' || latest_load;
END;
$$;

-- Serverless, so a minute-by-minute check doesn't keep the warehouse awake
CREATE TASK IF NOT EXISTS SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD_TASK
  USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'
  SCHEDULE = '1 MINUTE'
AS
  CALL SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD();

ALTER TASK SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD_TASK RESUME;

-- -----------------------------------------------------------------------------
-- 7. Grants to the execute-as role: insert into landing and control only
-- -----------------------------------------------------------------------------
GRANT USAGE ON WAREHOUSE SQLSERVER_FLOWS_WH TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT USAGE ON DATABASE SQLSERVER_FLOWS_DB TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT USAGE ON SCHEMA SQLSERVER_FLOWS_DB.RAW TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT INSERT ON TABLE SQLSERVER_FLOWS_DB.RAW.ORDERS_ENRICHED_LANDING TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT INSERT ON TABLE SQLSERVER_FLOWS_DB.RAW.PART_CATALOG_LANDING TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT INSERT ON TABLE SQLSERVER_FLOWS_DB.RAW.LINEITEM_LANDING TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
GRANT INSERT ON TABLE SQLSERVER_FLOWS_DB.RAW.LINEITEM_LOADS TO ROLE SQLSERVER_FLOWS_RUNTIME_RL;
