# =============================================================================
# flatten_and_save.R — turn a curveR calibration_result(_multiplate) into
# calib_* rows and persist them idempotently, keyed purely on curve_id.
#
# Design (see REFACTOR_PLAN.md §3 and the natural-key note):
#   * curve_lookup is authoritative and load-time only. This code NEVER writes
#     to it. It resolves curve_id by READ, and errors on an unresolved curve.
#   * Every write keys on curve_id (+ method). Idempotency = delete-by-
#     (curve_id, method) then insert, inside one transaction.
#   * The calibration_result contract is identical across engines; only the
#     selection fields differ (AIC vs LOO), handled in flatten_fit()/flatten_loo().
#
# Public functions:
#   lookup_curve_ids(conn, nk_df)          # read-only NK -> curve_id resolver
#   flatten_result(mp, job_id, method)     # -> named list of data.frames
#   save_calib(conn, flat, schema)         # idempotent transactional write
#
# Confirmed against curveRbayes source (fit_calibration_bayes.R):
#   * LLOQ/ULOQ + shape-LOQ read from cr$ensemble[[best]]$eligibility.
#   * LOO comparison/weights read from mp$meta$selection; weights aligned to
#     ensemble model order.
#   * Inflection point is the exact closed-form value from
#     curveRcore::compute_inflection(best_model, params) (point estimate);
#     .infl_from_grid() is a steepest-point fallback. inflect_x_lower/upper
#     (posterior CI) remain NA until curveRbayes emits a posterior inflection CI.
#
# Two OPTIONAL one-line curveRbayes changes would enrich output (not required):
#   (a) persist loo_results  -> populates calib_loo pareto-k counts
#   (b) keep names on loo_weights -> removes reliance on positional alignment
#   A posterior inflection CI in curveRbayes would fill inflect_x_lower/upper.
# =============================================================================

suppressWarnings(suppressMessages({ library(DBI); library(RPostgres) }))

`%||%` <- function(a, b) if (is.null(a) || length(a) == 0) b else a
.na <- function(x) if (is.null(x) || length(x) == 0) NA_real_ else suppressWarnings(as.numeric(x)[1])
.chr <- function(x) if (is.null(x) || length(x) == 0) NA_character_ else as.character(x)[1]


# ── READ-ONLY curve_id resolution ────────────────────────────────────────────
# nk_df: one row per curve with the 10 curve_lookup_nk columns. Returns nk_df
# with a curve_id column. Curves that don't resolve are an ERROR by default —
# the worker must not invent curve_lookup rows.
lookup_curve_ids <- function(conn, nk_df, schema = "madi_results",
                             on_missing = c("error", "warn", "drop")) {
  on_missing <- match.arg(on_missing)
  nk_cols <- c("project_id","study_accession","experiment_accession","plateid",
               "plate","nominal_sample_dilution","source","wavelength",
               "antigen","feature")
  miss <- setdiff(nk_cols, names(nk_df))
  if (length(miss)) stop("nk_df missing NK columns: ", paste(miss, collapse = ", "))

  lk <- DBI::dbReadTable(conn, DBI::Id(schema = schema, table = "curve_lookup"))
  out <- merge(nk_df, lk[, c(nk_cols, "curve_id")], by = nk_cols, all.x = TRUE)

  unresolved <- out[is.na(out$curve_id), , drop = FALSE]
  if (nrow(unresolved)) {
    msg <- sprintf("%d curve(s) have no curve_lookup row (loaded data missing?).",
                   nrow(unresolved))
    if (on_missing == "error") stop(msg, call. = FALSE)
    if (on_missing == "warn")  warning(msg, immediate. = TRUE)
    if (on_missing == "drop")  out <- out[!is.na(out$curve_id), , drop = FALSE]
  }
  out
}


# ── Normalise a multiplate/single result to a list of single-curve results ───
.as_plates <- function(mp) {
  if (inherits(mp, "calibration_result_multiplate")) return(mp$plates)
  if (inherits(mp, "calibration_result"))
    return(stats::setNames(list(mp), as.character(mp$meta$curve_id)))
  stop("mp must be a calibration_result or calibration_result_multiplate")
}

# per-model gate table, tried in the two places it may live
.get_gates <- function(cr, model_name) {
  g <- tryCatch(cr$ensemble[[model_name]]$eligibility$gates, error = function(e) NULL)
  if (is.data.frame(g)) return(g)
  g <- tryCatch(cr$selection$assessments[[model_name]]$gates, error = function(e) NULL)
  if (is.data.frame(g)) return(g)
  NULL
}
.get_assessment <- function(cr, model_name) {
  a <- tryCatch(cr$selection$assessments[[model_name]], error = function(e) NULL)
  if (!is.null(a)) return(a)
  tryCatch(cr$ensemble[[model_name]]$eligibility, error = function(e) NULL)
}


