# TigerData platform learnings

Durable, hard-won facts about TimescaleDB, Tiger Cloud, and PostGIS as they actually behave —
kept here so we stop rediscovering them. Read this before writing workshop SQL; see
[GRAFANA_PLATFORM.md](GRAFANA_PLATFORM.md) for anything Grafana-side and
[CLAUDE.md](CLAUDE.md) for repo conventions.

Every entry carries a confidence label:

| Label | Meaning |
|---|---|
| `VERIFIED` | Executed against a live Tiger Cloud service or local instance and observed. Date and version noted. |
| `DOCUMENTED` | Stated by Tiger/PostGIS/PostgreSQL docs or read directly in upstream source. Not executed by us. |
| `ASSUMED` | Inferred or version-dependent. Confirm before relying on it. |

Promote entries as they are proven. If you disprove one, correct it in place and say so — a
wrong entry here is worse than no entry.

**Reference environment** for everything marked `VERIFIED` below, unless stated otherwise: measured
2026-08-03/04 against `timescale/timescaledb-ha:pg17` — **PostgreSQL 17.10, TimescaleDB 2.29.0,
PostGIS 3.6.4**. Confirm against a live Tiger Cloud service before treating cloud behaviour as
identical.

---

## Continuous aggregates

### Row-level security is unusable on a modern hypertable — TWO barriers — `VERIFIED`

Measured 2026-08-03 on `timescale/timescaledb-ha:pg17` — TimescaleDB **2.29.0**, PostgreSQL 17.10,
PostGIS 3.6. Most write-ups mention only the second barrier; the first one is what you actually hit.

**Barrier 1 — RLS is incompatible with the columnstore, which is ON BY DEFAULT.**

```
ALTER TABLE positions ENABLE ROW LEVEL SECURITY;
ERROR:  operation not supported on hypertables that have columnstore enabled
```

A hypertable created with nothing but `WITH (tsdb.hypertable, tsdb.partition_column = 'time')`
already reports `compression_enabled = t`, so this fires on essentially every hypertable. Statement
order does not help: creating the continuous aggregates first and enabling RLS afterwards fails
identically. The only way through is to surrender columnar storage:

```sql
ALTER TABLE t SET (tsdb.enable_columnstore = false);
ALTER TABLE t ENABLE ROW LEVEL SECURITY;   -- now succeeds
```

**Barrier 2 — RLS is incompatible with continuous aggregates.** Having given up the columnstore:

```
CREATE MATERIALIZED VIEW c WITH (timescaledb.continuous) AS SELECT ... FROM t ...;
ERROR:  cannot create continuous aggregate on hypertable with row security
```

This is a catalog check on `pg_class.relrowsecurity || relforcerowsecurity`
(`tsl/src/continuous_aggs/common.c` → `ts_has_row_security()`), so it fires with **zero policies
defined** and **even for superusers**, who would otherwise bypass RLS entirely. A separate guard
rejects RLS on a *joined* plain table: `Row level security is not supported by continuous aggregate
views.`

**Consequence for design:** the real price of native RLS on a hypertable is *no columnar
compression AND no continuous aggregates*. For high-volume per-tenant time series that is not a
trade worth making. Use **`security_barrier` views plus `REVOKE` on the base tables** instead — the
boundary is the revoked privilege, not the view's WHERE clause. Worked example with a five-test
verification block: `SET ROLE` to the tenant role with the GUC set, then unset, then a
cross-tenant role — four assertions that fail loudly if the boundary is not where you think.

Do not try to sequence around barrier 2 either. A real-time aggregate
(`materialized_only = false`) UNIONs materialized rows against live raw rows; the materialized half
is computed by the refresh job and unfiltered, the live half would be RLS-filtered for the caller.
The view returns a blend of all-tenant history and one-tenant recent data.

### The informational views changed — two joins/columns that will bite you — `VERIFIED`

**1. `timescaledb_information.continuous_aggregates` has no `finalized` column.** Selecting it errors
with `column "finalized" does not exist`. Old-format aggregates could no longer be created from 2.14
and were removed in 2.25, so the flag is meaningless — but the docs still reference it, and so does a
lot of copied-around SQL. The current columns are: `hypertable_schema`, `hypertable_name`,
`view_schema`, `view_name`, `view_owner`, `materialized_only`, `compression_enabled`,
`materialization_hypertable_schema`, `materialization_hypertable_name`, `view_definition`.

**2. For a refresh policy, `jobs.hypertable_name` holds the USER-FACING VIEW NAME**, not the internal
materialization hypertable. This one is genuinely dangerous because the wrong version looks *more*
correct and fails silently — it reports every aggregate as unpolicied:

```sql
-- WRONG: always returns every aggregate
... AND j.hypertable_name = ca.materialization_hypertable_name   -- '_materialized_hypertable_13'

-- RIGHT
... AND j.hypertable_schema = ca.view_schema
    AND j.hypertable_name   = ca.view_name                       -- 'cagg_tenant_daily'
```

Verified: `jobs` shows `hypertable_name = 'cagg_device_hourly'` while
`continuous_aggregates` shows `materialization_hypertable_name = '_materialized_hypertable_13'`.

### `hypertable_columnstore_stats()` is the current name, and returns no table name — `VERIFIED`

`hypertable_compression_stats()` still works as an alias. Neither returns the hypertable's name, so
`SELECT hypertable_name, ... FROM hypertable_columnstore_stats('t')` fails with
`column "hypertable_name" does not exist`. Supply the label as a literal. Returned columns:
`total_chunks`, `number_compressed_chunks`, and `before_`/`after_compression_` ×
`table_`/`index_`/`toast_`/`total_bytes`.

### All PostgreSQL aggregates work in caggs since 2.7 — including PostGIS ones — `VERIFIED`

Since 2.7, caggs store the **finalized** value of the whole target expression rather than
aggregate partials. Two useful consequences:

1. **Non-parallelizable aggregates are legal.** This is why `ST_Collect` works despite having
   *no* `combinefunc` (it is declared `parallel = safe`, which only means safe to *run* inside a
   worker — not partial-aggregatable). Pre-2.7 it would have been rejected.
2. **You can wrap an aggregate in a non-aggregate function.** The materialization column takes the
   type of the outermost expression, so this is a single `geometry` column:

```sql
ST_Centroid(ST_Collect(location::geometry))   AS activity_centroid,
ST_ConvexHull(ST_Collect(location::geometry)) AS activity_footprint
```

`ST_Centroid`, `ST_ConvexHull`, and the `geography → geometry` cast are all
`IMMUTABLE STRICT PARALLEL SAFE`, satisfying the cagg immutability rule. Store the *hull*, not the
raw collection — a day of 10-second pings collects into a very large geometry.

Caveat: a hierarchical cagg stacked on top aggregates the **final** geometries, not the original
points, which is not the same thing semantically.

`ST_Union` and `ST_Extent` do have combine functions and are parallelizable; `ST_Union` gained its
parallel machinery in PostGIS 3.3.

### Aggregate a bearing by storing unit-vector component SUMS, never the angle — `VERIFIED`

A compass bearing is circular, so `AVG(wind_direction_deg)` is not merely imprecise — it is wrong
in a way that looks fine. Average 350° and 10° and you get 180°: due south, when the answer is due
north. Nothing errors, and the value is in range.

The fix is to leave angle space. Store the two component **sums**, which are ordinary additive
aggregates and therefore compose up a cagg hierarchy:

```sql
-- hourly, over the raw hypertable
SUM(SIN(RADIANS(wind_direction_deg))) AS dir_sin_sum,
SUM(COS(RADIANS(wind_direction_deg))) AS dir_cos_sum,
COUNT(*)                             AS readings

-- daily, over the hourly cagg: plain SUMs, because sums of sums are sums
SUM(dir_sin_sum) AS dir_sin_sum,
SUM(dir_cos_sum) AS dir_cos_sum,
SUM(readings)    AS readings
```

Recover the bearing at read time, in a view over the cagg rather than in the cagg itself:

```sql
CASE WHEN SQRT(dir_sin_sum^2 + dir_cos_sum^2) < 0.01 * readings THEN NULL
     ELSE MOD((DEGREES(ATAN2(dir_sin_sum, dir_cos_sum)) + 360.0)::numeric, 360.0)::DOUBLE PRECISION
END AS wind_direction_deg,
SQRT(dir_sin_sum^2 + dir_cos_sum^2) / NULLIF(readings, 0) AS dir_consistency
```

Four things this buys, and one it demands:

- **`ATAN2(sin, cos)`, in that argument order.** A bearing is `(east, north) = (sin θ, cos θ)`, the
  transpose of the mathematical convention — see the bearing-convention note under PostGIS below.
  Swap the arguments and every bearing reflects about 45°.
- **`+ 360` before `MOD`**, because `ATAN2` returns −π…π and PostgreSQL's `MOD` keeps the sign of
  the dividend, so a bare `MOD` leaves negative bearings.
- **The mean resultant length comes free.** `SQRT(sin²+cos²)/readings` is 0–1: near 1 the readings
  agreed on a direction, near 0 they boxed the compass. That is a genuinely useful metric
  (steadiness) that an angle column cannot express.
- **Guard the degenerate case.** When the resultant collapses, `ATAN2(0, 0)` returns 0 — a
  confident-looking due north. Return NULL instead; the threshold above is 1% of the reading count.
