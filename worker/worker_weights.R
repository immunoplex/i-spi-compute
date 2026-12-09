#!/usr/bin/env Rscript
# =============================================================================
# worker_weights.R — precision-weighting job (curveRweights).
#
# Sibling to worker_curveR.R, but reads already-PERSISTED calibration output
# instead of fitting from raw wells: no curveRfreq/curveRbayes calibration call
# here at all. A weights job is deliberately decoupled, in time and in failure
# domain, from the calibration pipeline -- a Stan crash in a precision-weight
# fit can never jeopardize an already-good calibration result, because it
# never touches the calibration job's code path, data, or Redis job entry.
#
# CONTRACT (see the architecture discussion in the project history):
#   The job is a curve_id batch, exactly like a calibration job (same
#   --curve_ids/--multiplate_group_ids CLI shape, same supervisor.py dispatch
#   mechanism via SCRIPT_REGISTRY["weights_bayesian"/"weights_frequentist"]).
#   For each multiplate_group_id in the batch (same grain calibration already
#   uses -- curves differing only by plate):
#     1. read madi_results.calib_samples (joined to curve_lookup for
#        multiplate_group_id/antigen/feature), filtered to this group + the
#        requested --method ('bayesian' | 'frequentist' -- calib_samples is
#        keyed by method, so a caller must pick one)
#     2. curveRweights::as_weight_data() on that data.frame directly (the
#        documented "foreign-data escape hatch" -- there is no in-memory
#        calibration_result here, just persisted rows)
#     3. curveRweights::fit_precision_weights()
#     4. persist to calib_weights (per-sample) + calib_weights_fit (per-group)
#
# Known limitation (inherited from curveRweights, not introduced here):
#   as_weight_data.data.frame() always assumes is_log_independent = TRUE (its
#   own documented behavior: "we do not know is_log_independent here, so we
#   assume TRUE when a log10 predicted_concentration column is present").
#   Holds for every study today (the settings cascade's is_log_independent
#   default is "true" everywhere) but would silently mis-scale a study that
#   ever ran with it FALSE. Not fixed here -- flagged, matching how
#   curveRweights documents it.
#
# DB creds from env: DB_NAME/HOST/PORT/USER/PASSWORD/SSLMODE (same as
# worker_curveR.R).
# =============================================================================

suppressWarnings(suppressMessages({
  library(DBI); library(RPostgres); library(jsonlite); library(curveRweights)
  library(parallel)
}))

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0 || (length(a) == 1 && is.na(a))) b else a

# Resolve this script's directory across launch modes (see worker_curveR.R for
# the full rationale -- same helper, duplicated rather than shared, matching
# this codebase's existing convention of light per-script duplication over a
# shared module: open_conn()/.in_ids()-style helpers are already duplicated
# between worker_curveR.R and verify_saved.R).
.script_dir <- local({
  a <- tryCatch(commandArgs(FALSE), error = function(e) character())
  m <- grep("^--file=", a, value = TRUE)
  if (length(m)) return(dirname(normalizePath(sub("^--file=", "", m[1]))))
  for (i in rev(seq_len(sys.nframe()))) {
    of <- sys.frame(i)$ofile
    if (!is.null(of) && nzchar(of)) return(dirname(normalizePath(of)))
  }
  getwd()
})

# Only flatten_and_save.R is needed, for its .append() (dynamic column
# intersection against information_schema.columns) -- reused as-is, no change
# made there. Sourcing it also defines a lot of calibration-specific functions
# (flatten_result(), save_calib(), ...) that this script simply never calls.
for (f in c("flatten_and_save.R")) {
  cand <- unique(file.path(c(Sys.getenv("WORKER_COMPONENTS_DIR", ""),
                             .script_dir, file.path(.script_dir, "worker"),
                             getwd(), file.path(getwd(), "worker")), f))
  hit <- cand[nzchar(cand) & file.exists(cand)]
  if (length(hit)) source(hit[1])
}
if (!exists(".append", mode = "function")) {
  stop("Could not load flatten_and_save.R beside worker_weights.R (need .append()).\n",
       "Searched near: ", .script_dir,
       "\nPut it in the same folder, or set WORKER_COMPONENTS_DIR.")
}