# ── FLATTEN ──────────────────────────────────────────────────────────────────
flatten_result <- function(mp, job_id, method = NULL) {
  plates <- .as_plates(mp)
  method <- method %||%
    (if (inherits(mp, "calibration_result_multiplate")) mp$meta$method else plates[[1]]$meta$method)
  is_bayes <- identical(method, "bayesian")

  fit_rows <- param_rows <- gate_rows <- grid_rows <- samp_rows <-
    diag_rows <- loo_rows <- hyper_rows <- draw_rows <- fitdiag_rows <- list()

  # pooled LOO info (bayes): computed once on the joint fit, replicated per curve
  loo_info <- if (is_bayes) .loo_table(mp) else NULL   # data.frame(model_name, elpd_loo, ...)

  for (cid in names(plates)) {
    cr <- plates[[cid]]; if (is.null(cr)) next
    ens  <- cr$ensemble %||% list()
    sel  <- cr$selection %||% list()
    best <- sel$best_model_name %||% NA_character_
    pkg  <- cr$meta$package %||% NA_character_
    ver  <- cr$meta$version %||% NA_character_
    cid_i <- suppressWarnings(as.numeric(cid))

    # AIC weights table (freq): model_name, aic, delta_aic, weight, converged
    aic_w <- if (!is_bayes) sel$weights else NULL

    for (m in names(ens)) {
      e   <- ens[[m]]
      # cr$ensemble[[m]]$eligibility is the per-curve assessment in BOTH
      # engines. .get_assessment() alone is NOT safe here: for curveRbayes's
      # pooled/hierarchical fits, cr$selection$assessments[[m]] is a POOLED,
      # model-level assessment shared across every curve in the batch (see
      # fit_calibration_bayes.R), so calling .get_assessment() first would
      # silently give every curve in a Bayesian job the SAME eligible/
      # dynamic_range_log10 value instead of its own. Preferring $ensemble
      # here matches what the diag_rows block below already does correctly.
      asm <- cr$ensemble[[m]]$eligibility %||% .get_assessment(cr, m)

      sscore <- if (is_bayes) {
        if (!is.null(loo_info)) .na(loo_info$elpd_loo[loo_info$model_name == m]) else NA_real_
      } else if (is.data.frame(aic_w)) .na(aic_w$aic[aic_w$model_name == m]) else NA_real_

      swt <- if (is_bayes) {
        if (!is.null(loo_info)) .na(loo_info$weight[loo_info$model_name == m]) else NA_real_
      } else if (is.data.frame(aic_w)) .na(aic_w$weight[aic_w$model_name == m]) else NA_real_

      fit_rows[[length(fit_rows)+1L]] <- data.frame(
        curve_id = cid_i, method = method, model_name = m,
        package = pkg, version = ver,
        converged = isTRUE(e$converged),
        eligible  = tryCatch(isTRUE(asm$eligible), error = function(z) NA),
        is_best   = identical(m, best),
        is_fallback = isTRUE(sel$fallback),
        criterion = sel$criterion %||% NA_character_,
        score_type = if (is_bayes) "loo_elpd" else "aic",
        selection_score = sscore,
        selection_weight = swt,
        dynamic_range_log10 = .na(asm$dynamic_range_log10),
        # nrow(NULL) is NULL, not an error: a model that failed outright on a
        # plate has no parameters, and a zero-length column would abort the
        # whole group's data.frame (seen on MADI_P3_GAPS, 2026-11-28).
        n_params = if (is.data.frame(e$parameters)) nrow(e$parameters) else NA_integer_,
        job_id = job_id, stringsAsFactors = FALSE)

      # parameters (long): freq term/estimate/std_error[/ci]; bayes term/mean/sd/q*
      p <- e$parameters
      if (is.data.frame(p) && nrow(p)) {
        est <- p$estimate %||% p$mean
        se  <- p$std_error %||% p$sd
        param_rows[[length(param_rows)+1L]] <- data.frame(
          curve_id = cid_i, method = method, model_name = m,
          term = as.character(p$term),
          estimate = .col(est, nrow(p)), std_error = .col(se, nrow(p)),
          q_lo  = .col(p[["q2.5"]] %||% p$ci_lower, nrow(p)),
          q_med = .col(p[["q50"]],                 nrow(p)),
          q_hi  = .col(p[["q97.5"]] %||% p$ci_upper, nrow(p)),
          stringsAsFactors = FALSE)
      }

      # gates
      g <- .get_gates(cr, m)
      if (is.data.frame(g) && nrow(g)) {
        gate_rows[[length(gate_rows)+1L]] <- data.frame(
          curve_id = cid_i, method = method, model_name = m,
          gate = as.character(g$gate),
          passed = as.logical(g$passed),
          detail = .col(g$detail, nrow(g), NA_character_),
          stringsAsFactors = FALSE)
      }

      # LOO per model (bayes) — group values replicated onto this curve_id
      if (is_bayes && !is.null(loo_info) && m %in% loo_info$model_name) {
        r <- loo_info[loo_info$model_name == m, , drop = FALSE][1, ]
        loo_rows[[length(loo_rows)+1L]] <- data.frame(
          curve_id = cid_i, method = "bayesian", model_name = m,
          elpd_loo = .na(r$elpd_loo), se_elpd_loo = .na(r$se_elpd_loo),
          p_loo = .na(r$p_loo), looic = .na(r$looic),
          elpd_diff = .na(r$elpd_diff), se_diff = .na(r$se_diff),
          pareto_k_good = .int(r$pareto_k_good), pareto_k_ok = .int(r$pareto_k_ok),
          pareto_k_bad = .int(r$pareto_k_bad), pareto_k_vbad = .int(r$pareto_k_vbad),
          job_id = job_id, stringsAsFactors = FALSE)
      }
    }

    # grid (best model)
    gd <- cr$grid
    if (is.data.frame(gd) && nrow(gd)) {
      grid_rows[[length(grid_rows)+1L]] <- data.frame(
        curve_id = cid_i, method = method, point_index = seq_len(nrow(gd)),
        model_name = best,
        log10_concentration = .col(gd$log10_concentration, nrow(gd)),
        concentration       = .col(gd$concentration, nrow(gd)),
        predicted_response  = .col(gd$predicted_response, nrow(gd)),
        ci_lower = .col(gd$ci_lower, nrow(gd)), ci_upper = .col(gd$ci_upper, nrow(gd)),
        predicted_concentration = .col(gd$predicted_concentration, nrow(gd)),
        se_concentration = .col(gd$se_concentration, nrow(gd)),
        pcov = .col(gd$pcov, nrow(gd)), pcov_rmse = .col(gd$pcov_rmse, nrow(gd)),
        pcov_pass = .col(gd$pcov_pass, nrow(gd), NA),
        d2y_dx2 = .col(gd$d2y_dx2, nrow(gd)),
        noise_mode = .col(gd$noise_mode, nrow(gd), NA_character_),
        job_id = job_id, stringsAsFactors = FALSE)
    }

    # samples (may be NULL / 0 rows). Identity cols are NOT NULL in the DB, so
    # coalesce missing identity to '__none__', then drop rows identical across the
    # full identity key (they'd violate the PK; real samples have distinct ids).
    sm <- cr$samples
    if (is.data.frame(sm) && nrow(sm)) {
      n <- nrow(sm)
      srow <- data.frame(
        curve_id = cid_i, method = method,
        sampleid   = .id(sm$sampleid,   n),
        patientid  = .id(sm$patientid,  n),
        timeperiod = .id(sm$timeperiod, n),
        dilution   = .id(sm$dilution,   n),
        predicted_concentration = .col(sm$predicted_concentration, n),
        predicted_log10_concentration = .col(sm$predicted_log10_concentration, n),
        final_concentration     = .col(sm$final_concentration, n),
        se_concentration = .col(sm$se_concentration, n),
        pcov = .col(sm$pcov, n), pcov_rmse = .col(sm$pcov_rmse, n),
        pcov_pass = .col(sm$pcov_pass, n, NA),
        pcov_gate_class = .col(sm$pcov_gate_class, n, NA_character_),
        # Non-key design/cohort column for curveRweights' saturated cell-means
        # model (as_weight_data(design = c("timeperiod", "agroup"))). Passed
        # through unmodified by curveRfreq/curveRbayes -- present here iff it
        # was present on the `samples` frame handed to the fitter, i.e. iff
        # madi_results.sample_for_fit still carries it from sample_unmasked.
        agroup = .col(sm$agroup, n, NA_character_),
        # Out-of-range handling (curveRcore >= 0.5.0; migration 008). Censoring
        # from classify_censoring_multiplate(); quantiles/probabilities from the
        # engines' summarize_conc_draws(). .col() yields NA on an older curveR.
        censor_class = .col(sm$censor_class, n, NA_character_),
        censor_type  = .col(sm$censor_type,  n, NA_character_),
        censor_lower = .col(sm$censor_lower, n),
        censor_upper = .col(sm$censor_upper, n),
        conc_q_lo  = .col(sm$conc_q_lo,  n),
        conc_q_med = .col(sm$conc_q_med, n),
        conc_q_hi  = .col(sm$conc_q_hi,  n),
        p_below_lloq   = .col(sm$p_below_lloq,   n),
        p_above_uloq   = .col(sm$p_above_uloq,   n),
        p_below_cutoff = .col(sm$p_below_cutoff, n),
        frac_draws_below_a = .col(sm$frac_draws_below_a, n),
        frac_draws_above_d = .col(sm$frac_draws_above_d, n),
        # Prior-based posterior summaries (curveRcore >= 0.14.0, curveRbayes >= 0.9.1;
        # migration 017). NA when posterior_estimates is none or the engine is
        # frequentist; .append() drops the columns on an un-migrated DB.
        post_mean            = .col(sm$post_mean, n),
        post_mean_below_lloq = .col(sm$post_mean_below_lloq, n),
        post_q_lo            = .col(sm$post_q_lo, n),
        post_q_med           = .col(sm$post_q_med, n),
        post_q_hi            = .col(sm$post_q_hi, n),
        post_p_below_lloq    = .col(sm$post_p_below_lloq, n),
        post_status          = .col(sm$post_status, n, NA_character_),
        prior_source         = .col(sm$prior_source, n, NA_character_),
        prior_location       = .col(sm$prior_location, n),
        prior_sd             = .col(sm$prior_sd, n),
        prior_zero_prob      = .col(sm$prior_zero_prob, n),
        noise_factor         = .col(sm$noise_factor, n),
        job_id = job_id, stringsAsFactors = FALSE)
      dup <- duplicated(srow[, c("sampleid","patientid","timeperiod","dilution")])
      if (any(dup))
        message(sprintf("  [flatten] curve %s: dropped %d sample row(s) with duplicate identity key",
                        cid, sum(dup)))
      samp_rows[[length(samp_rows)+1L]] <- srow[!dup, , drop = FALSE]
    }

    # diagnostics (one row per curve). LLOQ/ULOQ + shape-LOQ live on the BEST
    # model's per-curve eligibility (not $diagnostics, which this curveR build
    # leaves unset). Inflection is the exact closed-form value from the fitted
    # best-model parameters (curveRcore::compute_inflection); it falls back to the
    # steepest grid point only if parameters are unavailable. The old
    # min|d2y/dx2| grid search snapped to the flat lower asymptote
    # (~log10(grid_min_conc) = -4) and MUST NOT be reinstated.
    dl   <- cr$detection_limits %||% list()
    eb   <- cr$ensemble[[best]]$eligibility %||% .get_assessment(cr, best) %||% list()
    # Prefer the inflection point cached by classify_pcov_gates_multiplate()
    # (curveRcore) -- it computed this exact value to drive pcov_gate_class,
    # so reusing it here guarantees calib_diagnostics.inflect_x/y can never
    # disagree with what pcov_gate_class was actually classified against.
    # Falls back to recomputing directly only for objects that were never run
    # through that step (e.g. older results, ad hoc tests).
    infl <- dl$inflection
    if (is.null(infl) || !is.finite(infl$x %||% NA_real_)) {
      infl <- tryCatch(
        curveRcore::compute_inflection(best, cr$ensemble[[best]]$parameters),
        error = function(e) NULL
      )
    }
    if (is.null(infl) || !is.finite(infl$x %||% NA_real_))
      infl <- .infl_from_grid(cr$grid)
    diag_rows[[length(diag_rows)+1L]] <- data.frame(
      curve_id = cid_i, method = method, model_name = best,
      lloq_log10 = .na(eb$lloq), uloq_log10 = .na(eb$uloq),
      lloq_conc  = .pow10(eb$lloq), uloq_conc = .pow10(eb$uloq),
      shape_lloq_log10 = .na(eb$shape_lloq_log10), shape_uloq_log10 = .na(eb$shape_uloq_log10),
      shape_lloq_conc  = .na(eb$shape_lloq_conc),  shape_uloq_conc  = .na(eb$shape_uloq_conc),
      inflect_x = .na(infl$x), inflect_y = .na(infl$y),
      inflect_x_lower = NA_real_, inflect_x_upper = NA_real_,  # await curveR posterior inflection CI
      lower_lod_response = .na(dl$lods$lower_lod_response),
      upper_lod_response = .na(dl$lods$upper_lod_response),
      lower_lod_log10_conc = .na(dl$lods$lower_lod_log10_conc),
      upper_lod_log10_conc = .na(dl$lods$upper_lod_log10_conc),
      lower_lod_conc = .na(dl$lods$lower_lod_conc),
      upper_lod_conc = .na(dl$lods$upper_lod_conc),
      mdc_lower_log10 = .na(dl$mdc_rdl$mdc_lower_log10),
      mdc_upper_log10 = .na(dl$mdc_rdl$mdc_upper_log10),
      mdc_lower_conc  = .na(dl$mdc_rdl$mdc_lower_conc),
      mdc_upper_conc  = .na(dl$mdc_rdl$mdc_upper_conc),
      rdl_lower_log10 = .na(dl$mdc_rdl$rdl_lower_log10),
      rdl_upper_log10 = .na(dl$mdc_rdl$rdl_upper_log10),
      rdl_lower_conc  = .na(dl$mdc_rdl$rdl_lower_conc),
      rdl_upper_conc  = .na(dl$mdc_rdl$rdl_upper_conc),
      pcov_threshold = .na(cr$meta$pcov_threshold),
      cv_x_max = .na(cr$meta$cv_x_max),
      decision_cutoff  = .na(cr$meta$decision_cutoff),
      n_interval_draws = .na(cr$meta$n_interval_draws %||% cr$meta$n_draws_predict),
      alpha = .na(dl$alpha),
      job_id = job_id, stringsAsFactors = FALSE)

    # ── population/noise params + fit diagnostics + draws (selected model) ────
    # Population lives on the plate (per-plate arms: single-plate Bayes / freq)
    # or on the multiplate container (pooled Bayes) — take the plate's first,
    # else the pooled slot. model_name = the selected model. calib_draws rows
    # appear only when the fit was run with persist_draws (curveRbayes fills
    # $draws only then), so no explicit gate is needed here.
    pop <- cr$population %||% (if (inherits(mp, "calibration_result_multiplate")) mp$population else NULL)
    if (!is.null(pop)) {
      pop_model <- pop$model_name %||% best

      pp <- pop$params
      if (is.data.frame(pp) && nrow(pp)) {
        hyper_rows[[length(hyper_rows)+1L]] <- data.frame(
          curve_id = cid_i, method = method, model_name = pop_model,
          term = as.character(pp$term), param_scope = "population",
          estimate = .col(pp$estimate, nrow(pp)), std_error = .col(pp$std_error, nrow(pp)),
          q_lo = .col(pp$q_lo, nrow(pp)), q_med = .col(pp$q_med, nrow(pp)),
          q_hi = .col(pp$q_hi, nrow(pp)),
          job_id = job_id, stringsAsFactors = FALSE)
      }

      fd <- pop$fit_diag
      if (!is.null(fd)) {
        fitdiag_rows[[length(fitdiag_rows)+1L]] <- data.frame(
          curve_id = cid_i, method = method, model_name = pop_model,
          fit_seconds = .na(fd$fit_seconds), n_iterations = .na(fd$n_iterations),
          converged = if (is.null(fd$converged)) NA else isTRUE(fd$converged),
          fit_seed = .na(fd$fit_seed),
          rhat_max = .na(fd$rhat_max), ess_bulk_min = .na(fd$ess_bulk_min),
          ess_tail_min = .na(fd$ess_tail_min), n_divergent = .na(fd$n_divergent),
          pct_divergent = .na(fd$pct_divergent), max_treedepth_hit = .na(fd$max_treedepth_hit),
          ebfmi_min = .na(fd$ebfmi_min),
          hessian_condition_number = .na(fd$hessian_condition_number),
          gradient_norm = .na(fd$gradient_norm), optimizer_code = .na(fd$optimizer_code),
          rel_tol_achieved = .na(fd$rel_tol_achieved),
          job_id = job_id, stringsAsFactors = FALSE)
      }

      # draws: per-plate curve params (selected model's $draws) + population
      # draws. Term names match calib_param, so a curve can be rebuilt by
      # taking draw s of every term (all arrays of one curve/scope are index-
      # aligned and equal length -- verify_saved checks both). Frequentist
      # draws (curveRfreq >= 0.5.0) are persisted by default and are the same
      # draws behind the samples' intervals. A parameter held FIXED in the fit
      # (fixed lower asymptote) is not drawn; it is stored as a one-element
      # array with sample_kind = 'fixed' so the curve is still reconstructable.
      cur_draws <- tryCatch(cr$ensemble[[pop_model]]$draws, error = function(z) NULL)
      cur_fixed <- tryCatch(cr$ensemble[[pop_model]]$draws_fixed, error = function(z) NULL)
      kind <- if (is_bayes) "posterior" else "mvn"
      add_draws <- function(dl_list, scope, kind) {
        for (t in names(dl_list %||% list())) {
          v <- as.numeric(dl_list[[t]])
          if (!length(v)) next
          draw_rows[[length(draw_rows)+1L]] <<- data.frame(
            curve_id = cid_i, method = method, model_name = pop_model,
            term = t, param_scope = scope, sample_kind = kind,
            n_draws = length(v), job_id = job_id,
            draws = I(list(v)), stringsAsFactors = FALSE)
        }
      }
      add_draws(cur_draws, "curve", kind)
      if (length(cur_draws)) add_draws(cur_fixed, "curve", "fixed")
      add_draws(pop$draws, "population", kind)
    }
  }

  bind <- function(x) if (length(x)) do.call(rbind, x) else NULL
  run <- data.frame(
    job_id = job_id, method = method,
    package = if (inherits(mp,"calibration_result_multiplate")) mp$meta$package %||% NA else NA,
    version = NA_character_,
    best_model = if (inherits(mp,"calibration_result_multiplate")) mp$meta$best_model %||% NA else NA,
    params = .meta_json(mp), status = "completed",
    manifest = .run_manifest(),
    stringsAsFactors = FALSE)

  list(run = run, fit = bind(fit_rows), param = bind(param_rows),
       gate = bind(gate_rows), grid = bind(grid_rows), samples = bind(samp_rows),
       diagnostics = bind(diag_rows), loo = bind(loo_rows),
       hyperparam = bind(hyper_rows), fit_diag = bind(fitdiag_rows),
       draws = bind(draw_rows),
       method = method,
       curve_ids = unique(vapply(names(plates), function(x) suppressWarnings(as.numeric(x)), numeric(1))))
}


