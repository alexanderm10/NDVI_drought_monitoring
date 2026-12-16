# NDVI Drought Monitoring Workflow

## Overview
This pipeline processes HLS (Harmonized Landsat Sentinel-2) satellite data to monitor drought conditions across the Midwest DEWS domain using GAM-based vegetation anomaly detection with posterior uncertainty propagation.

## Current Workflow (DOY-Looped Approach)

The workflow uses a **day-of-year (DOY) looped** approach that processes each DOY separately in parallel, enabling:
- Memory-efficient processing of large spatial datasets
- Full posterior distribution capture for uncertainty quantification
- Incremental saving to prevent memory buildup

### Core Scripts

```
Utilities & one-time prep (00_*)
  00_setup_paths.R                       - Cross-platform path configuration
  00_posterior_functions.R               - Posterior simulation utilities (post.distns)
  00_reproject_nlcd.R                    - Land cover reprojection for filtering
  00_validate_ndvi_data.R                - Optional pre-flight: scan processed NDVI for truncated/corrupt files

Operational monthly monitor (top-level entry points)
  00_monthly_update.R                    - Operational R script: download → aggregate → re-fit current year
  monthly_update.sh                      - Shell wrapper for cron

Analysis pipeline (run sequentially)
  01_aggregate_to_4km_parallel.R         - Aggregate 30m HLS → 4km per-year timeseries (--workers, --tiles,
                                           --fmask-bit-mask [opt-in: apply documented Fmask bit rule from
                                           bulk_downloads_raw Fmask files; see SESSION_NOTES_20261216.md])
  01b_combine_year_files.R               - Combine per-year RDS files → conus_4km_ndvi_timeseries.rds
  02_doy_looped_norms.R                  - Fit baseline spatial GAMs by DOY (2013-2025 pooled, ±7 day window)
  03_doy_looped_year_predictions.R       - Fit year-specific spatial GAMs by DOY
  04_calculate_anomalies.R               - Calculate NDVI anomalies (year − baseline) with posterior CIs
  05a_timeseries_quick.R                 - Anomaly time-series figures (fast, ~2-3 min)
  05b_animation_maps.R                   - Anomaly maps + 600-frame animation (slow, ~45 min)
  05c_create_yearly_gifs.R               - Split 05b animation frames into 12 yearly GIFs
  06_calculate_change_derivatives.R      - Multi-window rate-of-change anomalies (3/7/14/30 day)
  07_visualize_derivatives.R             - Visualize change-derivative outputs (post-script-06)
  08_validation_data_setup.R             - Pull + grid USDM / GridMET / SPEI to the 4km pixel basis (--section= CLI)
  09_validate_drought_signal.R           - Phase 6 validation: align NDVI to weekly + skill-score vs USDM/SPEI (--section= CLI)
  10_phase6_figures.R                    - Phase 6 headline figures (domain map, complementarity, deep-dives) (--fig= CLI)

Acquisition module (sourced by 00_monthly_update.R; also runnable directly)
  acquisition/hls_acquisition_core.R              - NASA HLS STAC search + download helpers
  acquisition/midwest_data_acquisition_parallel.R - Parallel acquisition orchestrator (4 workers)

Historical bulk download (one-shot, 2013-2024)
  bulk_downloads/                                 - Self-contained orchestrator + tile filter
```

Script 05 is split into three pieces (5a / 5b / 5c) so you can run a fast time-series sanity check (~3 min) without paying the ~45 min animation cost. Run them in order.

## Running the Workflow

### Prerequisites
- Docker container: `docker compose up -d`
- NASA Earthdata credentials in `.netrc` (re-copy after container rebuild: `docker cp ~/.netrc conus-hls-drought-monitor:/.netrc`)
- HLS data downloaded into `/mnt/malexander/datasets/ndvi_monitor/processed_ndvi/daily/{YYYY}/` (handled by `bulk_downloads/bulk_download_docker.sh` for the 2013-2024 historical pull, or `acquisition/midwest_data_acquisition_parallel.R` for 2025+ and ongoing monthly updates)
- NLCD land cover reprojected via `00_reproject_nlcd.R` (one-time)
- **Optional pre-flight**: run `00_validate_ndvi_data.R` to scan the processed NDVI tree for truncated/corrupt files before launching multi-day jobs. Writes per-year reports to `validation_reports/`.