# ── CLI ──────────────────────────────────────────────────────────────────────
# Same curve_id-batch shape as worker_curveR.R; --method has NO default (the
# two script_types weights_bayesian/weights_frequentist always pass it via
# supervisor.py's method_flag) because calib_samples is keyed by method and
# silently defaulting would pick a method the caller never chose.
parse_args <- function(argv = commandArgs(trailingOnly = TRUE)) {
  p <- list(curve_ids = "", multiplate_group_ids = "",
            job_id = "local", progress_dir = tempdir(),
            method = "", design = "", scale_predictor = "se",
            model = "multiplicative", fix_beta1 = "true",
            # additive-model options (curveRweights >= 0.3.1); the defaults are
            # what 1.1.1 did implicitly, so a job without them is unchanged
            use_censoring = "true", patient_effect = "true", fix_kappa = "false",
            # warmup "" = derived from iter (.default_warmup(): 1000 at the
            # default 4000, so a job without these makes the 1.1.1 call)
            iter = "4000", warmup = "", chains = "4",
            adapt_delta = "0.95", seed = "")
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
    dbname   = Sys.getenv("DB_NAME",    "local_madi_ispi"),
    host     = Sys.getenv("DB_HOST",    "localhost"),
    port     = as.integer(Sys.getenv("DB_PORT", "5432")),
    user     = Sys.getenv("DB_USER",    ""),
    password = Sys.getenv("DB_PASSWORD", ""),
    sslmode  = Sys.getenv("DB_SSLMODE", "disable"),
    options  = "-c search_path=madi_results")
}

# Same IN-list-interpolation convention as worker_curveR.R's .in_ids(): these
# are worker-controlled integers (never user text), so building "IN (...)" by
# string interpolation carries no injection surface. RPostgres doesn't bind an
# R vector to a PG array parameter (see worker_curveR.R's note on this).
.in_ids <- function(curve_ids) {
  v <- suppressWarnings(as.integer(curve_ids)); v <- v[!is.na(v)]
  if (!length(v)) "NULL" else paste(v, collapse = ",")
}

# One row per persisted sample, joined to curve_lookup for the group/antigen/
# feature columns calib_samples itself doesn't carry.
fetch_calib_samples <- function(conn, curve_ids, method) {
  DBI::dbGetQuery(conn, sprintf(
    "SELECT cs.*, cl.multiplate_group_id, cl.antigen, cl.feature
       FROM madi_results.calib_samples cs
       JOIN madi_results.curve_lookup cl ON cl.curve_id = cs.curve_id
      WHERE cs.curve_id IN (%s) AND cs.method = $1",
    .in_ids(curve_ids)),
    params = list(method))
}


# ── progress (same file/field contract worker_curveR.R writes, so the
# supervisor's existing progress-poller needs no change) ────────────────────
write_progress <- function(dir, job_id, total, done, status, cur_group = "") {
  tryCatch({
    dir.create(dir, showWarnings = FALSE, recursive = TRUE)
    jsonlite::write_json(list(
      job_id = job_id, total_combos = total, completed_combos = done,
      percentage = if (total > 0) round(100 * done / total, 1) else 0,
      status = status, current_group = cur_group,
      updated_at = format(Sys.time(), "%Y-%m-%dT%H:%M:%S")),
      file.path(dir, paste0("progress_", job_id, ".json")), auto_unbox = TRUE)
  }, error = function(e) message("  (progress write skipped: ", conditionMessage(e), ")"))
}


