#!/usr/bin/env Rscript
# =============================================================================
# e2e_scaling_preprod.R -- end-to-end check that changing Top Standard
# Concentration (standard_curve_concentration) in the settings cascade scales
# the stored concentrations, through the real path: cascade -> worker -> fit ->
# madi_results.calib_*.
#
# READ-ONLY. Runs inside the compute worker pod (DB_* env set there), so no
# sample-level row leaves the cluster: the snapshot stays in the pod and the
# comparison prints aggregates only.
#
#   1. snapshot: record the current fits and the resolved setting per curve
#        Rscript e2e_scaling_preprod.R snapshot <project_id> <study> <experiment>
#   2. In I-SPI: change Top Standard Concentration for that experiment (at the
#      level where it is set; see the settings sheet's antigen_feature_values),
#      then refit both engines.
#   3. compare: every concentration should have moved by new/old setting
#        Rscript e2e_scaling_preprod.R compare  <project_id> <study> <experiment>
#
# Expected (see test-standard_concentration_scaling.R for the tolerances):
#   frequentist  final_concentration, censor bounds: ratio = new/old within
#                0.5% (exact for the inverse, grid resolution for the bounds);
#                censor_class unchanged
#   bayesian     within Monte Carlo error (a few %)
# The snapshot is /tmp/ispi_scaling_<project>_<study>_<experiment>.rds in the pod.
# =============================================================================
suppressMessages(library(DBI))
a <- commandArgs(TRUE)
if (length(a) != 4 || !a[1] %in% c("snapshot", "compare"))
  stop("usage: e2e_scaling_preprod.R snapshot|compare <project_id> <study> <experiment>")
mode <- a[1]; proj <- as.integer(a[2]); study <- a[3]; expt <- a[4]
snap_file <- sprintf("/tmp/ispi_scaling_%d_%s_%s.rds", proj, gsub("[^A-Za-z0-9_-]", "_", study),
                     gsub("[^A-Za-z0-9_-]", "_", expt))

con <- dbConnect(RPostgres::Postgres(), host = Sys.getenv("DB_HOST"), port = Sys.getenv("DB_PORT"),
                 dbname = Sys.getenv("DB_NAME"), user = Sys.getenv("DB_USER"),
                 password = Sys.getenv("DB_PASSWORD"))
on.exit(dbDisconnect(con), add = TRUE)
q <- function(sql, ...) {
  p <- list(...)
  if (length(p)) dbGetQuery(con, sql, params = p) else dbGetQuery(con, sql)
}

curves <- q("SELECT curve_id, antigen, feature, plateid FROM madi_results.curve_lookup
              WHERE project_id = $1 AND study_accession = $2 AND experiment_accession = $3",
            proj, study, expt)
if (!nrow(curves)) stop("no curves for this project / study / experiment")
ids <- paste(sprintf("%.0f", as.numeric(curves$curve_id)), collapse = ",")

