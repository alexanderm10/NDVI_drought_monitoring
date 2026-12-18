# Session notes 2026-12-18

## Fmask rerun died overnight, relaunched
- The Dec 17 rerun (`run_fmask_rerun.sh`, runner PID 692206) stopped at ~00:00 on Dec 18. Last worker batch
  written 23:59:26 CST while processing 2018 round 1; runner and container both gone by 08:30.
- Cause NOT confirmed. Old runner used `docker run --rm`, so logs and exit status were lost. No docker
  die/OOM events, host not rebooted (up 28 d), docker daemon up since Nov 19, memory fine.
  Leading hypotheses: (a) midnight CIFS backup-window hiccup (see feedback_cifs_post_rename_corruption),
  (b) session/login teardown killing the first, non-`setsid` launch. User believes machine/session was reset.
- Fix (commit `7fabae4`): runner no longer uses `--rm`; names each container, logs exit code / OOMKilled /
  finish time to `rerun.log`, removes the container only on rc=0.
- Relaunched 08:39 CST via `setsid nohup bash run_fmask_rerun.sh`. Script 01 resumed cleanly: skipped
  2013-2017, reused the partial 2018 batches (125 -> 339 temp files).
- 2018 finished 13:52 CST (`ndvi_4km_2018.rds`, gzip OK). 2019 started 13:53 CST (container clock UTC, +6 h).
  Remaining 2019-2025; rough ETA ~1.5-2 days from the relaunch (estimate).

## Audit items to run after stage 01 (added by user request)
1. **Midnight-gap check on 2018**: compare 2018 row counts (cells x dates, rows per DOY) against 2017 and
   2019 and look for a hole or a DOY/tile dip. This tells us whether batches written just before the crash
   were lost or truncated. `gzip -t` only catches a damaged file, not a silently missing batch.
2. Corrupt scenes: 2018 logged one unreadable scene,
   `HLS.L30.T14SNJ.2018127T171140.v2.0_NDVI.tif` ("cannot read values"), skipped by the callr subprocess.
   Total and list `ndvi_4km_*_corrupt_scenes.txt` across all years.
3. Missing-Fmask granules by year (carried over from the Dec 17 notes).
4. 13 year files present, `gzip -t` on each (the per-year .rds files are gzip, NOT xz; `xz -t` fails).

## Carried over from Dec 17
- Optional before/after skill check (pilot anomalies vs SPEI/USDM).
- 06/06b/06c and Phase 6 (08/09) rerun on the new root is not planned or chained.
- Band-file purge stays on hold until the rerun is validated.
- Make the 04 size guard configurable.
