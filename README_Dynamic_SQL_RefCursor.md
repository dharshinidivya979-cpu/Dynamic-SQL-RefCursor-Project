# Parameterized Dynamic SQL & Ref Cursors (Oracle PL/SQL)

An advanced PL/SQL project that builds flexible reporting queries at run time without SQL injection risk and without hard-parsing a new statement for every value.

| | |
|---|---|
| **SQL file** | `Dynamic_SQL_RefCursor_Project.sql` (single file, re-runnable) |
| **Database** | Oracle 12c or newer (uses `OFFSET ... FETCH`, identity columns, `STANDARD_HASH`) |
| **Tools** | SQL Developer (Run Script, F5), SQLcl or SQL*Plus |
| **Main object** | package `PKG_DYN_REPORT` |

---

## 1. The idea

Reporting screens let users pick the table, columns, filters, sort order and page. The SQL text therefore has to change at run time. Two things go wrong when this is done carelessly:

1. **SQL injection**: user text is glued into the statement.
2. **Hard parsing**: values are glued into the statement, so every value creates a new cursor and floods the shared pool.

This project avoids both with three layers:

| Layer | What it does |
|---|---|
| `DBMS_ASSERT.SIMPLE_SQL_NAME` | Every identifier (object, column, sort column) must be a simple SQL name. Anything else raises ORA-44003, which the package turns into ORA-20010 and logs. |
| Metadata whitelist | `REPORT_OBJECTS` and `REPORT_COLUMNS` list what may be queried. The SQL is built from the stored names, not from the user's text. Sensitive columns (for example `NATIONAL_ID`) are simply not listed. |
| Bind variables with `OPEN ... FOR ... USING` | Values are never part of the SQL text. They travel as binds, so one query shape equals one shared cursor. |

Operators, sort directions, aggregates and date buckets are never copied from user input. Input is only used to pick one of a few fixed words.

## 2. How the result reaches the caller

`get_report`, `get_summary` and `get_report_simple` return a `SYS_REFCURSOR`. Any client can fetch from it. `print_cursor` is a generic printer built with `DBMS_SQL.TO_CURSOR_NUMBER`, so the demos can show any result with `DBMS_OUTPUT`.

`OPEN ... FOR ... USING` needs exactly one USING value per placeholder. Because the number of filters changes, a private procedure `open_dispatch` chooses the right `OPEN` for 0 to 8 filter values. The last two binds are always the page offset and page size.

## 3. Objects created

| Object | Purpose |
|---|---|
| `DEPARTMENTS`, `EMPLOYEES`, `SALES_ORDERS` | Sample data (6 departments, 20 employees, 80 orders) |
| `REPORT_OBJECTS`, `REPORT_COLUMNS` | Whitelist: object, data type, selectable, filterable, sortable, groupable, measure flags |
| `REPORT_RUN_LOG` | Every generated query: SQL text, SHA-256 hash, bind count (autonomous transaction) |
| `REPORT_SECURITY_LOG` | Every rejected identifier, operator or value (autonomous transaction) |
| `PKG_DYN_REPORT` | The package |

### Package interface

| Subprogram | Description |
|---|---|
| `add_column`, `add_filter`, `add_sort` | Helpers that fill the input collections |
| `safe_identifier` | Validates one name with `DBMS_ASSERT.SIMPLE_SQL_NAME` and rejects quoted names |
| `get_report` | Detail report: columns, filters, sorting, paging |
| `get_summary` | Group-by report with `SUM`, `AVG`, `COUNT`, `MIN`, `MAX` and optional `YEAR`, `QUARTER`, `MONTH` bucket on a date column |
| `get_report_simple` | Scalar-only wrapper for SQL*Plus `VARIABLE`, JDBC, Python and similar clients |
| `print_cursor` | Prints any ref cursor |
| `run_security_tests` | Ten injection and abuse tests with PASS or FAIL output |

### Filter operators