# ── FLATTEN persisted standard/blank point sets ──────────────────────────────
# Build calib_standards / calib_blanks rows from the preprocessing output `pp`
# (curveRcore::preprocess_standards()), NOT from the fitted object: pp carries
# ALL rows (included + masked) with the transforms already applied, which is
# exactly the persisted contract. `pp$data` / `pp$blanks` each span the group's
# curve_ids (attached upstream by the worker), so rows are keyed per curve_id.
#
# Column mapping (handoff §5 DDL):
#   log10_concentration <- pp$data$concentration        (x used by the fit)
#   concentration       <- 10^log10_concentration        (raw scale)
#   response_model      <- pp$data[[response_var]]        (model-space response)
#   assay_response_raw  <- pp$data$assay_response_raw     (pristine response)
#   included            <- pp$data$included
#   exclusion_reason    <- included ? 'none' : 'prozone' when the hook rule
#                          masked it (curveRcore >= 0.9.0), 'low_spike' when the
#                          low-end rule did (curveRcore >= 0.12.0), else 'masked'
#                          ('lod' reserved)
#
# NOTE: calib_standards' PK is (curve_id, method, well, dilution). The synthetic
# blank_option=="included" anchor row has well='blank_mean', dilution=NA and
# would violate that PK — only relevant if the study runs with that option
# (worker default is 'ignored').
flatten_calib_points <- function(pp, job_id, method, response_var = "mfi",
                                 is_log_independent = TRUE) {
  cidv <- function(x) suppressWarnings(as.numeric(as.character(x)))

  # exclusion_reason stays in the controlled vocab (none|masked|prozone); the raw
  # `mask_reason` from the view is carried as its own column so it lands in the
  # DB IF a mask_reason column exists (.append drops unknown columns otherwise).
  std <- pp$data
  std_rows <- NULL
  if (is.data.frame(std) && nrow(std)) {
    # Drop synthetic anchor rows (blank_option=="included" appends a
    # well='blank_mean', dilution=NA point). It is a fit input, not an observed
    # well, and NA dilution would violate the calib_standards PK.
    keep <- !is.na(std$dilution)
    if ("well" %in% names(std)) keep <- keep & (as.character(std$well) != "blank_mean")
    std <- std[keep, , drop = FALSE]
  }
  if (is.data.frame(std) && nrow(std)) {
    n    <- nrow(std)
    logc <- .col(std$concentration, n)
    conc <- if (isTRUE(is_log_independent)) 10^logc else logc
    l10c <- if (isTRUE(is_log_independent)) logc else suppressWarnings(log10(conc))
    inc  <- as.logical(.col(std$included, n, TRUE))
    inc[is.na(inc)] <- TRUE
    std_rows <- data.frame(
      curve_id            = cidv(.col(std$curve_id, n, NA)),
      method              = method,
      well                = .id(std$well, n),
      dilution            = .col(std$dilution, n),
      concentration       = conc,
      log10_concentration = l10c,
      response_model      = .col(std[[response_var]], n),
      assay_response_raw  = .col(std$assay_response_raw, n),
      included            = inc,
      exclusion_reason    = ifelse(inc, "none",
                              ifelse(.col(std$exclusion_reason, n, NA_character_,
                                          as.character) %in% c("prozone", "low_spike"),
                                     .col(std$exclusion_reason, n, NA_character_,
                                          as.character), "masked")),
      mask_reason         = .col(std$mask_reason, n, NA_character_, as.character),
      job_id              = job_id, stringsAsFactors = FALSE)
    # De-duplicate on the calib_standards PK. The *_for_fit views can deliver a
    # standard well more than once for a curve (1-to-many grain) and preprocess
    # carries every row through; without this the COPY into calib_standards hits
    # its OWN rows -> "duplicate key value violates unique constraint". Mirrors
    # the calib_samples identity-dedup in flatten_result().
    .pk <- c("curve_id", "method", "well", "dilution")
    .d  <- duplicated(std_rows[, .pk])
    if (any(.d)) message(sprintf("  [flatten] dropped %d duplicate standard row(s) on (%s)",
                                 sum(.d), paste(.pk, collapse = ",")))
    std_rows <- std_rows[!.d, , drop = FALSE]
  }

  blk <- pp$blanks
  blk_rows <- NULL
  if (is.data.frame(blk) && nrow(blk)) {
    n   <- nrow(blk)
    inc <- as.logical(.col(blk$included, n, TRUE))
    inc[is.na(inc)] <- TRUE
    blk_rows <- data.frame(
      curve_id           = cidv(.col(blk$curve_id, n, NA)),
      method             = method,
      well               = .id(blk$well, n),
      response_model     = .col(blk[[response_var]], n),
      assay_response_raw = .col(blk$assay_response_raw, n),
      included           = inc,
      exclusion_reason   = ifelse(inc, "none", "masked"),
      mask_reason        = .col(blk$mask_reason, n, NA_character_, as.character),
      job_id             = job_id, stringsAsFactors = FALSE)
    # Same PK de-dup as standards (calib_blanks keys on curve_id/method/well —
    # no dilution column).
    .pk <- c("curve_id", "method", "well")
    .d  <- duplicated(blk_rows[, .pk])
    if (any(.d)) message(sprintf("  [flatten] dropped %d duplicate blank row(s) on (%s)",
                                 sum(.d), paste(.pk, collapse = ",")))
    blk_rows <- blk_rows[!.d, , drop = FALSE]
  }

  list(standards = std_rows, blanks = blk_rows)
}