read_state <- function() {
  sc <- q(sprintf("SELECT curve_id, value_text::float8 AS sc, tier_rank
                     FROM madi_results.resolve_settings_batch(ARRAY[%s]::bigint[])
                    WHERE param_name = 'standard_curve_concentration'", ids))
  tb <- function(t, keys) {
    cols <- paste(c("curve_id", "method", keys, "final_concentration", "censor_class",
                    "censor_lower", "censor_upper", "pcov"), collapse = ", ")
    d <- tryCatch(q(sprintf("SELECT %s FROM madi_results.%s WHERE curve_id IN (%s)", cols, t, ids)),
                  error = function(e) data.frame())
    if (nrow(d)) d$key <- do.call(paste, c(d[c("curve_id", "method", keys)], sep = "|"))
    d
  }
  diag <- q(sprintf("SELECT d.curve_id, d.method, d.lloq_conc, d.uloq_conc, d.lower_lod_conc
                       FROM madi_results.calib_diagnostics d
                       JOIN madi_results.calib_fit f ON f.curve_id = d.curve_id AND f.method = d.method
                        AND f.model_name = d.model_name AND f.is_best
                      WHERE d.curve_id IN (%s)", ids))
  diag$key <- paste(diag$curve_id, diag$method, sep = "|")
  list(taken_at = Sys.time(), sc = sc,
       standards = tb("calib_standards", c("well")),
       controls  = tb("calib_controls",  c("well", "sampleid")),
       samples   = tb("calib_samples",   c("sampleid", "dilution", "patientid", "timeperiod")),
       diagnostics = diag)
}

if (mode == "snapshot") {
  st <- read_state()
  saveRDS(st, snap_file)
  cat(sprintf("snapshot %s: %d curves; top concentration %s; rows: standards %d, controls %d, samples %d\n",
              snap_file, nrow(curves), paste(sort(unique(st$sc$sc)), collapse = "/"),
              nrow(st$standards), nrow(st$controls), nrow(st$samples)))
  quit(save = "no")
}

old <- readRDS(snap_file)
new <- read_state()
expect_ratio <- merge(old$sc[, c("curve_id", "sc")], new$sc[, c("curve_id", "sc")],
                      by = "curve_id", suffixes = c("_old", "_new"))
expect_ratio$k <- expect_ratio$sc_new / expect_ratio$sc_old
cat(sprintf("snapshot taken %s; top concentration old %s -> new %s\n", format(old$taken_at),
            paste(sort(unique(expect_ratio$sc_old)), collapse = "/"),
            paste(sort(unique(expect_ratio$sc_new)), collapse = "/")))
if (all(abs(expect_ratio$k - 1) < 1e-12))
  cat("NOTE: the resolved setting has not changed; change it in I-SPI and refit first.\n")

summ <- function(name, o, n, cols) {
  m <- merge(o, n, by = "key", suffixes = c("_old", "_new"))
  m$k <- expect_ratio$k[match(m$curve_id_old, expect_ratio$curve_id)]
  out <- list()
  for (meth in sort(unique(m$method_old))) {
    mm <- m[m$method_old == meth, ]
    for (cn in cols) {
      x <- mm[[paste0(cn, "_old")]]; y <- mm[[paste0(cn, "_new")]]
      ok <- is.finite(x) & is.finite(y) & x > 0
      r <- (y[ok] / x[ok]) / mm$k[ok]
      out[[length(out) + 1]] <- data.frame(
        table = name, method = meth, column = cn, n_matched = sum(ok),
        median_ratio_vs_expected = if (any(ok)) round(stats::median(r), 5) else NA,
        max_rel_error = if (any(ok)) signif(max(abs(r - 1)), 3) else NA)
    }
    if ("censor_class_old" %in% names(mm))
      out[[length(out) + 1]] <- data.frame(
        table = name, method = meth, column = "censor_class (n changed)",
        n_matched = nrow(mm), median_ratio_vs_expected = NA,
        max_rel_error = sum(mm$censor_class_old != mm$censor_class_new, na.rm = TRUE))
  }
  cat(sprintf("%s: %d rows before, %d after, %d matched\n", name, nrow(o), nrow(n), nrow(m)))
  do.call(rbind, out)
}
res <- rbind(
  summ("standards", old$standards, new$standards, c("final_concentration", "censor_lower", "censor_upper")),
  summ("controls",  old$controls,  new$controls,  c("final_concentration", "censor_lower", "censor_upper")),
  summ("samples",   old$samples,   new$samples,   c("final_concentration", "censor_lower", "censor_upper")),
  summ("diagnostics (best model)", old$diagnostics, new$diagnostics,
       c("lloq_conc", "uloq_conc", "lower_lod_conc")))
options(width = 200)
print(res, row.names = FALSE)
cat("\nPASS criteria: median ratio vs expected = 1; frequentist max_rel_error <= 0.005 and",
    "no censor_class change; bayesian max_rel_error a few % (Monte Carlo).\n")
