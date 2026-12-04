# Fleet & Hardware System Health Monitor

An end-to-end Business Intelligence and reliability analytics solution transforming **876,100 hourly telemetry logs** across **100 industrial assets** into an executive reliability scorecard and a calibrated early-warning alerting system.

**Tech Stack:** Python (Pandas, NumPy) | DuckDB SQL | Apache Parquet | Power BI Desktop (Galaxy Schema, DAX) | GitHub Feature-Branch Workflow

---

## Executive Summary & Business Problem

Industrial hardware fleets face two competing operational risks: **unplanned downtime** from cascading component failures and **operator alert fatigue** from noisy sensor thresholds.

This project ingests one full year of continuous hourly sensor telemetry, error logs, component failure records, and service histories (Microsoft Azure Predictive Maintenance dataset) to answer three leadership questions:

1. **Where is reliability breaking down?** Which hardware models, components, and individual assets drive disproportionate downtime?
2. **Which signals can engineering trust?** Which diagnostic error codes and sensor breaches reliably precede a breakdown within 24 hours?
3. **How do we reduce alert fatigue?** How should dispatch thresholds be tiered and debounced so maintenance teams respond to real risks rather than transient noise?

---

## Key Operational Findings

| Metric / Finding | Verified Result | Operational Implication |
| :--- | :--- | :--- |
| **Fleet Reliability Baseline** | **1,218.5 hrs** Weighted MTBF across **719** downtime incidents (**74.3%** preventive maintenance) | Establishes the fleet benchmark across 100 assets (including 2 zero-failure units: Machines 6 and 77). |
| **Hardware Durability Gap** | `model1` (**801.0h** MTBF, 60.5% PM) and `model2` (**930.9h** MTBF, 66.0% PM) lag `model3` (**1,446.4h**) and `model4` (**1,630.0h**) | **`comp3` failures** account for **36.0%–37.5%** of breakdowns on `model1`/`model2` (131 failures) vs. **0** on `model3`/`model4` despite active servicing across all models. |
| **Asset-Level Triage** | **9 of the 10** lowest-MTBF assets belong to `model1` and `model2`, led by **Machine 99** (**461.1h** MTBF, 19 incidents, 40.0% PM) | Enables targeted preventive overhaul rather than blanket fleet servicing. |
| **Compound vs. Isolated Error Risk** | Paired **`error2 + error3`** carries a **46.7x** 24-hour failure risk lift (**91.5%** conversion vs. 1.96% baseline); isolated `error2` or `error3` converts at **0.0%** | **1,106** standalone `error2`/`error3` logs (**28.2%** of all error traffic) are pure noise and should be suppressed unless paired. |
| **Pre-Failure Early-Warning Coverage** | Primary error precursors average **23.7–24.0h** advance lead time, covering **95.8%–98.8%** of breakdowns | Replacing exact-hour matching with a causal 24h auto-clearing latch raised 1h pre-failure visibility from **12.4%–12.8%** to **64.7%** (mandatory summons) and **98.5%** (including warnings). |
| **V2 Alert Tuning Target** | Directional 3-sigma sensor spikes generate **11,396 episodes** (~31.2/day) averaging **~1.2 hrs**, vs. **585** diagnostic summon episodes/year (~1.6/day) | Implementing a **2-consecutive-hour debounce rule** on sensor spikes is the highest-leverage V2 lever to eliminate pager fatigue. |

---

## Dashboard Showcase

### Page 1: Executive Fleet Health Scorecard
Monitors fleet-wide reliability KPIs, hardware model degradation, component failure concentration, monthly incident trends, and an interactive Bottom-10 Asset Watchlist for immediate cross-filtering.

![Executive Fleet Health Scorecard](powerbi/dashboard_screenshots/page1_executive_fleet_health.png)

### Page 2: Engineering Alert Operations
Evaluates early-warning signal precision, 24-hour failure risk lift by error pattern, priority alert quadrants (conversion vs. coverage), and operational workload by trigger to guide alert threshold tuning.

![Engineering Alert Operations](powerbi/dashboard_screenshots/page2_engineering_alert_operations.png)

---

## Data Architecture & Pipeline

The pipeline follows a modular medallion workflow engineered for analytical integrity and fast BI Import-mode performance:

```text
Raw CSV Logs (5 tables, ~80.4 MB)
       |
       v
[Phase 1: Python / Colab]  --> Data integrity audit (0 nulls, 0 dupes, 0 orphan keys)
                           --> Per-model directional Z-score calibration
                           --> Staged Parquet files
       |
       v
[Phase 2: DuckDB SQL]      --> Galaxy Schema (3 Dimensions + 4 Fact Tables)
                           --> Deduplicated downtime incidents & dual MTBF views
                           --> Causal 24h auto-clearing alert latch & episode tracking
                           --> 12 Gold Parquet tables (4.81 MB total)
       |
       v
[Phase 3: Power BI Desktop]--> Galaxy Semantic Model (14 active/inactive relationships)
                           --> Modular DAX _Measures (01_Reliability, 02_Maintenance, 03_Alerting)
                           --> 1:1 QA Reconciliation tab + 2-Page Executive/Engineering Report
```