# ── resource budgeting (duplicated from worker_curveR.R rather than sourcing
# it wholesale -- sourcing worker_curveR.R would also execute its own
# guarded-but-fragile auto-run block unless WORKER_SOURCE_ONLY is set. These
# three helpers are pure/short; same values, same env vars, same semantics --
# a weights fit is the same MCMC cost class as a bayesian calibration fit, so
# it reuses WORKER_FIT_MEM_MB_BAYES rather than inventing a new knob). ───────
worker_mem_mb <- function() {
  env <- suppressWarnings(as.integer(Sys.getenv("WORKER_MEM_MB", "")))
  if (!is.na(env) && env >= 1L) return(env)
  limit <- Inf
  for (p in c("/sys/fs/cgroup/memory.max",
              "/sys/fs/cgroup/memory/memory.limit_in_bytes")) {
    v <- tryCatch(readLines(p, n = 1, warn = FALSE), error = function(e) NA_character_)
    n <- suppressWarnings(as.numeric(v))
    if (length(n) && is.finite(n) && n > 0 && n < 8e18) { limit <- n / 1024^2; break }
  }
  if (!is.finite(limit)) return(Inf)
  frac <- suppressWarnings(as.numeric(Sys.getenv("WORKER_MEM_FRACTION", "0.90")))
  rsv  <- suppressWarnings(as.integer(Sys.getenv("WORKER_MEM_RESERVE_MB", "1500")))
  usable <- min(limit * if (is.finite(frac)) frac else 0.90,
                limit - if (!is.na(rsv)) rsv else 1500L)
  max(1L, as.integer(usable))
}

worker_fit_mem_mb <- function() {
  env <- suppressWarnings(as.integer(Sys.getenv("WORKER_FIT_MEM_MB_BAYES",
                                                Sys.getenv("WORKER_FIT_MEM_MB", ""))))
  if (!is.na(env) && env >= 1L) return(env)
  1280L
}

plan_parallelism <- function(cores, chains,
                             mem_mb = worker_mem_mb(),
                             fit_mem_mb = worker_fit_mem_mb()) {
  per_fit   <- max(1L, as.integer(chains))
  by_cores  <- max(1L, cores %/% per_fit)
  by_memory <- if (is.finite(mem_mb) && fit_mem_mb > 0)
                 max(1L, as.integer(mem_mb %/% fit_mem_mb)) else by_cores
  n_parallel <- min(by_cores, by_memory)
  cap <- suppressWarnings(as.integer(Sys.getenv("WORKER_MAX_PARALLEL", "")))
  if (!is.na(cap) && cap >= 1L) n_parallel <- min(n_parallel, cap)
  list(n_parallel = n_parallel, per_fit = per_fit,
       by_cores = by_cores, by_memory = by_memory, mem_mb = mem_mb)
}

.quiet <- function(expr) withCallingHandlers(expr, message = function(m) {
  if (grepl("Waiting for profiling", conditionMessage(m), fixed = TRUE))
    invokeRestart("muffleMessage")
})


# ── persistence: delete-by-key then insert, same idempotency convention as
# save_calib() (reuses .append() from flatten_and_save.R; defines its own
# delete+insert here rather than modifying save_calib(), keeping the weights
# path fully additive and untouched-by/untouching calibration code). ────────
save_weights <- function(conn, weights_df, fit_row, job_id) {
  DBI::dbBegin(conn)
  ok <- tryCatch({
    if (is.data.frame(weights_df) && nrow(weights_df)) {
      method <- weights_df$method[1]
      ids <- unique(weights_df$curve_id)
      DBI::dbExecute(conn, sprintf(
        "DELETE FROM madi_results.calib_weights WHERE method = %s AND curve_id IN (%s)",
        DBI::dbQuoteLiteral(conn, method), paste(ids, collapse = ",")))
      .append(conn, "madi_results", "calib_weights", weights_df)
    }
    if (is.data.frame(fit_row) && nrow(fit_row)) {
      DBI::dbExecute(conn, sprintf(
        "DELETE FROM madi_results.calib_weights_fit WHERE multiplate_group_id = %s AND method = %s",
        DBI::dbQuoteLiteral(conn, fit_row$multiplate_group_id[1]),
        DBI::dbQuoteLiteral(conn, fit_row$method[1])))
      .append(conn, "madi_results", "calib_weights_fit", fit_row)
    }
    TRUE
  }, error = function(e) { DBI::dbRollback(conn); stop("save_weights failed: ",
                                                       conditionMessage(e), call. = FALSE) })
  DBI::dbCommit(conn)
  invisible(ok)
}


