# Raw-HLS purge audit and Fmask mask finding — 2026-12-16

## Purpose
Storage flagged ~177 TB of HLS data. Decide what can be purged, and verify the per-granule
NDVI was computed correctly before dropping raw bands.

## Findings

**Disk (sampled sizes, ~±5%; total ~195 TB):**
| Stage | TB | Note |
|---|---|---|
| `bulk_downloads_raw` L30+S30 | ~102 (72 S30 / 30 L30) | raw B04, B05/B8A, Fmask. Fmask alone is ~1 MB/file, ~2.2 TB total |
| `processed_ndvi/daily` | ~80 | 30 m per-granule NDVI, ~37 MB each, 2.2 M files |
| `raw_hls_data` | ~10 (9,539 GiB by du) | older download trees, redundant |
| `gam_models` | 2.7 | keep |

Granule coverage raw → NDVI is 99.5–100% every year. (S30 granules have 4 band files, L30 3.)

**NDVI arithmetic is correct.** Recompute from B04/NIR matches stored tifs to <4e-5 (71 granules, no |diff|>1e-4).

**The Fmask masking is NOT consistent, and the live rule is leaky.**
- Live script `bulk_downloads/scripts/process_bulk_ndvi_docker.R` masks `fmask %in% c(1,2,3,255)`
  (exact values). Fmask also carries aerosol bits 6-7, so most cloud/shadow/snow pixels
  (e.g. 66, 130) are NOT masked. `GAM_METHODOLOGY.md` documents a bit-flag rule (bits 1-5) that the
  live script does not implement.
- Mask regime changed on **2026-02-17 ~22:00** (file mtime): before = bit-flag-like (old pipeline,
  made from `raw_hls_data`); after = leaky rule A. Bulk script skipped granules that already had NDVI.
- Census: **1.85 M of 2.2 M NDVI tifs (84%) are post-cutoff / leaky.** By year post share:
  2013 38%, 2014 41%, 2015 42%, 2016 60%, 2017 69%, 2018 81%, 2019 74%, 2020 93%, 2021 86%,
  2022–24 98%, 2025 88%. So the record is also era-inhomogeneous (early years cleaner).
- 4 km impact (169 granules, 2016–2025, pipeline's own median / min-5-px logic):
  post-cutoff: **43% of 4 km cell-scenes vanish** with correct mask (all-flagged cells),
  18% of remaining cells shift >0.05 NDVI, 12% >0.10, mean bias -0.049 (stored lower).
  Control (pre-cutoff): ~0 difference. Effect in both sensors, all years, worst in winter.
- NOT yet shown: whether GAM norms/anomalies/derivatives/Phase 6 skill change materially.

## Decisions / what can go
- `raw_hls_data/` (≈9.5 TB): **deletable**, user to delete manually. No readers found in r_projects
  or a bounded search of shared projects; 99.9% of granules also in bulk; 100% have NDVI.
  Only caveat: ~3,800 2016 granules exist as raw bands only there (their NDVI is correct).
  IT told to remove it from backup.
- **Hold** `bulk_downloads_raw` band files (~100 TB) until pilot done. Plan if approved: drop
  `*.B04.tif`/`*.B05.tif`/`*.B8A.tif` by pattern, KEEP all `*.Fmask.tif`. `processed_ndvi/daily` and
  `gam_models` stay.
- Preferred fix (if needed): apply Fmask bit rule at 4 km aggregation (script 01
  `--fmask-bit-mask`), NOT regenerate 30 m tifs. Only post-cutoff granules need it, but 01 and
  everything downstream (01b→06→09) reruns. Rough cost ~10–14 days compute; 01 alone ~100 h at 8
  workers (CPU-bound; more workers should help).

## Code changes
- `01_aggregate_to_4km_parallel.R`: new opt-in `--fmask-bit-mask` (+ `--fmask-root=`), default OFF
  (legacy behaviour unchanged). Missing Fmask → NDVI used as-is, logged to `worker_NN_fmask_missing.txt`.
- New diagnostics: `verify_raw_vs_ndvi.R`, `test_mask_impact_4km.R`.
- Evidence files (gitignored, local): `validation_reports/mask_audit_20261216/`.

## RUNNING OVERNIGHT: isolated A/B pilot (nohup)
Question: does the corrected mask change final anomalies enough to justify the rerun?
- Two roots, **`/tmp/pilot/stored`** (current NDVI as-is) and **`/tmp/pilot/corrected`**
  (`--fmask-bit-mask`), each mounted as `/data`; 30 m NDVI + bulk raw symlinked read-only
  (`/real`). Nothing touches production `gam_models`.
- Subset: 15 MGRS tiles 15T{U,V,W}{J,K,L,M,N} (~107 k granules, ~11 k pixels), 2013–2025.
- Chain per variant: 01 → 01b → 02 → 03 → 04 via `/tmp/pilot/run_variant.sh <variant>`
  (copy in `validation_reports/mask_audit_20261216/pilot_run_variant.sh`).
- Pilot-only patches (copies in `/tmp/pilot/scripts`, NOT repo): `EXPECTED_VALID_PIXELS` in 03/04 set
  to the subset count; 02/03 `n_cores` = 6.
- Launched 11:58 CST on 2026-12-16; runners PID 2589504 (stored) / 2589505 (corrected), parent 1.
  At session end both were on year 2023 of step 01 (~4.5 h in). Estimate: 01 done in a few more
  hours, then 02–04 (untimed on this subset, guess several hours).
- Monitor: `tail /tmp/pilot/<variant>/logs/pilot.log`; markers `/tmp/pilot/<variant>/DONE` or `FAILED`.
- **Disk risk**: step 03 posteriors may reach ~40 GB per variant; `/tmp` had 219 GB free.
  Check `df -h /tmp` before leaving it unattended if stages stall.
- If it dies mid-way: 01 resumes (skips finished years). Later stages: rerun the failing script by
  hand inside `docker run ... -v /tmp/pilot/<v>:/data ...` (see `run_variant.sh`).

## Next steps
1. When both `DONE`: compare `/tmp/pilot/{stored,corrected}/gam_models/modeled_ndvi_anomalies/anomalies_YYYY.rds`
   — pixel-day correlation, mean shift, shift by year (era effect), agreement of flagged
   drought/recovery days. Decide: full rerun, partial rerun, or document-the-caveat.
2. If rerun: commit the 01 flag, run 01 with `--fmask-bit-mask` (try ≥20 workers), then
   01b→02→03→04→06→…→09; update `EXPECTED_VALID_PIXELS` only if pixel set changes.
3. Then give IT the `bulk_downloads_raw` band-file pattern exclusion; fix `GAM_METHODOLOGY.md`/
   `process_bulk_ndvi_docker.R` to agree.
4. Tell science collaborators about the mask issue regardless of the outcome.
5. Optional: 8 of 177 impact-test granules errored. Two errors were seen
   ("replacement has 1 row, data has 0", likely a granule with no valid cells); the other six were
   not inspected. Cause unverified; probably benign but check `impact.log` / rerun those granules.