# recycle-safe column extractor
.col <- function(x, n, default = NA_real_, cast = identity) {
  if (is.null(x) || length(x) == 0) return(rep(cast(default), n))
  if (length(x) == 1L) return(rep(cast(x), n))
  cast(x)
}
# identity column: coerce to character, map NA/empty to the '__none__' sentinel.
# calib_samples identity cols are NOT NULL (default '__none__'), and an explicit
# NULL from dbAppendTable bypasses the default — so we must supply the sentinel.
.id <- function(x, n) {
  v <- .col(x, n, "__none__", as.character)
  v[is.na(v) | !nzchar(v)] <- "__none__"
  v
}
.int   <- function(x) if (is.null(x)||length(x)==0) NA_integer_ else as.integer(x)[1]
.pow10 <- function(x) { v <- .na(x); if (is.na(v)) NA_real_ else 10^v }

# Inflection (fallback only; prefer curveRcore::compute_inflection). The
# inflection of a monotone sigmoid is its STEEPEST point: argmax |dy/dx|. This is
# interior and unique, so — unlike the old min|d2y/dx2| rule — it is immune to the
# flat asymptotic tails of a wide grid (which have d2y/dx2 ≈ 0 and would otherwise
# capture the search at the grid's left edge, ~log10(grid_min_conc)). Point
# estimate only; CI needs the posterior.
.infl_from_grid <- function(gd) {
  if (!is.data.frame(gd) ||
      !all(c("log10_concentration","predicted_response") %in% names(gd)))
    return(list(x = NA_real_, y = NA_real_))
  x <- gd$log10_concentration; y <- gd$predicted_response
  ok <- is.finite(x) & is.finite(y)
  x <- x[ok]; y <- y[ok]
  n <- length(x)
  if (n < 3L) return(list(x = NA_real_, y = NA_real_))

  # First derivative via non-uniform central differences on interior points.
  slope <- rep(NA_real_, n)
  for (i in seq(2L, n - 1L)) {
    h <- x[i + 1L] - x[i - 1L]
    if (abs(h) > .Machine$double.eps) slope[i] <- (y[i + 1L] - y[i - 1L]) / h
  }
  j <- which.max(abs(slope))                 # steepest interior grid row
  if (length(j) == 0L || !is.finite(slope[j]))
    return(list(x = NA_real_, y = NA_real_))

  # Parabolic refinement of the |slope| peak using the three points around j.
  x_star <- x[j]
  if (j > 1L && j < n) {
    xi <- x[(j - 1L):(j + 1L)]; yi <- abs(slope[(j - 1L):(j + 1L)])
    denom <- (xi[1] - xi[2]) * (xi[1] - xi[3]) * (xi[2] - xi[3])
    if (all(is.finite(yi)) && abs(denom) > .Machine$double.eps * 1e8) {
      A <- (xi[3]*(yi[2]-yi[1]) + xi[2]*(yi[1]-yi[3]) + xi[1]*(yi[3]-yi[2])) / denom
      B <- (xi[3]^2*(yi[1]-yi[2]) + xi[2]^2*(yi[3]-yi[1]) + xi[1]^2*(yi[2]-yi[3])) / denom
      if (abs(A) > .Machine$double.eps) {
        xv <- -B / (2 * A)
        if (is.finite(xv) && xv >= min(xi) && xv <= max(xi)) x_star <- xv
      }
    }
  }
  y_star <- stats::approx(x, y, xout = x_star, rule = 2)$y
  list(x = as.numeric(x_star), y = as.numeric(y_star))
}

