-- ============================================================================
-- 04_rolling_sensors_and_alerts.sql
-- Purpose: Compute 24-hour rolling sensor baselines, unify the 5-tier
--          operational alerting hierarchy (24h auto-clearing latch +
--          directional 3-sigma sensors), and create two Gold views for
--          Power BI:
--            1. gold_daily_machine_health : Daily fleet & sensor rollup
--            2. gold_hourly_alert_feed    : Actionable hourly drill-through
--                                           (Emergency, Critical, Warning)
-- ============================================================================

-- 1. Core Analytical View: Hourly Rolling Sensors & Unified 5-Tier Alerts (876,100 rows)
CREATE OR REPLACE VIEW vw_hourly_rolling_alerts AS
WITH hourly_errors AS (
    SELECT
        machine_id,
        event_ts AS reading_ts,
        BOOL_OR(error_id = 'error1') AS has_e1,
        BOOL_OR(error_id = 'error2') AS has_e2,
        BOOL_OR(error_id = 'error3') AS has_e3,
        BOOL_OR(error_id = 'error4') AS has_e4,
        BOOL_OR(error_id = 'error5') AS has_e5
    FROM fct_errors
    GROUP BY machine_id, event_ts
),
hourly_failures AS (
    SELECT
        machine_id,
        failure_ts AS reading_ts,
        TRUE AS had_failure
    FROM vw_failure_incidents
),
rolling_and_latch_state AS (
    SELECT
        t.reading_ts,
        t.date_key,
        t.machine_id,
        t.volt,
        t.rotate,
        t.pressure,
        t.vibration,
        t.peak_risk_z,
        t.max_abs_z,
        t.sensor_alert_level,
        COALESCE(f.had_failure, FALSE) AS had_failure,
        -- 24-hour rolling sensor averages per machine
        ROUND(AVG(t.volt) OVER w24, 2) AS volt_roll_24h,
        ROUND(AVG(t.rotate) OVER w24, 2) AS rotate_roll_24h,
        ROUND(AVG(t.pressure) OVER w24, 2) AS pressure_roll_24h,
        ROUND(AVG(t.vibration) OVER w24, 2) AS vibration_roll_24h,
        ROUND(AVG(t.peak_risk_z) OVER w24, 2) AS peak_risk_z_roll_24h,
        -- Causal last-seen timestamps for 24h active latch & failure auto-clear
        MAX(CASE WHEN COALESCE(e.has_e1, FALSE) THEN t.reading_ts END) OVER w_hist AS last_e1_ts,
        MAX(CASE WHEN COALESCE(e.has_e2, FALSE) THEN t.reading_ts END) OVER w_hist AS last_e2_ts,
        MAX(CASE WHEN COALESCE(e.has_e3, FALSE) THEN t.reading_ts END) OVER w_hist AS last_e3_ts,
        MAX(CASE WHEN COALESCE(e.has_e4, FALSE) THEN t.reading_ts END) OVER w_hist AS last_e4_ts,
        MAX(CASE WHEN COALESCE(e.has_e5, FALSE) THEN t.reading_ts END) OVER w_hist AS last_e5_ts,
        MAX(CASE WHEN COALESCE(f.had_failure, FALSE) THEN t.reading_ts END) OVER w_hist AS last_fail_ts
    FROM fct_telemetry AS t
    LEFT JOIN hourly_errors AS e
        ON t.machine_id = e.machine_id AND t.reading_ts = e.reading_ts
    LEFT JOIN hourly_failures AS f
        ON t.machine_id = f.machine_id AND t.reading_ts = f.reading_ts
    WINDOW
        w24 AS (
            PARTITION BY t.machine_id
            ORDER BY t.reading_ts
            ROWS BETWEEN 23 PRECEDING AND CURRENT ROW
        ),
        w_hist AS (
            PARTITION BY t.machine_id
            ORDER BY t.reading_ts
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        )
),
latch_flags AS (
    SELECT
        *,
        (last_e1_ts IS NOT NULL AND DATE_DIFF('hour', last_e1_ts, reading_ts) <= 24
            AND (last_fail_ts IS NULL OR last_e1_ts > last_fail_ts)) AS e1_latch,
        (last_e2_ts IS NOT NULL AND DATE_DIFF('hour', last_e2_ts, reading_ts) <= 24
            AND (last_fail_ts IS NULL OR last_e2_ts > last_fail_ts)) AS e2_latch,
        (last_e3_ts IS NOT NULL AND DATE_DIFF('hour', last_e3_ts, reading_ts) <= 24
            AND (last_fail_ts IS NULL OR last_e3_ts > last_fail_ts)) AS e3_latch,
        (last_e4_ts IS NOT NULL AND DATE_DIFF('hour', last_e4_ts, reading_ts) <= 24
            AND (last_fail_ts IS NULL OR last_e4_ts > last_fail_ts)) AS e4_latch,
        (last_e5_ts IS NOT NULL AND DATE_DIFF('hour', last_e5_ts, reading_ts) <= 24
            AND (last_fail_ts IS NULL OR last_e5_ts > last_fail_ts)) AS e5_latch
    FROM rolling_and_latch_state
),
classified_tiers AS (
    SELECT
        reading_ts,
        date_key,
        machine_id,
        volt,
        rotate,
        pressure,
        vibration,
        volt_roll_24h,
        rotate_roll_24h,
        pressure_roll_24h,
        vibration_roll_24h,
        peak_risk_z,
        peak_risk_z_roll_24h,
        max_abs_z,
        had_failure,
        CASE
            WHEN e2_latch AND e3_latch THEN 'Emergency'
            WHEN e5_latch OR sensor_alert_level = 'Critical' THEN 'Critical'
            WHEN e1_latch OR e4_latch THEN 'Warning'
            WHEN sensor_alert_level = 'Warning' THEN 'Monitor'
            ELSE 'Normal'
        END AS alert_tier,
        CASE
            WHEN e2_latch AND e3_latch THEN 1
            WHEN e5_latch OR sensor_alert_level = 'Critical' THEN 2
            WHEN e1_latch OR e4_latch THEN 3
            WHEN sensor_alert_level = 'Warning' THEN 4
            ELSE 5
        END AS alert_severity_rank,
        (e2_latch AND e3_latch) OR e5_latch OR (sensor_alert_level = 'Critical') AS requires_summon,
        CASE
            WHEN e2_latch AND e3_latch THEN 'Summon - Immediate Dispatch'
            WHEN e5_latch OR sensor_alert_level = 'Critical' THEN 'Summon - Priority Intervention'
            WHEN e1_latch OR e4_latch THEN 'Display Only - Engineer Discretion'
            WHEN sensor_alert_level = 'Warning' THEN 'Passive Monitoring'
            ELSE 'No Action'
        END AS dispatch_action,
        CASE
            WHEN e2_latch AND e3_latch THEN 'error2 + error3 (comp2 risk)'
            WHEN e5_latch AND sensor_alert_level = 'Critical' THEN 'error5 + 3-Sigma Sensor'
            WHEN e5_latch THEN 'error5 (comp4 risk)'
            WHEN sensor_alert_level = 'Critical' THEN 'Directional 3-Sigma Sensor'
            WHEN e1_latch AND e4_latch THEN 'error1 + error4 (comp1/comp3 risk)'
            WHEN e1_latch THEN 'error1 (comp1 risk)'
            WHEN e4_latch THEN 'error4 (comp3 risk)'
            WHEN sensor_alert_level = 'Warning' THEN 'Sensor Drift (|z| > 2.0)'
            ELSE 'Baseline'
        END AS primary_trigger
    FROM latch_flags
)
SELECT
    *,
    CASE
        WHEN alert_tier = 'Normal' THEN FALSE
        WHEN COALESCE(
            LAG(alert_severity_rank) OVER (PARTITION BY machine_id ORDER BY reading_ts),
            5
        ) > alert_severity_rank THEN TRUE
        ELSE FALSE
    END AS is_new_alert_start
