-- =============================================================================
-- SQL Server custom flows for Openflow: Snowflake teardown
-- Uses the same placeholders as snowflake-setup.sql. Delete the three process
-- groups and five parameter contexts in the Openflow canvas first.
-- =============================================================================

-- Runtime: suspend, terminate, then drop (gen 2 deletion order)
USE ROLE <OPENFLOW_ADMIN_ROLE>;
ALTER OPENFLOW RUNTIME IF EXISTS <RUNTIME_DB>.<RUNTIME_SCHEMA>.SQLSERVER_FLOWS SUSPEND;
ALTER OPENFLOW RUNTIME IF EXISTS <RUNTIME_DB>.<RUNTIME_SCHEMA>.SQLSERVER_FLOWS TERMINATE;
-- Wait until SHOW OPENFLOW RUNTIMES reports TERMINATED, then:
DROP OPENFLOW RUNTIME IF EXISTS <RUNTIME_DB>.<RUNTIME_SCHEMA>.SQLSERVER_FLOWS;

-- Integration before the network rule it references
USE ROLE ACCOUNTADMIN;
DROP INTEGRATION IF EXISTS SQLSERVER_FLOWS_EAI;

-- Database (network rule, tables, Dynamic Tables, procedure, task) and warehouse
USE ROLE SQLSERVER_FLOWS_ROLE;
ALTER TASK IF EXISTS SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD_TASK SUSPEND;
DROP DATABASE IF EXISTS SQLSERVER_FLOWS_DB;
DROP WAREHOUSE IF EXISTS SQLSERVER_FLOWS_WH;

-- The generated seed file in your user stage
REMOVE @~/sqlserver-custom-flows/;

-- Roles last
USE ROLE ACCOUNTADMIN;
DROP ROLE IF EXISTS SQLSERVER_FLOWS_RUNTIME_RL;
DROP ROLE IF EXISTS SQLSERVER_FLOWS_ROLE;

-- Verify: each should return no rows
SHOW OPENFLOW RUNTIMES LIKE 'SQLSERVER_FLOWS' IN ACCOUNT;
SHOW INTEGRATIONS LIKE 'SQLSERVER_FLOWS_EAI';
SHOW DATABASES LIKE 'SQLSERVER_FLOWS_DB';
SHOW WAREHOUSES LIKE 'SQLSERVER_FLOWS_WH';
SHOW ROLES LIKE 'SQLSERVER_FLOWS%';
