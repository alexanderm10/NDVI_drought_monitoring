# ==============================================================================
# tmp_flash_drought_spei4w_rerun.R
#
# Post-hoc rerun of the flash-drought per-event hit-rate analysis using spei_4w
# as the SPEI partner instead of spei_13w. Inherits everything (events,
# is_flash_d1 / is_flash_d2 tags, NDVI hit definitions, op-point) from the
# existing flash_drought_10y.rds; only the SPEI side is recomputed.
#
# Rationale: ensemble_multi (Section 5.7) established that spei_4w is the
# canonical NDVI-SPEI partner. We need flash-subset SPEI hit rates with this
# partner for the memo §5.6 table.
#
# Output: prints the same three-row (All / Flash D1 / Flash D2) onset and
# recovery tables that exist for spei_13w, but with spei_4w SPEI hit rates.
# Also saves a small RDS for the memo.
#
# Runtime expectation: ~10-15 min (fire detection is the cost).
# ==============================================================================

Sys.setenv(OMP_NUM_THREADS = 2)
Sys.setenv(OPENBLAS_NUM_THREADS = 2)

suppressPackageStartupMessages({
  library(data.table)
})

# Source script 09 first — its CLI dispatcher is no-op when run without
# --section= (it just prints "No --section= flag; section functions defined
# but nothing dispatched." per line 5517-5520). Note: script 09 defines its
# own `paths` and `config` objects we need to use, so we define our local
# paths AFTER sourcing.
source("09_validate_drought_signal.R")

# Reach into script 09's config for the canonical file locations
my_paths <- list(
  flash_drought_10y = config$flash_drought_10y,
  align_10y         = config$align_out_10y,
  out_file          = file.path(paths$validation_data,
                                "tmp_flash_drought_spei4w_rerun.rds")
)

stopifnot(file.exists(my_paths$flash_drought_10y),
          file.exists(my_paths$align_10y))

cat("=== Flash drought spei_4w rerun ===\n\n")
t_start <- Sys.time()

# --- 1. Load existing flash drought results (we want events_pixel) ---
cat("[1] Load flash_drought_10y events_pixel...\n")
fd <- readRDS(my_paths$flash_drought_10y)
events_pixel <- as.data.table(fd$events_pixel)
stopifnot(c("pixel_id", "week_start", "event_type",
            "L2_code", "nlcd_juliana",
            "is_flash_d1", "is_flash_d2") %in% names(events_pixel))
cat(sprintf("    events_pixel: %s rows\n",
            format(nrow(events_pixel), big.mark = ",")))

# Preserve the original ndvi_z per-event hit from flash_drought (so we don't
# re-derive it — the user's request was specifically to swap the SPEI side).
# Pull from existing hit_rate_flash_lc -> we'll recompute it consistently.
# Simpler: re-derive NDVI hits from the events_pixel x pixel_event_map join
# the same way section_flash_drought does, then add spei_4w hits separately.

# Actually flash_drought saved the per-event hit cols in hit_rate_flash_lc, not
# at the pixel-event grain. To stay clean: we'll re-do the per-event hit calc
# for both ndvi_z and spei_4w side-by-side from re-detected fires + events.
# This is the cleanest apples-to-apples comparison.

# --- 2. Load align cache, slim, z-standardize ---
cat("\n[2] Load align cache + slim + z-standardize ndvi_z...\n")
dt_align <- as.data.table(readRDS(my_paths$align_10y))
ANOM_COLS    <- "ndvi_anom_mean"
NDVI_SIGNALS <- "ndvi_z"
keep <- c("pixel_id", "iso_year", "iso_week", "week_start",
          ANOM_COLS, "spei_4w", "L2_code")
dt_align <- dt_align[, ..keep]
gc(verbose = FALSE)
cat(sprintf("    align slimmed: %s rows x %d cols\n",
            format(nrow(dt_align), big.mark = ","), ncol(dt_align)))

setorder(dt_align, pixel_id, week_start)
drop_px <- zstandardize_signals_per_pixel(dt_align, ANOM_COLS, NDVI_SIGNALS,
                                          min_valid_weeks = 30L)
