# Two-Node Distributed ClickHouse Cluster (1 Shard × 2 Replicas) + ClickHouse Keeper

A local dev cluster on Docker Compose: **2 × ClickHouse server** nodes forming **1 shard × 2 replicas**,
coordinated by **1 × ClickHouse Keeper**. Both nodes hold a complete copy of the data, so either one can
serve reads and one node can be down without data loss.

Images are pinned to **ClickHouse 26.3 LTS**. All host ports are bound to `127.0.0.1`. No TLS, no
passwords — local development only.

---

## Topology

```
                            host
                              │
        ┌─────────────────────┴──────────────────────┐
        │                                            │
   127.0.0.1:8125 (HTTP)                      127.0.0.1:8124 (HTTP)
   127.0.0.1:9002 (native)                    127.0.0.1:9001 (native)
        │                                            │
  ┌─────▼──────────┐                         ┌─────▼──────────┐
  │ clickhouse-01  │                         │ clickhouse-02  │
  │  replica 01     │◄──── replication ────►│  replica 02     │
  │  shard 01       │                         │  shard 01       │
  └─────┬──────────┘                         └─────┬──────────┘
        │                                            │
        └────────────────┬───────────────────────────┘
                         │
              ┌──────────▼───────────┐
              │  clickhouse-keeper   │   ZooKeeper-protocol compatible
              │  tcp 9181 / http 9182│   single-voter Raft (standalone)
              └──────────────────────┘
```

Logical cluster `ch_cluster` = 1 shard × 2 replicas:

| shard | replica | host | internal port |
|---|---|---|---|
| 01 | 01 | clickhouse-01 | 9000 |
| 01 | 02 | clickhouse-02 | 9000 |

## Ports

| Host | Container | Service | Purpose |
|---|---|---|---|
| `127.0.0.1:8125` | 8123 | clickhouse-01 | HTTP interface |
| `127.0.0.1:9002` | 9000 | clickhouse-01 | Native protocol |
| `127.0.0.1:8124` | 8123 | clickhouse-02 | HTTP interface |
| `127.0.0.1:9001` | 9000 | clickhouse-02 | Native protocol |
| `127.0.0.1:9181` | 9181 | clickhouse-keeper | ZooKeeper client protocol |
| `127.0.0.1:9182` | 9182 | clickhouse-keeper | Keeper HTTP control (`/ready`) |
| — | 9234 | clickhouse-keeper | Raft peer port (not published) |

> **Host ports 8123 and 9000 were already taken** by an unrelated container on this machine, so
> `clickhouse-01` is published on **8125 / 9002** instead. Only the host side was changed — the
> container-side ports stay at 8123 / 9000 so the XML configs and the `remote_servers` block remain
> valid. To use 8123 / 9000, free those ports first and revert the `clickhouse-01` `ports:` mapping.

## Quick start

```bash
cp .env.example .env          # only needed if .env is missing
docker compose up -d
docker compose ps             # wait for clickhouse-keeper to report (healthy)
```

Verify the cluster:

```bash
# Keeper is live and ready
curl -s --fail http://127.0.0.1:9182/ready

# Topology registered on both nodes
for p in 8125 8124; do
  curl -s "http://127.0.0.1:$p/" --data-binary \
    "SELECT cluster, shard_num, replica_num, host_name, port FROM system.clusters WHERE cluster='ch_cluster'"
done
```

