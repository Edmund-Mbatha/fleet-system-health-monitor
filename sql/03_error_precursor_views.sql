-- ============================================================================
-- 03_error_precursor_views.sql
-- Purpose: Build two focused Gold precursor views for Power BI:
--   1. gold_error_precursor_ranking : Precision-ranked error-to-component map
--   2. gold_error_pattern_lift      : Mutually exclusive solo vs. paired lift
-- ============================================================================

-- 1. Gold View: Error-to-Component Precursor Ranking (grain: 20 rows = 4 components x 5 errors)
CREATE OR REPLACE VIEW gold_error_precursor_ranking AS
WITH error_totals AS (
    SELECT
        error_id,
        COUNT(*) AS total_error_events
    FROM fct_errors
    GROUP BY error_id
),
comp_totals AS (
    SELECT
        component_id,
        COUNT(*) AS total_comp_failures
    FROM fct_failures
    GROUP BY component_id
),
paired_events AS (
    SELECT
        e.machine_id,
        e.event_ts,
        e.error_id,
        f.failure_ts,
        f.component_id,
        DATE_DIFF('hour', e.event_ts, f.failure_ts) AS lead_hours
    FROM fct_errors AS e
    INNER JOIN fct_failures AS f
        ON e.machine_id = f.machine_id
       AND DATE_DIFF('hour', e.event_ts, f.failure_ts) BETWEEN 1 AND 24
),
-- Count unique error occurrences followed by that component failing within 1-24h (for Precision)
error_hits AS (
    SELECT
        component_id,
        error_id,
        COUNT(*) AS error_events_followed_by_fail
    FROM (
        SELECT DISTINCT component_id, error_id, machine_id, event_ts
        FROM paired_events
    )
    GROUP BY component_id, error_id
),
-- Count unique component failures preceded by that error within 1-24h (for Recall)
failure_hits AS (
    SELECT
        component_id,
        error_id,
        COUNT(*) AS unique_failures_preceded
    FROM (
        SELECT DISTINCT component_id, error_id, machine_id, failure_ts
        FROM paired_events
    )
    GROUP BY component_id, error_id
),
lead_stats AS (
    SELECT
        component_id,
        error_id,
        ROUND(AVG(lead_hours), 1) AS avg_lead_time_hours
    FROM paired_events
    GROUP BY component_id, error_id
),
precursor_metrics AS (
    SELECT
        c.component_id,
        e.error_id,
        e.total_error_events,
        COALESCE(eh.error_events_followed_by_fail, 0) AS error_events_followed_by_fail,
        ROUND(
            COALESCE(eh.error_events_followed_by_fail, 0) * 100.0 / e.total_error_events,
            2
        ) AS conversion_rate_pct,
        c.total_comp_failures,
        COALESCE(fh.unique_failures_preceded, 0) AS unique_failures_preceded,
        ROUND(
            COALESCE(fh.unique_failures_preceded, 0) * 100.0 / c.total_comp_failures,
            1
        ) AS failure_coverage_pct,
        ls.avg_lead_time_hours
    FROM comp_totals AS c
    CROSS JOIN error_totals AS e
    LEFT JOIN error_hits AS eh
        ON c.component_id = eh.component_id
       AND e.error_id = eh.error_id
    LEFT JOIN failure_hits AS fh
        ON c.component_id = fh.component_id
       AND e.error_id = fh.error_id
    LEFT JOIN lead_stats AS ls
        ON c.component_id = ls.component_id
       AND e.error_id = ls.error_id
)
SELECT
    component_id,
    RANK() OVER (
        PARTITION BY component_id
        ORDER BY conversion_rate_pct DESC, error_events_followed_by_fail DESC
    ) AS precision_rank,
    error_id,
    total_error_events,
    error_events_followed_by_fail,
    conversion_rate_pct,
    total_comp_failures,
    unique_failures_preceded,
    failure_coverage_pct,
    avg_lead_time_hours
FROM precursor_metrics
ORDER BY component_id, precision_rank;

