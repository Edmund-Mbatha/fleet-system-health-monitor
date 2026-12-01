-- ============================================================================
-- 02_mtbf_reliability_views.sql
-- Purpose: Deduplicate breakdowns to system downtime incidents, compute
--          dual MTBF metrics (LAG elapsed interval + operating-hours ratio),
--          and build machine-level and model-level reliability views.
-- ============================================================================

-- 1. Intermediate View: System Downtime Incidents (grain: 1 row per machine + failure timestamp)
CREATE OR REPLACE VIEW vw_failure_incidents AS
WITH deduplicated_incidents AS (
    SELECT
        machine_id,
        failure_ts,
        date_key,
        COUNT(*) AS components_failed_in_incident,
        STRING_AGG(component_id, ', ' ORDER BY component_id) AS failed_components
    FROM fct_failures
    GROUP BY machine_id, failure_ts, date_key
),
incident_intervals AS (
    SELECT
        machine_id,
        failure_ts,
        date_key,
        components_failed_in_incident,
        failed_components,
        LAG(failure_ts) OVER (
            PARTITION BY machine_id
            ORDER BY failure_ts
        ) AS prev_incident_ts
    FROM deduplicated_incidents
)
SELECT
    machine_id,
    failure_ts,
    date_key,
    components_failed_in_incident,
    failed_components,
    prev_incident_ts,
    DATE_DIFF('hour', prev_incident_ts, failure_ts) AS hours_since_prev_incident
FROM incident_intervals;

-- 2. Gold View: Machine-Level Reliability Scorecard (grain: 1 row per machine, all 100 units)
CREATE OR REPLACE VIEW gold_machine_reliability AS
WITH telem_hours AS (
    SELECT
        machine_id,
        COUNT(*) AS total_operating_hours
    FROM fct_telemetry
    GROUP BY machine_id
),
incident_stats AS (
    SELECT
        machine_id,
        COUNT(*) AS downtime_incidents,
        SUM(components_failed_in_incident) AS total_component_failures,
        SUM(CASE WHEN components_failed_in_incident > 1 THEN 1 ELSE 0 END) AS multi_comp_incidents,
        ROUND(AVG(hours_since_prev_incident), 1) AS mtbf_lag_hours
    FROM vw_failure_incidents
    GROUP BY machine_id
),
comp3_stats AS (
    SELECT
        machine_id,
        COUNT(*) AS comp3_failures
    FROM fct_failures
    WHERE component_id = 'comp3'
    GROUP BY machine_id
),
error_stats AS (
    SELECT
        machine_id,
        COUNT(*) AS errors_2015
    FROM fct_errors
    GROUP BY machine_id
),
maint_stats AS (
    SELECT
        machine_id,
        COUNT(*) AS maint_2015_total,
        COUNT(*) FILTER (WHERE maint_type = 'Preventive') AS maint_preventive_2015,
        COUNT(*) FILTER (WHERE maint_type = 'Reactive') AS maint_reactive_2015
    FROM fct_maintenance
    WHERE is_in_telemetry_window = TRUE
    GROUP BY machine_id
)
SELECT
    m.machine_id,
    m.model,
    m.age,
    t.total_operating_hours,
    COALESCE(i.downtime_incidents, 0) AS downtime_incidents,
    COALESCE(i.total_component_failures, 0) AS total_component_failures,
    COALESCE(i.multi_comp_incidents, 0) AS multi_comp_incidents,
    COALESCE(c3.comp3_failures, 0) AS comp3_failures,
    i.mtbf_lag_hours,
    ROUND(t.total_operating_hours * 1.0 / NULLIF(COALESCE(i.downtime_incidents, 0), 0), 1) AS mtbf_operating_hours,
    CASE
        WHEN COALESCE(i.downtime_incidents, 0) = 0 THEN '0 Incidents (No Failures)'
        WHEN i.downtime_incidents = 1 THEN '1 Incident (No LAG Interval)'
        ELSE '2+ Incidents (Full MTBF)'
    END AS mtbf_status,
    COALESCE(e.errors_2015, 0) AS errors_2015,
    COALESCE(mt.maint_2015_total, 0) AS maint_2015_total,
    COALESCE(mt.maint_preventive_2015, 0) AS maint_preventive_2015,
    COALESCE(mt.maint_reactive_2015, 0) AS maint_reactive_2015,
    ROUND(COALESCE(mt.maint_preventive_2015, 0) * 100.0 / NULLIF(mt.maint_2015_total, 0), 1) AS preventive_maint_pct
FROM dim_machines AS m
LEFT JOIN telem_hours AS t ON m.machine_id = t.machine_id
LEFT JOIN incident_stats AS i ON m.machine_id = i.machine_id
LEFT JOIN comp3_stats AS c3 ON m.machine_id = c3.machine_id
LEFT JOIN error_stats AS e ON m.machine_id = e.machine_id
LEFT JOIN maint_stats AS mt ON m.machine_id = mt.machine_id;

-- 3. Gold View: Hardware Model Reliability Rollup (grain: 1 row per hardware model)
CREATE OR REPLACE VIEW gold_model_reliability AS
SELECT
    model,
    COUNT(*) AS machine_count,
    ROUND(AVG(age), 1) AS avg_age,
    SUM(total_operating_hours) AS fleet_operating_hours,
    SUM(downtime_incidents) AS total_incidents,
    SUM(total_component_failures) AS total_component_failures,
    SUM(comp3_failures) AS comp3_failures,
    ROUND(SUM(downtime_incidents) * 1.0 / COUNT(*), 2) AS incidents_per_machine,
    ROUND(SUM(total_operating_hours) * 1.0 / NULLIF(SUM(downtime_incidents), 0), 1) AS model_mtbf_operating_hours,
    ROUND(AVG(mtbf_lag_hours), 1) AS avg_machine_mtbf_lag_hours,
    ROUND(SUM(maint_preventive_2015) * 100.0 / NULLIF(SUM(maint_2015_total), 0), 1) AS preventive_maint_pct
FROM gold_machine_reliability
GROUP BY model
ORDER BY model_mtbf_operating_hours ASC;
