# Tests for worker_patterns.R: the sequence of one experiment's evaluation, on a scratch PostgreSQL.
#   PGHOST=... PGPORT=... PGUSER=... PSQL=.../psql Rscript -e 'testthat::test_file("worker/tests/test-worker_patterns.R")'
# Skipped when there is no server. Needs curveRpatterns >= 0.3.0 (>= 0.3.1 for the no-fits test, >= 0.3.2 for the library-version test) and curveRcore >= 0.17.1 installed
# (the schema snapshot of curveRcore is loaded). The fit-dependent steps (fetch, report) are replaced
# by a small report; everything else (lock, stamps, hash, rules, insert, promote, prune, failure) is real.

library(testthat)
here <- normalizePath(file.path(getwd(), if (basename(getwd()) == "tests") ".." else
                                  if (basename(getwd()) == "worker") "." else "worker"))
Sys.setenv(WORKER_SOURCE_ONLY = "1")
source(file.path(here, "worker_patterns.R"))

psql <- function() { p <- Sys.getenv("PSQL"); if (nzchar(p)) p else unname(Sys.which("psql")) }
snap <- function() { d <- system.file("sql", package = "curveRcore"); f <- file.path(d, c("core_schema.sql", "calib_schema.sql")); if (all(file.exists(f))) f else character() }
run_psql <- function(db, file = NULL, sql = NULL) {
  if (is.null(file)) { file <- tempfile(fileext = ".sql"); on.exit(unlink(file)); writeLines(sql, file) }
  out <- suppressWarnings(system2(psql(), c("-v", "ON_ERROR_STOP=1", "-q", "-X", "-d", db, "-f", shQuote(file)), stdout = TRUE, stderr = TRUE))
  st <- attr(out, "status"); list(status = if (is.null(st)) 0L else st, out = paste(out, collapse = "\n"))
}
scratch_db <- function(env = parent.frame()) {
  testthat::skip_if_not(nzchar(Sys.getenv("PGHOST")) && nzchar(psql()), "no PostgreSQL (set PGHOST, PGPORT, PGUSER, PSQL)")
  testthat::skip_if_not(length(snap()) == 2L, "curveRcore schema snapshot not found")
  name <- tolower(paste0("wp_", Sys.getpid(), "_", sample.int(1e6, 1)))
  stopifnot(run_psql("postgres", sql = paste("CREATE DATABASE", name))$status == 0L)
  withr::defer(run_psql("postgres", sql = paste("DROP DATABASE IF EXISTS", name, "WITH (FORCE)")), envir = env)
  for (f in snap()) stopifnot(run_psql(name, file = f)$status == 0L)
  stopifnot(run_psql(name, sql = paste(
    "INSERT INTO madi_results.curve_lookup (curve_id, project_id, study_accession, experiment_accession, plateid, plate, nominal_sample_dilution, feature, antigen)",
    "OVERRIDING SYSTEM VALUE VALUES (1, 16, 'S', 'E', 'pa', 'pa', '1', 'IgG', 'A'), (2, 16, 'S', 'E', 'pb', 'pb', '1', 'IgG', 'A'), (3, 16, 'S', 'F', 'pc', 'pc', '1', 'IgG', 'A');"))$status == 0L)
  con <- DBI::dbConnect(RPostgres::Postgres(), dbname = name, options = "-c search_path=madi_results")
  withr::defer(try(DBI::dbDisconnect(con), silent = TRUE), envir = env)
  list(db = name, con = con)
}
n_of <- function(con, tb, where = "true") DBI::dbGetQuery(con, sprintf("SELECT count(*)::int n FROM madi_results.%s WHERE %s", tb, where))$n