`=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE` (text only, case-insensitive), `BETWEEN`, `IS NULL`, `IS NOT NULL`. Names such as `EQ`, `NE`, `GE` are also accepted. Dates are passed as `YYYY-MM-DD` text and numbers with a dot as decimal separator. Both are checked before binding and converted on the bind side, so indexes on the column stay usable.

## 4. How to run

1. Connect to Oracle as a normal schema user (not SYS). The user needs `CREATE SESSION`, `CREATE TABLE`, `CREATE PROCEDURE` and a tablespace quota.
2. SQL Developer: open `Dynamic_SQL_RefCursor_Project.sql` and press **F5** (Run Script). Open the **DBMS Output** panel or use the Script Output tab.
3. SQLcl or SQL*Plus: `@Dynamic_SQL_RefCursor_Project.sql`
4. After the package body, two rows with status **VALID** must appear. If not, `SHOW ERRORS` output is printed just above them.
5. The script drops and recreates its own objects on every run, so it can be run again.

Optional: create a clean user first (commented at the top of the file, run as a DBA).

## 5. What the demos show

| Demo | Shows |
|---|---|
| 0 | What `SIMPLE_SQL_NAME` accepts and rejects |
| 1 | `=` and `>=` filters with descending sort. Expected 4 rows |
| 2 | Case-insensitive `LIKE`. Expected Sharma, Shankar, Sheikh, Smith |
| 3 | `BETWEEN` on a date column. Expected 6 rows |
| 4 | Several filters on orders with paging (page 2, size 5) |
| 5A to 5E | Summary reports: by region, monthly and quarterly buckets, average salary by department, head count by job title |
| 6 | Soft-parse proof: five region values produce one `sql_hash` with 5 executions |
| 7 | Ten injection tests. Expected line: `Security tests passed: 10 of 10`, then the security log |
| Section 6 | Client style: `VARIABLE rc REFCURSOR`, `EXEC :rc := ...`, `PRINT rc` |

Optional query on `V$SQL` (needs privileges) is included as a comment to see the real shared cursor.

## 6. Error codes

| Code | Meaning |
|---|---|
| -20010 | Invalid identifier (failed `SIMPLE_SQL_NAME`, or quoted) |
| -20011 | Identifier is empty |
| -20012 | Object is not in the catalog |
| -20013 | Column not allowed for this action (select, filter, sort, group, measure) |
| -20014 | Unknown operator |
| -20015 | Missing or invalid filter value |
| -20016 | Too many columns or more than 8 filter values |
| -20017 | Invalid sort direction, aggregate or bucket |
| -20018 | Invalid page or page size |
| -20019 | Option does not fit the column type (for example `LIKE` on a number) |

Section 7 of the file contains ten commented tests that trigger these errors one by one.

## 7. Adding your own report object

1. Insert a row into `REPORT_OBJECTS` (name, description, default order column, maximum page size).
2. Insert one row per column into `REPORT_COLUMNS` with its type (`NUMBER`, `DATE`, `VARCHAR2`) and the flags.
3. Grant nothing else. The package builds the query for any object found in the catalog.

## 8. Security notes

- The package runs with definer rights. Give users `EXECUTE` on the package only, not on the tables (example grants are in the file).
- `DBMS_ASSERT.SIMPLE_SQL_NAME` checks the shape of a name, not whether it is allowed. That is why the whitelist exists.
- `DBMS_ASSERT.ENQUOTE_LITERAL` is not needed because values are always bound.
- Limits: 8 filter values, 30 columns, page size capped per object.

## 9. Troubleshooting

| Problem | Fix |
|---|---|
| `ORA-00933` near `OFFSET` | Oracle is older than 12c |
| Package body has errors | Read the `SHOW ERRORS` output above the status query |
| No output from demos | Run `SET SERVEROUTPUT ON SIZE UNLIMITED` and check the DBMS Output panel |
| `PRINT rc` shows nothing in your tool | Use the DBMS_OUTPUT demos, or run section 6 in SQL*Plus or SQLcl |
| `ORA-00955` or similar | Run the whole file again. The cleanup block at the top removes old objects |