Or run the full automated suite — see [Automated test suite](#automated-test-suite):

```bash
tests/validate.sh
```

Shut down (keep data) or wipe everything:

```bash
docker compose down            # keep volumes
docker compose down -v         # destroy volumes too — full reset
```

### Checking that all three services are up

One command for the whole stack — **2 × ClickHouse + 1 × Keeper**:

```bash
docker compose ps
```

All three must report `Up`; `clickhouse-keeper` must additionally report `(healthy)`. To assert
programmatically instead of eyeballing the table:

```bash
# Keeper must answer /ready and hold a leader
curl -s --fail http://127.0.0.1:9182/ready && echo

# Both ClickHouse nodes must answer and see the full 1 shard x 2 replicas topology
for p in 8125 8124; do
  echo -n "port $p: "
  curl -s --fail "http://127.0.0.1:$p/" --data-binary \
    "SELECT version() || ' ' || hostName() || ' shards=' ||
     (SELECT countDistinct(shard_num) FROM system.clusters WHERE cluster='ch_cluster') ||
     ' replicas=' ||
     (SELECT count() FROM system.clusters WHERE cluster='ch_cluster')"
  echo
done
```

Expected: `{"status":"ok","hasLeader":true,...}` from Keeper, and both ports reporting version 26.3
with `shards=1 replicas=2`.

### Stopping the stack

```bash
# Stop all three services (2 x ClickHouse + 1 x Keeper), keep the volumes and data
docker compose stop

# Or stop them individually
docker compose stop clickhouse-01 clickhouse-02 clickhouse-keeper

# Confirm they are down (add -a to also list stopped containers)
docker compose ps -a       # every service shows "Exited (0)"

# Bring them back up
docker compose start

# Start only the Keeper (it gates the ClickHouse nodes via service_healthy)
docker compose start clickhouse-keeper
docker compose start clickhouse-01 clickhouse-02
```

> **Stopping Keeper is the dangerous one.** Keeper is a single-voter Raft node and the cluster's
> single point of failure: while it is down, `ON CLUSTER` DDL and any new replicated table stop
> working, and existing tables become **read-only**. Reads of already-materialised data still
> succeed. Restart it before running any DDL again:
>
> ```bash
> docker compose start clickhouse-keeper
> curl -s --fail http://127.0.0.1:9182/ready   # wait for the leader
> ```

## Connecting

**Native protocol** (recommended):

```bash
clickhouse-client --host 127.0.0.1 --port 9002
clickhouse-client --host 127.0.0.1 --port 9001
```

From inside the network:

```bash
docker exec -it clickhouse-01 clickhouse-client
docker exec -it clickhouse-02 clickhouse-client
```

**HTTP**:

```bash
curl -s http://127.0.0.1:8125/ --data-binary "SELECT version(), hostName()"
```

No credentials are required — the `default` user has no password but does have `access_management=1`,
so `CREATE USER` / `GRANT` work.

## Example schema

```sql
CREATE DATABASE IF NOT EXISTS demo ON CLUSTER ch_cluster;

-- Local replicated table, created on every node
CREATE TABLE demo.events_local ON CLUSTER ch_cluster
(
    id      UInt32,
    message String
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/{uuid}', '{replica}')
ORDER BY id;

-- Distributed table, created on every node
CREATE TABLE demo.events ON CLUSTER ch_cluster AS demo.events_local
ENGINE = Distributed('ch_cluster', 'demo', 'events_local', id);

INSERT INTO demo.events SETTINGS distributed_foreground_insert = 1
VALUES (0, 'hello'), (1, 'keeper');

SELECT id, message FROM demo.events ORDER BY id;
```

The `{shard}` / `{replica}` placeholders resolve from the per-node `<macros>` block
(`shard=01`, `replica=01` / `replica=02`).

## Data flow

1. Client → `127.0.0.1:8125` (or `:8124`) → a ClickHouse node.
2. The node resolves the `Distributed` table and forwards to the shard's replica over the internal
   Docker network on port 9000. `<internal_replication>true</internal_replication>` means the write
   lands on **one** replica and then replicates — it is not sent to both.
3. The write lands in the local `ReplicatedMergeTree` table with ZK path
   `/clickhouse/tables/{shard}/{uuid}`.
4. The node registers the new part in **Keeper** (`clickhouse-keeper:9181`); the peer replica pulls it
   and materialises its own copy.
5. Reads on either node return identical data; either node can serve the whole dataset.

## Verifying replication

Checking the `Distributed` table alone can hide a broken replica. Verify each node physically holds
the rows:

```bash
for p in 8125 8124; do
  curl -s "http://127.0.0.1:$p/" --data-binary "SYSTEM SYNC REPLICA demo.events_local" >/dev/null
  echo -n "port $p local rows: "
  curl -s "http://127.0.0.1:$p/" --data-binary "SELECT count() FROM demo.events_local"
done
```

Both must report the same count. Then confirm the distributed read is not duplicated — a count of 4 for
2 inserted rows means `<internal_replication>` was lost:

```bash
curl -s http://127.0.0.1:8125/ --data-binary "SELECT count() FROM demo.events"
```

### Node failure tolerance

```bash
docker compose stop clickhouse-02
curl -s http://127.0.0.1:8125/ --data-binary "SELECT count() FROM demo.events"   # still full dataset
docker compose start clickhouse-02
```

## Cell tower data (`celltowers` database)

The cluster also hosts an OpenCellID cell-level dataset — **563,245 cells for MCC 310 (USA)** —
loaded from a headerless CSV export. The scripts live in [`sql/`](sql/):

| File | Purpose |
|---|---|
| [`sql/schema.sql`](sql/schema.sql) | Database, `cells_local`, `cells`, `cells_geo`, `cells_geo_mv` — all `ON CLUSTER ch_cluster` |
| [`sql/load.sql`](sql/load.sql) | Bulk `INSERT ... FORMAT CSV` with the settings that matter for a headerless file |

The CSV is **not** included in this repo — it is downloaded from OpenCellID. See
[Downloading the CSV](#downloading-the-csv) for the link and the exact steps.

### Schema

| Object | Engine | Role |
|---|---|---|
| `celltowers.cells_local` | `ReplicatedMergeTree` | The real data — one full copy per node |
| `celltowers.cells` | `Distributed('ch_cluster', ...)` | Stable API surface; sharding key `cityHash64(mcc, mnc, radio, lac, cell_id)` |
| `celltowers.cells_geo` | `ReplicatedMergeTree` | Geohash-precision-5 grid for bounding-box search |
| `celltowers.cells_geo_mv` | `MaterializedView` → `cells_geo` | Populating MV; keeps the grid in sync with inserts |

Column mapping — the CSV is **positional with no header row**:

| # | CSV column | Table column | Type | Notes |
|---|---|---|---|---|
| 1 | radio | `radio` | `LowCardinality(String)` | `GSM` / `UMTS` / `LTE` / `NR` |
| 2 | mcc | `mcc` | `UInt16` | constant `310` in this export |
| 3 | net | `mnc` | `UInt16` | operator id (260, 410, 830, 240, …) |
| 4 | area | `lac` | `UInt32` | LAC / TAC; `0` = unknown |
| 5 | cell | `cell_id` | `UInt64` | max observed 39,637,519,387 — exceeds `UInt32` |
| 6 | unit | `unit` | `Int32` | PSC / PCI; `-1` = unknown |
| 7 | lon | `lon` | `Float64` | **column 7 is longitude, 8 is latitude** |
| 8 | lat | `lat` | `Float64` | |
| 9 | range | `range_m` | `UInt32` | position-approximation radius in metres, **not** coverage radius |
| 10 | samples | `samples` | `UInt32` | measurement count, capped at 50 |
| 11 | changeable | `changeable` | `UInt8` | deprecated upstream, always `1` |
| 12 | created | `created_at` | `DateTime` | Unix epoch **seconds** |
| 13 | updated | `updated_at` | `DateTime` | Unix epoch **seconds** |
| 14 | averageSignal | `average_signal` | `Int32` | deprecated upstream, always `0` |

`ORDER BY (mcc, mnc, radio, lac, cell_id)` matches the natural key, which is **100% unique** across
the dataset. `cell_id` on its own is *not* unique — always filter on the full tuple.

### Applying the schema

DDL goes to **one node only**; `ON CLUSTER ch_cluster` propagates it:

```bash
docker exec -i clickhouse-01 clickhouse-client --multiquery < sql/schema.sql
```

Statement order matters: `cells_geo_mv` must exist **before** the bulk insert, otherwise the grid
stays empty. To backfill after a missed window:

```sql
INSERT INTO celltowers.cells_geo
SELECT geohashEncode(lon, lat, 5) AS geohash, lon, lat, radio, mnc, lac, cell_id
FROM celltowers.cells_local;
```

### Downloading the CSV

The dataset is **not** bundled with this repo — download it from [OpenCellID](https://opencellid.org),
the community database operated by Unwired Labs.

| What | Link |
|---|---|
| **Download page** (paste your token, then click *Show files*) | <https://opencellid.org/downloads/> |
| Country export for MCC **310** (USA) | `https://opencellid.org/downloads.php?token=<YOUR_TOKEN>&type=mcc&file=310.csv.gz` |
| Full worldwide export | `https://opencellid.org/downloads.php?token=<YOUR_TOKEN>&file=cell_towers.csv.gz` |
| Column / type reference | <https://docs.opencellid.org/docs/downloads/database-format> |
| Download guide | <https://docs.opencellid.org/docs/downloads/overview> |
| License & attribution rules | <https://docs.opencellid.org/docs/attribution> |
| Register an account | <https://my.opencellid.org/register> |

Steps:

1. **Create a free account** at <https://my.opencellid.org/register> and sign in.
2. **Reveal your API token** on the dashboard (*API Access Tokens*) and copy the full value.
3. Open the [download page](https://opencellid.org/downloads/), paste the token, click **Show files**.
4. Filter by **MCC** `310` (United States) and download the `310.csv.gz` file.
5. **Decompress it** — the export ships gzipped:

   ```bash
   gunzip -k 310.csv.gz      # keeps 310.csv.gz, writes 310.csv
   mv 310.csv ~/Downloads/310.csv
   ```

A `curl` shortcut, once you have a token:

```bash
TOKEN='<YOUR_TOKEN>'
curl -L -o 310.csv.gz \
  "https://opencellid.org/downloads.php?token=${TOKEN}&type=mcc&file=310.csv.gz"
gunzip 310.csv.gz && mv 310.csv ~/Downloads/310.csv
```

`downloads.php` and the older `/ocid/downloads` path both work:

```
https://opencellid.org/downloads.php?token=<TOKEN>&type=mcc&file=310.csv.gz
https://opencellid.org/ocid/downloads?token=<TOKEN>&type=mcc&file=310.csv.gz
```

An invalid token redirects back to the download page instead of serving the file, so check that the
response is actually a gzip stream before loading it:

```bash
file 310.csv.gz          # expect: gzip compressed data
```

> **The token is a secret.** It authorises API lookups and dataset downloads — never commit it to
> git, paste it into a public post, or put it in a URL you share. This repo ignores `.env`, so keep
> the token there if you script the download.

### What to expect from the export

| Property | Value |
|---|---|
| Rows | **~563,245** for MCC 310 — the number the [validation suite](#automated-test-suite) asserts |
| Size | ~45 MB uncompressed |
| Header row | **None** — the file is positional, 14 columns, no header |
| Format | CSV, `.csv.gz` on the download page |
| Columns | `radio, mcc, net, area, cell, unit, lon, lat, range, samples, changeable, created, updated, averageSignal` |

Country exports carry **no header row**. The worldwide `cell_towers.csv` export *does* carry a
header line describing the columns — if you use that file instead, strip the first line before
loading, or the load will fail on the column count.

The export is regenerated daily by 02:00 GMT and contains cells observed in the **last 18 months**,
so the row count moves over time. Two consequences:

- The `563245` figure in this README is the count of the snapshot this lab was built against. A
  fresh download may differ by a few thousand rows. Re-baseline with
  `tests/validate.sh --expect-cells <N>` if you are validating a different snapshot.
- A cell visible in the OpenCellID **API** may be missing from a CSV export if it was last seen
  more than 18 months ago. The API reaches further back than the exports do.

You can download each file **twice per day**; the rate limit is per file, not per account.

### Loading the CSV

```bash
docker cp ~/Downloads/310.csv clickhouse-01:/tmp/310.csv
docker cp sql/load.sql       clickhouse-01:/tmp/load.sql

docker exec -i clickhouse-01 clickhouse-client --queries-file /tmp/load.sql < ~/Downloads/310.csv
```

Three details are load-bearing:

- **`--queries-file`, not `--multiquery`** — with `--multiquery` the client reads stdin as a
  *script* rather than as INSERT data. The load then completes with **no error and zero rows**.
  The script carries the settings and the `INSERT`; stdin carries only the CSV.
- **`input_format_csv_detect_header = 0`** — header auto-detection is on by default since 23.1. The
  export has **no header row**, so the default silently consumes row 1 and drops it (563,244 rows).
- **`async_insert = 0`** — async insert is on by default since 26.2/26.3. One 45 MB batch gains
  nothing from it and it obscures error attribution.

The explicit column list is mandatory — the file is positional, so the order above must match the
CSV exactly. `DateTime` accepts Unix epoch seconds directly; no conversion function is needed.

Load into `cells_local` on **one node only** and let replication carry it to the peer; loading on
both nodes directly would double the row count.

### Query patterns

**Cell lookup by network identifiers** — use the full tuple, never `cell_id` alone:

```bash
curl -s http://127.0.0.1:8125/ --data-binary "
  SELECT radio, mnc, lac, cell_id, lon, lat, range_m
  FROM celltowers.cells
  WHERE radio='GSM' AND mnc=410 AND lac=7033 AND cell_id=17811"
```

**Bounding-box search via the geo grid** — the grid narrows the scan, `cells` supplies the full row:

```sql
SELECT c.*
FROM celltowers.cells AS c
WHERE (c.radio, c.mnc, c.lac, c.cell_id) IN (
    SELECT (g.radio, g.mnc, g.lac, g.cell_id)
    FROM celltowers.cells_geo AS g
    WHERE g.geohash IN (SELECT arrayJoin(geohashesInBox(-122.45, 37.70, -122.35, 37.83, 5)))
)
  AND c.lon BETWEEN -122.45 AND -122.35
  AND c.lat BETWEEN 37.70 AND 37.83;
```

Geohash precision 5 is roughly a 4.9 km × 4.9 km cell — coarse enough to be selective, fine enough
that a 1 km-radius search still needs the coordinate post-filter above.

### Why `Distributed` is a pass-through today

The cluster is **1 shard × 2 replicas**. `cells` routes to shard 01, and
`<internal_replication>true</internal_replication>` makes the write land on one replica and replicate
to the peer. The data is therefore **stored twice but not split** — both nodes serve the complete
dataset, which is what gives read failover.

Adding a second shard later is a **configuration-only change**, with no schema change and no data
reload: add the shard to `<remote_servers>` in both `config.xml` files, then re-point the
`Distributed` table's sharding key. The `cityHash64(mcc, mnc, radio, lac, cell_id)` sharding key is
already in the DDL for exactly this reason — it keeps every cell co-located on one shard instead of
skewing on `mcc`/`mnc`/`radio` alone.

### Verifying the cell tower data

```bash
for p in 8125 8124; do
  echo -n "port $p local: "; curl -s "http://127.0.0.1:$p/" --data-binary "SELECT count() FROM celltowers.cells_local"
  echo -n "port $p grid:  "; curl -s "http://127.0.0.1:$p/" --data-binary "SELECT count() FROM celltowers.cells_geo"
done
```

Expected on **both** nodes: `563245` for `cells_local` and `cells_geo`. The `Distributed` table must
also report `563245` — a doubled count means `<internal_replication>` was lost. The radio
distribution is GSM 2,856 / LTE 424,719 / NR 130,120 / UMTS 5,550.

## Automated test suite

Every check in this README is also covered by an executable script:
[`tests/validate.sh`](tests/validate.sh). It asserts **96 checks** across nine groups and exits
non-zero when anything fails, so it drops straight into CI or a pre-commit hook.

```bash
docker compose up -d          # the suite needs a running stack
tests/validate.sh              # run all 96 checks
```

Output is one line per check, with a summary at the end:

```
8. ON CLUSTER DDL propagation
------------------------------------------------------------
  PASS  CREATE DATABASE ON CLUSTER succeeds
  PASS  CREATE TABLE ... ON CLUSTER succeeds
  ...
------------------------------------------------------------
Summary  passed=96  failed=0  skipped=0

All checks passed.
```

Failed checks are listed by name under the summary, and the exit code is `1` — so
`tests/validate.sh && echo "cluster healthy"` is a valid pipeline step.

### Options

| Option | Effect |
|---|---|
| *(none)* | Run all nine groups |
| `--quick` | Skip the two disruptive groups (`ddl`, `failover`) — 80 checks, no container is stopped |
| `--only <group>` | Run a single group |
| `--list` | List the available groups |
| `--expect-cells N` | Override the expected `celltowers` row count (default `563245`) |

```bash
tests/validate.sh --list
tests/validate.sh --only topology
tests/validate.sh --quick
```

Ports can be overridden with the `PORT_CH01`, `PORT_CH02`, `PORT_KEEPER`, and `PORT_KEEPER_HTTP`
environment variables if the host mapping in `docker-compose.yaml` ever changes.

### What it checks

| Group | Checks | Covers |
|---|---|---|
| `stack` | 12 | All three containers running, Keeper healthy, every published port listening, both nodes on the pinned version |
| `keeper` | 5 | `/ready` status and leader, ZooKeeper `ruok` / `stat`, no coordination errors in the Keeper log |
| `topology` | 11 | 1 shard × 2 replicas on both nodes, two distinct hosts, internal port 9000, `<internal_replication>true</internal_replication>`, both nodes on the same keeper endpoint |
| `schema` | 15 | All four `celltowers` objects on both nodes with the right engines, sorting key, `cell_id` as `UInt64`, all 14 CSV columns in the right order (`lon` before `lat`) |
| `replication` | 13 | No read-only replicas, 2/2 active, empty replication queue, no expired sessions, distinct replica macros, Keeper holds the `/clickhouse/tables/01` path |
| `data` | 12 | `563245` rows in `cells_local` and `cells_geo` on both nodes, the `Distributed` count not doubled, radio distribution, `max(cell_id)` not truncated, epoch-second timestamps, `FixedString(5)` geohash |
| `queries` | 12 | Cell lookup by the full key, negative lookup, bounding-box search, grid narrower than the full table, shard/replica/cluster macros, `cell_id` not unique but the full key is |
| `ddl` | 9 | `ON CLUSTER` create / replicate / drop for a throwaway table, plus no orphaned Keeper metadata left behind |
| `failover` | 7 | Node 02 stopped — node 01 still serves the full dataset; node 02 restarts with all data and both replicas re-established |

The `data` group is **read-only**: it asserts the loaded rows rather than reloading the CSV. Run the
[load steps](#loading-the-csv) first, or the row-count checks will fail.

### Safety of the `ddl` group

The `ddl` group creates a throwaway `validators_ddl.replicated_probe` table, exercises it, and drops
it again. Two details keep it repeatable:

- The ZooKeeper path is **unique per run** (`.../validators/probe_<pid>`). A fixed path breaks on
  the second run, because `DROP TABLE` only removes the znode when the table still exists — see the
  `REPLICA_ALREADY_EXISTS` row in the [troubleshooting table](#troubleshooting).
- The znode is removed afterwards with `clickhouse-keeper-client -q "rmr <path>"`, so the cluster is
  left exactly as it was found.

The `failover` group stops and restarts `clickhouse-02`. Use `--quick` if you want a read-only run.

### Cleaning up orphaned metadata

If a previous run was interrupted, an orphaned replica znode can survive. The suite removes its own,
but a stray one needs the Keeper client:

```bash
docker exec clickhouse-keeper clickhouse-keeper-client \
  --host 127.0.0.1 --port 9181 -q "rmr /clickhouse/tables/01/validators"
```

Note the `-q` flag — `clickhouse-keeper-client` takes the command as a query argument, and without
it the client tries to read the command as a config file path.

## Configuration layout

```
clickhouse-cluster-lab/
├── .env                                  # CHVER / CHKVER pins (gitignored)
├── .env.example                          # committed template
├── docker-compose.yaml
├── README.md
├── sql/
│   ├── schema.sql                        # celltowers DDL (ON CLUSTER)
│   └── load.sql                          # bulk CSV load settings + INSERT
├── tests/
│   └── validate.sh                       # automated validation suite (96 checks)
└── fs/volumes/
    ├── clickhouse-01/etc/clickhouse-server/
    │   ├── config.d/config.xml            # server config, macros, remote_servers, zookeeper
    │   └── users.d/users.xml              # profiles / users / quotas
    ├── clickhouse-02/etc/clickhouse-server/
    │   ├── config.d/config.xml
    │   └── users.d/users.xml
    └── clickhouse-keeper-01/etc/clickhouse-keeper/
        └── keeper_config.xml              # keeper + raft + http_control
```

The two `config.xml` files differ **only** in `<display_name>` and `<macros><replica>`. The
`<remote_servers>` block is cluster-wide and must be byte-identical on both nodes.

## Known limitations

- **Single Keeper = single point of failure.** If Keeper dies, `ON CLUSTER` DDL and new
  replicated tables stop working; existing tables become read-only. Acceptable for local dev.
- **No TLS** between any components, and **no authentication** beyond the passwordless `default` user.
- **No backups** and no restore testing.
- **No monitoring** (Prometheus / Grafana).
- Data is lost on `docker compose down -v`.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Keeper exits: `Couldn't create necessary directory: /var/lib/clickhouse/coordination` | `CLICKHOUSE_DATA_DIR` not set → entrypoint targets the un-created `/var/lib/clickhouse`; named volume stays root-owned | Set `CLICKHOUSE_DATA_DIR: /var/lib/clickhouse-keeper` and mount the volume there |
| Keeper exits: `Configuration file ... isn't readable by user with id '101'` | Config file mode/ownership wrong on the host | `chmod 644` the XML; the bind mount is `:ro` so the container cannot fix it |
| Keeper restart loop: `Raft configuration contains hostname ... equal to 'keeper_server.tcp_port'` | Raft port == client port | Raft `<server><port>` must be `9234`, client `tcp_port` is `9181` |
| Keeper log: `DNSResolver: Cannot resolve host (clickhouse-keeper)` / `Code: 198` | `hostname_checks_enabled` rejecting the endpoint | `<hostname>` must be the compose service name `clickhouse-keeper`, **not** `localhost` |
| ClickHouse: `Coordination::Exception: All connection tries failed ... nodes: [clickhouse-keeper:9181]` | Keeper not up when ClickHouse started, or Keeper died | `docker compose logs clickhouse-keeper`; the `service_healthy` gate should prevent this |
| `ON CLUSTER` hangs / distributed DDL errors | Keeper unreachable (single-node SPOF) | `docker compose restart clickhouse-keeper` |
| Replicated table exists on one node only | Macro or ZK path mismatch between nodes | Diff the `<macros>` blocks; run `SYSTEM SYNC REPLICA` on the lagging node |
| Rows duplicated in `demo.events` | `<internal_replication>true</internal_replication>` missing | Restore it in `<remote_servers>` |
| ClickHouse fails to start: permission denied on `/var/lib/clickhouse` | Named volume pre-created by an earlier root-run container | `docker compose down -v` then `up -d`; the image copies up 101:101 ownership on a fresh volume |
| `default` user cannot `CREATE USER` | `access_management` not enabled | `users.xml` must set `<access_management>1</access_management>` |
| Port already in use on `up` | Another project uses 8125/8124/9002/9001/9181/9182 | Change the **host-side** port only (left of `:`); keep the container-side port unchanged so the XML configs stay valid |
| Healthcheck `unhealthy` but Keeper is actually fine | `wget` missing / `/ready` not enabled | Confirm the `http_control` block exists in `keeper_config.xml`; fallback to `echo ruok \| nc -w 2 127.0.0.1 9181 \| grep -q imok` |
| Not sure what is actually running | — | `docker compose ps` for all three services; `curl -s --fail http://127.0.0.1:9182/ready` for Keeper; query `system.clusters` on ports 8125 / 8124 for the topology |
| Everything stopped after a `docker compose stop` | Expected — `stop` keeps containers but halts them | `docker compose start` brings the whole stack back, Keeper first (`service_healthy` gate) |
| `celltowers.cells_local` has one row fewer than expected (563,244) | ClickHouse ate row 1 as a CSV header | `SET input_format_csv_detect_header = 0` on the load |
| `celltowers.cells_geo` is empty | The MV was created after the bulk insert | Create the MV first; backfill with `INSERT INTO celltowers.cells_geo SELECT geohashEncode(lon, lat, 5), ... FROM celltowers.cells_local` |
| `celltowers.cells` count is double the local count | `<internal_replication>true</internal_replication>` missing, or both replicas were loaded directly | Restore the setting in `<remote_servers>`; load into `cells_local` on one node only |
| `INSERT` fails with a `UInt32` overflow on `cell_id` | `cell_id` declared too narrow | It must be `UInt64` — the max observed value is 39,637,519,387 |
| Towers land in the wrong hemisphere | `lon` and `lat` swapped | CSV order is `lon` **then** `lat` (columns 7 and 8); keep the explicit `INSERT` column list |
| `created_at` shows 1970 or a year in the far future | Timestamps parsed as milliseconds | `DateTime` takes epoch **seconds**; the export is already in seconds |
| The load finishes with no error but `cells_local` is empty | `--multiquery` was used, so stdin was read as a script rather than as INSERT data | Use `--queries-file /tmp/load.sql` and keep stdin for the CSV only |
| `CREATE TABLE` fails with `Replica ... already exists` after a `DROP TABLE` | The dropped table left orphaned replica metadata in Keeper; `DROP TABLE` only cleans the ZK path when the table actually exists | Remove the orphaned znodes with the Keeper client (`rmr /clickhouse/tables/01/celltowers/<table>/replicas/01`, confirmed with `y`) |
| Download returns an HTML page instead of a CSV | The API token is missing, invalid, or the daily per-file limit was hit | Confirm the token on the dashboard; an invalid token redirects to the download page. Each file can be downloaded twice per day — wait for the reset |
| `gunzip` fails with "not in gzip format" | The file is the error page, not the export | Re-download and verify with `file 310.csv.gz` — it must report `gzip compressed data` |
| The load fails on a column-count mismatch | The worldwide `cell_towers.csv` export has a header line; country exports do not | Use the MCC **310** country export, or delete the first line of the worldwide file before loading |
| A cell is in the OpenCellID API but missing from the CSV | Exports only contain cells observed in the last 18 months; the API reaches further back | Expected behaviour — the API serves older observations that the export omits |
| `tests/validate.sh` exits 1 with row-count failures | The `celltowers` data was never loaded | Run the [load steps](#loading-the-csv) first; the `data` group asserts the loaded rows |
| `tests/validate.sh` exits 1 with `cells_geo` empty | The MV was created after the bulk insert | Same fix as above — recreate the MV, then backfill the grid |
| `tests/validate.sh` exits 1 on `CREATE TABLE ... ON CLUSTER` | An orphaned probe znode from an interrupted run | `docker exec clickhouse-keeper clickhouse-keeper-client --host 127.0.0.1 --port 9181 -q "rmr /clickhouse/tables/01/validators"` |
| `tests/validate.sh` exits 1 on the failover group | `clickhouse-02` was already stopped by something else | `docker compose start clickhouse-02`; or run `tests/validate.sh --quick` to skip the disruptive groups |
| `clickhouse-keeper-client` says `Configuration file <cmd> doesn't exist` | The command was passed without `-q` | Use `-q "<command>"` — the client reads the first argument as a config path otherwise |

## Growing to 3 Keeper nodes (HA)

1. Add `clickhouse-keeper-02` and `clickhouse-keeper-03` services with `server_id` 2 and 3, each with
   its own named volume and `CLICKHOUSE_DATA_DIR`.
2. In **all three** `keeper_config.xml` files, list **all three** servers in `<raft_configuration>` — the
   topology must be byte-identical on every node.
3. Update the `<zookeeper>` block in **both** ClickHouse `config.xml` files to list all three keeper
   endpoints.
4. Keep the `server_id` ↔ `hostname` mapping stable for the life of the cluster.
5. Restart keepers, wait for quorum (`Mode: leader` on one, `Mode: follower` on the others), then
   restart ClickHouse.

## Adding a load-balancing proxy

Add a `ch-proxy` service on host port `8320` pointing at `clickhouse-01:9000` and `clickhouse-02:9000`,
then repoint clients. Not included here — direct per-node access was chosen so per-node behaviour stays
visible.

## Out of scope

TLS / certificates · authentication beyond the passwordless `default` user · backups / restore testing ·
production deployment (single Keeper SPOF, no quorum) · monitoring · ClickHouse Cloud compatibility ·
Keeper `/dashboard` and HTTP API beyond the `/ready` readiness endpoint.

## References

- Official 1S/2R recipe: https://github.com/ClickHouse/examples/tree/main/docker-compose-recipes/recipes/cluster_1S_2R
- Official 1-node + 1-Keeper recipe: https://github.com/ClickHouse/examples/tree/main/docker-compose-recipes/recipes/ch-1S_1K
- ClickHouse Keeper docs: https://clickhouse.com/docs/guides/oss/deployment-and-scaling/keeper
- Keeper HTTP API / `http_control`: https://clickhouse.com/docs/concepts/features/tools-and-utilities/clickhouse-keeper-http-api
- `zookeeper_*` server settings: https://clickhouse.com/docs/reference/settings/server-settings/settings/zookeeper
- Replicated + scaling guide: https://clickhouse.com/docs/guides/oss/deployment-and-scaling/examples/2-shards-2-replicas
- OpenCellID download page: https://opencellid.org/downloads/
- OpenCellID database format (CSV columns): https://docs.opencellid.org/docs/downloads/database-format
- OpenCellID download guide: https://docs.opencellid.org/docs/downloads/overview
- OpenCellID access & limits: https://docs.opencellid.org/docs/getting-started/access-and-limits
- OpenCellID license & attribution: https://docs.opencellid.org/docs/attribution

## Data attribution

The `celltowers` dataset in this lab is derived from **OpenCellID**, licensed under
[CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). If you share data derived from this
repo, credit OpenCellID and link to the source and license:

> Cell tower data from [OpenCellID](https://opencellid.org), licensed under
> [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).

See the [attribution guide](https://docs.opencellid.org/docs/attribution) for placement guidance and
the required credit formats.
