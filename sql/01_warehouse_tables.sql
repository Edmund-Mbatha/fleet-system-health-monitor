-- ============================================================================
-- 01_warehouse_tables.sql
-- Purpose: Build the Galaxy Schema base layer (3 Dimensions + 4 Fact Tables)
--          from Phase 1 staged Parquet outputs.
-- ============================================================================

-- 1. Dimension: Master Machine Registry (100 physical assets)
CREATE OR REPLACE TABLE dim_machines AS
SELECT
    machineID AS machine_id,
    model,
    age
FROM read_parquet('staging/machines_staged.parquet');

-- 2. Dimension: Hardware Components (shared across failures and maintenance)
CREATE OR REPLACE TABLE dim_components AS
SELECT DISTINCT
    comp AS component_id
FROM read_parquet('staging/maint_staged.parquet')
ORDER BY component_id;

-- 3. Dimension: Calendar Date Table (covers 2014-06-01 maint start through 2016-01-01)
CREATE OR REPLACE TABLE dim_date AS
SELECT
    CAST(d AS DATE) AS date_key,
    EXTRACT(YEAR FROM d) AS year,
    EXTRACT(QUARTER FROM d) AS quarter,
    EXTRACT(MONTH FROM d) AS month_num,
    strftime(d, '%B') AS month_name,
    EXTRACT(ISODOW FROM d) AS day_of_week_num,
    strftime(d, '%A') AS day_name,
    EXTRACT(ISODOW FROM d) IN (6, 7) AS is_weekend,
    CAST(d AS DATE) >= DATE '2015-01-01' AS is_telemetry_window_date
FROM generate_series(DATE '2014-06-01', DATE '2016-01-01', INTERVAL 1 DAY) AS t(d);

-- 4. Fact: Hourly Telemetry & Phase 1 Sensor Z-Scores (grain: 1 row per machine-hour)
CREATE OR REPLACE TABLE fct_telemetry AS
SELECT
    datetime AS reading_ts,
    CAST(datetime AS DATE) AS date_key,
    machineID AS machine_id,
    volt,
    rotate,
    pressure,
    vibration,
    volt_zscore,
    rotate_zscore,
    pressure_zscore,
    vibration_zscore,
    peak_risk_z,
    max_abs_z,
    sensor_alert_level
FROM read_parquet('staging/telemetry_staged.parquet');

-- 5. Fact: Diagnostic Warning Events (grain: 1 row per warning event)
CREATE OR REPLACE TABLE fct_errors AS
SELECT
    datetime AS event_ts,
    CAST(datetime AS DATE) AS date_key,
    machineID AS machine_id,
    errorID AS error_id
FROM read_parquet('staging/errors_staged.parquet');

-- 6. Fact: Hardware Breakdown Events (grain: 1 row per component failure)
CREATE OR REPLACE TABLE fct_failures AS
SELECT
    datetime AS failure_ts,
    CAST(datetime AS DATE) AS date_key,
    machineID AS machine_id,
    failure AS component_id
FROM read_parquet('staging/failures_staged.parquet');

-- 7. Fact: Maintenance Service Logs (classified as Reactive, Preventive, or Pre-2015 Historical)
CREATE OR REPLACE TABLE fct_maintenance AS
SELECT
    m.datetime AS maint_ts,
    CAST(m.datetime AS DATE) AS date_key,
    m.machineID AS machine_id,
    m.comp AS component_id,
    m.is_in_telemetry_window,
    CASE
        WHEN m.is_in_telemetry_window = FALSE THEN 'Historical (Pre-2015)'
        WHEN f.machine_id IS NOT NULL THEN 'Reactive'
        ELSE 'Preventive'
    END AS maint_type
FROM read_parquet('staging/maint_staged.parquet') AS m
LEFT JOIN fct_failures AS f
    ON m.machineID = f.machine_id
   AND m.datetime = f.failure_ts
   AND m.comp = f.component_id;