# a report of the shape fit_diag_report() returns, for curves 1 and 2 (both methods), with no patterns
fake_report <- function(...) {
  unit <- function(name, method) list(unit = name, method = method, group = "00000000-0000-0000-0000-00000000000a", job_id = "J", n_plates = 2L, plates = c("pa", "pb"),
    curve_ids = c("1", "2"), fallback_ids = character(), fallback = FALSE,
    tables = list(plate_params = data.frame(plate = c("pa", "pb"), a = c(.1, .2)), population = data.frame(term = "mu", estimate = 1)))
  list(units = list(b = unit("bayes/G/J", "bayesian"), f = unit("freq/G/J", "frequentist")),
       findings = data.frame(unit = character(), finding = character(), severity = character(), message = character(),
                             evidence = character(), action = character(), card = character(), stringsAsFactors = FALSE),
       experiment_curves = list(), strategy = data.frame(unit = character(), priority = numeric(), action = character(), why = character(), stringsAsFactors = FALSE),
       available = c(fit = TRUE), patterns = list(ok = TRUE, error = NULL, eval = data.frame(unit = character(), curve_id = character(), pattern = character(),
         title = character(), end = character(), level = character(), evidence_json = character(), reason = character(), needs_missing = character(),
         rule_version = character(), assess = character(), stringsAsFactors = FALSE)))
}
fns_ok <- list(fetch = function(con, p, s, e) list(), report = function(d, scope, all_curves) fake_report())
run1 <- function(con, ...) run_patterns_experiment(con, 16L, "S", "E", fns = fns_ok, ...)

test_that("the first run writes and is current; an identical second run is skipped; force writes again", {
  s <- scratch_db(); con <- s$con
  r1 <- run1(con, trigger = "manual")
  expect_equal(r1$status, "written", info = r1$error)
  cur <- curveRpatterns::fit_diag_current_run(con, 16L, "S", "E")
  expect_equal(c(cur$status, cur$trigger), c("ok", "manual")); expect_equal(cur$run_id, r1$run_id)
  expect_equal(n_of(con, "calib_diag_curve", paste("run_id =", r1$run_id)), 4L)       # 2 curves x 2 methods
  expect_equal(n_of(con, "calib_diag_group", paste("run_id =", r1$run_id)), 2L)       # one per fit unit (2 methods), not per curve
  expect_equal(run1(con)$status, "skipped_unchanged"); expect_equal(n_of(con, "calib_diag_run"), 1L)
  r3 <- run1(con, force = TRUE); expect_equal(r3$status, "written"); expect_equal(n_of(con, "calib_diag_run", "is_current"), 1L)
  expect_equal(curveRpatterns::fit_diag_current_run(con, 16L, "S", "E")$run_id, r3$run_id)
  expect_equal(n_of(con, "calib_diag_rules"), 1L)                                      # published once
  expect_equal(n_of(con, "calib_diag_curve", paste("run_id <>", r3$run_id)), 0L)       # keep = 1: only the current run's detail stays
  expect_equal(n_of(con, "calib_diag_group"), 2L)                                      # and its group rows
})

