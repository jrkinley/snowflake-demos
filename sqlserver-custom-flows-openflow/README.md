# SQL Server custom flows for Openflow

Three small Openflow flows that load SQL Server into Snowflake for the source shapes the SQL Server connector doesn't cover well: a query that joins several tables, a view, and a table with no primary key. Each flow is its own process group in its own flow file, so you can import, change and run one without touching the others. They share two parameter contexts for the SQL Server connection and the Snowflake destination, borrowed from the layout of the SQL Server CDC connector. The two incremental flows land rows append-only and a Dynamic Table keeps the latest version of each row. The keyless flow reloads the whole table and swaps it in atomically, so nobody querying the target ever sees it empty or half loaded. The source data is a small subset of the TPC-H sample data that ships with every Snowflake account. The flows themselves don't depend on it: everything tied to TPC-H is a parameter value, so you can point them at your own SQL Server objects (see Adapt to your own database).

## Prerequisites

- A Snowflake account with an Openflow gen 2 deployment, and a role that can create runtimes in it (shown as `<OPENFLOW_ADMIN_ROLE>`).
- ACCOUNTADMIN for the one-off setup steps marked in `sql/snowflake-setup.sql`: roles, account grants, the network rule and the external access integration.
- SQL Server 2016 or later that Snowflake can reach on port 1433. The walkthrough creates an Amazon RDS for SQL Server Express instance with the AWS CLI. Any SQL Server works if you already have one.
- Local tools: AWS CLI v2, [go-sqlcmd](https://github.com/microsoft/go-sqlcmd) (`brew install sqlcmd`), the [Snowflake CLI](https://docs.snowflake.com/en/developer-guide/snowflake-cli/index) (`snow`), `keytool` (any JDK) and `curl`.
- Access to the `SNOWFLAKE_SAMPLE_DATA` database, which most accounts have by default.
- The Microsoft JDBC driver, `mssql-jdbc-<version>.jre11.jar`, from [Maven Central](https://repo1.maven.org/maven2/com/microsoft/sqlserver/mssql-jdbc/). It's not in this folder: download it rather than commit it.

Copy `.env.example` to `.env`, fill it in and `source .env` before each step. Passwords stay in that file, never on the command line.

## Setup

### 1. SQL Server source

Skip this step if you're using your own SQL Server: create the schema and load the data as below against it, then go to step 2.

Create a parameter group that forces TLS, a security group for port 1433 and the smallest Express instance:

```bash
aws rds create-db-parameter-group --db-parameter-group-name sqlserver-flows-demo \
  --db-parameter-group-family sqlserver-ex-16.0 --description "Force TLS"
aws rds modify-db-parameter-group --db-parameter-group-name sqlserver-flows-demo \
  --parameters ParameterName=rds.force_ssl,ParameterValue=1,ApplyMethod=pending-reboot

SG=$(aws ec2 create-security-group --group-name sqlserver-flows-demo \
  --description "SQL Server 1433" --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 1433 --cidr <allowed-cidr>

aws rds create-db-instance --db-instance-identifier sqlserver-flows-demo \
  --engine sqlserver-ex --engine-version 16.00.4305.5.v1 --license-model license-included \
  --db-instance-class db.t3.micro --allocated-storage 20 --storage-type gp3 \
  --master-username "$SQLSERVER_ADMIN_USER" --master-user-password "$SQLCMDPASSWORD" \
  --vpc-security-group-ids "$SG" --db-parameter-group-name sqlserver-flows-demo \
  --publicly-accessible --backup-retention-period 0 --no-deletion-protection
aws rds wait db-instance-available --db-instance-identifier sqlserver-flows-demo
```

Snowflake deployments don't egress from a fixed public address, so a demo has to open 1433 widely. Keep the instance only as long as you need it. For real workloads, use private connectivity or the Data Connectivity Proxy instead.

Create the source schema. This creates database `TPCH_DEMO`, schema `tpch` and a read-only login for Openflow:

```bash
sqlcmd -S "tcp:$SQLSERVER_HOST,1433" -U "$SQLSERVER_ADMIN_USER" -N true -C \
  -v OPENFLOW_PASSWORD="$OPENFLOW_PASSWORD" -i sql/sqlserver-seed.sql
```

`-C` skips certificate checks for these admin steps from your laptop, because go-sqlcmd can't take a custom certificate authority. The flows themselves validate the server certificate.

Then copy the data across. `sql/snowflake-export-seed.sql` reads 100 customers, their 999 orders and 4,025 line items, 200 parts and the 25 nations from `SNOWFLAKE_SAMPLE_DATA.TPCH_SF1`, and writes them to your user stage as batched `INSERT` statements:

```bash
snow sql -c <connection> -f sql/snowflake-export-seed.sql
snow stage copy @~/sqlserver-custom-flows/tpch-data.sql sql/ -c <connection>
sqlcmd -S "tcp:$SQLSERVER_HOST,1433" -U "$SQLSERVER_ADMIN_USER" -N true -C -i sql/tpch-data.sql
```

TPC-H has no change columns, so the seed adds a `modified_at` column to the tables the incremental flows read, and a `discontinued` flag to `part`. `lineitem` is created as a heap with no primary key.

### 2. Truststore

The flows connect with `encrypt=true;trustServerCertificate=false`, so the JDBC driver needs the certificate authority that signed the SQL Server certificate. For RDS, build a PKCS12 truststore from the regional bundle. For your own SQL Server, import your CA instead.

```bash
mkdir -p /tmp/rds-ts
(
  cd /tmp/rds-ts
  curl -sSfO "https://truststore.pki.rds.amazonaws.com/$AWS_REGION/$AWS_REGION-bundle.pem"
  awk '/BEGIN CERTIFICATE/{n++} {print > ("cert-" n ".pem")}' "$AWS_REGION-bundle.pem"
  for f in cert-[1-9]*.pem; do
    keytool -importcert -noprompt -storetype PKCS12 -keystore rds-truststore.p12 \
      -storepass "$TRUSTSTORE_PASSWORD" -alias "${f%.pem}" -file "$f"
  done
)
```

### 3. Snowflake

Replace the placeholders at the top of `sql/snowflake-setup.sql` and run it. It creates:

- role `SQLSERVER_FLOWS_ROLE`, which owns everything below, and the execute-as role `SQLSERVER_FLOWS_RUNTIME_RL`, which can only insert into the landing and control tables
- warehouse `SQLSERVER_FLOWS_WH` and database `SQLSERVER_FLOWS_DB`, with schemas `RAW` (landing) and `CURATED` (current state)
- the network rule and external access integration for the SQL Server host
- runtime `SQLSERVER_FLOWS`, which takes 3 to 5 minutes to become ACTIVE
- per flow: a landing table, a Dynamic Table or reload target, and for the keyless flow a control table, the apply procedure and a serverless task

### 4. Import the flows

In the Openflow canvas of the `SQLSERVER_FLOWS` runtime, drag a process group onto the canvas, choose to upload a flow definition and pick a file from `flows/`. Import one, two or all three: each file carries its own ingestion context and both shared contexts. A later import reuses shared contexts that already exist by name, so you fill in the connection once.

After the first import, open SQLServer Source Parameters and set:

| Parameter | Value |
|---|---|
| SQLServer Connection URL | Replace `<SQLSERVER_HOST>` (and `TPCH_DEMO` if your database differs). Keep `encrypt=true;trustServerCertificate=false` |
| SQLServer Username | The read-only login, `openflow_reader` |
| SQLServer Password | Its password |
| SQLServer JDBC Driver | Upload the `mssql-jdbc` jar as an asset |
| SQLServer Truststore | Upload `/tmp/rds-ts/rds-truststore.p12` as an asset |
| SQLServer Truststore Password | The truststore password |

Snowflake Destination Parameters already points at `SQLSERVER_FLOWS_DB.RAW` with `SNOWFLAKE_MANAGED` authentication, so the flows write as the runtime's execute-as role. Then enable the controller services in each process group. Every processor should show as valid without any other change.

## Run the demo

Start the view and join flows. Within a minute, `SQLSERVER_FLOWS_DB.CURATED.PART_CATALOG` shows 200 parts and `CURATED.ORDERS_ENRICHED` shows 999 orders. Start the keyless flow and run its Start Reload processor once, rather than waiting for the cron. Resume the apply task while you're watching:

```sql
ALTER TASK SQLSERVER_FLOWS_DB.CURATED.APPLY_LINEITEM_LOAD_TASK RESUME;
```

Then change the source:

```bash
sqlcmd -S "tcp:$SQLSERVER_HOST,1433" -U "$SQLSERVER_ADMIN_USER" -N true -C -i sql/sqlserver-changes.sql
```

### Joins: `sqlserver-join-incremental`

`QueryDatabaseTableRecord` runs a custom query that joins `tpch.orders` to `tpch.customer` and `tpch.nation`, and fetches only rows past the last watermark it saw. The trick is the watermark column. A join has a modified time per table, so the query returns the later of the two that change:

```sql
CASE WHEN o.modified_at >= c.modified_at THEN o.modified_at ELSE c.modified_at END AS change_ts
```

That works on SQL Server 2016 and later (`GREATEST` only arrived in 2022). `nation` is reference data that doesn't change, so it doesn't need to be in the expression. The custom query is wrapped as a subquery, so it can't contain `ORDER BY`.

The aha moment is customer 1. The changes script renames the customer and doesn't touch any of its orders. After the next run, all six of its orders in `CURATED.ORDERS_ENRICHED` (3868359 among them) carry the new name, because the customer's `modified_at` moved each order's `change_ts`.

### Views: `sqlserver-view-incremental`

The same processor reads a view by name (`tpch.v_part_catalog`) with `modified_at` as the watermark. The view only needs a column that moves on every change. After the changes script, the Dynamic Table shows the new part 201, the new price on part 2 and `IS_ACTIVE = FALSE` for part 3.

### No primary key: `sqlserver-keyless-reload`

A table with no key and no change column (`tpch.lineitem`, created as a heap, so it even allows exact duplicate rows) can't be loaded incrementally, so this flow reloads all of it on a cron:

1. `GenerateFlowFile` fires on the schedule and `UpdateAttribute` gives the run a `load.id`.
2. `ExecuteSQLRecord` reads the whole table, adding `ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS src_row_num`.
3. `PublishSnowpipeStreaming` appends every row to `RAW.LINEITEM_LANDING`, tagged with the load ID. On a Standard channel with FlowFile offset tracking, it routes to success only after Snowflake has committed the rows.
4. Only then, `ExecuteSQLStatement` writes `(LOAD_ID, ROW_COUNT)` to `RAW.LINEITEM_LOADS`.
5. Every minute the task calls `CURATED.APPLY_LINEITEM_LOAD()`. It picks the newest load whose distinct `SRC_ROW_NUM` count matches its `ROW_COUNT` and swaps it into `CURATED.LINEITEM` with `INSERT OVERWRITE` in one transaction.

Poll `SELECT COUNT(*) FROM SQLSERVER_FLOWS_DB.CURATED.LINEITEM` while a reload runs. It goes straight from the old count (4,025) to the new one (4,026) and never shows zero or a partial number. After the swap, the deleted line is gone, the update is there and the duplicated line appears twice, as it does in the source. Counting distinct row numbers means a batch Openflow retries can't make a load look complete early, and the swap keeps one copy of each row number.

### Deletes

The two incremental flows never see a delete. A row removed from the source simply stops appearing in query results, so its last version stays in the Dynamic Table. Soft deletes, like `discontinued` in the view, do come through, because they're updates. The keyless reload does pick up deletes, since each swap replaces the whole table. If hard deletes matter for a keyed table, you can reload it periodically as well, or use the SQL Server CDC connector.

### Failures

Every `failure` and `invalid` relationship goes to an `UpdateAttribute` that sets `failure.reason` (for example `SOURCE_READ_FAILED`, `SNOWPIPE2_UPLOAD_FAILED` or `INVALID_ROWS`), then into a funnel where the FlowFile waits for you. Rows Snowflake rejects go to `invalid`, with the count in `channel.status.row.errors.added`. A failed reload never writes its control row, so the target keeps the last good copy. `QueryDatabaseTableRecord` only has a `success` relationship, so a source error in the incremental flows shows up as a bulletin rather than a queued FlowFile.

### How these differ from the SQL Server connector

The connector reads SQL Server change tracking or CDC, merges into the destination and handles deletes and schema changes. It needs a primary key or a configured key on every table, though, and it reads tables rather than views or queries. These flows trade those features for fewer source requirements:

| | SQL Server connector | These flows |
|---|---|---|
| Source objects | Tables with a key | Joins, views, tables with no key |
| Source setup | Change tracking or CDC enabled | `SELECT` only |
| Hard deletes | Replicated | Missed by the incremental flows, picked up by the reload |
| Schema changes | Evolves the destination | Change the landing table yourself |
| Reload | Clones to an archive table, truncates, reloads | Atomic swap, readers never see it half done |
| Current state | Merged in flight | Dynamic Table over an append-only landing table |

The flows also borrow from the connector. They use its parameter context layout, its `PublishSnowpipeStreaming` settings, its `_SNOWFLAKE_INSERTED_AT`, `_SNOWFLAKE_UPDATED_AT` and `_SNOWFLAKE_DELETED` columns, its named failure reasons and its connection pool settings (`SELECT 1` validation, `socketTimeout`, a 10 minute maximum lifetime).

### Adapt to your own database

The processors and controller services never mention TPC-H. Everything that ties a flow to this data is a parameter value or a Snowflake table, so you repoint a flow without opening a processor:

| Flow | Parameters to change | Snowflake objects to match |
|---|---|---|
| All | SQLServer Source Parameters (URL, login, driver, truststore) | Network rule for your host |
| Join | Source Query, Watermark Column, Source Object (any name, it labels the processor state), Destination Table | Landing table with your query's columns, and a Dynamic Table keyed on your key |
| View | Source Object (`schema.view`), Watermark Column, Destination Table | The same, for the view's columns |
| Keyless | Source Object (`schema.table`), Destination Table, Control Table, Reload Schedule | Landing, control and target tables, and the apply procedure's column list |

The landing tables need your source's columns plus the three `_SNOWFLAKE_` columns (and `LOAD_ID` and `SRC_ROW_NUM` for a reload). Name them the same as the source columns: Snowpipe Streaming matches by name.

Before you point an incremental flow at a table, check it has a column that moves on every insert and update, and that every joined table you care about has one too. If a table has neither a key nor such a column, the reload is the only safe option.

### Things to know before you adapt them

- The JSON writer sets `Timestamp Format` and `Date Format`. Left at the defaults, it writes epoch milliseconds, which Snowflake rejects for `DATE` columns.
- A FlowFile that Openflow sends again after a stop or a timeout lands twice. Both current-state Dynamic Tables and the keyless swap remove those duplicates, which is why rows land append-only rather than straight into the target.
- The incremental flows trust the watermark. A transaction that commits after a later watermark has already been read can be skipped. Add a lookback if your source has long-running writers.
- Snowflake matches the lowercase JSON field names to the uppercase landing columns, so you don't need aliases in the query.
- To reload an incremental flow from scratch, stop it and clear the state on Fetch Changed Rows.

## Teardown

In the Openflow canvas, stop and delete the three process groups, then delete the five parameter contexts. Then run `sql/snowflake-teardown.sql`, which ends with `SHOW` commands that should each return no rows. Then remove the AWS resources:

```bash
aws rds delete-db-instance --db-instance-identifier sqlserver-flows-demo \
  --skip-final-snapshot --delete-automated-backups
aws rds wait db-instance-deleted --db-instance-identifier sqlserver-flows-demo
aws rds delete-db-parameter-group --db-parameter-group-name sqlserver-flows-demo
aws ec2 delete-security-group --group-id "$SG"
rm -rf /tmp/rds-ts .env sql/tpch-data.sql
```

## Status

Last verified: 2026-11-30, on an Openflow gen 2 runtime (bundles 2026.11.19.8) against RDS for SQL Server Express 2022.

- I imported each flow file through the NiFi API from a runtime with no process groups or contexts. The canvas upload should behave the same, but I haven't tested it.
- `QueryDatabaseTableRecord` has no failure relationship (see Failures).
- The teardown steps haven't been run yet.
