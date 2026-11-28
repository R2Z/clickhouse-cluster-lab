-- Cell towers: OpenCellID cell-level data (MCC 310 / USA).
--
-- Apply to ONE node only; ON CLUSTER ch_cluster propagates to the peer:
--   docker exec -i clickhouse-01 clickhouse-client --multiquery < sql/schema.sql
--
-- Statement order is load-bearing: cells_geo_mv must exist before the bulk
-- insert into cells_local, otherwise the geo grid stays empty.

CREATE DATABASE IF NOT EXISTS celltowers ON CLUSTER ch_cluster;

-- The real data. ReplicatedMergeTree: each node holds a complete copy.
CREATE TABLE IF NOT EXISTS celltowers.cells_local ON CLUSTER ch_cluster
(
    radio           LowCardinality(String),
    mcc             UInt16,
    mnc             UInt16,
    lac             UInt32,
    cell_id         UInt64,
    unit            Int32,
    lon             Float64,
    lat             Float64,
    range_m         UInt32,
    samples         UInt32,
    changeable      UInt8,
    created_at      DateTime,
    updated_at      DateTime,
    average_signal  Int32
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/celltowers/cells_local', '{replica}')
PARTITION BY mcc
ORDER BY (mcc, mnc, radio, lac, cell_id);

-- Stable API surface. With 1 shard this is a pass-through; with 2+ shards the
-- sharding key keeps every cell co-located on one shard.
CREATE TABLE IF NOT EXISTS celltowers.cells ON CLUSTER ch_cluster
AS celltowers.cells_local
ENGINE = Distributed('ch_cluster', 'celltowers', 'cells_local', cityHash64(mcc, mnc, radio, lac, cell_id));

-- Geo grid for bounding-box search (geohash precision 5 ~ 4.9 km cells).
CREATE TABLE IF NOT EXISTS celltowers.cells_geo ON CLUSTER ch_cluster
(
    geohash  FixedString(5),
    lon      Float64,
    lat      Float64,
    radio    LowCardinality(String),
    mnc      UInt16,
    lac      UInt32,
    cell_id  UInt64
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/celltowers/cells_geo', '{replica}')
ORDER BY geohash;

-- Populating MV: rows appear in cells_geo only for data inserted after this
-- exists. Backfill if needed: INSERT INTO cells_geo SELECT ... FROM cells_local.
CREATE MATERIALIZED VIEW IF NOT EXISTS celltowers.cells_geo_mv ON CLUSTER ch_cluster
TO celltowers.cells_geo
AS
SELECT
    geohashEncode(lon, lat, 5) AS geohash,
    lon, lat, radio, mnc, lac, cell_id
FROM celltowers.cells_local;