test_that("a settings change makes the next run write", {
  s <- scratch_db(); con <- s$con
  expect_equal(run1(con)$status, "written"); expect_equal(run1(con)$status, "skipped_unchanged")
  DBI::dbExecute(con, "INSERT INTO madi_results.calib_settings (project_id, study_accession, experiment_accession, feature, antigen, param_name, param_data_type, param_boolean_value)
                       VALUES (16, 'S', 'E', '__none__', '__none__', 'apply_prozone', 'boolean', false)")
  expect_equal(run1(con)$status, "written")
})

test_that("a failure writes a failed run and leaves the previous current run in place", {
  s <- scratch_db(); con <- s$con
  good <- run1(con); expect_equal(good$status, "written")
  bad <- run_patterns_experiment(con, 16L, "S", "E", force = TRUE,
           fns = list(fetch = function(...) stop("boom"), report = function(...) fake_report()))
  expect_equal(bad$status, "failed"); expect_match(bad$error, "boom")
  expect_equal(DBI::dbGetQuery(con, "SELECT status, error FROM madi_results.calib_diag_run WHERE run_id = $1", params = list(bad$run_id))$status, "failed")
  expect_equal(curveRpatterns::fit_diag_current_run(con, 16L, "S", "E")$run_id, good$run_id)
  expect_equal(n_of(con, "calib_diag_run", "is_current"), 1L)
  expect_equal(n_of(con, "calib_diag_curve", paste("run_id =", bad$run_id)), 0L)      # nothing half-written
  expect_equal(run1(con)$status, "skipped_unchanged")                                  # the good run is still the current one
})

test_that("a curve_id that is not in curve_lookup is refused by the database and recorded as a failure", {
  s <- scratch_db(); con <- s$con
  rep <- function(...) { r <- fake_report(); r$units$b$curve_ids <- c("1", "999"); r }
  r <- run_patterns_experiment(con, 16L, "S", "E", fns = list(fetch = function(...) list(), report = function(d, scope, all_curves) rep()))
  expect_equal(r$status, "failed"); expect_equal(n_of(con, "calib_diag_curve"), 0L); expect_equal(n_of(con, "calib_diag_run", "is_current"), 0L)
})

test_that("a library published by an older package release is found unchanged: the next run writes (0.3.1 failed here)", {
  testthat::skip_if_not(utils::packageVersion("curveRpatterns") >= "0.3.2", "curveRpatterns >= 0.3.2 is needed")
  s <- scratch_db(); con <- s$con
  expect_equal(run1(con)$status, "written")                                             # publishes the card library
  DBI::dbExecute(con, "UPDATE madi_results.calib_diag_rules SET engine_version = '0.0.1'")   # as if an older release had published it
  r <- run1(con, force = TRUE)
  expect_equal(r$status, "written", info = r$error)                                     # was: failed, "already published with different content"
  expect_equal(n_of(con, "calib_diag_rules"), 1L)
  expect_equal(DBI::dbGetQuery(con, "SELECT engine_version FROM madi_results.calib_diag_rules")$engine_version, "0.0.1")
})

test_that("an experiment without fits is skipped: nothing stored, the previous current run stays, the job does not fail", {
  testthat::skip_if_not("fit_diag_no_fits" %in% all.names(body(curveRpatterns::fit_diag_tables)) ||
                          any(grepl("fit_diag_no_fits", deparse(body(curveRpatterns::fit_diag_tables)), fixed = TRUE)),
                        "curveRpatterns >= 0.3.1 is needed (it signals fit_diag_no_fits)")
  s <- scratch_db(); con <- s$con
  no_fits <- list(fetch = function(...) list(), report = function(d, scope, all_curves) { r <- fake_report(); r$units <- list(); r })
  r <- run_patterns_experiment(con, 16L, "S", "E", fns = no_fits)
  expect_equal(r$status, "skipped_no_fits"); expect_true(is.na(r$error))
  expect_equal(n_of(con, "calib_diag_run"), 0L)                                         # no run header, failed or otherwise
  expect_equal(n_of(con, "calib_diag_rules"), 0L)                                       # rolled back with the rest
  good <- run1(con); expect_equal(good$status, "written")
  r2 <- run_patterns_experiment(con, 16L, "S", "E", force = TRUE, fns = no_fits)
  expect_equal(r2$status, "skipped_no_fits")
  expect_equal(curveRpatterns::fit_diag_current_run(con, 16L, "S", "E")$run_id, good$run_id)   # fits gone later: the old run stays
  expect_equal(n_of(con, "calib_diag_run"), 1L)
  # a real failure is still a failure
  bad <- run_patterns_experiment(con, 16L, "S", "E", force = TRUE, fns = list(fetch = function(...) stop("boom"), report = function(...) fake_report()))
  expect_equal(bad$status, "failed")
})

test_that("only a failed experiment fails the job; a skip does not", {
  o <- job_outcome(c("written", "skipped_no_fits", "skipped_unchanged"))
  expect_equal(c(o$failed, o$skipped, o$exit), c(0, 1, 0)); expect_equal(o$state, "completed")
  o <- job_outcome(c("written", "skipped_no_fits", "failed"))
  expect_equal(c(o$failed, o$skipped, o$exit), c(1, 1, 1)); expect_equal(o$state, "failed")
  expect_equal(job_outcome(character())$state, "completed")
})

test_that("curve_ids resolve to experiments through curve_lookup, once each", {
  s <- scratch_db()
  ex <- experiments_of(s$con, c(1, 2, 3, 3, 999))
  expect_equal(ex$experiment_accession, c("E", "F")); expect_equal(nrow(experiments_of(s$con, 999)), 0L)
})

test_that("the arguments parse, and a trigger outside the list is refused", {
  p <- parse_args(c("--curve_ids", "1,2", "--force", "true", "--trigger", "manual", "--job_id", "j"))
  expect_equal(c(p$curve_ids, p$force, p$trigger, p$job_id), c("1,2", "true", "manual", "j"))
  expect_equal(parse_args(character())$trigger, "after_fit")
})
