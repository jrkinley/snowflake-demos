-- =============================================================================
-- SQL Server custom flows for Openflow: generate the source rows
--
-- Reads a small subset of SNOWFLAKE_SAMPLE_DATA.TPCH_SF1 (customers 1 to 100,
-- their orders and line items, parts 1 to 200, all nations) and writes it as
-- T-SQL INSERT statements to your user stage. Download and load it with:
--
--   snow sql -c <connection> -f sql/snowflake-export-seed.sql
--   snow stage copy @~/sqlserver-custom-flows/tpch-data.sql sql/
--   sqlcmd -S "tcp:$SQLSERVER_HOST,1433" -U "$SQLSERVER_ADMIN_USER" -N true -C -i sql/tpch-data.sql
--
-- sql/tpch-data.sql is generated, so it's gitignored. Needs a warehouse and
-- access to the SNOWFLAKE_SAMPLE_DATA share.
-- =============================================================================

COPY INTO @~/sqlserver-custom-flows/tpch-data.sql
FROM (
  WITH
  cust AS (SELECT * FROM SNOWFLAKE_SAMPLE_DATA.TPCH_SF1.CUSTOMER WHERE C_CUSTKEY <= 100),
  ord AS (SELECT o.* FROM SNOWFLAKE_SAMPLE_DATA.TPCH_SF1.ORDERS o JOIN cust c ON c.C_CUSTKEY = o.O_CUSTKEY),
  rows_out AS (
    SELECT 1 AS tbl, 'tpch.nation (nation_key, nation_name, region_key)' AS cols,
           N_NATIONKEY AS k1, 0 AS k2,
           N_NATIONKEY || ', N''' || REPLACE(N_NAME, '''', '''''') || ''', ' || N_REGIONKEY AS vals
    FROM SNOWFLAKE_SAMPLE_DATA.TPCH_SF1.NATION
    UNION ALL
    SELECT 2, 'tpch.customer (cust_key, customer_name, nation_key, market_segment, account_balance)',
           C_CUSTKEY, 0,
           C_CUSTKEY || ', N''' || REPLACE(C_NAME, '''', '''''') || ''', ' || C_NATIONKEY || ', N'''
             || C_MKTSEGMENT || ''', ' || C_ACCTBAL
    FROM cust
    UNION ALL
    SELECT 3, 'tpch.orders (order_key, cust_key, order_status, total_price, order_date, order_priority)',
           O_ORDERKEY, 0,
           O_ORDERKEY || ', ' || O_CUSTKEY || ', ''' || O_ORDERSTATUS || ''', ' || O_TOTALPRICE || ', '''
             || TO_CHAR(O_ORDERDATE, 'YYYY-MM-DD') || ''', N''' || O_ORDERPRIORITY || ''''
    FROM ord
    UNION ALL
    SELECT 4, 'tpch.part (part_key, part_name, brand, part_type, retail_price)',
           P_PARTKEY, 0,
           P_PARTKEY || ', N''' || REPLACE(P_NAME, '''', '''''') || ''', N''' || P_BRAND || ''', N'''
             || P_TYPE || ''', ' || P_RETAILPRICE
    FROM SNOWFLAKE_SAMPLE_DATA.TPCH_SF1.PART WHERE P_PARTKEY <= 200
    UNION ALL
    SELECT 5, 'tpch.lineitem (order_key, line_number, part_key, quantity, extended_price, discount, ship_date)',
           L_ORDERKEY, L_LINENUMBER,
           L_ORDERKEY || ', ' || L_LINENUMBER || ', ' || L_PARTKEY || ', ' || L_QUANTITY || ', '
             || L_EXTENDEDPRICE || ', ' || L_DISCOUNT || ', ''' || TO_CHAR(L_SHIPDATE, 'YYYY-MM-DD') || ''''
    FROM SNOWFLAKE_SAMPLE_DATA.TPCH_SF1.LINEITEM l JOIN ord o ON o.O_ORDERKEY = l.L_ORDERKEY
  ),
  -- SQL Server takes at most 1,000 rows per VALUES list; use 500 per statement
  batched AS (
    SELECT tbl, cols, vals, k1, k2,
           FLOOR((ROW_NUMBER() OVER (PARTITION BY tbl ORDER BY k1, k2) - 1) / 500) AS batch
    FROM rows_out
  ),
  stmts AS (
    SELECT 0 AS tbl, 0 AS batch, 'SET NOCOUNT ON; USE TPCH_DEMO;' AS line
    UNION ALL
    SELECT tbl, batch,
           'INSERT INTO ' || ANY_VALUE(cols) || ' VALUES (' || LISTAGG(vals, '), (') WITHIN GROUP (ORDER BY k1, k2) || ');'
    FROM batched GROUP BY tbl, batch
  )
  SELECT line FROM stmts ORDER BY tbl, batch
)
FILE_FORMAT = (TYPE = CSV COMPRESSION = NONE FIELD_DELIMITER = NONE
               FIELD_OPTIONALLY_ENCLOSED_BY = NONE ESCAPE_UNENCLOSED_FIELD = NONE)
SINGLE = TRUE
OVERWRITE = TRUE
MAX_FILE_SIZE = 104857600;