# pooled LOO -> per-model table (bayes). Location confirmed: mp$meta$selection
# carries loo_comparison (a loo_compare matrix) and loo_weights (unnamed numeric
# in ensemble/fit order). loo_results is NOT persisted by this curveR build, so
# pareto-k counts stay NA unless curveRbayes is changed to keep loo_results
# (one line: `eligible_selection$loo_results <- loo_selection$loo_results`).
.loo_table <- function(mp) {
  sel <- tryCatch(mp$meta$selection, error = function(e) NULL)
  if (is.null(sel) || is.null(sel$loo_comparison)) return(NULL)
  comp <- as.data.frame(sel$loo_comparison, stringsAsFactors = FALSE)
  ens  <- tryCatch(names(mp$plates[[1]]$ensemble), error = function(e) NULL)

  # Model identity: rownames if they name the models, else a column whose values
  # match the ensemble names (installed curveRbayes returns a compare.loo
  # data.frame that may carry the model id in a column, not rownames).
  mn <- rownames(comp)
  if (is.null(mn) || !length(mn) || (!is.null(ens) && !any(mn %in% ens))) {
    chr <- names(comp)[vapply(comp, function(x) is.character(x) || is.factor(x), logical(1))]
    for (cc in chr)
      if (!is.null(ens) && any(as.character(comp[[cc]]) %in% ens)) { mn <- as.character(comp[[cc]]); break }
  }
  comp$model_name <- mn
  getc <- function(nm) if (nm %in% names(comp)) comp[[nm]] else rep(NA_real_, nrow(comp))

  # weights: align by name; else by matching length to the comparison rows;
  # else leave NA rather than mis-assign (installed build may return a length
  # that doesn't match the model count).
  wts  <- sel$loo_weights
  wvec <- stats::setNames(rep(NA_real_, nrow(comp)), comp$model_name)
  if (!is.null(wts) && length(wts)) {
    if (!is.null(names(wts)) && any(names(wts) %in% comp$model_name)) {
      hit <- intersect(names(wts), comp$model_name); wvec[hit] <- wts[hit]
    } else if (length(wts) == nrow(comp) && !is.null(ens)) {
      names(wts) <- ens[seq_len(nrow(comp))]
      hit <- intersect(names(wts), comp$model_name); wvec[hit] <- wts[hit]
    }
  }

  res <- sel$loo_results   # NULL in current build -> pareto-k NA
  pk <- function(m) {
    k <- tryCatch(res[[m]]$diagnostics$pareto_k, error = function(e) NULL)
    if (is.null(k)) return(c(NA_integer_, NA_integer_, NA_integer_, NA_integer_))
    c(sum(k < .5), sum(k >= .5 & k < .7), sum(k >= .7 & k < 1), sum(k >= 1))
  }
  pkm <- t(vapply(comp$model_name, pk, numeric(4)))
  data.frame(
    model_name = comp$model_name,
    elpd_loo = getc("elpd_loo"), se_elpd_loo = getc("se_elpd_loo"),
    p_loo = getc("p_loo"), looic = getc("looic"),
    elpd_diff = getc("elpd_diff"), se_diff = getc("se_diff"),
    pareto_k_good = pkm[,1], pareto_k_ok = pkm[,2],
    pareto_k_bad = pkm[,3], pareto_k_vbad = pkm[,4],
    weight = wvec[comp$model_name],
    stringsAsFactors = FALSE)
}