- **It demands the raw angle at the bottom.** You cannot retrofit this over a cagg that already
  stored an averaged bearing; the information is gone.

Verified: over an identical row set the raw hypertable, the hourly cagg and the daily cagg stacked
on it all return `245.9176853179` — agreeing to **1e-12**, i.e. exact to float rounding, two tiers
of `SUM`-of-`SUM` deep. And the wrap case executed: `AVG` of 350° and 10° returns **180.0** (due
south) where the circular mean returns **0.0** (due north).

**When you check this yourself, align the window first, or the arithmetic will look broken.**
Comparing `MAX()`-to-`MAX()` across tiers gave a 0.4956° discrepancy that had nothing to do with
the math — the trailing partial buckets are not materialized, so the tiers covered *different rows*
(25972 raw / 25932 hourly / 25856 daily). Constrain every tier to a bucket-aligned, fully
materialized interior window and assert the reading counts match **before** comparing the values:

```sql
WITH w AS (SELECT MIN(day) + INTERVAL '1 day' AS lo,
                  MAX(day) - INTERVAL '1 day' AS hi FROM cagg_readings_daily)
-- then filter raw on time, hourly on bucket, daily on day, all against w
-- and confirm COUNT(*) = SUM(readings) = SUM(readings) = 23664 first
```

This applies to validating *any* cagg against its source, not just circular quantities.

### Real-time aggregation is OFF by default since 2.13 — `DOCUMENTED`

Always state it explicitly rather than inheriting a default that changed:

```sql
WITH (timescaledb.continuous, timescaledb.materialized_only = false)
```

Omit it on 2.13+ and queries return only materialized data, so "now" panels sit stale until the
next refresh. The tradeoff is real: real-time aggregation unions against the raw hypertable on
**every** query.

### `timescaledb.finalized` and `timescaledb.invalidate_using` no longer exist — `DOCUMENTED`

The docs still mention them. The option list in
`src/with_clause/create_materialized_view_with_clause.c` is now exactly: `continuous`,
`materialized_only`, `create_group_indexes`, `columnstore`, `chunk_interval`, `segmentby`,
`orderby`, `compress_chunk_interval`, `enable_granular_refresh`. Old-format caggs could not be
*created* from 2.14 and were removed entirely in 2.25. Don't design around `finalized => false`.

### cagg JOINs never invalidate on dimension-table edits — `DOCUMENTED`

JOINs in caggs are supported since **2.10** (INNER, one hypertable + one plain table, single
equality condition), broadened in **2.16** (LEFT, LATERAL, multiple plain tables, arbitrary
conditions). Permanent limits: only INNER/LEFT/LATERAL, exactly one hypertable, no `FROM ONLY`,
no joining another cagg's materialization.

**The footgun:** only changes to the *hypertable* are tracked. Update the joined dimension table
and the cagg keeps serving stale joined values until a full manual re-refresh.

**Therefore:** for a dimension that a cagg groups by, **denormalize the column into the
hypertable at insert time** instead of joining. It removes the join, removes the staleness trap,
and is faster. Denormalise the dimension column onto the fact rows at insert time.

### Other cagg restrictions worth remembering — `DOCUMENTED`

No `DISTINCT`/`DISTINCT ON` in the query body (fine *inside* an aggregate), no CTEs, no sublinks
(subqueries only via `LATERAL`), no `UNION`/`EXCEPT`/`INTERSECT`, no `GROUPING SETS`/`ROLLUP`/`CUBE`,
no `LIMIT`/`OFFSET`, and `GROUP BY` must include `time_bucket` on the hypertable's time dimension.
Window functions are behind an experimental GUC (off by default). Non-immutable functions became a
WARNING rather than an ERROR in 2.22.

Hierarchical caggs: the parent bucket must be an integer multiple of the child's, and you cannot
put a fixed-width bucket (seconds…days) on top of a variable-width one (months, years) — nor
months/years on top of weeks.

---

## Hypercore, compression, and late-arriving data

### Columnstore chunks accept INSERT, UPDATE, DELETE and upserts — `VERIFIED`

This corrects widely-repeated folklore. Tiger's docs are explicit: *"Once a chunk is in the
columnstore, it still supports inserts, updates, deletes, and upserts. Hypercore, the underlying
storage engine, handles this transparently."*

Tested directly: an `INSERT` into a chunk confirmed compressed
(`timescaledb_information.chunks.is_compressed = true`) succeeded with no error and no manual
decompression step, and a `DELETE` against the same chunk also succeeded.

So a late-arriving write into an already-compressed chunk is **not** rejected and **not**
corrupting. If you are writing workshop prose, do not claim otherwise.

The real reasons to keep `compress_after` beyond your late-arrival horizon are:

1. **Lock contention.** Conversion contends with concurrent writes to the same chunk; a backfill
   racing a columnstore policy can stall or fail. Documented remedy — pause, backfill, convert,
   resume:
   ```sql
   SELECT job_id FROM timescaledb_information.jobs
    WHERE proc_name = 'policy_compression' AND hypertable_name = 'my_table';
   SELECT alter_job(<JOB_ID>, scheduled => false);
   -- backfill here
   SELECT alter_job(<JOB_ID>, scheduled => true);
   ```
2. **Write cost.** Columnstore writes are more expensive than rowstore writes.
3. **Keep the hot window in the rowstore**, where high-frequency inserts land cheapest.

### A chunk must be ENTIRELY older than `compress_after` to be eligible — `VERIFIED`

Non-obvious, and it silently produces a 0% compression ratio. A columnstore policy converts a chunk
only when the chunk's whole range clears the threshold — effectively when `range_end` is older than
`now() - compress_after`, not `range_start`.

Consequence: with the **default 7-day chunk interval** and an 8-day compression window, a chunk is not
eligible until its newest possible row is 8 days old — so roughly 15 days of history are needed before
anything compresses at all. On a 12-day dataset, `number_compressed_chunks` was **0** and the
compression demo showed nothing.

Setting `tsdb.chunk_interval = '1 day'` on the high-rate table fixed it: 4 of 13 chunks compressed,
**88.1% saved** (20 MB → 2440 kB) on the same data. Sizing chunks so several fit inside the
compression window is worth doing deliberately, not just for the ratio but because it is the
recommended sizing anyway (recent chunks plus indexes should fit in memory).

### `add_columnstore_policy` can race your own manual conversion — `VERIFIED`

Adding a columnstore policy registers a background job, and TimescaleDB's scheduler may start it
within seconds. If the same script then converts chunks by hand — a normal thing to do in a demo, so
the compression numbers are visible immediately — the two race:

```
ERROR:  chunk "_hyper_2_3_chunk" is already compressed
```

`if_not_columnstore` already **defaults to true and does not save you**, because the flag is
evaluated when the call begins; a chunk the policy compresses microseconds later still raises. Handle
it per chunk:

```sql
DO $$
DECLARE v_chunk REGCLASS;
BEGIN
  FOR v_chunk IN SELECT show_chunks('my_table', older_than => INTERVAL '7 days') LOOP
    BEGIN
      PERFORM convert_to_columnstore(v_chunk, if_not_columnstore => true);
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE '% already handled (%)', v_chunk, SQLERRM;
    END;
  END LOOP;
END $$;
```

`convert_to_columnstore(chunk, if_not_columnstore, recompress)` is the current name;
`compress_chunk(uncompressed_chunk, if_not_compressed, recompress)` remains as an alias. This is the
same conversion-versus-concurrent-work contention that justifies keeping `compress_after` beyond any
window in which writes are still expected.

### `enable_columnstore = true` without a policy is silent and permanent — `VERIFIED`

Enabling the columnstore on a continuous aggregate and adding a policy that acts on it are
two separate steps, and skipping the second fails invisibly:

```sql
ALTER MATERIALIZED VIEW cagg_site_daily
  SET (timescaledb.enable_columnstore = true,
       timescaledb.segmentby = 'site_id', timescaledb.orderby = 'day');
-- looks configured. Nothing will ever convert it.
```

`timescaledb_information.continuous_aggregates.compression_enabled` reports `t`, and
`compression_settings` shows the segmentby and orderby you asked for — so every catalog
view you would naturally check says "configured". But with no `policy_compression` job the
aggregate simply grows uncompressed forever. Found exactly this on two of eight aggregates
here: the enable-block had been updated when they were added, a hand-written policy array
had not.

Two things follow:

- **Enumerate the catalog, never a literal list.** Any hand-maintained array of aggregate
  names will drift the moment someone adds one:
  ```sql
  FOR v_cagg IN SELECT view_name FROM timescaledb_information.continuous_aggregates
                 WHERE view_schema = 'public' AND compression_enabled ORDER BY view_name
  ```
- **Assert the pairing.** The check is cheap and catches the drift at build time. Note that
  for these policies `jobs.hypertable_name` holds the **user-facing view name**, not the
  materialization hypertable — getting that wrong reports every aggregate as unpolicied
  (see the informational-views entry above):
  ```sql
  SELECT ca.view_name FROM timescaledb_information.continuous_aggregates ca
   WHERE ca.compression_enabled
     AND NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs j
                      WHERE j.proc_name = 'policy_compression'
                        AND j.hypertable_name = ca.view_name);   -- must be empty
  ```