FROM classified_tiers;

-- 2. Gold View: Actionable Hourly Alert Feed (Emergency, Critical, Warning drill-through)
CREATE OR REPLACE VIEW gold_hourly_alert_feed AS
SELECT
    reading_ts,
    date_key,
    machine_id,
    alert_tier,
    alert_severity_rank,
    requires_summon,
    dispatch_action,
    primary_trigger,
    is_new_alert_start,
    volt,
    rotate,
    pressure,
    vibration,
    volt_roll_24h,
    rotate_roll_24h,
    pressure_roll_24h,
    vibration_roll_24h,
    peak_risk_z,
    peak_risk_z_roll_24h,
    max_abs_z,
    had_failure
FROM vw_hourly_rolling_alerts
WHERE alert_tier IN ('Emergency', 'Critical', 'Warning');

-- 3. Gold View: Daily Machine Health & Rolling Sensor Rollup (100 machines x 366 days)
CREATE OR REPLACE VIEW gold_daily_machine_health AS
SELECT
    date_key,
    machine_id,
    COUNT(*) AS observed_hours,
    ROUND(AVG(volt_roll_24h), 2) AS avg_volt_roll_24h,
    ROUND(AVG(rotate_roll_24h), 2) AS avg_rotate_roll_24h,
    ROUND(AVG(pressure_roll_24h), 2) AS avg_pressure_roll_24h,
    ROUND(AVG(vibration_roll_24h), 2) AS avg_vibration_roll_24h,
    ROUND(MAX(peak_risk_z), 2) AS max_peak_risk_z,
    ROUND(MAX(max_abs_z), 2) AS max_abs_z,
    MIN(alert_severity_rank) AS worst_severity_rank,
    CASE MIN(alert_severity_rank)
        WHEN 1 THEN 'Emergency'
        WHEN 2 THEN 'Critical'
        WHEN 3 THEN 'Warning'
        WHEN 4 THEN 'Monitor'
        ELSE 'Normal'
    END AS worst_daily_alert_tier,
    BOOL_OR(requires_summon) AS had_summon_alert,
    COUNT(*) FILTER (WHERE alert_tier = 'Emergency') AS emergency_hours,
    COUNT(*) FILTER (WHERE alert_tier = 'Critical') AS critical_hours,
    COUNT(*) FILTER (WHERE alert_tier = 'Warning') AS warning_hours,
    COUNT(*) FILTER (WHERE alert_tier = 'Monitor') AS monitor_hours,
    COUNT(*) FILTER (WHERE alert_tier = 'Normal') AS normal_hours,
    COUNT(*) FILTER (WHERE requires_summon) AS summon_hours,
    COUNT(*) FILTER (WHERE requires_summon AND is_new_alert_start) AS new_summon_episodes,
    COUNT(*) FILTER (WHERE alert_tier = 'Warning' AND is_new_alert_start) AS new_warning_episodes,
    COUNT(*) FILTER (WHERE had_failure) AS downtime_incidents
FROM vw_hourly_rolling_alerts
GROUP BY date_key, machine_id;
