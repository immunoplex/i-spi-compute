#!/usr/bin/env Rscript
# =============================================================================
# worker_patterns.R -- the `patterns` job: evaluate the fit patterns of experiments and store
# them (curveRpatterns >= 0.2.0).
#
# A separate process from calibration and weights jobs, like worker_weights.R: it reads what the
# fits stored and writes only the calib_diag_* tables, so a failure here can never touch a fit.
#
# THE UNIT IS curve_id. Every stored row is keyed by (run_id, curve_id, method) and references
# curve_lookup; this script never creates, copies or re-keys curve_lookup rows. The job names
# curve_ids (as every job does); they are resolved to experiments through curve_lookup, and one
# evaluation is made per experiment.
#
# THE SEQUENCE (design note curverpatterns_api_and_writer.md, section 4). The WORKER owns the
# transaction; curveRpatterns begins and ends none:
#   1 begin  2 lock  3 stamps + settings -> input hash  4 skip if the current run is ok with the
#   same hash (unless --force)  5 publish the rules if absent  6 fetch + report  7 build the rows
#   and write the run (not current)  8 promote  9 prune  10 commit.
# An error in 5 to 9 rolls back everything; the failure is then written in a second short
# transaction as a failed run, and the previous current run stays current.
#
# CLI: --curve_ids 1,2,3  --job_id X  --progress_dir D  [--force true]  [--trigger after_fit]
#      [--source_job_id Y]   (--method and --multiplate_group_ids are accepted and ignored)
# DB credentials from env: DB_NAME/HOST/PORT/USER/PASSWORD/SSLMODE (as the other workers).
# Exit status: 0 when every experiment was written or skipped as unchanged, 1 when any failed.
# =============================================================================

suppressWarnings(suppressMessages({ library(DBI); library(RPostgres); library(curveRpatterns) }))

TRIGGERS <- c("after_fit", "manual", "recompute", "backfill", "settings")

parse_args <- function(argv = commandArgs(trailingOnly = TRUE)) {
  p <- list(curve_ids = "", job_id = "local", progress_dir = tempdir(), force = "false",
            trigger = "after_fit", source_job_id = "")
  i <- 1L
  while (i <= length(argv)) {
    key <- sub("^--", "", argv[i])
    val <- if (i + 1L <= length(argv) && !grepl("^--", argv[i + 1L])) argv[i + 1L] else ""
    p[[key]] <- val
    i <- i + (if (nzchar(val)) 2L else 1L)
  }
  p
}

open_conn <- function() {
  DBI::dbConnect(RPostgres::Postgres(),
    dbname = Sys.getenv("DB_NAME", "local_madi_ispi"), host = Sys.getenv("DB_HOST", "localhost"),
    port = as.integer(Sys.getenv("DB_PORT", "5432")), user = Sys.getenv("DB_USER", ""),
    password = Sys.getenv("DB_PASSWORD", ""), sslmode = Sys.getenv("DB_SSLMODE", "disable"),
    options = "-c search_path=madi_results")
}

