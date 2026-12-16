# One-off verification: does stored per-granule NDVI match an independent recompute
# from raw bands, and which Fmask rule produced it?  Read-only.
# Usage: Rscript verify_raw_vs_ndvi.R sample.csv out.csv
library(terra)
args <- commandArgs(TRUE); smp <- read.csv(args[1], stringsAsFactors = FALSE)
nir_band <- function(s) if (s == "L30") "B05" else "B8A"
res <- lapply(seq_len(nrow(smp)), function(i) {
  r <- smp[i, ]
  base <- file.path(r$dir, r$gran)
  out <- data.frame(gran = r$gran, sensor = r$sensor, year = r$year, doy = r$doy, season = r$season)
  tryCatch({
    red <- values(rast(paste0(base, ".B04.tif")), mat = FALSE)
    nir <- values(rast(paste0(base, ".", nir_band(r$sensor), ".tif")), mat = FALSE)
    fm  <- values(rast(paste0(base, ".Fmask.tif")), mat = FALSE)
    fm[is.na(fm)] <- 255L   # terra reads the declared Fmask nodata (255, fill) as NA (seen on S30)
    st  <- values(rast(r$ndvi), mat = FALSE)
    fillv <- is.na(red) | is.na(nir) | red == -9999 | nir == -9999
    den <- nir + red
    ref <- ifelse(fillv | den == 0, NA_real_, (nir - red) / den)
    mA <- fm %in% c(1, 2, 3, 255)                       # live script rule
    mB <- bitwAnd(as.integer(fm), 62L) != 0 | fm == 255  # documented rule: bits 1-5 + fill
    sv <- !is.na(st); rv <- !is.na(ref)
    both <- sv & rv
    refA <- rv & !mA; refB <- rv & !mB
    ok <- rv & !mA   # pixels the live rule keeps
    tv <- sort(table(fm[ok]), decreasing = TRUE); tv <- head(tv / sum(tv), 6)
    top_vals <- paste(sprintf("%s:%.3f", names(tv), tv), collapse = " ")
    fl <- function(b) mean(bitwAnd(as.integer(fm[ok]), b) != 0)
    cbind(out, n = length(st), n_ref_valid = sum(rv), n_stored_valid = sum(sv),
      max_abs_diff = if (any(both)) max(abs(st[both] - ref[both])) else NA,
      n_diff_gt_1e4 = sum(abs(st[both] - ref[both]) > 1e-4),
      mism_ruleA = sum(sv != refA), mism_ruleB = sum(sv != refB),
      exact_A = sum(sv != refA) == 0, exact_B = sum(sv != refB) == 0,
      stored_na_ref_valid = sum(!sv & rv), stored_valid_ref_na = sum(sv & !rv),
      stored_out_of_range = sum(st[sv] < -1 | st[sv] > 1),
      keptA_frac_cirrus = fl(1L), keptA_frac_cloud = fl(2L), keptA_frac_adj = fl(4L),
      keptA_frac_shadow = fl(8L), keptA_frac_snow = fl(16L), keptA_frac_water = fl(32L),
      keptA_frac_any_B = mean(mB[ok]), top_vals_kept_by_A = top_vals, extra_masked_by_B_frac_of_refvalid = sum(rv & mB & !mA) / sum(rv))
  }, error = function(e) cbind(out, err = conditionMessage(e)))
})
data.table::fwrite(data.table::rbindlist(res, fill = TRUE), args[2])
cat("done", nrow(smp), "\n")