The same split exists on plain hypertables, but there it is harder to miss because
declaring `segmentby`/`orderby` at `CREATE TABLE` time auto-creates a default policy (next
entry). Aggregates get no such default.

### Declaring `segmentby`/`orderby` auto-creates a columnstore policy — `DOCUMENTED`

*"When you create a hypertable with `segmentby` and `orderby` options, TimescaleDB automatically
creates a columnstore policy."* A later `add_columnstore_policy` therefore raises
`ERROR 42710: policy already exists`. Always remove first:

```sql
CALL remove_columnstore_policy('my_table', if_exists => true);
CALL add_columnstore_policy('my_table', after => INTERVAL '7 days');
```

### Segment by tenant; do not add a space dimension for it — `DOCUMENTED`

For per-tenant time-series (every tenant, every few seconds), partition on **time only** and get
tenant locality from:

- `btree (tenant_id, time DESC)` for the uncompressed hot window, and
- `tsdb.segmentby = 'tenant_id'` + `tsdb.orderby = 'time DESC'` for compressed chunks.

A `tenant_id` space dimension multiplies chunk count — and therefore planning cost and per-chunk
overhead — without improving per-tenant scans.

### `add_tiering_policy` requires tiered storage on the service — `DOCUMENTED`

Several workshops here call it. It is a Tiger Cloud feature that needs object-storage
tiering enabled, so it **fails on a free/dev service**. Don't put it on the critical path of a
workshop; comment it out with a note, or gate it behind an explicit "if your service has tiering
enabled" instruction.

### Direct compress is a tech preview — `DOCUMENTED`

`timescaledb.enable_direct_compress_insert` / `_copy`, and the per-table
`timescaledb.direct_compress` option (2.29+), compress during ingestion. Explicitly labelled
**not production-ready**, and it can regress query performance or compression ratio when rows
arrive unsorted relative to `orderby` or the data is very high cardinality. Don't teach it as a
default.

---

## Tiger Cloud: what is actually available

### Extension inventory — `DOCUMENTED`

From the Tiger Cloud extensions page (AWS and Azure lists match):

- **Tiger Data:** `timescaledb`, `timescaledb_toolkit`, `pgvector`, `pgvectorscale`,
  `pg_textsearch`, `pgai`.
- **Third-party:** `postgis`, `postgis_raster`, `postgis_sfcgal`, `postgis_topology`,
  `postgis_tiger_geocoder`, `h3`, `pgrouting`, `pgaudit`, `pgpcre`, `pg_repack`, `pg_cron`, `unit`.
- **Contrib:** the usual set — `postgres_fdw`, `pg_stat_statements`, `pg_trgm`, `hstore`, `ltree`,
  `pgcrypto`, `tablefunc`, `earthdistance`, `cube`, `uuid-ossp`, `plperl`, and others.

**Not available:** `http` (pgsql-http), `pg_net`, `plpython3u`.

### There is no way to make an HTTP request from SQL on Tiger Cloud — `DOCUMENTED`

`http` and `pg_net` are both absent, and `plpython3u` is not offered. If a workshop idea depends
on calling an external API from inside the database, either generate the data natively in
PL/pgSQL or move the fetch outside the database. A deterministic in-database model
took the first route, and documents Open-Meteo as an optional swap for self-hosted setups.

For self-hosted Docker (`timescale/timescaledb-ha`), `pgsql-http` is also **not** bundled, but the
image is Ubuntu 22.04 with the PGDG repo already configured, so
`apt-get install postgresql-16-http` in a derived image works. `pg_net` is not in PGDG apt at all.

**And do not route around it by self-hosting `pgsql-http`.** The availability gap is the smaller
reason; the larger one is that giving the database engine outbound network access is a security
posture worth refusing on purpose:

- any SQL injection becomes **server-side request forgery**, issued from inside the database
- the engine gains reach into internal endpoints and cloud instance-metadata services
- API credentials end up stored in the database, and are therefore carried by every dump
- an unbounded, blocking network call runs inside a transaction, holding its locks and snapshot
  for as long as the remote host takes to answer

Fetch from outside the database instead — a small script, scheduled or run by hand — and let SQL
do only the derivation. That keeps the ingest boundary where it can be reviewed and the
credentials where they belong.

### `pg_cron` is listed but support-gated — `DOCUMENTED`

The extensions page annotates it: *"(contact support@tigerdata.com to enable)"*. Treat it as
unavailable for any workshop an attendee self-provisions. Use **`add_job()`** instead — see below.

On self-hosted `timescaledb-ha`, `pg_cron` is installed but **not preloaded**, so
`CREATE EXTENSION pg_cron` fails until you start Postgres with
`-c shared_preload_libraries=timescaledb,pg_cron`. `cron.database_name` is `PGC_POSTMASTER` and
cannot be `SET` at runtime; pg_cron may only be installed in one database per cluster, and jobs
registered elsewhere are recorded but silently never run — use `cron.schedule_in_database()` to
target another database. Sub-minute (`'30 seconds'`, N in 1–59) schedules need pg_cron ≥ 1.5.
A job never overlaps itself, but queued runs accumulate.

### In-database scheduling: use `add_job()` — `DOCUMENTED`

Available everywhere, no preload, no ticket, and what most workshops here already rely on
via policies. The procedure must take `(job_id INT, config JSONB)`:

```sql
CREATE PROCEDURE job_do_the_thing(job_id INT, config JSONB) LANGUAGE plpgsql AS $$
BEGIN
  PERFORM do_the_thing();
END $$;

SELECT add_job('job_do_the_thing', '15 minutes');
```

Observe with `timescaledb_information.jobs` (registered jobs and `next_start`),
`timescaledb_information.job_history` (per-run success and error, since 2.12), and
`timescaledb_information.job_stats` (aggregate stats). Manually trigger with `run_job(job_id)`;
pause with `alter_job(job_id, scheduled => false)`.

On Tiger Cloud, jobs are owned by `tsdbadmin`, and a trigger on
`_timescaledb_config.bgw_job` prevents any user creating or modifying jobs owned by another user.

### Load a published file with client-side `\copy ... FROM PROGRAM`, and check the row count — `VERIFIED` (self-hosted)

Server-side `COPY ... FROM '<file>'` and `COPY ... FROM PROGRAM` are not available on Tiger Cloud:
the database user can't read server files or run server programs (`DOCUMENTED`, Tiger docs,
*Insert data*, "Bulk insert with COPY"). psql's `\copy ... FROM PROGRAM` runs the command on the
**client**, where psql runs, and streams its output through `COPY FROM STDIN`. So a file on a
public URL loads in one statement with no download step, on Tiger Cloud and self-hosted alike, and
the fetch stays outside the database (see the HTTP entry above):

```sql
\copy readings FROM PROGRAM 'curl -sfL https://example-bucket.s3.amazonaws.com/readings.csv.gz | gzip -dc' WITH (FORMAT csv, HEADER)
```

Use `curl -f`, so an HTTP error is a non-zero exit instead of an error page fed to `COPY`.

**The failure mode: a program that fails between two rows leaves those rows loaded.** psql
finishes the `COPY` with the rows it received, prints `COPY n`, and only then reports that the
child process failed. Measured with psql 18 against PostgreSQL 18.6
(`timescale/timescaledb-ha:pg18.6-ts2.31.0`), with a command that emitted 3 complete CSV rows and
then ran `exit 1`: `COPY 3`, then `child process exited with exit code 1`, and the table kept all 3
rows. A stream cut in the middle of a row fails on the server instead (`unterminated CSV quoted
field`) and keeps nothing, and a 404 under `curl -f` keeps nothing. With `ON_ERROR_STOP` the
script stops, but the partial rows stay. So follow every such load with a row-count check
against a known value. Wrapping the `\copy` in `BEGIN`/`COMMIT` doesn't help: the failure
happens in the client, the server transaction isn't aborted, and in the same test `COMMIT`
succeeded and kept the 3 rows.

### `tsdbadmin` is not a superuser — `DOCUMENTED`

It has `CREATEROLE` (so multi-tenant role demos work) but cannot disable triggers in internal
schemas, and cannot set `PGC_POSTMASTER` GUCs. Design workshops so nothing needs superuser.

### Prefer non-`-oss` images when self-hosting — `DOCUMENTED`

Continuous aggregates are TSL-licensed and live in `tsl/`. A `timescaledb-ha:*-oss` image cannot
create them. Also note `-all` tags mean *additional PostgreSQL major versions* for `pg_upgrade`,
not additional extensions.

---

## Idempotent data generation

### Parallel backfill works — but only if the chunks already exist — `VERIFIED`

A chunk-aligned parallel backfill looks obviously correct: split the range into disjoint
windows, give each worker whole chunks, no two workers touch the same chunk. Run it and you get
**1.09x on four workers**. The reason is a lock, and it is not the one you would guess from the
symptom.

**Creating a chunk takes `ShareUpdateExclusiveLock` on the PARENT hypertable, and PostgreSQL
holds locks until the transaction commits.** SUE self-conflicts, so the first worker to create a
chunk holds the parent for its *entire* transaction and every other worker queues behind it.
Sampled mid-run with 4 workers: 3 of 4 backends on `Lock / relation`, every ungranted lock
`ShareUpdateExclusiveLock on derived_metrics`, `pg_blocking_pids()` showing a clean chain
`{482} <- {482,483} <- {482,483,484}`, and container CPU pinned at **100% of a 400% ceiling**.