write_progress <- function(dir, job_id, total, done, status, cur = "") {
  tryCatch({
    dir.create(dir, showWarnings = FALSE, recursive = TRUE)
    jsonlite::write_json(list(job_id = job_id, total_combos = total, completed_combos = done,
      percentage = if (total > 0) round(100 * done / total, 1) else 0, status = status,
      current_group = cur, updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S")),
      file.path(dir, paste0("progress_", job_id, ".json")), auto_unbox = TRUE)
  }, error = function(e) message("  (progress write skipped: ", conditionMessage(e), ")"))
}

# The experiments of a batch of curve_ids, from curve_lookup (the only place curve_ids are defined).
experiments_of <- function(conn, curve_ids) {
  ids <- suppressWarnings(as.integer(curve_ids)); ids <- ids[!is.na(ids)]
  if (!length(ids)) return(data.frame(project_id = integer(), study_accession = character(), experiment_accession = character()))
  DBI::dbGetQuery(conn, sprintf(
    "SELECT DISTINCT project_id, study_accession, experiment_accession FROM madi_results.curve_lookup
      WHERE curve_id IN (%s) ORDER BY project_id, study_accession, experiment_accession",
    paste(ids, collapse = ",")))   # worker-controlled integers, as in the other workers
}

# One experiment, the sequence above. `fns` lets a test replace the two steps that need fitted data
# (fetch and report); everything else is the package's own function on the worker's connection.
# Returns list(status = "written" | "skipped_unchanged" | "skipped_no_fits" | "failed", run_id, seconds, error).
# An experiment whose curves have no stored fits has nothing to evaluate: it is skipped, nothing is
# stored for it and it does not fail the job (curveRpatterns >= 0.3.1 signals it with the class
# fit_diag_no_fits; before that it was an ordinary error and recorded as a failure).
run_patterns_experiment <- function(conn, project, study, experiment, force = FALSE,
                                    trigger = "after_fit", source_job_id = NA_character_,
                                    fns = list(fetch = curveRpatterns::fit_diag_fetch,
                                               report = curveRpatterns::fit_diag_report)) {
  t0 <- Sys.time(); secs <- function() as.numeric(difftime(Sys.time(), t0, units = "secs"))
  meta <- list(project_id = as.integer(project), study_accession = study, experiment_accession = experiment,
               source_job_id = if (is.na(source_job_id) || !nzchar(source_job_id)) NA_character_ else source_job_id,
               trigger = trigger)
  hash <- NULL; stamps <- NULL
  out <- tryCatch({
    DBI::dbBegin(conn)                                                                  # 1
    curveRpatterns::fit_diag_lock(conn, project, study, experiment)                     # 2
    stamps <- curveRpatterns::fit_diag_stamps(conn, project, study, experiment)         # 3
    settings <- curveRpatterns::fit_diag_settings(conn, project, study, experiment)
    hash <- curveRpatterns::fit_diag_input_hash(stamps, settings)
    cur <- curveRpatterns::fit_diag_current_run(conn, project, study, experiment)       # 4
    if (!force && nrow(cur) && identical(cur$status, "ok") && identical(cur$input_hash, hash$input_hash)) {
      DBI::dbCommit(conn)
      return(list(status = "skipped_unchanged", run_id = cur$run_id, seconds = secs(), error = NA_character_))
    }
    curveRpatterns::fit_diag_publish_rules(conn)                                        # 5
    d <- fns$fetch(conn, project, study, experiment)                                    # 6
    report <- fns$report(d, scope = list(project = project, study = study, experiment = experiment),
                         all_curves = TRUE)
    meta$hash <- hash; meta$stamps <- stamps; meta$seconds <- secs()
    tables <- curveRpatterns::fit_diag_tables(report, meta)                             # 7
    run_id <- curveRpatterns::fit_diag_insert_run(conn, tables)
    curveRpatterns::fit_diag_promote_run(conn, run_id)                                  # 8
    curveRpatterns::fit_diag_prune(conn, project, study, experiment)                    # 9
    DBI::dbCommit(conn)                                                                 # 10
    list(status = "written", run_id = run_id, seconds = secs(), error = NA_character_)
  }, fit_diag_no_fits = function(e) {
    try(DBI::dbRollback(conn), silent = TRUE)
    list(status = "skipped_no_fits", run_id = NA_real_, seconds = secs(), error = NA_character_)
  }, error = function(e) {
    try(DBI::dbRollback(conn), silent = TRUE)
    msg <- conditionMessage(e)
    # a second, short transaction records the failure; the previous current run stays current
    rec <- tryCatch({
      DBI::dbBegin(conn)
      id <- curveRpatterns::fit_diag_record_failure(conn, project, study, experiment, msg,
              list(hash = hash, stamps = stamps, seconds = secs(), source_job_id = meta$source_job_id, trigger = trigger))
      DBI::dbCommit(conn); id
    }, error = function(e2) { try(DBI::dbRollback(conn), silent = TRUE)
      message("  could not record the failure: ", conditionMessage(e2)); NA_real_ })
    list(status = "failed", run_id = rec, seconds = secs(), error = msg)
  })
  out
}

# What a job reports when its experiments are done: only a failed experiment fails the job; a skip
# (no fits) is not a failure. `statuses` are the statuses run_patterns_experiment() returned.
job_outcome <- function(statuses) {
  failed <- sum(statuses == "failed"); skipped <- sum(statuses == "skipped_no_fits")
  list(failed = failed, skipped = skipped, state = if (failed > 0L) "failed" else "completed",
       exit = if (failed > 0L) 1L else 0L)
}

main <- function() {
  P <- parse_args()
  force <- tolower(P$force) %in% c("true", "t", "1", "yes")
  if (!P$trigger %in% TRIGGERS) stop("--trigger must be one of: ", paste(TRIGGERS, collapse = ", "))
  ids <- strsplit(P$curve_ids, ",")[[1]]
  conn <- open_conn(); on.exit(try(DBI::dbDisconnect(conn), silent = TRUE), add = TRUE)
  ex <- experiments_of(conn, ids)
  if (!nrow(ex)) stop("none of the curve_ids is in curve_lookup")
  message(sprintf("patterns job %s: %d curve_id(s) -> %d experiment(s)%s", P$job_id, length(ids), nrow(ex),
                  if (force) " (force)" else ""))
  total <- nrow(ex); done <- 0L; statuses <- character()
  write_progress(P$progress_dir, P$job_id, total, done, "running")
  for (i in seq_len(total)) {
    tag <- sprintf("%s/%s/%s", ex$project_id[i], ex$study_accession[i], ex$experiment_accession[i])
    r <- run_patterns_experiment(conn, ex$project_id[i], ex$study_accession[i], ex$experiment_accession[i],
                                 force = force, trigger = P$trigger, source_job_id = P$source_job_id)
    message(sprintf("  %s: %s%s (%.1fs)", tag, r$status,
                    if (!is.na(r$error)) paste0(" -- ", r$error) else if (identical(r$status, "skipped_no_fits")) " -- no stored fits to evaluate" else "",
                    r$seconds))
    statuses <- c(statuses, r$status)
    done <- done + 1L
    write_progress(P$progress_dir, P$job_id, total, done, "running", cur = tag)
  }
  o <- job_outcome(statuses)
  write_progress(P$progress_dir, P$job_id, total, done, o$state)
  message(sprintf("==== DONE -- %d experiment(s), %d failed, %d skipped (no fits) ====", total, o$failed, o$skipped))
  o$exit
}

.source_only <- identical(Sys.getenv("WORKER_SOURCE_ONLY"), "1") || isTRUE(getOption("worker_patterns.source_only", FALSE))
if (!.source_only) {
  status <- tryCatch(main(), error = function(e) { message("FATAL: ", conditionMessage(e)); 2L })
  if (!interactive()) quit(status = status)
}
