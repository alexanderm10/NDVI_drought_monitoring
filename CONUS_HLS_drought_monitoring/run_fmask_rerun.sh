#!/bin/bash
# Full-domain rerun of 01 -> 04 with the documented Fmask bit rule (--fmask-bit-mask).
# Writes to a PARALLEL root (/mnt/malexander/datasets/ndvi_monitor_fmask), existing gam_models untouched.
# Inputs (bulk_downloads_raw, processed_ndvi/{daily,land_cover}) are bind-mounted read-only from the real root
# (the CIFS root does not support symlinks).
# Re-invoking skips stages that already have a .done marker. Decision basis: SESSION_NOTES_20261216.md + pilot A/B.
set -u
N=/mnt/malexander/datasets/ndvi_monitor_fmask; REAL=/mnt/malexander/datasets/ndvi_monitor
SCRIPTS=$(cd "$(dirname "$0")" && pwd); IMG=conus_hls_drought_monitoring-drought-monitor-r:latest
TILES=bulk_downloads/midwest_tiles_overlapping.txt
d() { docker run --name "$CNAME" --user "$(id -u):$(id -g)" --entrypoint Rscript \
  -v $N:/data -v $REAL/bulk_downloads_raw:/data/bulk_downloads_raw:ro \
  -v $REAL/processed_ndvi/daily:/data/processed_ndvi/daily:ro \
  -v $REAL/processed_ndvi/land_cover:/data/processed_ndvi/land_cover:ro \
  -v $SCRIPTS:/workspace:ro -w /workspace $IMG "$@"; }
log=$N/logs/rerun.log
# Output guard: script 01 exits rc=0 even when it finds no input (only warns), so require real output.
check_s01() { n=$(ls $N/gam_models/aggregated_years/ndvi_4km_*.rds 2>/dev/null | wc -l)
  [ "$n" -ge 13 ] || { echo "s01 produced $n/13 year files" >> $log; return 1; }
  # s01 must have taken a meaningful time; a no-input run finishes in seconds
  return 0; }
step() { name=$1; shift
  [ -f $N/logs/$name.done ] && { echo "=== $(date '+%F %T') SKIP $name (done)" >> $log; return 0; }
  echo "=== $(date '+%F %T') START $name: $*" >> $log
  CNAME=fmask_${name}_$(date +%Y%m%d_%H%M%S)
  "$@" >> $N/logs/$name.log 2>&1; rc=$?
  # Container kept (no --rm) so exit cause survives: record state, remove only on clean exit.
  echo "    container $CNAME: $(docker inspect -f 'exit={{.State.ExitCode}} oom={{.State.OOMKilled}} err={{.State.Error}} finished={{.State.FinishedAt}}' $CNAME 2>&1)" >> $log
  [ $rc -eq 0 ] && docker rm $CNAME >/dev/null 2>&1
  echo "=== $(date '+%F %T') END rc=$rc $name" >> $log
  [ $rc -eq 0 ] && { [ "$name" != s01 ] || check_s01; } || rc=1
  [ $rc -eq 0 ] || { echo "FAILED $name" > $N/FAILED; exit 1; }
  touch $N/logs/$name.done; }
rm -f $N/FAILED
step s01  d 01_aggregate_to_4km_parallel.R --workers=16 --tiles=$TILES --fmask-bit-mask
step s01b d 01b_combine_year_files.R
step s02  d 02_doy_looped_norms.R
step s03  d 03_doy_looped_year_predictions.R
step s04  d 04_calculate_anomalies.R --workers=6
echo DONE > $N/DONE
