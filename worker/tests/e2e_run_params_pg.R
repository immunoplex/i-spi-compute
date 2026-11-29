#!/usr/bin/env Rscript
# =============================================================================
# e2e_run_params_pg.R -- calib_run.params of a job with several fit groups,
# against a LOCAL throwaway PostgreSQL (never the shared DB).
#
# A job fits one group (antigen x feature) at a time and every group saves into
# the job's single calib_run row. Before i-spi-compute 1.4.1 the upsert replaced
# params, so the row kept only the LAST group's noise model, response
# adjustment and per-curve hook summary. Checked here:
#   A  two groups saved in turn -> params.groups holds both records; hook.curves
#      holds both groups' curves; top-level keys are the last group's
#   B  the first group saved again (a retry) -> its record and hook rows are
#      replaced, not duplicated; the other group's are kept
#   C  the backfill's per-curve lookup (BF_GROUP_PARAMS_JOIN) returns each
#      curve's own group's noise model and offset
#   D  a run stored before 1.4.1 (no params.groups) -> the lookup falls back to
#      the top-level keys
#   E  a group with hook handling 'none' after a 'mask' group -> the mask
#      group's hook rows are kept
#
# Wrapper: e2e_run_params_pg.sh starts/stops the temp server. Env: PGPORT
# (default 54332), CORE_DDL (path to curveRcore R/calib_schema.sql).
# =============================================================================
suppressMessages({library(DBI); library(RPostgres); library(jsonlite)})
exec <- function(con, sql) invisible(DBI::dbExecute(con, sql))

port <- Sys.getenv("PGPORT", "54332")
ddl  <- Sys.getenv("CORE_DDL")
here <- normalizePath(file.path(dirname(sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[1])), ".."))
stopifnot(file.exists(ddl))
source(file.path(here, "flatten_and_save.R"))
source(file.path(here, "backfill_point_estimates.R"))

admin <- dbConnect(RPostgres::Postgres(), dbname = "postgres", host = "localhost",
                   port = as.integer(port), user = "tester")
exec(admin, "DROP DATABASE IF EXISTS e2e_params")
exec(admin, "CREATE DATABASE e2e_params")
dbDisconnect(admin)
con <- dbConnect(RPostgres::Postgres(), dbname = "e2e_params", host = "localhost",
                 port = as.integer(port), user = "tester")

# calib_run exactly as the core DDL defines it (CREATE + the manifest ALTER);
# calib_fit reduced to the columns the lookups read.
sql <- readLines(ddl, warn = FALSE)
i <- grep("^CREATE TABLE IF NOT EXISTS madi_results.calib_run", sql)[1]
j <- i + which(grepl("^\\);", sql[(i + 1):length(sql)]))[1]
exec(con, "CREATE SCHEMA madi_results")
exec(con, paste(sql[i:j], collapse = "\n"))
exec(con, "ALTER TABLE madi_results.calib_run ADD COLUMN IF NOT EXISTS manifest jsonb")
exec(con, "CREATE TABLE madi_results.calib_fit (curve_id bigint, method text,
                  is_best boolean, job_id varchar(64))")

n_fail <- 0L
check <- function(tag, ok, what) {
  cat(sprintf("[%s] %s  %s\n", tag, if (isTRUE(ok)) "PASS" else "FAIL", what))
  if (!isTRUE(ok)) n_fail <<- n_fail + 1L
}

# One group's params as .meta_json() writes them.
group_params <- function(noise, offset, hook_curves = NULL, handling = "mask") {
  hook <- list(handling = handling, source = "hook_handling", hook_mask_sd = 1,
               hook_mask_max_levels = 0)
  if (!is.null(hook_curves)) hook$curves <- hook_curves
  as.character(toJSON(list(chains = 4, noise_model = noise,
                           response_adjustment = list(blank_value = 0, offset = offset),
                           hook = hook), auto_unbox = TRUE, null = "null", digits = NA))
}
hook_rows <- function(ids, detected) data.frame(curve_id = ids, hook_detected = detected,
                                                n_masked = as.integer(detected) * 2L)
save_group <- function(job, params, ids) {
  run <- data.frame(job_id = job, method = "frequentist", package = "curveRfreq",
                    version = NA, best_model = "logistic5", params = params,
                    status = "completed", stringsAsFactors = FALSE)
  run$params <- .with_group_record(run$params, ids)
  invisible(.upsert_run(con, "madi_results", run, curve_ids = ids))
}
params_of <- function(job) fromJSON(dbGetQuery(con, sprintf(
  "SELECT params::text AS p FROM madi_results.calib_run WHERE job_id = '%s'", job))$p,
  simplifyVector = FALSE)
grp_ids <- function(p) lapply(p$groups, function(g) sort(as.numeric(unlist(g$curve_ids))))
hook_ids <- function(p) sort(vapply(p$hook$curves, function(e) e$curve_id, numeric(1)))