# Release manifest of this job (calib_run.manifest, migration 011): the worker
# image's version and commit, R, curveR packages, CmdStan, calib schema version.
# NA with curveRcore < 0.7.0; .append() drops the column on an un-migrated DB.
.run_manifest <- function() {
  if (!"release_manifest" %in% getNamespaceExports("curveRcore")) return(NA_character_)
  tryCatch(curveRcore::manifest_json(curveRcore::release_manifest(
    component = "i-spi-compute-worker",
    version   = Sys.getenv("ISPI_COMPUTE_VERSION", NA_character_),
    commit    = Sys.getenv("ISPI_COMPUTE_COMMIT", NA_character_),
    lockfile  = if (nzchar(Sys.getenv("RENV_LOCKFILE"))) Sys.getenv("RENV_LOCKFILE") else NULL)),
    error = function(e) NA_character_)
}

.meta_json <- function(mp) {
  m <- tryCatch(if (inherits(mp,"calibration_result_multiplate")) mp$meta else mp$meta,
                error = function(e) list())
  keep <- m[intersect(names(m),
    c("chains","warmup","sampling","adapt_delta","seed","pcov_threshold",
      "use_heteroscedastic_noise","n_draws_predict","n_draws_ensemble",
      "decision_cutoff","n_interval_draws","interval_seed",
      "is_log_response","is_log_independent","include_measurement_error",
      # curveRbayes/curveRfreq >= 0.6.0: noise model, its pooled frequentist
      # terms, and the response adjustment (blank_value, offset, floor) the
      # standards, samples and controls were put on. The backfill reads the
      # adjustment back to transform controls as the fit did.
      "noise_model","noise_params","response_offset","response_adjustment",
      # i-spi-compute >= 1.4.0: hook (prozone) handling as applied -- mode and
      # where it came from, threshold, cap, rule version, the noise used, and a
      # per-curve summary (hooked, levels masked, guard, unresolved).
      "hook",
      # i-spi-compute >= 1.6.0: low-end spike/dip handling as applied (mode,
      # thresholds, rule version, flagged wells, curves not assessed).
      "low_end",
      # i-spi-compute >= 1.7.0: hierarchical group-scale form as applied (rule,
      # the form each fit group got, plates in the group, size limit).
      "group_scale",
      # i-spi-compute >= 1.8.0: prior-based posterior estimates as applied (mode,
      # zero probability, minimum samples, rule version, prior used).
      "posterior_run"))]
  # digits = NA: full precision. toJSON's default (4 decimals) would round the
  # offset and floor the backfill re-applies to controls.
  tryCatch(jsonlite::toJSON(keep, auto_unbox = TRUE, null = "null", digits = NA),
           error = function(e) NA_character_)
}