if (length(drop_px) > 0L) {
  dt_align <- dt_align[!pixel_id %in% drop_px]
  cat(sprintf("    dropped %d pixels with <30 valid weeks\n",
              length(drop_px)))
}
dt_align[, (ANOM_COLS) := NULL]

# --- 3. Detect fires for ndvi_z + spei_4w at headline op-point ---
cat("\n[3] Detect fires (ndvi_z + spei_4w @ z=1.5, K=2)...\n")
t_fires <- Sys.time()
HEADLINES <- list(
  list(signal = "ndvi_z",  z = 1.5, K = 2L, is_raw_spei = FALSE),
  list(signal = "spei_4w", z = 1.5, K = 2L, is_raw_spei = TRUE)
)
fires_list <- list()
for (hdl in HEADLINES) {
  for (dir_ in c("onset", "recovery")) {
    fires <- detect_fires_global(dt_align, hdl$signal,
                                 hdl$z, hdl$K, dir_,
                                 is_raw_spei = hdl$is_raw_spei)
    if (!is.null(fires)) fires_list[[length(fires_list) + 1L]] <- fires
  }
}
fires_all <- rbindlist(fires_list, use.names = TRUE, fill = TRUE)
rm(dt_align, fires_list); gc(verbose = FALSE)
cat(sprintf("    fires: %s rows in %.1f min\n",
            format(nrow(fires_all), big.mark = ","),
            as.numeric(Sys.time() - t_fires, units = "mins")))

# --- 4. Match fires to events per (signal x direction) ---
cat("\n[4] Match fires to events at +/-8wk lead window...\n")
setkey(fires_all, signal_col, direction)

per_event_hits <- list()
for (sig in c("ndvi_z", "spei_4w")) {
  for (dir_ in c("onset", "recovery")) {
    ev_sub <- events_pixel[event_type == dir_,
                            .(pixel_id, week_start, ev_id = .I)]
    f_sub  <- fires_all[.(sig, dir_), nomatch = 0L,
                        .(pixel_id, week_start)]
    matched <- match_fires_to_events_vec(ev_sub, f_sub, lead_window_weeks = 8L)
    matched[, `:=`(signal = sig, direction = dir_)]
    per_event_hits[[length(per_event_hits) + 1L]] <- matched[, .(pixel_id, week_start, signal, direction, hit)]
  }
}
hits_long <- rbindlist(per_event_hits, use.names = TRUE)
hits_wide <- dcast(hits_long, pixel_id + week_start + direction ~ signal,
                   value.var = "hit")
setnames(hits_wide, c("ndvi_z", "spei_4w"), c("ndvi_hit", "spei_hit"))
rm(per_event_hits, hits_long, fires_all); gc(verbose = FALSE)

# Join hits back into events with their flash flags
ev_hits <- merge(events_pixel[, .(pixel_id, week_start, event_type,
                                   L2_code, nlcd_juliana,
                                   is_flash_d1, is_flash_d2)],
                 hits_wide, by.x = c("pixel_id", "week_start", "event_type"),
                 by.y = c("pixel_id", "week_start", "direction"))
cat(sprintf("    ev_hits: %s rows\n",
            format(nrow(ev_hits), big.mark = ",")))

# --- 5. Domain-wide summary per (subset x direction) ---
cat("\n[5] Domain-wide subset summary...\n")
summarize_subset <- function(dt, label) {
  rbindlist(lapply(c("onset", "recovery"), function(d) {
    sub <- dt[event_type == d]
    if (nrow(sub) == 0L) return(NULL)
    data.table(
      subset      = label,
      direction   = d,
      n_events    = nrow(sub),
      ndvi_hit    = mean(sub$ndvi_hit, na.rm = TRUE),
      spei_hit    = mean(sub$spei_hit, na.rm = TRUE),
      both_hit    = mean(sub$ndvi_hit &  sub$spei_hit, na.rm = TRUE),
      ndvi_only   = mean(sub$ndvi_hit & !sub$spei_hit, na.rm = TRUE),
      spei_only   = mean(!sub$ndvi_hit & sub$spei_hit, na.rm = TRUE),
      either_hit  = mean(sub$ndvi_hit |  sub$spei_hit, na.rm = TRUE)
    )
  }))
}