**Pre-create the chunks in one cheap serial pass and the same fan-out scales.** Use
[`create_chunk()`](https://www.tigerdata.com/docs/reference/timescaledb/hypertables/create_chunk),
which takes the range explicitly and creates the chunk with zero rows:

```sql
SELECT (_timescaledb_functions.create_chunk(
          'readings'::regclass,
          jsonb_build_object('time', jsonb_build_array(
            (EXTRACT(EPOCH FROM lo) * 1000000)::BIGINT,     -- epoch MICROSECONDS
            (EXTRACT(EPOCH FROM hi) * 1000000)::BIGINT)))).created;
```

Verified on 2.29.0: it is **idempotent** — an existing chunk returns `created => false` rather
than raising, so no exception handler is needed — the chunk is created with zero rows and **zero
dead tuples**, and subsequent inserts route into it without creating another. Pass the bounds as
epoch microseconds rather than ISO strings to sidestep any question of timezone interpretation,
and round the window start down to a multiple of the interval **since the epoch**, because that is
where TimescaleDB places boundaries — a range that is not on a real boundary creates a chunk the
inserts then do not use.

Measured, 20 devices x 730 days (1.4M rows/hypertable), 4 CPU / 8 GiB:

| | 1 worker | 4 workers | speed-up |
|---|---|---|---|
| workers create their own chunks | 34.3 s | 31.2 s | **1.09x** |
| chunks pre-created | 34.3 s | **9.3 s** | **3.67x** |

With pre-creation, all four backends sample as `RUNNING` with **zero** wait events and CPU sits at
**384% of 400%**. Pre-creation costs one single-row insert per chunk (105 for a two-year history),
then `DELETE` them — **not** `TRUNCATE`, which drops the chunks again and undoes the point.

**This is not in the documentation.** The published backfill guidance says to use parallel
workers but "ensure time ranges across workers do not overlap, to prevent contention" — which is
exactly the 1.09x row above. Non-overlapping ranges are necessary but not sufficient; each worker
still creates its own chunks, and that is the serialisation. This entry rests on our own
measurements alone, so re-check it against a live service before quoting it externally.

Things that are NOT the cause, each ruled out by measurement rather than reasoning:

- **Not the read side.** The generator reads five dimension tables on every row
  (`devices`, `sites`, `regions`, `device_neighbors`, `device_faults`). All take
  `AccessShareLock`, which is shared and conflicts only with `AccessExclusiveLock`; all four
  workers held all five simultaneously, all granted. Replacing the two read-heavy functions with
  constants moved 1.07x to only 1.22x, while pre-creating chunks moved it to 3.67x.
- **Not direct compress.** `enable_direct_compress_insert = on` scaled 2.2x on its own.
- **Not writing two hypertables from one CTE.** That shape scaled 2.55x.
- **Not transaction scope.** One transaction per chunk instead of per window bought 14%.

### Since 2.28 `refresh_continuous_aggregate()` batches by itself — sequentially, in BUCKETS — `VERIFIED`

One call is no longer one giant operation, which retires the most common reason people hand-roll a
windowed fill. Three defaults describe it, and two are easy to misread:

| option | default | what it means |
|---|---|---|
| `buckets_per_batch` | `10` | Batch size in **buckets** — not chunks, not rows. Batch range = bucket width x this, so 10 hours for an hourly aggregate, 10 days for a daily one. |
| `refresh_newest_first` | `true` | Newest slice first, so recent data appears while the backlog is still filling. |
| `max_batches_per_execution` | `0` | No cap. |

**The batches are SEQUENTIAL, not parallel.** One call is one backend doing one thing at a time.
What each batch gets is its **own transaction** — locks released, memory reclaimed and rows visible
per batch. That is what bounds peak memory; it is not concurrency, and reading it as "N in
parallel" leads to sizing compute that nothing will use.

Confirm the batching rather than trusting it, by counting commits across one call:

```sql
SELECT xact_commit FROM pg_stat_database WHERE datname = current_database();
CALL refresh_continuous_aggregate('cagg_readings_hourly', NULL, NULL);
SELECT xact_commit FROM pg_stat_database WHERE datname = current_database();
```

Measured on 2.29.0, 115k source rows, 2880 hourly buckets: **1202 commits** by default versus
**6** with `options => '{"buckets_per_batch": 0}'`. `NULL, NULL` batches like any other range —
whole-range does not mean single-transaction. `buckets_per_batch: 0` is how you deliberately
reproduce the pre-2.28 single-transaction memory profile.

Consequence for a build script: **reach for hand-rolled windowing to bound MEMORY only if you have
measured that you need it.** Measured over eight aggregates of a four-deep hierarchy, 6.73M source
rows per hypertable, 8 GiB / 4 CPU — the volume that used to be OOM-killed:

| strategy | time | peak RSS |
|---|---|---|
| monthly windows + reconnect per aggregate | 37 s | 2.25 GiB |
| **one call per aggregate, fresh connection** | **30 s** | **2.24 GiB** |
| one call per aggregate, one session | 33 s | 2.27 GiB |

Same memory to within noise, and the simple version is the fastest.

### The initial fill still parallelises by WINDOW — but price it before building it — `VERIFIED`

`refresh_continuous_aggregate()` can run **concurrently on the same aggregate over disjoint
windows**. Measured on `cagg_readings_hourly`, 12 windows of 70 days: 3105 ms serial, **1258 ms on 4
workers (2.47x)**, no errors. The error people remember —
`could not refresh continuous aggregate due to a concurrent refresh` — comes from a manual
refresh overlapping a refresh **policy's** window, not from disjoint manual windows. Register the
policies after the initial fill and leave them paused, and the conflict cannot arise.

Two axes are available, and they are not equally good. Measured over all eight aggregates of a
four-deep hierarchy, 20 devices x 730 days, 4 CPU:

| strategy | time | speed-up |
|---|---|---|
| fully serial | 13590 ms | — |
| **4 window workers per aggregate, aggregates in dependency order** | **4805 ms** | **2.83x** |
| aggregates within a dependency level run concurrently | 9119 ms | 1.49x |
| both combined | 5664 ms | 2.40x |

**Parallelise the windows, not the aggregates.** Window-parallelism is both faster and simpler —
it needs no dependency-level bookkeeping beyond the ordering correctness already demands.
Combining the two oversubscribes the CPUs and loses ground.

**But weigh it against the whole build before you ship it.** 2.83x on the fill is a real number
attached to a small slice: on a build where the fill is ~16 s of ~100 s, it saves ~10 s for a window
planner, a config flag, a conditional in the SQL, and the shell to drive it. Since 2.28 removed the
memory argument, window-parallelism is a **pure speed optimisation** — justify it by its share of
total wall-clock, not by the speed-up factor. A teaching artifact in particular pays twice, because
the planner is dead code on the path every reader takes.

Two things to get right if you do build it:

- **Order is a correctness constraint, not a performance one.** In a hierarchy, refreshing a
  child before its parent is materialised yields an **empty child, silently**. Derive the order in
  SQL from the actual chain rather than trusting a hand-kept list, and never sort the aggregate
  names alphabetically — `cagg_site_daily` sorts before `cagg_site_hourly`, which is
  exactly backwards.
- **Align windows to the MATERIALIZATION hypertable's `chunk_interval`, not the bucket width.**
  TimescaleDB defaults it to 10x the bucket, so an hourly aggregate over 7-day source chunks gets
  **70-day** materialization chunks:
  ```sql
  SELECT d.time_interval FROM timescaledb_information.continuous_aggregates ca
    JOIN timescaledb_information.dimensions d
      ON d.hypertable_name = ca.materialization_hypertable_name
   WHERE ca.view_name = 'cagg_readings_hourly';     -- 70 days
  ```
  Same reason as the raw backfill: workers that straddle a materialization chunk boundary contend
  to create it, and chunk creation holds `ShareUpdateExclusiveLock` on the parent until commit.

Verified lossless: after a parallel fill, the hourly aggregate's `SUM(readings)` equalled the raw
row count exactly (1,120,992 = 1,120,992) with a **0.00000000%** difference in summed power.

### A refresh ending inside an OPEN bucket creates a permanent hole in it — `VERIFIED`

The most expensive aggregate bug to find, because every individual piece of it behaves as
documented and the result is missing rows with no error anywhere.

Three facts compose badly:

1. **A refresh range snaps to bucket boundaries, and the upper end snaps DOWN.** Ask for
   `refresh_continuous_aggregate(ca, lo, now())` at 14:24 on an hourly aggregate and it refreshes up
   to 14:00. The 14:00–15:00 bucket is *not* refreshed.
2. **But a refresh whose range ends inside an open bucket materialises that whole bucket and moves
   the watermark to the bucket's END.** A `NULL, NULL` refresh at 14:24 leaves the watermark at
   **15:00 — ahead of the wall clock.** Verified directly:
   ```sql
   SELECT _timescaledb_functions.to_timestamp(_timescaledb_functions.cagg_watermark(
            (SELECT mat_hypertable_id FROM _timescaledb_catalog.continuous_agg
              WHERE user_view_name = 'cagg_readings_hourly')));   -- 15:00, while now() = 14:24
   ```
3. **Real-time aggregation only unions raw rows ABOVE the watermark.** With the watermark at 15:00,
   a row written at 14:30 is below it, so `materialized_only = false` does not rescue it. The bucket
   is served entirely from a materialisation taken before that row existed.

So any row written into the current bucket **after** something refreshed past it is invisible, and
`force => true` does **not** fix it — the forced refresh's upper bound snaps down the same way, so
it never touches the offending bucket. Measured: a job that appended rows and then refreshed with an
upper bound of `now()` left **exactly one row per device** out of the hourly aggregate (721 raw
rows against 720 aggregated). Refreshing with an upper bound of
`date_trunc('hour', now()) + INTERVAL '1 hour'` brought the difference to 0.

- **Bound a post-write refresh at the END of the current bucket, not at `now()`.** Refreshing past
  `now()` is legal and materialises only buckets that actually have data. Match the bucket width:
  `date_trunc('hour', now()) + INTERVAL '1 hour'` for hourly, `date_trunc('day', now()) +
  INTERVAL '1 day'` for daily.
- **Conversely, when you do NOT want the open bucket materialised, bound at
  `date_trunc(<bucket>, now())`** and let real-time aggregation serve the incomplete one. That is
  the right default for an initial fill: it keeps the watermark behind the wall clock, so every
  later arrival is unioned live. Materialising an open bucket is what forfeits that.
- **Assert the invariant in any build script**, because nothing else surfaces it:
  ```sql
  SELECT (SELECT COALESCE(SUM(readings), 0) FROM cagg_readings_hourly)
       - (SELECT COUNT(*) FROM readings);        -- must be 0
  ```
  This requires a `COUNT(*) AS readings` column in the aggregate — worth adding for exactly this
  reason. Verified sensitive: injecting one row into an already-materialised bucket moves it to −1.

### `enable_merge_on_cagg_refresh` is silently ignored on any columnstore aggregate — `VERIFIED`

`timescaledb.enable_merge_on_cagg_refresh` (2.17+, PG15+, **off** by default) makes a refresh
`MERGE` into the materialization instead of deleting the old rows and re-inserting them, cutting
written data and WAL. It is a genuine I/O win in a narrow band, and outside that band it does
**nothing at all** — no warning, no error, no hint that it was ignored. Measured on 2.29.0, 115k
source rows:

| aggregate | GUC | time | WAL |
|---|---|---|---|
| no columnstore, **re-refresh** of a materialised range | off | 244 ms | 8462 kB |
| no columnstore, **re-refresh** of a materialised range | **on** | 342 ms | **454 kB** — 18x less |
| **columnstore enabled**, re-refresh | off | 277 ms | 8447 kB |
| **columnstore enabled**, re-refresh | **on** | 259 ms | 8511 kB — **no effect** |
| no columnstore, **cold** fill of an empty aggregate | off | 257 ms | 7225 kB |
| no columnstore, **cold** fill of an empty aggregate | **on** | 236 ms | 7227 kB — **no effect** |

Two conditions, and most real aggregates fail at least one:

- **The aggregate must not have columnstore enabled.** The gate is `compression_enabled` on the
  **aggregate** (`timescaledb_information.continuous_aggregates`), *not* whether the chunk being
  written is compressed yet — verified by testing an aggregate with
  `timescaledb.enable_columnstore = true` but no policy and no converted chunks: still ignored.
  Any aggregate with a columnstore policy is therefore permanently outside the band.
- **There must be existing materialized data to replace.** A cold fill has nothing to
  delete-and-reinsert, so `MERGE` has nothing to improve on.

Where it pays: a repeatedly-refreshed **rowstore-only** aggregate whose refresh policy has a wide
`start_offset`, so each run rewrites buckets it has already written. Check
`compression_enabled = false` before crediting the setting with anything, and A/B it on
`pg_current_wal_lsn()` deltas rather than on wall-clock — the WAL reduction is the effect, and it
cost ~40% more time at this volume.

### A single load session cannot use more than one core — `VERIFIED`

Do not size compute expecting a serial load to use it. PostgreSQL's rule:
*"If a query contains a data-modifying operation either at the top level or within a CTE, no
parallel plans for that query will be generated"* — the only exceptions being `CREATE TABLE AS`,
`SELECT INTO`, `CREATE MATERIALIZED VIEW` and `REFRESH MATERIALIZED VIEW`. So `INSERT .. SELECT`
runs in one backend on one core no matter how many CPUs the service has, and marking the
generator functions `PARALLEL SAFE` changes nothing.

Measured single-session throughput, both hypertables, on cgroup-limited containers:

| resources | total rows/s |
|---|---|
| 0.5 CPU / 2 GiB | 21,400 |
| 1 CPU / 4 GiB | 40,300 |
| 2 CPU / 8 GiB | 54,600 |
| 4 CPU / 16 GiB | 57,700 |

Flat past ~2 CPU. **Buy CPU for a load only if the loader is parallel; otherwise buy memory**,
which is what the continuous-aggregate fill actually needs.

The corollary matters just as much, and it points the opposite way to intuition: **because the work
is CPU-bound in one backend, connection-level parallelism needs spare CORES to pay, and below 2 CPU
it is a straight LOSS.** Measured, identical 563,588 rows per hypertable, whole-build wall clock,
chunks pre-created in every case:

| resources | 1 worker | 2 workers | 4 workers |
|---|---|---|---|
| 0.5 CPU / 2 GiB | 50 s | 68 s (**+36%**) | — |
| 1 CPU / 4 GiB | 21 s | 24 s (**+14%**) | 30 s (**+43%**) |
| 4 CPU / 8 GiB | 20 s | 15 s (−25%) | 13 s (−35%) |

So **derive the worker count from the detected core count and let it fall to 1** — do not default a
generated backfill to "a few" workers. On the smallest plans, which is what a service provisioned
minutes ago will be, one worker is not a missing optimisation but the fastest setting available. The
lever on a small service is a core (0.5 → 1 CPU nearly doubles single-session throughput), not
concurrency.

When a tool reports "serial", **say why in the same breath**, or it reads as an unimplemented
feature: name the detected CPU count and note that more workers measured slower at that size.

### `COPY` is not faster than `INSERT .. SELECT` when the rows are generated in SQL — `VERIFIED`

The advice to prefer `COPY` over `INSERT` is about bulk loading **from a client or file**, where
the alternative is many single-row `INSERT` statements and per-statement overhead dominates. It
does not transfer to a generated load. Measured on identical generation logic, 27 chunk windows:

| | 1 worker | 4 workers |
|---|---|---|
| `INSERT .. SELECT` | 7295 ms | 2102 ms |
| `COPY (SELECT ...) TO STDOUT` piped to `COPY ... FROM STDIN` (binary) | 7294 ms | 2133 ms |

A dead heat, because the insert is not the cost:

```
SELECT only, rows discarded   6012 ms   (85%)
SELECT + INSERT               7045 ms   -> insert accounts for 1033 ms (15%)
```

Generation dominates. `COPY` optimises the 15% and adds a serialise/pipe/deserialise round trip
through the client to do it. `ORDER BY time` within a window bought ~4%, at the edge of noise;
ordering by `(segmentby, orderby)` to match the columnstore added nothing.

There is also a correctness reason not to reach for it here: `COPY` writes one table, so a
generator that must populate two hypertables from ONE `MATERIALIZED` source — guaranteeing both
get identical values including the random sensor noise — cannot be expressed as a single `COPY`
without staging. Generating twice would give the two tables different noise.

`COPY` remains the right tool when the rows come from outside the database:
`timescaledb-parallel-copy --workers <cores>` is the documented path for file-based bulk loads.

### Derive the insert window from the data, not from `ON CONFLICT` — `DOCUMENTED`

Attendees re-run scripts. The robust pattern for a re-runnable generator:

```sql
SELECT COALESCE(MAX(time), now() - INTERVAL '30 days') INTO v_from FROM my_hypertable;
-- generate strictly after v_from, up to now()
```

A second run finds nothing to do. Prefer this over unique constraints plus upserts, because a
unique index on a hypertable **must include the partitioning column**, and upserts against
columnstore chunks add complexity for no benefit here.

### PostgreSQL type traps that bite generator SQL — `VERIFIED`

Four that each cost a debugging cycle here. None are TimescaleDB-specific,
but generator SQL hits all of them.

**`mod()` has no double-precision overload.** Only `smallint`, `int`, `bigint`, `numeric`. Wrapping a
computed heading or hour to a range needs a numeric round trip:

```sql
MOD((expr)::numeric, 360.0)::DOUBLE PRECISION       -- not MOD(expr, 360.0)
```

**`round(double precision, integer)` does not exist.** `round(double)` (no digits) and
`round(numeric, int)` do. `ROUND(SUM(x) / 1000.0, 1)` on a double column fails with
`function round(double precision, integer) does not exist` — cast to `::numeric` first.

**Untyped decimal literals are `numeric`, not `double precision`.** So `260.0 + 45.0 * sin(...)`
yields double (sin dominates), but `CASE WHEN ... THEN 260.0 ELSE 100.0 END` yields *numeric*. Mixed
expressions silently change result type and then fail at the next function call.

**`EXTRACT(HOUR FROM timestamptz)` depends on the session `TimeZone`.** This quietly breaks
`IMMUTABLE`: two sessions with different `TimeZone` settings get different answers from what you
declared to be a pure function, so generated history is not reproducible. `EXTRACT(EPOCH FROM ...)` is
absolute and safe. Normalise first for anything calendar-shaped:

```sql
EXTRACT(DOY  FROM (ts AT TIME ZONE 'UTC'))
EXTRACT(HOUR FROM (ts AT TIME ZONE 'UTC'))
```

PostgreSQL does not verify volatility declarations — it trusts you, then punishes the lie with cached
plans that reuse a stale value.

### psql: `\gset` fails on an empty result set — `VERIFIED`

`\gset command failed: no rows returned`, which aborts the script under `-v ON_ERROR_STOP=1`. If a
file might run before its data is seeded, make the query always return exactly one row:

```sql
SELECT COALESCE((SELECT id::text FROM t ORDER BY name LIMIT 1), '00000000-0000-0000-0000-000000000000')
         AS demo_id
\gset
```

### psql: a pasted `\set` swallows the SQL pasted with it — `VERIFIED`

psql 18.6 with readline turns bracketed paste on (`ESC[?2004h`). A terminal then delivers a
multi-line paste as one line, and a meta-command reads to the end of its line. Pasting this block
into interactive psql:

```sql
\set q 'some words'

SELECT ... to_bm25query(:'q', 'my_idx') ... ;
```

runs no query. It sets `q` to `some wordsSELECT...;`, every argument concatenated with its spaces
removed. `psql -f` reads the same text line by line and works, so a file tests clean while the
README's copy of it fails. Reproduced 2026-12-07 by sending the block through `expect` inside
`ESC[200~ … ESC[201~` to `docker exec -it <container> psql`. The same text sent without the
markers worked.

In a README, give each meta-command its own code block, and tell the reader to paste the blocks
one at a time. To check, run `\echo :q` after the paste.

### `DROP SCHEMA public CASCADE` destroys TimescaleDB — `VERIFIED`

TimescaleDB installs its objects into `public`, so this apparently-clean reset takes the extension with
it. Everything then fails with `unrecognized parameter namespace "tsdb"` and
`procedure remove_columnstore_policy(...) does not exist`, which looks like a version problem rather
than self-inflicted damage. To reset a workshop, drop the specific tables — or recreate the container.

### Make the generator a pure function of (entity, timestamp) — `DOCUMENTED`

If your model function is `IMMUTABLE` and takes the timestamp as an argument, historical backfill
and incremental "live" generation become the *same code path* differing only in window, and
history is reproducible. Add stochastic noise in the **caller**, not inside the immutable
function.

`random_normal(mean, stddev)` is **new in PostgreSQL 16** — use it for Gaussian noise instead of
hand-rolling Box-Muller. Note `random(min, max)` did *not* arrive until PG 17.

---

## PostGIS

### geography vs geometry — `DOCUMENTED`

Store GPS/global data as `geography(Point, 4326)`: distances come back in metres and are true
spheroidal. Cast to `::geometry` only for operations geography lacks, and cast back before
measuring. GiST is the only index type for geography. Use `ST_DWithin(col, point, metres)` for
radius filters — filtering on `ST_Distance(...) < x` cannot use the index.

### Use `ST_Project` for metre offsets, never degree arithmetic — `VERIFIED`

`ST_Project(geography, distance_m, azimuth_radians)` walks a true geodesic on the spheroid and
returns a geography. Verified exact: `ST_Distance(g, ST_Project(g, 750, radians(45)))` returns
750.00.

This is the correct way to place points at known metre offsets — building a sensor grid, a survey
pattern, an equipment layout. The tempting alternative is to divide metres by 111,320 to get degrees.
That is right for latitude and **wrong for longitude by a factor of 1/cos(latitude)** — 1.7x at 55°N,
2x at 60°N. A grid built that way is stretched east-west and looks entirely plausible.

Measured on a 96-device layout spanning 8°N to 56°N: nearest-neighbour spacing matched the intended
value to within a metre at every latitude. Verify it by measuring nearest-neighbour spacing at several latitudes against the intended
figure — a degree-arithmetic layout passes at the equator and fails progressively towards the
poles.

**Bearing convention trap.** A compass bearing θ as an (east, north) unit vector is
`(sin θ, cos θ)` — the transpose of the mathematical convention. So rotating an offset to a bearing
is:

```
east  = dx·cos θ + dy·sin θ
north = dy·cos θ - dx·sin θ
```

Using the textbook rotation matrix rotates by **−θ**, mirroring the layout. Spacing checks still
pass; only an orientation check catches it. And `ST_Azimuth` returns **radians**, so wrap it in
`DEGREES()` before comparing against a bearing in degrees.

**`ST_Project`'s azimuth is periodic, so do not wrap it.** `RADIANS(bearing + 180.0)` and
`RADIANS(bearing - 180.0)` land on the same point — measured **0 m** apart for 380° against 20°. Two
consequences: reaching for `MOD` here is pointless, and it is actively harmful because
`MOD(double precision, numeric)` has no overload (see the type-traps entry above), so the wrap you
did not need is what breaks the query. Note that `ST_Equals` on the two results still returns false —
they differ in the last floating-point bit — so assert with `ST_Distance(...) = 0`, not `ST_Equals`.

**`ST_Azimuth` is undefined for coincident points** and returns NULL, which then propagates through
every downstream `COS`/`SIN`/`MAX`. When decomposing device offsets about a site centre, one
device may sit exactly on that centre:

```sql
LEFT JOIN devices t ON t.site_id = p.site_id
                    AND ST_Distance(p.center_location, t.location) > 0   -- drop the coincident one
...
COALESCE(MAX(ABS(...)), 400.0) AS along_m    -- and give the all-coincident case a floor
```

Without both halves a single-device site yields NULL extents and the overlay silently vanishes —
no error, just nothing drawn. Verified by forcing the no-off-centre-device case: the `COALESCE`
fires and the geometry still builds three non-NULL points.

### `ST_DWithin` in a LATERAL is index-assisted; `ST_Distance` in a WHERE is not — `VERIFIED`

The difference between a linear and a quadratic neighbour search, and both spellings look equally
reasonable.

```sql
-- QUADRATIC: no index. Planner materialises every pair, then filters.
FROM devices a JOIN devices b ON b.site_id = a.site_id
 WHERE ST_Distance(a.location, b.location) <= 12 * p.rotor_diameter_m
-- plan: Merge Join ... Join Filter: (st_distance(...) <= ...)

-- LINEAR: GiST index prunes per outer row.
FROM devices a
CROSS JOIN LATERAL (
  SELECT b.device_id FROM devices b
   WHERE b.site_id = a.site_id
     AND ST_DWithin(b.location, a.location, 12 * p.rotor_diameter_m)
) nb
-- plan: Nested Loop -> Index Scan using idx_devices_location
--       Index Cond: (location && _st_expand(a.location, ...))
```

Measured on a device layout, 6 sites: the quadratic form examined 336 pairs to keep 228 at 8
devices per site (1.5x waste) and 59,400 to keep 5,016 at 100 (12x) — the waste ratio grows
linearly with group size, so total work is O(n²). The indexed form produced **identical output** with
each doubling of rows costing under 2x the time, and marginal cost per row *falling* (0.391 →
0.147 ms) as fixed overhead amortised. 3,072 rows of layout plus 28,548 neighbour pairs built in
451 ms.

Note the radius may be a per-row expression — it does not need to be a literal. That is different
from the KNN `<->` operator, which only gets index assistance when one operand is a **constant**.

Also worth checking your *verification* queries: a `MIN(ST_Distance(...))` nearest-neighbour check
over the same group is itself O(n²) and can end up more expensive than the thing it verifies. Reuse
the precomputed neighbour table instead.

### `LPAD` truncates — it does not just fail to pad — `VERIFIED`

```sql
SELECT LPAD('99', 2, '0'), LPAD('100', 2, '0');   -- '99', '10'
```

`LPAD(value, n, ...)` returns *exactly* n characters, so a value wider than n is **cut from the
right**. Zero-padding an identifier to a hard-coded width therefore silently collides once the
counter passes that width: `T100` became `T10`, duplicating `T10`, and an `ON CONFLICT DO NOTHING`
insert discarded it without a word. A request for 150 devices per site produced 99.

Pad to a width derived from the maximum:

```sql
LPAD(n::text, GREATEST(2, LENGTH(max_n::text)), '0')
```

The general lesson: `ON CONFLICT DO NOTHING` plus a generated key is a silent-data-loss combination.
If a generator is supposed to produce a known number of rows, assert the count.

### `ST_MakeLine` is geometry-only, and needs an explicit ORDER BY — `DOCUMENTED`

There is no geography overload of the aggregate. Row order is not guaranteed without `ORDER BY`
inside the aggregate call, and getting it wrong yields self-crossing spaghetti:

```sql
ST_MakeLine(location::geometry ORDER BY sequence)::geography
```

The cast is safe here because `ST_MakeLine` only assembles vertices — no distance math.

### `ST_LineInterpolatePoint` on geography needs PostGIS ≥ 3.4 — `VERIFIED` on 3.6

Confirmed present on PostGIS 3.6.4 as `st_lineinterpolatepoint(geography, double precision, boolean)`
— the third argument is `use_spheroid`, defaulted, so two-argument calls work. Also confirmed:
`st_azimuth(geography, geography)` exists, and **`st_makeline` is geometry-only** (overloads are
`geometry[]`, `(geometry, geometry)` and the `geometry` aggregate — no geography form).

The ≥ 3.4 lower bound remains inference: the geography overload appears in the 3.4 manual and not the
3.3 one, and the sibling `ST_LineSubstring` explicitly documents "Geography support was introduced in
version 3.4.0". No direct changelog line found. Check with `SELECT postgis_version();` if you might be
on 3.3 or older, and use the `ST_Transform`-to-UTM fallback if so.

**Why it matters:** the geometry overload interpolates in **degree space**. On a multi-vertex route
mixing north–south and east–west legs, fraction `0.5` is *not* the midpoint by true distance — at
52°N a degree of longitude is ~68 km against ~111 km for latitude. Fallback for older PostGIS is
to project to a local UTM zone, interpolate, and transform back. Do not use SRID 3857 for distance
work; its scale error is `1/cos(lat)`.

### KNN `<->` measures sphere on geography, while `ST_Distance` measures spheroid — `DOCUMENTED`

True (exact) KNN for geometry *and* geography arrived in PostGIS 2.2. But the docs note geography
KNN "is based on sphere rather than spheroid", so `<->` and `ST_Distance` disagree by up to ~0.3%.
Order with `<->`, then report the distance with `ST_Distance`.

**The index is only used when one operand is a constant** — not a subquery, CTE, or column
reference. A lateral join against a column silently degrades to a full scan. Always `EXPLAIN` KNN
demos and look for `Index Scan ... ORDER BY (col <-> '...'::geography)`.

---

## Search extensions: `pg_textsearch` (BM25) and `pg_vectorsearch` (PRISM)

**Environment** for the entries below: `timescale/timescaledb-ha:pg18.6-ts2.31.0` on arm64 and amd64,
and a Tiger Cloud service on PostgreSQL 18.7, all with `pg_textsearch` 1.5.1, `pg_vectorsearch`
0.1.0 and `vector` 0.8.7, measured 2026-11-30. The corpus was 724 passages of about 350 words with
768-dim unit-length embeddings, PRISM `nlist` 26. Both extensions are young: re-check an entry
against a newer version before quoting it.

### Which Docker images ship the search extensions — `VERIFIED`

Read from each image's `/usr/share/postgresql/<major>/extension/*.control` on 2026-11-30:

| Image tag | `pg_textsearch` | `pg_vectorsearch` | `vector` |
|---|---|---|---|
| `timescale/timescaledb-ha:pg17.10-ts2.29.1` | 1.3.0 | **absent** | yes |
| `timescale/timescaledb-ha:pg18.6-ts2.31.0` | 1.5.1 | 0.1.0 | 0.8.7 |
| `timescale/timescaledb-ha:pg18.7-ts2.32.1` | 1.5.1 | 0.1.0 | 0.8.7 |

A workshop that uses PRISM needs a **PostgreSQL 18** image. In these images `pg_textsearch` is
preloaded (`shared_preload_libraries = timescaledb,pg_textsearch`) and `pg_vectorsearch` isn't, which
matches Tiger Cloud. Tiger Cloud's `pg_available_extension_versions` listed only `pg_vectorsearch`
0.1.0 on the same day, although upstream released 0.2.0 on 2026-11-20. Check a tag with:

```bash
docker run --rm --entrypoint sh <image> -c 'cd /usr/share/postgresql/*/extension; grep -H default_version pg_textsearch.control pg_vectorsearch.control vector.control'
```

### A NULL query vector in a PRISM index scan crashes the backend — `VERIFIED` (self-hosted)

When the query vector is NULL **at execution time** and the planner chose the PRISM index, the
backend dies with signal 11, and PostgreSQL restarts every session on the server. The common way to
get there is a scalar subquery that finds no row, for example a lookup of a stored query by a
mistyped key:

```sql
SELECT id FROM documents
ORDER BY embedding <=> (SELECT embedding FROM saved_queries WHERE name = 'typo')
LIMIT 5;
-- server closed the connection unexpectedly
-- server log: client backend (PID …) was terminated by signal 11: Segmentation fault
```

It reproduced on both 18.6 and 18.7 images (0.1.0). A literal `NULL::vector` and a prepared
statement executed with a NULL parameter did not crash, and neither did any form when the planner
picked a sequential scan instead (300 rows; it needed `SET enable_seqscan = off` to reach the
index). This is upstream [pg_vectorsearch#377](https://github.com/timescale/pg_vectorsearch/issues/377),
closed 2026-10-21, after 0.1.0. On Tiger Cloud the version is the same 0.1.0, so the crash is
`ASSUMED` there; we didn't trigger it on a shared service on purpose.

**Pattern that can't produce the NULL:** start from the row that holds the query vector, and run
the nearest-neighbour scan in a `LATERAL` subquery. With a `NOT NULL` vector column, a missing key
gives zero rows instead of a NULL, and the plan is still a PRISM index scan:

```sql
SELECT p.id, p.distance
  FROM saved_queries q
 CROSS JOIN LATERAL (SELECT id, embedding <=> q.embedding AS distance
                       FROM documents ORDER BY distance LIMIT 5) p
 WHERE q.name = :'name';
-- Nested Loop -> Seq Scan on saved_queries q -> Limit -> Index Scan using documents_prism_idx
--                                                         Order By: (embedding <=> q.embedding)
```

A `WHERE EXISTS (…)` guard on the scalar-subquery form also works (the plan gets a `One-Time
Filter` above the index scan), but it is easier to get wrong.

### PRISM's default results depend on the `LIMIT` — `VERIFIED`

With default settings (`prism.nprobe` and `prism.rerank_pool` both automatic), the re-rank pool is
sized from the query's `LIMIT`. So the same query returns a **different top 5** depending on how many
rows it asks for. Measured against the exact answer (`SET enable_indexscan = off`) over 14 queries,
724 rows, `nlist` 26, auto `nprobe` 10:

| Query | Rows matching the exact top k |
|---|---|
| `LIMIT 5` | 67 of 70 |
| `LIMIT 10` | 130 of 140 |
| `LIMIT 20` | 280 of 280 (exact) |

For the `LIMIT 10` case, `prism.rerank_pool = -1` alone gave 135 of 140, `prism.nprobe = 26` (every
cluster) alone gave 135, and both together 140. For `LIMIT 5` over a subset of 8 queries, either
setting alone gave 40 of 40, as did taking the first 5 of a `LIMIT 20`.

**Corrected 2026-12-07: a larger `LIMIT` is not a general fix.** On a bigger table the misses come
from clusters the search skips, not from the pool, and asking for more rows doesn't help. Same
model, 8 queries, 23,844 rows (`nlist` 169 auto, `nprobe` 10 auto), `pg18.6-ts2.31.0`, remeasured
2026-12-08 (the first measurement, on 10,481 of the same rows, gave the same pattern: 38 of 40,
75 of 80, 146 of 160):

| Query | Rows matching the exact top k |
|---|---|
| `LIMIT 5` | 37 of 40 |
| `LIMIT 10` | 72 of 80 |
| `LIMIT 20` | 145 of 160 |
| `LIMIT 50` | 350 of 400 |
| first 5 of a `LIMIT 20` or of a `LIMIT 50` | 37 of 40 (no better than `LIMIT 5`) |

There, `prism.nprobe = 40` gave 40 of 40 at `LIMIT 5` (`nprobe = 20`: 39) and 397 of 400 at
`LIMIT 50`, and `prism.rerank_pool = -1` gave 40 of 40 at `LIMIT 5`. Recall falls as the `LIMIT`
grows, which matters for a query that takes a long candidate list and aggregates it, such as
grouping the top 50 sentences by their parent passage. An earlier version of this entry said that a fusion query taking the top
20 from each list gets exact vector results with no setting changed; that held only for the 724-row
table above. Consequences:

- Don't compare "top 5" against "top 10" from separate queries and expect the first 5 to agree.
- Whether a larger `LIMIT` improves the first rows depends on the data and on `nlist`. Measure it;
  don't rely on it.

Measure recall with the same `LIMIT` your application uses. The check is the comparison above: the
same query with `SET enable_indexscan = off` gives the exact answer.

### PRISM builds are identical across CPU architectures — `VERIFIED`

A serial build (`max_parallel_maintenance_workers = 0`) of a table rewritten in key order by
`CLUSTER` gave the same index on arm64 (native) and amd64 (emulated) Docker containers of
`pg18.6-ts2.31.0`, and on Tiger Cloud (PostgreSQL 18.7, arm64): the same `nlist`, the same top 20 for
14 queries, the same `LIMIT 5` misses, compared by md5 of the result ids. So expected outputs pasted
from one machine hold for attendees on another, as long as the build is serial and the row order is
fixed. Without `CLUSTER`, a bulk load can leave rows out of file order, and k-means samples a
different set of rows.

### Tiger Cloud's `EXPLAIN` prints an extra `Allocated Memory` line — `VERIFIED`

On Tiger Cloud (PostgreSQL 18.7, 2026-11-30), `EXPLAIN (COSTS OFF)` of an index scan ended with a
line that self-hosted PostgreSQL 18.6 doesn't print:

```
 Allocated Memory: allocated_by_plan=100kB base_allocation=3388kB
```

The plan nodes above it were identical. A workshop that pastes `EXPLAIN` output as its expected
result should say so, or an attendee on Tiger Cloud sees a mismatch.

### `bm25` index options: `k1` is 0.1 to 10, `b` is 0 to 1 — `VERIFIED`

The Tiger docs show `k1 = 1.2, b = 0.75` but give no limits. pg_textsearch 1.5.1 (self-hosted,
PostgreSQL 18.6) enforces them as reloption bounds, and an out-of-range value fails the
`CREATE INDEX`:

```
ERROR:  value 0 out of bounds for option "k1"
DETAIL:  Valid values are between "0.100000" and "10.000000".
ERROR:  value 1.1 out of bounds for option "b"
DETAIL:  Valid values are between "0.000000" and "1.000000".
```

Both ends of `b` are accepted (0 turns length normalization off, 1 applies it fully). `k1` can't
be 0, so repetition always counts for something.

The scoring follows the textbook BM25 term-frequency curve, `tf × (k1 + 1) / (tf + k1)` at
average length. Measured with `b = 0` on a 6-row table, scores for 2 and 5 uses of a word relative
to 1 use were 1.05 and 1.08 at `k1 = 0.1`, 1.38 and 1.77 at `k1 = 1.2`, and 1.83 and 3.67 at
`k1 = 10`: exactly the formula's values.

`b` follows the same formula, with `k1` scaled by `1 − b + b × length / average length`.
Measured with `k1 = 1.2` on an 11-row table (average length 4 terms, from the build `NOTICE`),
one use of a word in passages at 0.5, 2 and 4 times the average length scored 1.26, 0.71 and 0.45
of the average-length score at `b = 0.75`, and 1.38, 0.65 and 0.38 at `b = 1`. At `b = 0` all
were 1.00. To re-check on a newer version, run
`CREATE INDEX ... USING bm25 (...) WITH (k1 = 0)` inside `BEGIN; ... ROLLBACK;` and read the
`DETAIL` line.

### `bm25` indexes take expressions, partial `WHERE` and `text[]` since 1.1.0 — `VERIFIED` (self-hosted)

Material from the 1.0 release, such as a blog post on it, lists "no expression indexing" as a
limit. That stopped being true in 1.1.0. The Tiger docs page *Optimize full text search with BM25*
has a section, "Index expressions, subsets of rows, and arrays", marked "Since pg_textsearch
v1.1.0". It covers an expression such as `(title || ' ' || body)` or a JSONB field, a partial
index with `WHERE`, and a `text[]` column scored as one flattened document. One expression per
index still holds, so to search several fields, concatenate them in the expression.

Checked on 1.5.1 (`timescale/timescaledb-ha:pg18.6-ts2.31.0`, 2026-12-09). The index builds
from the expression, and a query must repeat the same expression on the left of `<@>`:

```sql
CREATE INDEX docs_bm25_idx ON docs USING bm25 ((title || ' ' || body)) WITH (text_config = 'english');
SELECT id FROM docs
 ORDER BY (title || ' ' || body) <@> to_bm25query('departure', 'docs_bm25_idx') LIMIT 5;
```

The partial-index and `text[]` forms are `DOCUMENTED` only. Before relying on any of these
forms, check the version on the target service with
`SELECT extversion FROM pg_extension WHERE extname = 'pg_textsearch';`. It must be 1.1.0 or
later.

### `bm25` `text_config`: required, schema-qualify custom configs, and `ALTER` does nothing until `REINDEX` — `VERIFIED` (self-hosted)

Measured on pg_textsearch 1.5.1, `timescale/timescaledb-ha:pg18.6-ts2.31.0`, 2026-12-07, on a
3-row scratch table. Not yet repeated on Tiger Cloud.

`text_config` names an ordinary PostgreSQL text search configuration (`pg_ts_config`), and the
query text goes through the index's configuration as well. Four behaviours the Tiger docs don't
state:

- **It is required.** There's no fallback to `default_text_search_config`:
  `ERROR: text_config parameter is required for bm25 indexes`. An unknown name fails the
  `CREATE INDEX` with `text search configuration "<name>" does not exist`.
- **A custom configuration must be schema-qualified.** `CREATE TEXT SEARCH CONFIGURATION
  public.my_english (COPY = english)` then `WITH (text_config = 'my_english')` fails with
  `does not exist`, though `public` is on the `search_path` and `to_tsvector('my_english', ...)`
  works. `'public.my_english'` builds. The built-in ones resolve unqualified (`'french'`) or as
  `'pg_catalog.french'`.
- **`ALTER INDEX ... SET (text_config = ...)` fails silently.** It returns `ALTER INDEX` and
  `pg_class.reloptions` shows the new value, but scoring keeps the configuration the index was
  built with, in the same session and in a new one. An index built with `english` and altered to
  `simple` still matched "repurchased" for the query "repurchase" (score −0.93, unchanged). After
  `REINDEX INDEX` the build `NOTICE` reported `Using text search configuration: simple` and the
  query stopped matching. So `reloptions` can't tell you which configuration an index uses.
  The build `NOTICE` can, and so can a probe query whose result depends on stemming.
- **A query of only stop words matches nothing.** On an `english` index, `'the'` scored 0 on every
  row.

PostgreSQL 18.6 ships 30 configurations. `simple` lowercases only. 15 languages stem and drop stop
words (danish, dutch, english, finnish, french, german, hungarian, italian, nepali, norwegian,
portuguese, russian, spanish, swedish, turkish). 14 stem only, because PostgreSQL has no stop-word
file for them (arabic, armenian, basque, catalan, estonian, greek, hindi, indonesian, irish,
lithuanian, romanian, serbian, tamil, yiddish). To check another version, read `dictinitoption`
for the `word` token:

```sql
SELECT c.cfgname, d.dictinitoption
  FROM pg_ts_config c
  JOIN pg_ts_config_map m ON m.mapcfg = c.oid
   AND m.maptokentype = (SELECT tokid FROM ts_token_type('default') WHERE alias = 'word')
  JOIN pg_ts_dict d ON d.oid = m.mapdict
 ORDER BY 1;
```

`hindi` and `russian` map Latin-script words (`asciiword`) to `english_stem`, so English words
inside Hindi or Russian text get English stemming and stop words.

### Split text into sentences losslessly in SQL: mark, then split — `VERIFIED` (self-hosted)

An embedding of a long document averages a dozen topics, and a search result can't show which part
matched. Search sentences instead: store each sentence with its own embedding, keyed by
`(document_id, sentence_number)`, and keep the document as that grouping key, with no table of its
own. The split can be lossless, so
`string_agg(sentence, '' ORDER BY sentence_number)` gives back the document byte for byte.
`regexp_split_to_table` drops the delimiter, so split on an inserted marker instead:

```sql
regexp_split_to_table(
  regexp_replace(body,
                 '((?<!\m(?:Mr|Ms|Dr|Inc|Co|Corp|vs|Jan|Feb|Aug|[A-Z]))[.!?]["”’)]*[ \t]+(?=["“A-Z0-9])|\n+)',
                 '\1' || chr(1), 'g'),
  chr(1)) WITH ORDINALITY AS s(sentence, n)
```

The marker goes *after* the captured stop and its whitespace, so each sentence keeps its trailing
whitespace. PostgreSQL's regex engine supports the lookbehind, `\m` (word start) inside it, and the
lookahead. Drop the empty piece after a final marker (`WHERE sentence <> ''`); no other piece is
empty. Check first that the text never contains the marker character.

Measured on PostgreSQL 18.6, 2026-12-07: 724 documents of about 350 words gave 23,844 pieces, and
all 724 rebuilt exactly, also after a round trip through a gzipped CSV (`COPY ... CSV` keeps
trailing spaces in unquoted fields). Without the abbreviation lookbehind, "Mr.", "Inc.", "Aug."
and single initials ("K. Smith") cut sentences apart. Most pieces are table cells and headings; embed
only pieces of 8 words or more (44% here) and store NULL for the rest; PRISM leaves NULL rows out of
the index, so semantic search never returns them, and keyword search still finds them. Rounding
the vectors to 4 decimal places halves a gzipped 768-dim CSV (1.5 KB per vector against 3.3 KB at
full precision). Each component is then off by at most 0.00005, which moves a cosine distance by
about 0.00003 (computed, not measured): enough to swap two results that tie to 4 decimal places.
Take expected outputs from the rounded data.

## Open questions to resolve

- Whether Tiger Cloud ships the same versions as the reference environment above (PG 17.10 /
  TimescaleDB 2.29.0 / PostGIS 3.6.4). The RLS, columnstore-write and informational-view findings are
  version-sensitive; re-check them on a live service before quoting them externally.
- Whether `add_job` reliably honours schedule intervals below one minute.
- Whether the `ALTER TABLE … ENABLE ROW LEVEL SECURITY` / columnstore incompatibility is a deliberate
  permanent restriction or a current implementation limit. It is worth asking upstream, because it
  removes native RLS as an option for essentially every hypertable.