### Gold Analytics Layer (12 Parquet Tables — 4.81 MB)
* **Dimensions (3):** `dim_machines` (100 rows), `dim_components` (4 rows), `dim_date` (580 rows)
* **Event Facts (3):** `fct_failures` (761 rows), `fct_maintenance` (3,286 rows), `gold_failure_incidents` (719 rows)
* **Pre-Aggregated Analytical Tables (6):** `gold_machine_reliability`, `gold_model_reliability`, `gold_error_precursor_ranking`, `gold_error_pattern_lift`, `gold_daily_machine_health` (36,600 rows), `gold_hourly_alert_feed` (67,543 rows)

---

## Key Engineering & BI Design Decisions

* **Galaxy Schema & Zero-Fan-Out Discipline:** Same-hour multi-event collisions exist across raw error (577 rows), failure (84 rows), and maintenance (1,514 rows) logs. Separating facts at their native grain and pre-aggregating inside SQL CTEs prevented many-to-many join inflation.
* **Weighted Operating-Hours MTBF vs. Unweighted LAG():** Fleet rollups use `SUM(operating_hours) / SUM(downtime_incidents)` rather than averaging per-machine `LAG()` intervals. On `model4`, weighted MTBF is **1,630.0h** vs. **2,196.7h** unweighted—preserving zero-failure assets (Machines 6 and 77) in the numerator and preventing sparse-failure outliers from skewing executive KPIs.
* **Directional Per-Model Sensor Thresholds:** Empirical failure-rate auditing proved that sensor failure risk is one-sided (`volt > +3`, `rotate < -3`, `pressure > +3`, `vibration > +3`). Switching from two-sided `|z| > 3.0` to directional `peak_risk_z > 3.0` eliminated **2,981 non-risk Critical alert hours** (a **16.7%** noise reduction).
* **Causal 24-Hour Auto-Clearing Latch & Episode Detection:** Exact-hour error matching missed ~87% of breakdowns one hour prior to failure because warnings typically fire ~24 hours early. Pairing a causal 24-hour latch (auto-cleared upon breakdown) with `LAG()` episode start detection (`is_new_alert_start`) separates active alert hours (**67,543**) from distinct episodes (**13,479**) without 24x KPI inflation.
* **Executive Visual Refinement:**
  * Replaced a precursor lookup Matrix with a **4-quadrant Scatter Chart** to display conversion reliability, failure coverage, volume, and native lead-time tooltips simultaneously.
  * Upgraded the Alert Workload breakdown from a 6-column table to a **Line and Clustered Column Combo Chart** so high-volume, short-duration 3-sigma spikes visually contrast against sustained Emergency/Warning incidents.
  * Consolidated paired `error2 + error3` into a single emergency indicator on the Risk Lift chart after verifying the 0.7x event-grain variance (`46.7x` vs. `46.0x`) stemmed from offset 24h lookahead windows rather than distinct operational behavior.

---

## Repository Structure

```text
fleet-system-health-monitor/
|-- notebooks/
|   |-- 01_log_extraction_and_eda.ipynb      # Phase 1: Integrity audit & directional Z-score calibration
|   |-- 02_sql_analytics_views.ipynb         # Phase 2: DuckDB pipeline runner, QA checks & Gold exports
|-- sql/
|   |-- 01_warehouse_tables.sql              # Galaxy base layer (3 dimensions + 4 fact tables)
|   |-- 02_mtbf_reliability_views.sql        # Deduplicated downtime incidents & dual MTBF scorecards
|   |-- 03_error_precursor_views.sql         # Precision-ranked precursors & mutually exclusive lift
|   |-- 04_rolling_sensors_and_alerts.sql    # 24h rolling baselines, causal latch & 5-tier alerting
|-- powerbi/
|   |-- fleet_system_health_monitor.pbix     # Power BI model, DAX measures, QA tab & 2-page report
|   |-- dashboard_screenshots/
|       |-- page1_executive_fleet_health.png
|       |-- page2_engineering_alert_operations.png
|-- .gitignore                               # Excludes raw CSVs, staging/gold Parquet & DuckDB files
|-- README.md
```

---

## How to Inspect & Reproduce

* **Explore the Dashboard Immediately (No Setup Required):** Download the `.pbix` file from `powerbi/` and open it in **Power BI Desktop**. All 12 Gold Parquet tables are cached inside the file, so slicers, cross-filtering, tooltips, DAX measures, and the `QA Reconciliation` tab work immediately offline without clicking Refresh.
* **Inspect the SQL & Python Logic:** Review the modular DuckDB scripts in `sql/` and the curated analytical outputs saved inside `notebooks/`.
* **Re-Run the Full Pipeline:** Download the public **Microsoft Azure Predictive Maintenance** dataset (Kaggle), place the 5 raw CSVs in a local `data/` directory, and execute `notebooks/01_log_extraction_and_eda.ipynb` followed by `notebooks/02_sql_analytics_views.ipynb` to regenerate the Gold Parquet exports.