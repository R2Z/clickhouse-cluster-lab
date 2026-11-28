-- Bulk load of an OpenCellID CSV export into celltowers.cells_local.
--
-- The CSV is positional and has NO header row (14 columns):
--   radio,mcc,mnc,lac,cell,unit,lon,lat,range,samples,changeable,created,updated,averageSignal
--
-- Usage (from the repo root):
--
--   docker cp ~/Downloads/310.csv clickhouse-01:/tmp/310.csv
--   docker cp sql/load.sql       clickhouse-01:/tmp/load.sql
--   docker exec -i clickhouse-01 clickhouse-client --queries-file /tmp/load.sql < ~/Downloads/310.csv
--
-- Do NOT add --multiquery: it makes the client read stdin as a script rather
-- than as INSERT data, and the load then silently inserts nothing.

-- ClickHouse 23.1+ auto-detects CSV headers and would eat the first data row.
SET input_format_csv_detect_header = 0;
SET input_format_with_names_use_header = 0;

-- ClickHouse 26.2+ enables async insert by default; a single 45 MB batch gains
-- nothing from it and it obscures error attribution.
SET async_insert = 0;
SET wait_for_async_insert = 1;

SET input_format_parallel_parsing = 1;

-- Column list is explicit and must match the CSV order exactly.
INSERT INTO celltowers.cells_local
    (radio, mcc, mnc, lac, cell_id, unit, lon, lat, range_m, samples, changeable, created_at, updated_at, average_signal)
FORMAT CSV