### Step-by-Step Execution

#### **Script 01: Aggregate HLS Data** (~1 hour per year with tile filter)
```bash
# Single year (always pass --tiles to skip non-overlapping tiles)
docker exec conus-hls-drought-monitor Rscript 01_aggregate_to_4km_parallel.R 2025 \
  --workers=8 --tiles=bulk_downloads/midwest_tiles_overlapping.txt

# Year range (e.g. re-aggregating 2013-2018 after re-download)
docker exec conus-hls-drought-monitor Rscript 01_aggregate_to_4km_parallel.R 2013 2018 \
  --workers=8 --tiles=bulk_downloads/midwest_tiles_overlapping.txt
```
- Input: Raw 30m HLS NDVI files
- Output per year: `aggregated_years/ndvi_4km_YYYY.rds`
- **Tile filter is essential.** The bulk download fetched all 1209 CONUS MGRS tiles, but only 308 (~25%) overlap the Midwest 4km grid. Without `--tiles`, ~75% of compute is wasted reading rasters that can't contribute. The filter file `bulk_downloads/midwest_tiles_overlapping.txt` is generated by `bulk_downloads/generate_midwest_tile_filter.R`.
- **Note:** Script skips years where `ndvi_4km_YYYY.rds` already exists. Delete the file first to force a re-run.

#### **Script 01b: Combine Year Files** (~5 minutes)

After Script 01 completes for all years, combine into the single file that Scripts 02-06 read:

```bash
docker exec conus-hls-drought-monitor Rscript 01b_combine_year_files.R
# or specify a year range:
docker exec conus-hls-drought-monitor Rscript 01b_combine_year_files.R 2013 2025
# or force-rebuild an existing combined file:
docker exec conus-hls-drought-monitor Rscript 01b_combine_year_files.R --force
```

- Input: `aggregated_years/ndvi_4km_YYYY.rds` (one per year from script 01)
- Output: `conus_4km_ndvi_timeseries.rds`
- Validation performed before save:
  - All expected year files present (errors if any missing)
  - Schema check across years (column names + types match)
  - Duplicate `(pixel_id, sensor, date)` detection broken down by sensor; errors with example keys if any are found (none are expected — same-date L30 + S30 observations are NOT duplicates because they differ in `sensor`)
  - Per-year + combined sanity report (rows, pixels, sensor mix, NDVI range)
- Skips if output is already up-to-date relative to input year files; pass `--force` to rebuild.

