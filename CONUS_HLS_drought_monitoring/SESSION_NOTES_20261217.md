# Fmask A/B pilot result and full corrected-mask rerun launch — 2026-12-17

## Purpose
Finish the overnight A/B pilot from 2026-12-16 (see `SESSION_NOTES_20261216.md`), decide whether
to rerun the pipeline with the documented Fmask bit rule, and launch the rerun.

## Pilot outcome
- Overnight run reached stage 04 for both variants and **failed there on a size guard**, not on the
  data: `RESUME_MIN_BYTES = 5e8` in `04_calculate_anomalies.R` is calibrated for the full domain;
  the 15-tile pilot writes ~50-90 MB yearly files. Pilot-only copy patched to 1e6 (repo script
  unchanged), stage 04 rerun alone for both variants: both `DONE` (rc=0), 13 years each, ~25 min.
- Stored vs corrected (15 tiles, 9,640 pixels/year, finite everywhere):
  - Per-year pixel x DOY anomaly correlation only **0.06-0.37**; median |diff| 0.06-0.14 NDVI.
    (Each variant builds its own baseline, so this compares whole pipelines.)
  - Stored is noisier/biased: yearly mean anomaly +0.07 (2015) to -0.04 (2022); SD 0.17-0.21 in
    2013-15. Corrected centered near 0, SD ~0.06-0.13.
  - Share of anomalies < -0.05: stored 20-47%, corrected 5-26%. `significant` share ~91% vs ~80%.
  - Corrected loses coverage: DOYs 206 vs 221 (2013), pixel-DOY rows -7% (2013), -30% (2014),
    ~-12% (2019); later years -1 to -4%.
  - Exceptions worth a look: 2019 corrected SD higher (0.133 vs 0.106); 2025 correlation 0.058.
- Caveat: shows the corrected series behaves like a cleaner one, not that it is more accurate.
  No SPEI/USDM skill check run on the pilot yet.
- **Decision (user, 2026-12-17): rerun everything from the start with the correct mask.**

## Rerun launched
- Runner: `run_fmask_rerun.sh` (new, in repo). Chain 01 (`--fmask-bit-mask`, 16 workers, 308 tiles from
  `bulk_downloads/midwest_tiles_overlapping.txt`) -> 01b -> 02 -> 03 -> 04 (`--workers=6`). Stops after 04;
  06/06b/06c and Phase 6 (08/09) are NOT chained.
- **Parallel output root** `/mnt/malexander/datasets/ndvi_monitor_fmask/` (user choice). Existing
  `/mnt/malexander/datasets/ndvi_monitor/gam_models/` untouched until the new results are validated.
- Launched via `docker run` (the `conus-hls-drought-monitor` container is Exited), not compose.
  Inputs bind-mounted read-only: `bulk_downloads_raw`, `processed_ndvi/{daily,land_cover}`.
- Repo scripts run unmodified. `EXPECTED_VALID_PIXELS` stays 129,310 in 03/04; if 02 changes the
  count they hard-stop on purpose.
- Started 2026-12-17 10:00 CST, runner PID 692206. Stage 01 throughput ~152 files/min
  (2013: 10,713 files / 70 min; 2014: 15,211 / 100 min); 2013-2015 done by 14:43 CST.
  Rough ETA for stage 01: Dec 19-20 (estimate; later S2-heavy years unmeasured).
  Container logs are UTC (subtract 6 h).

## Gotchas found
1. New root is on CIFS: **symlinks unsupported** (the pilot root was on local /tmp). Use bind mounts.
2. **Script 01 exits rc=0 when it finds no input** (missing year directory is only a warning). The
   first launch "succeeded" in 8 s with nothing processed. The runner now requires >= 13
   `ndvi_4km_*.rds` files before stage 01 counts as done.
3. Containers must run with `--user $(id -u):$(id -g)`; repo scripts are mode 600.
4. Missing-Fmask granules (used unmasked, logged to `worker_NN_fmask_missing.txt` in the per-year temp
   dir): only 1-6 seen early on, but the temp dirs are cleared as years finish, so this is not a
   running total. TODO after stage 01: total and split by year (post-2026-02-17 granules matter;
   ~3,800 2016 granules exist as raw bands only and are pre-cutoff).
5. Docker `Monitor` watches cap at 30 min; use a single background `until` watcher with a long
   timeout for stage-level waits.

## Storage estimate (for IT)
- New `gam_models`: 2.1-2.5 TB (change_derivatives_posteriors 1.5 TB, year_predictions_posteriors
  353 GB, change_derivatives 200 GB, baseline_posteriors 28 GB, anomalies 15 GB, modeled_ndvi 14 GB,
  4 km time series ~1.6 GB). Stage 01 temp: under 1 GB. Phase 6 rerun: <= ~27 GB (validation 26 GB).
- Total new ~2.2-2.6 TB; ~4.3-4.7 TB peak while old and new coexist; net ~0 after old set deleted.
- Unchanged: 30 m per-granule NDVI (~80 TB), raw band + Fmask (~100 TB).

## Pending / next steps
1. Check `FAILED` / `DONE` in the new root and `logs/rerun.log`; audit outputs (13 year files, DOY
   counts, pixel count 129,310) before declaring complete.
2. Total missing-Fmask granules by year after stage 01.
3. Optional before/after skill check (pilot anomalies vs SPEI/USDM).
4. Not yet planned: 06/06b/06c derivatives and Phase 6 (08/09) rerun on the new root, comparison
   against the old results, and the swap/delete of the old `gam_models/`.
5. Band-file purge in `bulk_downloads_raw` stays on hold until the rerun is validated.
6. Make the 04 size guard configurable (currently hard-coded for the full domain).
7. Pilot evidence copied to `validation_reports/mask_audit_20261216/` (gitignored, local);
   `/tmp/pilot` can be deleted.