# ── SAVE (idempotent, curve_id-keyed, one transaction) ───────────────────────
save_calib <- function(conn, flat, schema = "madi_results", verbose = TRUE) {
  method <- flat$method
  # The DELETE key set must cover every curve_id we are about to INSERT, not just
  # the fitted plates (flat$curve_ids). flatten_calib_points() builds standards/
  # blanks from the whole preprocessed group, which can include curve_ids with no
  # fitted plate (e.g. a curve dropped for non-convergence). If such a curve_id is
  # inserted but never deleted first, it collides with a prior run's surviving
  # rows -> duplicate key on calib_standards_pkey. Union across all child frames.
  .frame_ids <- function(...) {
    out <- numeric(0)
    for (d in list(...)) if (is.data.frame(d) && "curve_id" %in% names(d))
      out <- c(out, suppressWarnings(as.numeric(d$curve_id)))
    unique(out[is.finite(out)])
  }
  ids <- union(
    flat$curve_ids[is.finite(flat$curve_ids)],
    .frame_ids(flat$fit, flat$grid, flat$samples, flat$diagnostics,
               flat$standards, flat$blanks, flat$controls))
  if (!length(ids)) { warning("no curve_ids to save"); return(invisible(NULL)) }
  id_list <- paste(ids, collapse = ",")
  mq <- DBI::dbQuoteLiteral(conn, method)

  DBI::dbBegin(conn)
  ok <- tryCatch({
    # run provenance (job-level upsert). A job saves one fit group at a time
    # into the same calib_run row, so the group's own settings go into a
    # curve-keyed record (params.groups) that the upsert merges.
    if (!is.null(flat$run)) {
      run <- flat$run
      run$params <- .with_group_record(run$params[1], ids)
      .upsert_run(conn, schema, run, curve_ids = ids)
    }

    # clear prior rows for these curves+method. Deleting calib_fit cascades to
    # param/gate/loo; grid/samples/diagnostics reference curve_lookup so delete
    # them explicitly.
    for (t in c("calib_grid","calib_samples","calib_diagnostics",
                "calib_standards","calib_blanks","calib_fit")) {
      DBI::dbExecute(conn, sprintf(
        "DELETE FROM %s.%s WHERE method = %s AND curve_id IN (%s)",
        schema, t, mq, id_list))
    }
    # calib_controls (migration 011) is replaced with the fit, also when the
    # refit has no controls, so no curve keeps another fit's control estimates.
    has_controls <- .has_table(conn, schema, "calib_controls")
    if (has_controls)
      DBI::dbExecute(conn, sprintf(
        "DELETE FROM %s.calib_controls WHERE method = %s AND curve_id IN (%s)",
        schema, mq, id_list))

    # insert in FK order: parents (fit) before children (param/gate/loo);
    # grid/samples/diagnostics/standards/blanks reference curve_lookup, so they
    # can be written any time (nothing depends on them).
    .append(conn, schema, "calib_fit",         flat$fit)
    .append(conn, schema, "calib_param",       flat$param)
    .append(conn, schema, "calib_gate",        flat$gate)
    .append(conn, schema, "calib_loo",         flat$loo)
    .append(conn, schema, "calib_grid",        flat$grid)
    .append(conn, schema, "calib_samples",     flat$samples)
    .append(conn, schema, "calib_diagnostics", flat$diagnostics)
    # schema-expansion tables (FK -> calib_fit ON DELETE CASCADE, so the
    # calib_fit DELETE above already cleared any prior rows for these curves).
    .append(conn, schema, "calib_hyperparam",  flat$hyperparam)
    .append(conn, schema, "calib_fit_diag",    flat$fit_diag)
    .append_draws(conn, schema, "calib_draws", flat$draws)
    .append(conn, schema, "calib_standards",   flat$standards)
    .append(conn, schema, "calib_blanks",      flat$blanks)
    if (has_controls) .append(conn, schema, "calib_controls", flat$controls)
    TRUE
  }, error = function(e) { DBI::dbRollback(conn); stop("save_calib failed: ",
                                                       conditionMessage(e), call. = FALSE) })
  DBI::dbCommit(conn)

  if (verbose) {
    n <- function(d) if (is.null(d)) 0L else nrow(d)
    message(sprintf("Saved method=%s curves=%d | fit=%d param=%d gate=%d grid=%d samples=%d diag=%d loo=%d std=%d blank=%d control=%d",
                    method, length(ids), n(flat$fit), n(flat$param), n(flat$gate),
                    n(flat$grid), n(flat$samples), n(flat$diagnostics), n(flat$loo),
                    n(flat$standards), n(flat$blanks), n(flat$controls)))
  }
  invisible(TRUE)
}

# TRUE when schema.table exists (tables added by a later migration).
.has_table <- function(conn, schema, table)
  !is.na(DBI::dbGetQuery(conn, sprintf("SELECT to_regclass(%s) AS t",
    DBI::dbQuoteLiteral(conn, paste0(schema, ".", table))))$t[1])

# append df, keeping only columns that exist in the target table (robust to
# schema/column drift); no-op on NULL/empty.
.append <- function(conn, schema, table, df) {
  if (is.null(df) || !nrow(df)) return(invisible(0L))
  cols <- DBI::dbGetQuery(conn, sprintf(
    "SELECT column_name FROM information_schema.columns
      WHERE table_schema = %s AND table_name = %s",
    DBI::dbQuoteLiteral(conn, schema), DBI::dbQuoteLiteral(conn, table)))$column_name
  keep <- intersect(names(df), cols)
  DBI::dbAppendTable(conn, DBI::Id(schema = schema, table = table), df[, keep, drop = FALSE])
}