-- 2. Gold View: Solo vs. Paired Pattern Lift (grain: mutually exclusive buckets summing to all 3,919 errors)
CREATE OR REPLACE VIEW gold_error_pattern_lift AS
WITH fleet_baseline AS (
    -- Dynamically compute fleet baseline: % of all 876,100 hours falling 1-24h before any failure incident
    WITH pre_fail_hours AS (
        SELECT DISTINCT
            t.machine_id,
            t.reading_ts
        FROM fct_telemetry AS t
        INNER JOIN vw_failure_incidents AS f
            ON t.machine_id = f.machine_id
           AND t.reading_ts >= f.failure_ts - INTERVAL 24 HOUR
           AND t.reading_ts < f.failure_ts
    )
    SELECT
        ROUND(COUNT(*) * 100.0 / (SELECT COUNT(*) FROM fct_telemetry), 2) AS baseline_24h_fail_pct
    FROM pre_fail_hours
),
error_context AS (
    SELECT
        e.machine_id,
        e.event_ts,
        e.error_id,
        EXISTS (
            SELECT 1
            FROM fct_errors AS p
            WHERE p.machine_id = e.machine_id
              AND p.error_id <> e.error_id
              AND ABS(DATE_DIFF('hour', e.event_ts, p.event_ts)) <= 24
        ) AS has_any_partner_24h,
        EXISTS (
            SELECT 1
            FROM fct_errors AS p
            WHERE p.machine_id = e.machine_id
              AND p.error_id = CASE
                    WHEN e.error_id = 'error2' THEN 'error3'
                    WHEN e.error_id = 'error3' THEN 'error2'
                    ELSE '__none__'
                  END
              AND ABS(DATE_DIFF('hour', e.event_ts, p.event_ts)) <= 24
        ) AS has_e23_partner_24h,
        EXISTS (
            SELECT 1
            FROM fct_failures AS f
            WHERE f.machine_id = e.machine_id
              AND f.component_id = 'comp2'
              AND DATE_DIFF('hour', e.event_ts, f.failure_ts) BETWEEN 1 AND 24
        ) AS comp2_fail_24h,
        EXISTS (
            SELECT 1
            FROM fct_failures AS f
            WHERE f.machine_id = e.machine_id
              AND DATE_DIFF('hour', e.event_ts, f.failure_ts) BETWEEN 1 AND 24
        ) AS any_fail_24h
    FROM fct_errors AS e
),
classified_errors AS (
    SELECT
        error_id,
        CASE
            WHEN error_id IN ('error2', 'error3') AND has_e23_partner_24h THEN 'Paired (error2 + error3)'
            WHEN error_id IN ('error2', 'error3') AND has_any_partner_24h THEN 'Co-occurring (Other Error)'
            WHEN has_any_partner_24h THEN 'Co-occurring (2+ Types)'
            ELSE 'Solo (Isolated)'
        END AS pattern_category,
        comp2_fail_24h,
        any_fail_24h
    FROM error_context
),
pattern_metrics AS (
    SELECT
        c.error_id,
        c.pattern_category,
        COUNT(*) AS total_error_events,
        ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 1) AS pct_of_all_errors,
        COUNT(*) FILTER (WHERE c.any_fail_24h) AS events_followed_by_fail_24h,
        ROUND(COUNT(*) FILTER (WHERE c.any_fail_24h) * 100.0 / COUNT(*), 1) AS any_fail_conversion_pct,
        ROUND(COUNT(*) FILTER (WHERE c.comp2_fail_24h) * 100.0 / COUNT(*), 1) AS comp2_fail_conversion_pct,
        b.baseline_24h_fail_pct,
        ROUND(
            (COUNT(*) FILTER (WHERE c.any_fail_24h) * 100.0 / COUNT(*)) / NULLIF(b.baseline_24h_fail_pct, 0),
            1
        ) AS risk_lift_vs_baseline
    FROM classified_errors AS c
    CROSS JOIN fleet_baseline AS b
    GROUP BY c.error_id, c.pattern_category, b.baseline_24h_fail_pct
)
SELECT
    RANK() OVER (
        ORDER BY any_fail_conversion_pct DESC, total_error_events DESC
    ) AS overall_risk_rank,
    error_id,
    pattern_category,
    total_error_events,
    pct_of_all_errors,
    events_followed_by_fail_24h,
    any_fail_conversion_pct,
    comp2_fail_conversion_pct,
    baseline_24h_fail_pct,
    risk_lift_vs_baseline
FROM pattern_metrics
ORDER BY overall_risk_rank;