# ---- A: two groups, saved in turn ------------------------------------------
g1 <- c(101, 102, 103); g2 <- c(201, 202, 167749)
save_group("job-A", group_params("add_prop", 0.25, hook_rows(g1, c(TRUE, FALSE, TRUE))), g1)
save_group("job-A", group_params("constant", 0,    hook_rows(g2, c(FALSE, TRUE, FALSE))), g2)
p <- params_of("job-A")
check("A", length(p$groups) == 2, "params.groups has one record per group")
check("A", identical(grp_ids(p), list(g1, g2)), "each record lists its group's curve ids")
check("A", identical(vapply(p$groups, function(g) g$noise_model, ""), c("add_prop", "constant")),
      "each record keeps its own noise model")
check("A", identical(vapply(p$groups, function(g) g$response_adjustment$offset, 0), c(0.25, 0)),
      "each record keeps its own response offset")
check("A", identical(hook_ids(p), sort(c(g1, g2))), "hook.curves holds both groups' curves")
check("A", is.null(p$groups[[1]]$hook$curves) && identical(p$groups[[1]]$hook$handling, "mask"),
      "group record keeps the hook settings without the per-curve rows")
check("A", identical(p$noise_model, "constant") && p$chains == 4,
      "top-level keys are the last group's (readers before 1.4.1)")

# ---- B: the first group again (retry) -------------------------------------
save_group("job-A", group_params("add_prop", 0.5, hook_rows(g1, c(FALSE, FALSE, FALSE))), g1)
p <- params_of("job-A")
check("B", length(p$groups) == 2, "still one record per group (replaced, not duplicated)")
check("B", identical(sort(unlist(lapply(p$groups, function(g) g$response_adjustment$offset))), c(0, 0.5)),
      "the retried group's record has its new offset")
check("B", length(p$hook$curves) == 6 && identical(hook_ids(p), sort(c(g1, g2))),
      "hook.curves: six curves, none duplicated")
hk <- Filter(function(e) e$curve_id %in% g1, p$hook$curves)
check("B", !any(vapply(hk, function(e) isTRUE(e$hook_detected), TRUE)),
      "the retried group's hook rows are the new ones")

# ---- C/D: per-curve lookup as the backfill reads it -------------------------
exec(con, "INSERT INTO madi_results.calib_run (job_id, method, params) VALUES
  ('job-old', 'frequentist', '{\"noise_model\": \"add_prop\", \"response_adjustment\": {\"offset\": 0.75}}')")
exec(con, "INSERT INTO madi_results.calib_fit VALUES
  (101, 'frequentist', TRUE, 'job-A'), (201, 'frequentist', TRUE, 'job-A'),
  (167749, 'frequentist', TRUE, 'job-A'), (901, 'frequentist', TRUE, 'job-old')")
lk <- dbGetQuery(con, paste0(
  "SELECT f.curve_id, gp.p ->> 'noise_model' AS noise_model,
          (gp.p -> 'response_adjustment' ->> 'offset')::float8 AS offset
     FROM madi_results.calib_fit f
     LEFT JOIN madi_results.calib_run r ON r.job_id = f.job_id ", BF_GROUP_PARAMS_JOIN, "
    ORDER BY f.curve_id"))
lk$curve_id <- as.numeric(lk$curve_id)
check("C", identical(lk$noise_model[lk$curve_id == 101], "add_prop") && lk$offset[lk$curve_id == 101] == 0.5,
      "curve 101 reads its own group (add_prop, offset 0.5)")
check("C", identical(lk$noise_model[lk$curve_id %in% c(201, 167749)], c("constant", "constant")) &&
           all(lk$offset[lk$curve_id %in% c(201, 167749)] == 0),
      "curves 201 and 167749 read theirs (constant, offset 0)")
check("D", identical(lk$noise_model[lk$curve_id == 901], "add_prop") && lk$offset[lk$curve_id == 901] == 0.75,
      "a run without params.groups falls back to the top-level keys")

# ---- E: a 'none' group after a 'mask' group --------------------------------
save_group("job-E", group_params("add_prop", 0, hook_rows(g1, c(TRUE, TRUE, FALSE))), g1)
save_group("job-E", group_params("add_prop", 0, NULL, handling = "none"), g2)
p <- params_of("job-E")
check("E", identical(hook_ids(p), g1), "the mask group's hook rows are kept")
check("E", identical(vapply(p$groups, function(g) g$hook$handling, ""), c("mask", "none")),
      "each record keeps its own hook handling")

# ---- single-group job and empty params: unchanged behaviour ---------------
save_group("job-1", group_params("constant", 0, hook_rows(g1, c(FALSE, FALSE, FALSE))), g1)
p <- params_of("job-1")
check("S", length(p$groups) == 1 && identical(hook_ids(p), g1), "single-group job: one record, its hook rows")
check("S", is.na(.with_group_record(NA_character_, g1)), "NA params pass through")

dbDisconnect(con)
cat(sprintf("\n%d check(s) failed\n", n_fail))
quit(status = if (n_fail) 1L else 0L)