# ── fit ONE multiplate group (forked child, or inline when n_parallel == 1).
# Mirrors fit_one_group()'s isolation contract in worker_curveR.R: opens its
# OWN connection, never mutates parent state, returns a small result -- one
# group's failure is caught here and never aborts the batch. ────────────────
.weights_pkg_version <- function()
  as.character(utils::packageVersion("curveRweights"))

# curveRcore >= 0.6.0 carries the data contract (weights_contract(),
# validate_weights_table()); older images simply skip validation on the
# multiplicative path and refuse the additive one.
.have_contract <- function()
  requireNamespace("curveRcore", quietly = TRUE) &&
    exists("weights_contract", envir = asNamespace("curveRcore"), inherits = FALSE)

# Build the calib_weights rows for one group from a precision_weights fit. Pure
# (no DB), so the row shape of both models is testable without a database.
# pw$weights carries obs_id/sampleid/curve_id/se/pcov/sigma/w/w_norm (+ the
# additive columns) but not patientid/timeperiod/dilution/agroup -- rejoin to
# the original rows by the stable positional obs_id (as_weight_data() never
# reorders/drops rows when drop_oor = FALSE, the default used here). agroup is
# carried through regardless of whether it was one of --design's columns: it is
# calib_samples identity/context, and the "Computed weights by design cell" UI
# cross-tabs on it even when only timeperiod was used as the design column.
build_weight_rows <- function(pw, sg, method, job_id, model = "multiplicative") {
  ident <- sg[, c(".obs_id", "patientid", "timeperiod", "dilution", "agroup"), drop = FALSE]
  wrow <- merge(pw$weights, ident, by.x = "obs_id", by.y = ".obs_id")
  wrow$method <- method
  wrow$job_id <- job_id
  # as_weight_data() coerces curve_id to character (out$curve_id <-
  # as.character(tidy$curve_id)) -- cast back for the bigint column, or
  # dbAppendTable() may reject it or silently misbehave.
  wrow$curve_id <- as.integer(wrow$curve_id)
  wrow$model <- model
  wrow$weights_pkg_version <- .weights_pkg_version()
  cols <- c("curve_id", "method", "sampleid", "patientid", "timeperiod",
            "dilution", "agroup", "se", "pcov", "sigma", "w", "w_norm", "job_id",
            "model", "weights_pkg_version")
  if (identical(model, "additive")) {
    extra <- c("v_meas", "tau2", "reliability", "reliability_lo", "reliability_hi",
               "censor_type", "bound")
    cols <- c(cols, extra)
    # Postgres would store NaN/Infinity as values; NULL is the honest "not defined".
    for (cn in c("sigma", "w", "w_norm", extra[1:5], "bound"))
      wrow[[cn]][!is.finite(wrow[[cn]])] <- NA_real_
  }
  wrow[, cols, drop = FALSE]
}