#### **Script 02: Baseline Norms** (~6-8 hours, serial with BLAS threads = 2)
```bash
docker exec conus-hls-drought-monitor Rscript 02_doy_looped_norms.R
```
- **Approach**: Processes each DOY (1-365) sequentially, fitting one spatial GAM per DOY against a ±7 day window pooled across all years and both HLS sensors (L30 + S30, no mission correction term — see [02_doy_looped_norms.R:122-131](02_doy_looped_norms.R#L122-L131) for the rationale)
- **Model formula**: `gam(NDVI ~ s(x, y))` — pure spatial smooth; no temporal term beyond the ±7 day window selection, no sensor term (HLS is NASA-harmonized)
- **Output**:
  - Summary statistics: `doy_looped_norms.rds` (~1.1 GB)
  - Posteriors: `baseline_posteriors/doy_*.rds` (~26 GB, 365 files)
  - Valid pixels: `valid_pixels_landcover_filtered.rds` (land cover mask, 125,798 pixels)
- **Features**:
  - Incremental posterior saving (avoids memory buildup)
  - Land cover filtering (excludes NLCD water/NoData)
  - 100 posterior simulations per pixel-DOY, with per-DOY seed (`1034 + day`) so the sims are statistically independent across DOYs (matters for script 06's change derivatives)
  - Resume mode: skips DOYs whose summary stats AND posterior file are both present; reprocesses if either is missing
  - Reports the count of leap-year DOY-366 observations dropped (baseline structure is fixed at 1:365)

#### **Script 03: Year Predictions** (~1.5-2 days, 3 cores)
```bash
docker exec conus-hls-drought-monitor Rscript 03_doy_looped_year_predictions.R
```
- **Approach**: Year-by-year, DOY-by-DOY processing
- **Models**: Spatial GAMs with 16-day trailing window
- **Output**:
  - Summary statistics: `modeled_ndvi/modeled_ndvi_YYYY.rds` (12 files, 6.7 GB)
  - Posteriors: `year_predictions_posteriors/YYYY/doy_*.rds` (171 GB)
- **Features**:
  - 3 cores (conservative for memory safety)
  - Incremental posterior saving
  - Same land cover mask as script 02

#### **Script 04: Calculate Anomalies** (~45 minutes)
```bash
docker exec conus-hls-drought-monitor Rscript 04_calculate_anomalies.R
```
- **Calculation**: anomaly = year_prediction - baseline_norm
- **Output**: `modeled_ndvi_anomalies/anomalies_YYYY.rds` (12 files, 6.7 GB)
- **Features**:
  - Land cover verification (confirms 125,798 valid pixels)
  - Uncertainty propagation (mean ± 95% CI)

#### **Script 05: Visualize Anomalies** (split into 5a / 5b / 5c)

Run in order. 5a is fast and gives you a sanity check before paying for the slow animation step.

```bash
# Quick TS only (~2-3 min) — domain-average + faceted-by-year time series
docker exec conus-hls-drought-monitor Rscript 05a_timeseries_quick.R

# Slow: spatial maps + ~600 animation frames + full-period GIF (~45 min)
docker exec conus-hls-drought-monitor Rscript 05b_animation_maps.R

# Split the 600 frames into 12 yearly GIFs (more shareable)
docker exec conus-hls-drought-monitor Rscript 05c_create_yearly_gifs.R
```

- **Output location**: `/data/figures/MIDWEST/`
- The previous monolithic `05_visualize_anomalies.R` was archived to `.archive/` on 2026-05-01; the split scripts produce the same final figures.

#### **Script 06: Change Derivatives** (~1.5-2 days, 3 cores)
```bash
docker exec conus-hls-drought-monitor Rscript 06_calculate_change_derivatives.R
```
- **Approach**: Point-to-point change using posteriors
- **Windows**: 3, 7, 14, 30-day intervals
- **Calculation**:
  ```
  baseline_change = baseline[day] - baseline[day-k]
  year_change = year[day] - year[day-k]
  change_anomaly = year_change - baseline_change
  ```
- **Output**:
  - Summary statistics: `change_derivatives/derivatives_YYYY.rds`
  - Posteriors: `change_derivatives_posteriors/YYYY/doy_XXX_window_YY.rds`
- **Features**:
  - Independent window calculation (handles missing data gracefully)
  - Statistical significance testing (95% CI exclusion)
  - Posterior probability scores

#### **Script 07: Visualize Derivatives** (~15-30 minutes)
```bash
docker exec conus-hls-drought-monitor Rscript 07_visualize_derivatives.R
```
- Spatial maps of change-rate anomalies for each window (3/7/14/30 day)
- Maps highlighting only statistically significant rapid browning/greening pixels
- Domain-average time series of change rates by window
- Faceted-by-year time series for each window
- **Location**: `/data/figures/DERIVATIVES/`

### Phase 6: Validation

#### **Script 00b: NLCD 2019 Extraction** (~25 min; one-time, prerequisite for LC-stratified sections)
```bash
docker exec -w /workspace conus-hls-drought-monitor \
  Rscript 00b_extract_nlcd_2019.R
```
Resamples standard NLCD 2019 16-class (from `/data/input_data/nlcd/Annual_NLCD_LndCov_2019_CU_C1V0.tif`) to the 4km HLS grid via `terra::segregate + aggregate(fun="mean")`, joins to valid_pixels, applies the Juliana collapse (crop / forest / grassland / urban_* / other). Output: `/data/gam_models/valid_pixels_nlcd2019.rds` (superset of `valid_pixels_landcover_filtered.rds`; legacy file untouched).

#### **Script 08: Validation Data Setup** (~3-18 hr depending on sections)
```bash
docker exec -w /workspace conus-hls-drought-monitor \
  Rscript 08_validation_data_setup.R --section=<name>
```
Pulls + rasterizes reference data onto the 4 km Midwest pixel basis. Sections: `ecoregion`, `usdm_download`, `usdm_process`, `gridmet`, `spei`, `gridmet_weekly`, `spei_weekly`, `qc`. Outputs in `/data/validation/` (USDM weekly, GridMET daily/weekly, SPI/SPEI weekly + monthly, ecoregion lookup).

#### **Script 09: Validate Drought Signal** (~5 hr align_weekly; ~20-60 min per analysis section)
```bash
docker exec -w /workspace conus-hls-drought-monitor \
  Rscript 09_validate_drought_signal.R --section=<name> [--scope=10y|13y]
```
Sections: `align_weekly` builds the master pixel-week join (NDVI summaries + USDM + SPEI + ecoregion); the analysis sections read the cached join and score the NDVI signal against USDM (categorical, two-track skill) and SPEI (continuous β/r²). Available analysis sections:
- `within_week_diagnostic` — within-week vs across-week SD ratio per pixel (gates grain choice for event_detection)
- `categorical_usdm` — v3 two-track (binary onset/end + ordinal within-drought) skill sweep + permutation null (eco-only)
- `categorical_usdm_nlcd` — LC-stratified version: full eco × 5-LC grid (crop / forest / grass / urban_dense / urban_diffuse) + two-track sweep + correlation per (eco × LC × dom)
- `continuous_spei` — pooled + iso_week-FE regression NDVI ~ SPEI per ecoregion (3 SPEI windows × 5 signals)
- `continuous_spei_nlcd` — LC-stratified version: full eco × 5-LC grid + per-ecoregion LC-interaction model + Wald slopes-differ test
- `event_detection_nlcd` — LC-stratified event-anchored skill (2026-06-15): 8 fire signals (ndvi_z + 4 derivative windows + 3 SPEI windows) × 3 z × 3 K × 2 lead × 2 dir × 100 stratum tracks. SPEI joined as both fire signal AND ±8wk trajectory descriptor per event. POD/FAR/HSS/ETS from 4-week temporal-block contingency. Runtime ~5 hr full population
- `event_detection` — original eco-only version (uses scalar matcher with a known row-ordering bug; superseded by `_nlcd` variant — see [[legacy-event-matcher-bug]] memory)
- `flash_drought` — Otkin-style flash drought subset re-scoring of Section B (2026-06-17). Re-tags Section B events with `is_flash_d1`/`is_flash_d2` (max USDM in ±4wk window ≥ D1 or D2), then re-runs both (a) per-event hit rate from `pixel_event_map` at headline op AND (b) temporal-block HSS by re-detecting fires from align cache. Output: `flash_drought_{scope}.rds` (~164 MB). Runtime ~12 min. Supersedes `tmp_flash_drought_exploration.R` (deleted 2026-06-17).
- `ensemble_or` — Logical-OR ensemble of `ndvi_z` + `spei_13w` at headline op (2026-06-17). Tests whether complementarity translates to operational lift. Per-event hit rate AND temporal-block HSS for {ndvi, spei, or}. Output: `ensemble_or_{scope}.rds` (~160 MB). Runtime ~10 min. **Finding: OR lifts hit rate +14-20 pts but HSS roughly cancels (POD up, FAR up).** Note: superseded by `ensemble_multi` which shows `spei_4w` is the better SPEI partner than `spei_13w`.
- `ensemble_multi` — Broader ensemble sweep: Tier 1 (8 single signals) + Tier 3 (3 cross-pairs: ndvi_z + spei_{4w,13w,26w}) × z-sweep (1.0/1.5/2.0) × 2 directions. Per-event hit rate + block-based HSS per cell. Output: `ensemble_multi_{scope}.rds` (~160 KB long format). Runtime ~62 min. **Finding: `ndvi_z OR spei_4w` is the best cross-pair at every z; +15.5 pt onset / +13.9 pt recovery lift over best single signal (spei_4w). HSS lift is ≤0 domain-wide for all pairs (POD up, FAR up), but ~1/3 of strata DO show positive per-cell HSS lift.**
- `qc` — stub

The validation question is **NDVI monitor skill against typical drought measures (USDM, SPEI)**. Lead/lag is a diagnostic byproduct, not an optimization target.

#### **Script 10: Phase 6 Figures** (~1-2 min per figure; Fig 7 set is ~5 min for 57 panels)
```bash
docker exec -w /workspace conus-hls-drought-monitor \
  Rscript 10_phase6_figures.R --fig=<0|1|1b|2|3|4|5|6|7|8|all>
```
Builds Phase 6 headline figures from the analysis-section outputs. Currently includes:
- `fig0` — domain reference map (EPA L2 ecoregions + NLCD 2019 modal LC, 2-panel)
- `fig1` — NDVI ⊥ SPEI complementarity per ecoregion (100% stacked bar)
- `fig1b` — same with LC × ecoregion facets
- `fig2` — 8.3 Southeastern USA Plains deep-dive (3-panel: orientation + per-pixel POD map + HSS heatmap)
- `fig3` — Section A (state agreement) vs Section B (transition skill) scatter per (eco × LC). Open grey circle = SPEI-reference HSS; segment = NDVI–SPEI gap. Faceted by direction. Colored by LC.
- `fig4` — NDVI⊥SPEI per-pixel complementarity atlas (where does NDVI add information?). Two panels (Onset / Recovery). Pixel color = fraction of events where NDVI fired but SPEI didn't.
- `fig5` — Headline op-points: 2×8 heatmap of best HSS per (signal × direction). Top facet = NDVI monitor (5 signals); bottom = SPEI reference (3 windows). Cell label = (best stratum, op, n).
- `fig6` — domain-wide case-year time series (NDVI anom / deriv anom / USDM stacked area, faceted by year ∈ {2017, 2019, 2021, 2023})
- `fig7` — same case-year layout per stratum: 43 (eco × LC) cells + 9 per-eco + 5 per-LC (57 panels total, output `phase6_fig7_*.png`)
- `fig8` — per-ecoregion LC overlay: all 5 NLCD Juliana classes as colored lines on the same axes within each eco (9 panels)

Outputs land in `/data/figures/phase6/phase6_<figN>_<slug>.png` at 300 dpi. See PHASE6_VALIDATION_MEMO.md "Figures log" section for key takeaways per figure, and the Glossary section for acronym definitions.

Growing-season band in fig6/7/8 is currently a fixed calendar default (Mar 1 – Sep 30). The empirical per-stratum calculator (`00c_compute_growing_seasons.R`) is in-tree but parked — Juliana's 15% amplitude rule and a derivative-threshold @ 25% both produced biologically-implausible windows for our multi-LC Midwest data; needs a tuning pass (try amplitude @ 50% or derivative @ 50%) before wiring into figures.

#### **Script 00c: Per-stratum growing seasons** (~2 min — currently parked)
```bash
docker exec -w /workspace conus-hls-drought-monitor \
  Rscript 00c_compute_growing_seasons.R
```
Outputs `/data/gam_models/growing_seasons_stratum.rds` — a 58-row lookup of (season_start, season_end, qc_flag) for every analysis stratum (eco × LC + eco + LC + domain). Reads `doy_looped_norms.rds`, aggregates per-stratum median NDVI per yday, fits a cyclic cubic spline (k=12, matches Juliana's spatial_analysis/02), applies derivative-threshold @ 25% for SOS and NDVI-symmetry for EOS. Resulting windows are not currently wired into Script 10 — see "parked" note above.

## Data Flow

```
HLS L30 (30m)
    ↓
4km NDVI timeseries (cloud-masked, deduplicated)
    ↓
Baseline GAMs (DOY-looped, 2013-2025 pooled, ±7 day window per DOY)
    ├─ Summary stats (mean, CI)
    └─ Posteriors (100 sims × 125,798 pixels × 365 DOYs; leap-year DOY 366 excluded)
    ↓
Year-specific GAMs (DOY-looped, each year)
    ├─ Summary stats
    └─ Posteriors (100 sims × 125,798 pixels × ~195 DOYs × 13 years)
    ↓
NDVI Anomalies (year - baseline)
    ↓
Change Derivatives (rate of change anomalies)
    └─ 4 time windows (3, 7, 14, 30 days)
```

## Key Features

### Land Cover Filtering
- **Applied in**: Scripts 02, 03, 04, 05, 06
- **Excludes**: Water bodies (NLCD code 1) — current filter is `!is.na(nlcd_code) & nlcd_code != 1`
- **Valid pixels**: 129,310 (from 147,880 total 4km CONUS pixels) — *updated 2026-05-08 after the May 6 timeseries rebuild added ~5,000 grid cells from corrected tile coverage*
- **Source of truth**: Script 02 writes `valid_pixels_landcover_filtered.rds` each baseline run; downstream scripts read it.

#### Maintenance: `EXPECTED_VALID_PIXELS` constant in scripts 03/04/06

Scripts 03, 04, and 06 each hard-code an `EXPECTED_VALID_PIXELS` constant (currently `129310L`) that must match `nrow(valid_pixels_landcover_filtered.rds)`. If they drift, **script 04 and 06 hard-stop** and script 03 prints a warning. This invariant aligns matrix rows across the per-DOY posterior `.rds` files; a silent mismatch would produce wrong anomalies.

**Re-check the constant whenever script 02 is re-run after any change to:**
1. The 4km grid construction (extent, resolution) in 01_aggregate_to_4km_parallel.R
2. The NLCD raster `/data/processed_ndvi/land_cover/nlcd_4km_albers.tif` (i.e. 00_reproject_nlcd.R re-ran, or NLCD source changed)
3. 02's NLCD filter logic
4. The combined timeseries `conus_4km_ndvi_timeseries.rds` (i.e. 01 → 01b were re-run with different inputs)

**Update procedure** (run inside the container, after script 02 finishes):
```r
# Print the new count
nrow(readRDS("/data/gam_models/valid_pixels_landcover_filtered.rds"))
# Then update EXPECTED_VALID_PIXELS in 03/04/06 to match — and update the
# "Valid pixels" line above in WORKFLOW.md.
```

> **Future refactor option:** have script 02 (or 01b) write the count to a small `valid_pixel_count.txt` and have 03/04/06 source it at startup instead of hard-coding the constant. Removes the maintenance burden at the cost of one extra file read.

### Posterior Distributions

### Posterior Distributions
- **Purpose**: Proper uncertainty propagation through all calculations
- **Simulations**: 100 per pixel-DOY
- **Storage**: xz compression, incremental saving
- **Total size**: ~200 GB (26 GB baseline + 171 GB years + derivatives)

### Memory Management
- **Strategy**: Incremental saving of posteriors, return only summaries
- **Parallelization**: Conservative core counts (3-4) to stay within 96 GB limit
- **Processing**: DOY-by-DOY (not all DOYs at once)

### Edge Case Handling
- **Year boundaries**: DOY wrapping for change derivatives
- **Missing data**: Graceful NULL returns for unavailable DOYs
- **Mission correction**: Cross-calibration for Landsat 5/7/8/9

## Storage Requirements

| Component | Size | Location |
|-----------|------|----------|
| Raw HLS data | ~150 GB | `/data/raw_hls_data/` |
| 4km timeseries | 99 MB | `/data/gam_models/` |
| Baseline posteriors | 26 GB | `/data/gam_models/baseline_posteriors/` |
| Year posteriors | 171 GB | `/data/gam_models/year_predictions_posteriors/` |
| Model outputs | 6.7 GB | `/data/gam_models/modeled_ndvi/` |
| Anomalies | 6.7 GB | `/data/gam_models/modeled_ndvi_anomalies/` |
| Derivatives | ~TBD | `/data/gam_models/change_derivatives/` |
| **Total** | **~370 GB** | |

## Runtime Estimates

| Script | Runtime | Cores | Memory |
|--------|---------|-------|--------|
| 01 | 3-4 hours | 1 | ~8 GB |
| 02 | 6-8 hours | 4 | ~64 GB peak |
| 03 | 1.5-2 days | 3 | ~70 GB peak |
| 04 | 45 minutes | 1 | ~8 GB |
| 05 | 15-30 minutes | 1 | ~12 GB |
| 06 | 1.5-2 days | 3 | ~70 GB peak |
| **Total** | **3-4 days** | | |

## Important Notes

- **Docker required**: All scripts run inside Docker container with R environment
- **Sequential execution**: Scripts must run in order (dependencies)
- **Resumable**: Scripts 02, 03, 06 can resume from checkpoints
- **Land cover consistency**: Same valid pixels used across all scripts
- **Posterior storage**: Keep posteriors for derivatives (don't delete)

## Operational: Monthly Incremental Updates

After the historical pipeline is complete, monthly updates only reprocess the current year — no baseline refit needed.

The `00_monthly_update.R` script (with shell wrapper `monthly_update.sh`) chains the operational steps below. Source it via `monthly_update.sh` in cron, or invoke the underlying steps manually:

```bash
# 1. Download new scenes for target month (sourced from acquisition/)
docker exec conus-hls-drought-monitor Rscript acquisition/midwest_data_acquisition_parallel.R 2026 01

# 2. Re-aggregate current year (script skips already-processed scenes)
docker exec conus-hls-drought-monitor Rscript 01_aggregate_to_4km_parallel.R 2026 \
  --workers=8 --tiles=bulk_downloads/midwest_tiles_overlapping.txt

# 3. Re-combine timeseries (force overwrite to incorporate new year data)
docker exec conus-hls-drought-monitor Rscript 01b_combine_year_files.R --force

# 4. Refit current year predictions
docker exec conus-hls-drought-monitor Rscript 03_doy_looped_year_predictions.R

# 5. Recalculate anomalies
docker exec conus-hls-drought-monitor Rscript 04_calculate_anomalies.R
```

**Cron job (5th of each month at 2am):**
```bash
0 2 5 * * /home/malexander/r_projects/github/NDVI_drought_monitoring/CONUS_HLS_drought_monitoring/monthly_update.sh >> /home/malexander/monthly_update_cron.log 2>&1
```

**Annual baseline update (January 1st, after prior year is complete):**
```bash
# Archive old baseline
cp /data/gam_models/doy_looped_norms.rds /data/gam_models/archive/doy_looped_norms_$(date +%Y%m%d).rds

# Refit baseline with new year included (update year range in script first)
docker exec conus-hls-drought-monitor Rscript 02_doy_looped_norms.R

# Refit all year predictions for consistency with new baseline
docker exec conus-hls-drought-monitor Rscript 03_doy_looped_year_predictions.R
docker exec conus-hls-drought-monitor Rscript 04_calculate_anomalies.R
```

## Troubleshooting

**Memory errors**:
- Reduce `n_cores` in script config
- Check Docker memory limit (should be 96 GB)

**Missing posteriors**:
- Re-run script 02 or 03 with posterior saving enabled
- Check for disk space (need ~200 GB free)

**Pixel count mismatches**:
- Verify `valid_pixels_landcover_filtered.rds` exists
- Check land cover reprojection (script 00_reproject_nlcd.R)
- If scripts 04 or 06 hard-stop with "Valid pixel count X does not match expected Y": the upstream pixel count drifted (likely after script 01 + 01b were re-run). Update `EXPECTED_VALID_PIXELS` in 03/04/06 — see [Land Cover Filtering > Maintenance](#maintenance-expected_valid_pixels-constant-in-scripts-030406) above.

**Slow performance**:
- Scripts 03 and 06 are CPU-intensive (expected 1.5-2 days each)
- Monitor with `docker stats` for memory/CPU usage

## Reference Documentation

- **`GAM_METHODOLOGY.md`** - Statistical approach and model specifications
- **`DOCKER_SETUP.md`** - Container setup and configuration
- **`README.md`** - Project overview and background
- **`CLAUDE.md`** - AI assistant guidance for code modifications
- **`.archive/`** - Historical documentation (optimization logs, change logs)

## Citation

If using this workflow, please cite:
- HLS data: NASA's Harmonized Landsat Sentinel-2 project
- GAM methodology: `mgcv` package (Wood 2017)
- Posterior simulation approach: Based on Gavin Simpson's derivative functions