# calib_draws carries a `draws` list-column (one numeric vector per row) that
# must land in a Postgres double precision[] column. Rather than rely on the
# driver serialising an R list-column to an array (behaviour varies by RPostgres
# version), format each vector as an array literal and cast it explicitly. The
# draws path is gated by persist_draws, so row volume here is bounded.
.append_draws <- function(conn, schema, table, df) {
  if (is.null(df) || !nrow(df)) return(invisible(0L))
  sql <- sprintf(
    "INSERT INTO %s.%s
       (curve_id, method, model_name, term, param_scope, sample_kind, draws, n_draws, job_id)
     VALUES ($1,$2,$3,$4,$5,$6,$7::double precision[],$8,$9)", schema, table)
  for (i in seq_len(nrow(df))) {
    v   <- as.numeric(df$draws[[i]])
    # %.17g round-trips a double exactly (format() kept only ~7 significant
    # digits, so stored draws did not reproduce the in-memory ones).
    lit <- paste0("{", paste(sprintf("%.17g", v), collapse = ","), "}")
    DBI::dbExecute(conn, sql, params = list(
      as.numeric(df$curve_id[i]), df$method[i], df$model_name[i], df$term[i],
      df$param_scope[i], df$sample_kind[i], lit, as.integer(df$n_draws[i]), df$job_id[i]))
  }
  invisible(nrow(df))
}

# Keys of calib_run.params that belong to one fit group (antigen x feature),
# not to the whole job.
.GROUP_PARAM_KEYS <- c("noise_model", "noise_params", "response_offset",
                       "response_adjustment", "hook", "low_end", "group_scale", "posterior_run")

# Add params.groups = [ {curve_ids, noise_model, noise_params, response_offset,
# response_adjustment, hook (without its per-curve rows)} ] for the group being
# saved. Readers find a curve's group by curve_id; the top-level keys stay (the
# last group saved) for readers that predate the record.
.with_group_record <- function(params_json, curve_ids) {
  if (length(params_json) != 1L || is.na(params_json) || !nzchar(params_json))
    return(params_json)
  p <- tryCatch(jsonlite::fromJSON(params_json, simplifyVector = FALSE),
                error = function(e) NULL)
  if (!is.list(p) || is.null(names(p))) return(params_json)
  g <- p[intersect(names(p), .GROUP_PARAM_KEYS)]
  if (is.list(g$hook)) g$hook$curves <- NULL
  ids <- sort(unique(as.numeric(curve_ids)))
  g$curve_ids <- as.list(ids[is.finite(ids)])
  p$groups <- list(g)
  as.character(jsonlite::toJSON(p, auto_unbox = TRUE, null = "null", digits = NA))
}

# SQL array literal of curve ids (numbers only, so safe to splice).
.sql_id_array <- function(ids) {
  ids <- suppressWarnings(as.numeric(ids)); ids <- ids[is.finite(ids)]
  if (!length(ids)) return("ARRAY[]::numeric[]")
  sprintf("ARRAY[%s]::numeric[]", paste(format(ids, scientific = FALSE, trim = TRUE), collapse = ","))
}

# Upsert the job's calib_run row. Each fit group of the job calls this (the
# groups may run in parallel); on conflict the params are MERGED, atomically
# under the row lock the upsert takes:
#   * top-level keys from the group being saved (as before);
#   * params.groups: earlier groups' records kept unless they share a curve_id
#     with this one (a retried group replaces its record), this group appended;
#   * params.hook.curves: earlier groups' per-curve hook rows kept unless the
#     curve is in this group, this group's rows appended.
# Before i-spi-compute 1.4.1 the params were replaced, so a job kept only its
# last group's noise model, response adjustment and hook summary.
.upsert_run <- function(conn, schema, run, curve_ids = numeric(0)) {
  ids <- .sql_id_array(curve_ids)
  arr <- function(x) sprintf("CASE WHEN jsonb_typeof(%s) = 'array' THEN %s ELSE '[]'::jsonb END", x, x)
  merge_sql <- paste0(
    "CASE WHEN EXCLUDED.params IS NULL OR cr.params IS NULL
          THEN COALESCE(EXCLUDED.params, cr.params) ELSE
       EXCLUDED.params
       || jsonb_build_object('groups',
            COALESCE((SELECT jsonb_agg(g) FROM jsonb_array_elements(", arr("cr.params -> 'groups'"), ") g
                       WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(", arr("g -> 'curve_ids'"), ") c
                                          WHERE c::numeric = ANY(", ids, "))), '[]'::jsonb)
            || ", arr("EXCLUDED.params -> 'groups'"), ")
       || CASE WHEN jsonb_typeof(EXCLUDED.params -> 'hook') = 'object' THEN
            jsonb_build_object('hook', (EXCLUDED.params -> 'hook') || jsonb_build_object('curves',
              COALESCE((SELECT jsonb_agg(e) FROM jsonb_array_elements(", arr("cr.params -> 'hook' -> 'curves'"), ") e
                         WHERE NOT ((e ->> 'curve_id')::numeric = ANY(", ids, "))), '[]'::jsonb)
              || ", arr("EXCLUDED.params -> 'hook' -> 'curves'"), "))
          ELSE '{}'::jsonb END
     END")
  DBI::dbExecute(conn, sprintf(
    "INSERT INTO %s.calib_run AS cr (job_id, method, package, version, best_model, params, status, finished_at)
       VALUES (%s, %s, %s, %s, %s, %s::jsonb, %s, now())
     ON CONFLICT (job_id) DO UPDATE SET
       method=EXCLUDED.method, package=EXCLUDED.package, version=EXCLUDED.version,
       best_model=EXCLUDED.best_model, params=%s,
       status=EXCLUDED.status, finished_at=now()",
    schema,
    DBI::dbQuoteLiteral(conn, run$job_id[1]),
    DBI::dbQuoteLiteral(conn, run$method[1]),
    DBI::dbQuoteLiteral(conn, run$package[1] %||% NA),
    DBI::dbQuoteLiteral(conn, run$version[1] %||% NA),
    DBI::dbQuoteLiteral(conn, run$best_model[1] %||% NA),
    DBI::dbQuoteLiteral(conn, run$params[1] %||% NA),
    DBI::dbQuoteLiteral(conn, run$status[1] %||% "completed"),
    merge_sql))
  # Release manifest (migration 011). Written only where the column exists, so a
  # worker on curveRcore >= 0.7.0 still runs against an un-migrated database.
  man <- run$manifest[1] %||% NA_character_
  if (!is.na(man) && nzchar(man)) {
    has_col <- nrow(DBI::dbGetQuery(conn, sprintf(
      "SELECT 1 FROM information_schema.columns
        WHERE table_schema = %s AND table_name = 'calib_run' AND column_name = 'manifest'",
      DBI::dbQuoteLiteral(conn, schema)))) > 0
    if (has_col)
      DBI::dbExecute(conn, sprintf(
        "UPDATE %s.calib_run SET manifest = %s::jsonb WHERE job_id = %s", schema,
        DBI::dbQuoteLiteral(conn, man), DBI::dbQuoteLiteral(conn, run$job_id[1])))
  }
  invisible(TRUE)
}