# One calib_weights_fit row for a group. The multiplicative row is the 0.2.x row
# plus model/weights_pkg_version; the additive row fills tau/kappa/reliability
# (phi is left NULL: it does not exist in that model).
build_fit_row <- function(pw, gb, design_cols, scale_predictor, job_id, method,
                          model = "multiplicative") {
  est  <- pw$estimates
  base <- data.frame(
    multiplate_group_id = gb$gid, method = method,
    antigen = gb$antigen, feature = gb$feature,
    design_cols = paste(design_cols, collapse = ","),
    scale_predictor = if (identical(model, "additive")) "se" else scale_predictor,
    stringsAsFactors = FALSE)
  if (!identical(model, "additive")) {
    out <- cbind(base, data.frame(
      phi = est$phi, phi_lo = est$phi_CI[["lo"]], phi_hi = est$phi_CI[["hi"]],
      beta1 = est$beta1, beta1_lo = est$beta1_CI[["lo"]], beta1_hi = est$beta1_CI[["hi"]],
      interpretation = est$interpretation,
      n_fit = as.integer(est$diagnostics$n_fit %||% NA_integer_),
      n_eff = est$diagnostics$weight$n_eff %||% NA_real_,
      weight_ratio = est$diagnostics$weight$weight_ratio %||% NA_real_,
      job_id = job_id, model = model,
      weights_pkg_version = .weights_pkg_version(),
      stringsAsFactors = FALSE))
    return(.add_fit_diagnostics(out, est))
  }
  ncens <- unlist(est$diagnostics$n_by_censoring)
  out <- cbind(base, data.frame(
    beta1 = est$beta1, beta1_lo = est$beta1_CI[["lo"]], beta1_hi = est$beta1_CI[["hi"]],
    interpretation = est$interpretation,
    n_fit = as.integer(est$diagnostics$n_fit %||% NA_integer_),
    n_eff = est$diagnostics$weight$n_eff %||% NA_real_,
    weight_ratio = est$diagnostics$weight$weight_ratio %||% NA_real_,
    job_id = job_id, model = model, weights_pkg_version = .weights_pkg_version(),
    tau = est$tau, tau_lo = est$tau_CI[["lo"]], tau_hi = est$tau_CI[["hi"]],
    kappa = est$kappa, kappa_lo = est$kappa_CI[["lo"]], kappa_hi = est$kappa_CI[["hi"]],
    reliability = est$reliability,
    reliability_lo = est$reliability_CI[["lo"]], reliability_hi = est$reliability_CI[["hi"]],
    fix_beta1 = isTRUE(est$diagnostics$fix_beta1),
    n_censored = as.integer(sum(ncens[intersect(names(ncens), c("left", "right", "interval"))])),
    identifiability = est$interpretation,
    stringsAsFactors = FALSE))
  if (.contract_has("fit", "fit_options") && !is.null(est$options))
    out$fit_options <- .fit_options_json(est$options)
  .add_fit_diagnostics(out, est)
}

# Fit diagnostics shared by both models (curveRweights >= 0.3.1, curveRcore >=
# 0.7.1): convergence, prior dominance, residual check. Added only when the
# contract has the columns AND the fit reported them, so an older package
# writes the row exactly as before.
FIT_DIAG_COLS <- c("rhat_max", "n_divergent", "ess_min", "ident_sd_ratio",
                   "resid_sd", "resid_sd_ratio")
.add_fit_diagnostics <- function(out, est) {
  dg <- est$diagnostics
  if (is.null(dg) || !any(FIT_DIAG_COLS %in% names(dg))) return(out)
  for (k in FIT_DIAG_COLS) {
    if (!.contract_has("fit", k)) next
    v <- dg[[k]]
    v <- if (is.null(v) || length(v) != 1 || !is.finite(suppressWarnings(as.numeric(v))))
      NA_real_ else as.numeric(v)
    out[[k]] <- if (k == "n_divergent") as.integer(v) else v
  }
  out
}

# Warm-up when the job sets only iter: a quarter of the iterations, at least
# 1000 (so the default 4000 keeps the 1.1.1 warm-up of 1000).
.default_warmup <- function(iter) max(1000L, as.integer(iter) %/% 4L)

# TRUE if the installed curveRcore weights contract knows this column
# (fit_options arrived in curveRcore 0.7.1; older images must not write it).
.contract_has <- function(table, column) {
  .have_contract() && column %in% curveRcore::weights_contract(table)$column
}

# The options the additive fit actually applied, as stored in
# calib_weights_fit.fit_options. NULL entries (no patient / sample term) are
# written as JSON null so every key is always present.
.fit_options_json <- function(o) {
  keys <- c("use_censoring", "patient_col", "plate_col", "fix_beta1", "fix_kappa")
  out <- lapply(keys, function(k) if (is.null(o[[k]])) NA else o[[k]])
  names(out) <- keys
  as.character(jsonlite::toJSON(out, auto_unbox = TRUE, na = "null"))
}

# Refuse to write rows the contract does not allow (e.g. tau filled in a
# multiplicative row) before they reach the database.
.validate_weight_rows <- function(wrow, fit_row, model) {
  if (!.have_contract()) return(invisible(NULL))
  curveRcore::validate_weights_table(wrow, "sample", model)
  curveRcore::validate_weights_table(fit_row, "fit", model)
  invisible(NULL)
}

