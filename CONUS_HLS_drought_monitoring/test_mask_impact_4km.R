# One-off diagnostic: how much does re-masking with the documented Fmask bit rule change
# the per-scene 4 km medians produced by 01_aggregate_to_4km_parallel.R?  Read-only on /data.
# Aggregation logic copied from aggregate_scene_to_4km() (median, min 5 px, [-1,1] clamp).
# Usage: Rscript test_mask_impact_4km.R sample2.csv out_cells.csv out_scenes.csv [cores]
library(terra); library(dplyr); library(data.table); library(parallel)
a <- commandArgs(TRUE); smp <- read.csv(a[1], stringsAsFactors = FALSE); cores <- if (length(a) >= 4) as.integer(a[4]) else 12L
create_4km_grid <- function(resolution = 4000, bbox_latlon = c(-104.5, 37.0, -82.0, 47.5)) {
  bb <- project(vect(data.frame(x = bbox_latlon[c(1,3,3,1,1)], y = bbox_latlon[c(2,2,4,4,2)]), geom = c("x","y"), crs = "EPSG:4326"), "EPSG:5070")
  g <- rast(extent = ext(bb), resolution = resolution, crs = "EPSG:5070"); values(g) <- 1:ncell(g); g }
agg <- function(ids, v) {
  v[v < -1 | v > 1] <- NA
  df <- data.frame(pixel_id = ids, ndvi = v); df <- df[!is.na(df$pixel_id) & !is.na(df$ndvi), ]
  if (!nrow(df)) return(NULL)
  r <- df %>% group_by(pixel_id) %>% summarise(ndvi = median(ndvi), n = n(), .groups = "drop") %>% filter(n >= 5)
  if (!nrow(r)) NULL else r }
one <- function(i) {
  r <- smp[i, ]
  tryCatch({
    grid <- create_4km_grid(); nd <- rast(r$ndvi)
    g30 <- resample(project(grid, crs(nd), method = "near"), nd, method = "near")
    ids <- values(g30, mat = FALSE); st <- values(nd, mat = FALSE)
    fm <- values(rast(r$fmask), mat = FALSE); fm[is.na(fm)] <- 255L
    bad <- bitwAnd(as.integer(fm), 62L) != 0 | fm == 255L   # documented rule: bits 1-5 + fill
    cor <- st; cor[bad] <- NA
    A <- agg(ids, st); B <- agg(ids, cor)
    cells <- merge(if (is.null(A)) data.frame(pixel_id=integer(), ndvi_A=numeric(), n_A=integer()) else setNames(as.data.frame(A), c("pixel_id","ndvi_A","n_A")),
                   if (is.null(B)) data.frame(pixel_id=integer(), ndvi_B=numeric(), n_B=integer()) else setNames(as.data.frame(B), c("pixel_id","ndvi_B","n_B")), by = "pixel_id", all = TRUE)
    cells$gran <- r$gran; cells$year <- r$year; cells$sensor <- r$sensor; cells$doy <- r$doy; cells$gen <- r$gen
    cells
  }, error = function(e) { message("ERR ", r$gran, ": ", conditionMessage(e)); NULL })
}
res <- mclapply(seq_len(nrow(smp)), one, mc.cores = cores, mc.preschedule = FALSE)
fwrite(rbindlist(res, fill = TRUE), a[2]); cat("done", sum(!sapply(res, is.null)), "of", nrow(smp), "\n")