summary_dt <- rbindlist(list(
  summarize_subset(ev_hits,                              "all"),
  summarize_subset(ev_hits[is_flash_d1 == TRUE],         "flash_d1"),
  summarize_subset(ev_hits[is_flash_d2 == TRUE],         "flash_d2")
), use.names = TRUE)

cat("\n=== HEADLINE TABLE: NDVI hit vs spei_4w hit, by subset x direction ===\n")
print(summary_dt[, .(subset, direction, n_events,
                     ndvi_hit = round(ndvi_hit, 3),
                     spei_hit = round(spei_hit, 3),
                     both     = round(both_hit, 3),
                     ndvi_only = round(ndvi_only, 3),
                     spei_only = round(spei_only, 3),
                     either   = round(either_hit, 3))])

# Per-stratum (eco x LC) hit rates — needed for the 9.4 grass recovery
# exception claim. We only print/save; downstream readers can filter.
cat("\n[5b] Per-stratum (eco x LC) summary by subset x direction...\n")
summarize_stratum <- function(dt, label) {
  if (nrow(dt) == 0L) return(NULL)
  dt[, .(subset = label,
         n_events = .N,
         ndvi_hit = mean(ndvi_hit, na.rm = TRUE),
         spei_hit = mean(spei_hit, na.rm = TRUE),
         both_hit = mean(ndvi_hit &  spei_hit, na.rm = TRUE),
         ndvi_only = mean(ndvi_hit & !spei_hit, na.rm = TRUE),
         spei_only = mean(!ndvi_hit & spei_hit, na.rm = TRUE)),
     by = .(L2_code, nlcd_juliana, event_type)]
}
stratum_dt <- rbindlist(list(
  summarize_stratum(ev_hits,                              "all"),
  summarize_stratum(ev_hits[is_flash_d1 == TRUE],         "flash_d1"),
  summarize_stratum(ev_hits[is_flash_d2 == TRUE],         "flash_d2")
), use.names = TRUE)

cat("\n--- 9.4 grass: NDVI hit rate by subset x direction ---\n")
print(stratum_dt[L2_code == "9.4" & nlcd_juliana == "grassland",
                  .(subset, event_type, n_events,
                    ndvi_hit = round(ndvi_hit, 3),
                    spei_hit = round(spei_hit, 3))])

cat("\n--- 9.4 crop: NDVI hit rate by subset x direction ---\n")
print(stratum_dt[L2_code == "9.4" & nlcd_juliana == "crop",
                  .(subset, event_type, n_events,
                    ndvi_hit = round(ndvi_hit, 3),
                    spei_hit = round(spei_hit, 3))])

# --- 6. Save ---
saveRDS(list(
  domain_summary = summary_dt,
  stratum_summary = stratum_dt,
  ev_hits_sample = ev_hits[sample(.N, min(50000, .N))],  # sample for QC
  meta = list(
    signal_pair    = c("ndvi_z", "spei_4w"),
    op_point       = list(z = 1.5, K = 2L, lead_window_weeks = 8L),
    is_raw_spei    = TRUE,
    sources        = list(
      flash_drought_10y = my_paths$flash_drought_10y,
      align_10y         = my_paths$align_10y
    ),
    runtime_min    = as.numeric(Sys.time() - t_start, units = "mins"),
    created        = format(Sys.time(), "%Y-%m-%d %H:%M:%S %Z")
  )
), my_paths$out_file, compress = "xz")

cat(sprintf("\nDone. Total: %.1f min. Saved: %s (%.1f KB)\n",
            as.numeric(Sys.time() - t_start, units = "mins"),
            basename(my_paths$out_file),
            file.size(my_paths$out_file) / 1024))