# .append() silently drops data-frame columns the table lacks, so an un-migrated
# DB would lose the additive columns with no error. Additive: hard stop.
# Multiplicative: the 0.2.x path still works without them, so only say so.
.check_weights_columns <- function(conn, model) {
  have <- DBI::dbGetQuery(conn,
    "SELECT table_name, column_name FROM information_schema.columns
      WHERE table_schema = 'madi_results'
        AND table_name IN ('calib_weights', 'calib_weights_fit')")
  if (!.have_contract()) {
    if (identical(model, "additive"))
      stop("--model additive needs curveRcore >= 0.6.0 (weights_contract()) in this image.")
    return(invisible(TRUE))
  }
  tbl <- c(sample = "calib_weights", fit = "calib_weights_fit")
  miss <- unlist(lapply(names(tbl), function(k) {
    need <- curveRcore::weights_contract(k, model = model)$column
    m <- setdiff(need, have$column_name[have$table_name == tbl[[k]]])
    if (length(m)) paste0(tbl[[k]], ": ", paste(m, collapse = ", "))
  }))
  if (length(miss)) {
    msg <- paste0("madi_results weights tables lack column(s) -- bring the database to the ",
                  "curveRcore schema snapshot with a generated migration (curveRcore ",
                  "inst/scripts/generate_migration.sh; history/010_calib_weights_model.sql and ",
                  "012_calib_weights_fit_options.sql describe the columns: model, fit options and diagnostics) first: ",
                  paste(miss, collapse = "; "))
    if (identical(model, "additive")) stop(msg)
    message("note: ", msg, " (multiplicative rows will be written without them)")
  }
  invisible(TRUE)
}

fit_one_weights_group <- function(gb, method, design_cols, scale_predictor,
                                  iter, warmup, chains, adapt_delta, seed,
                                  job_id, per_fit, model = "multiplicative",
                                  fix_beta1 = TRUE, add_opts = list()) {
  options(mc.cores = per_fit)
  # No DB read happens in this function (the batch was already fetched once,
  # in the parent, before forking) -- the connection is opened lazily, right
  # before the one place it's actually needed: persisting this group's result.

  .quiet(tryCatch({
    sg <- gb$sg
    sg$.obs_id <- seq_len(nrow(sg))   # positional key back from as_weight_data()'s obs_id

    wd <- curveRweights::as_weight_data(
      sg, design = design_cols, source = "samples", include_plate = TRUE)

    pw <- if (identical(model, "additive")) {
      # patientid/dilution/censor_* ride along from calib_samples via as_weight_data()
      # add_opts: use_censoring / patient_col / fix_kappa, only
      # those the job asked for (see .additive_opts()), so a job without them
      # calls exactly what 1.1.1 called
      do.call(curveRweights::fit_precision_weights, c(
        list(wd, model = "additive", plate_col = "curve_id", fix_beta1 = fix_beta1,
             iter = iter, warmup = warmup, chains = chains, cores = per_fit,
             adapt_delta = adapt_delta, seed = seed),
        add_opts))
    } else {
      curveRweights::fit_precision_weights(
        wd, scale_predictor = scale_predictor, plate_col = "curve_id",
        iter = iter, warmup = warmup, chains = chains, cores = per_fit,
        adapt_delta = adapt_delta, seed = seed)
    }

    wrow    <- build_weight_rows(pw, sg, method, job_id, model)
    fit_row <- build_fit_row(pw, gb, design_cols, scale_predictor, job_id, method, model)
    .validate_weight_rows(wrow, fit_row, model)

    conn <- open_conn(); on.exit(try(DBI::dbDisconnect(conn), silent = TRUE), add = TRUE)
    save_weights(conn, wrow, fit_row, job_id)

    list(done = 1L, fail = NULL)
  }, error = function(e) {
    message("  FAIL ", gb$tag, ": ", conditionMessage(e))
    list(done = 0L, fail = list(gid = gb$gid, antigen = gb$antigen,
                                feature = gb$feature, msg = conditionMessage(e)))
  }))
}


# Additive-model options from the job params. Only options that differ from
# fit_precision_weights()'s own defaults are passed, so a job that sets none of
# them makes exactly the 1.1.1 call. Options needing curveRweights >= 0.3.1
# (patient term off, fix_kappa) stop the job on an older image instead of being
# silently ignored. There is deliberately no sample-term option: a sample
# random intercept absorbs the signal and drives tau to zero (curveRweights
# 0.3.1 NEWS, "Known limitation").
.additive_opts <- function(P) {
  yes <- function(x) tolower(trimws(x %||% "")) %in% c("true", "t", "1", "yes")
  no  <- function(x) tolower(trimws(x %||% "")) %in% c("false", "f", "0", "no")
  o <- list()
  if (no(P$use_censoring))  o$use_censoring <- FALSE
  if (no(P$patient_effect)) o$patient_col   <- NA       # opt out of (1 | patientid)
  if (yes(P$fix_kappa))     o$fix_kappa     <- TRUE
  needs_031 <- intersect(names(o), c("fix_kappa", "patient_col"))
  if (length(needs_031) &&
      utils::packageVersion("curveRweights") < package_version("0.3.1"))
    stop("option(s) ", paste(needs_031, collapse = ", "), " need curveRweights >= 0.3.1 ",
         "in this image (installed: ", as.character(utils::packageVersion("curveRweights")), ").")
  o
}


# ── MAIN ─────────────────────────────────────────────────────────────────────
main <- function() {
  P <- parse_args()
  if (!nzchar(P$method))
    stop("--method is required ('bayesian' or 'frequentist') -- calib_samples ",
         "is keyed by method; there is no default.")
  method <- match.arg(P$method, c("bayesian", "frequentist"))
  design_cols <- trimws(strsplit(P$design, ",")[[1]])
  design_cols <- design_cols[nzchar(design_cols)]
  if (!length(design_cols))
    stop("--design is required (comma-joined column names, e.g. timeperiod,agroup)")

  scale_predictor <- match.arg(P$scale_predictor, c("se", "pcov"))
  model_kind <- match.arg(P$model, c("multiplicative", "additive"))
  fix_beta1  <- !tolower(P$fix_beta1) %in% c("false", "f", "0", "no")
  add_opts   <- if (identical(model_kind, "additive")) .additive_opts(P) else list()
  iter        <- suppressWarnings(as.integer(P$iter))
  # Sanity only: the compute API holds jobs to iter 1000-20000; shorter runs
  # stay possible from the CLI (tests, quick local checks).
  if (is.na(iter) || iter < 100L || iter > 20000L)
    stop("--iter must be a whole number from 100 to 20000 (got '", P$iter, "')")
  warmup      <- if (nzchar(P$warmup)) suppressWarnings(as.integer(P$warmup))
                 else min(.default_warmup(iter), iter %/% 2L)
  if (is.na(warmup) || warmup < 50L || warmup >= iter)
    stop("--warmup must be a whole number of at least 50 and below --iter (got '", P$warmup, "')")
  chains      <- as.integer(P$chains)
  adapt_delta <- as.numeric(P$adapt_delta)
  # NB: NOT NULL when unset -- fit_saturated_weight()'s own default is 42, but
  # that default only applies if the `seed` arg is omitted entirely. Passing
  # seed = NULL explicitly (rather than omitting it) reaches brms::brm() as a
  # literal NULL and fails with "Cannot coerce 'seed' to a single numeric
  # value" (confirmed via smoke test). Match the package's own default instead
  # of trying to omit the argument through several layers of `...`.
  seed        <- if (nzchar(P$seed)) as.integer(P$seed) else 42L

  batch <- suppressWarnings(as.integer(strsplit(trimws(P$curve_ids), "\\s*,\\s*")[[1]]))
  batch <- unique(batch[!is.na(batch)])
  if (!length(batch)) { message("No curve_ids supplied (nothing to do)."); return(3L) }

  worker_cores <- local({
    env <- suppressWarnings(as.integer(Sys.getenv("WORKER_CORES", "")))
    if (!is.na(env) && env >= 1L) env
    else max(1L, tryCatch(parallel::detectCores(), error = function(e) 1L))
  })
  options(mc.cores = worker_cores)

  conn <- open_conn(); on.exit(try(DBI::dbDisconnect(conn), silent = TRUE), add = TRUE)
  cs <- fetch_calib_samples(conn, batch, method)
  .check_weights_columns(conn, model_kind)
  try(DBI::dbDisconnect(conn), silent = TRUE)
  # Exit non-zero: supervisor.py marks the job `failed` (with this message) instead
  # of `completed`. A weights job that did nothing must never look like a success.
  if (!nrow(cs)) {
    message("No calib_samples rows for this batch/method (", method,
            "). Was calibration run (and persisted) for these curve_ids first? ",
            "Nothing to do.")
    return(3L)
  }

  gids <- unique(as.character(cs$multiplate_group_id))
  total_groups <- length(gids)
  done <- 0L; failures <- 0L; fail_log <- list()

  build_bundle <- function(gid) {
    sg <- cs[as.character(cs$multiplate_group_id) == gid, , drop = FALSE]
    list(gid = gid, sg = sg,
         antigen = as.character(sg$antigen[1]), feature = as.character(sg$feature[1]),
         tag = sprintf("group=%s antigen=%s feature=%s n_samples=%d",
                       gid, sg$antigen[1], sg$feature[1], nrow(sg)))
  }
  bundles <- lapply(gids, build_bundle)

  pp_plan <- plan_parallelism(worker_cores, chains)
  np <- pp_plan$n_parallel; per_fit <- pp_plan$per_fit

  message(sprintf("worker_weights: method=%s model=%s n_groups=%d design=%s job=%s",
                  method, model_kind, length(gids), paste(design_cols, collapse = ","), P$job_id))
  message(sprintf("parallelism: %d group(s) at once x %d core(s)/fit (cores=%d)",
                  np, per_fit, worker_cores))
  write_progress(P$progress_dir, P$job_id, total_groups, done, "running")

  absorb <- function(r, gb) {
    if (inherits(r, "try-error") || is.null(r) || !is.list(r) || is.null(r$done)) {
      failures <<- failures + 1L
      msg <- if (inherits(r, "try-error")) conditionMessage(attr(r, "condition")) else "worker returned no result (crash/OOM?)"
      fail_log[[length(fail_log) + 1L]] <<- list(gid = gb$gid, msg = paste("child failed:", msg))
      message("  FAIL ", gb$tag)
    } else if (!is.null(r$fail)) {
      failures <<- failures + 1L
      fail_log[[length(fail_log) + 1L]] <<- r$fail
    } else {
      done <<- done + r$done
    }
  }

  run_one <- function(gb) fit_one_weights_group(
    gb, method, design_cols, scale_predictor, iter, warmup, chains,
    adapt_delta, seed, P$job_id, per_fit, model_kind, fix_beta1, add_opts)

  if (np <= 1L) {
    for (gb in bundles) {
      absorb(run_one(gb), gb)
      write_progress(P$progress_dir, P$job_id, total_groups, done, "running", cur_group = gb$tag)
    }
  } else {
    batches <- split(seq_along(bundles), ceiling(seq_along(bundles) / np))
    for (bi in batches) {
      outs <- parallel::mclapply(bundles[bi], run_one, mc.cores = np, mc.preschedule = FALSE)
      for (k in seq_along(bi)) absorb(outs[[k]], bundles[[bi[k]]])
      write_progress(P$progress_dir, P$job_id, total_groups, done, "running",
                     cur_group = sprintf("%d/%d group(s) fit", done, total_groups))
    }
  }

  status <- if (failures == 0L) "completed" else "failed"
  write_progress(P$progress_dir, P$job_id, total_groups, done, status)
  message(sprintf("\n==== DONE — %d/%d group(s) saved, %d failed ====",
                  done, total_groups, failures))
  for (f in fail_log) message("  ", f$gid, ": ", f$msg)
  if (failures > 0L) 1L else 0L
}

.source_only <- identical(Sys.getenv("WORKER_SOURCE_ONLY"), "1") ||
                isTRUE(getOption("worker_weights.source_only", FALSE))
if (!.source_only) {
  status <- tryCatch(main(), error = function(e) { message("FATAL: ", conditionMessage(e)); 2L })
  if (!interactive()) quit(status = status)
}
