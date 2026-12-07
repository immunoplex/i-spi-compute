# Unit tests for the prior-based posterior setting in the curveR worker (no database, no Stan).
#   Rscript -e 'testthat::test_file("worker/tests/test-posterior.R")'
library(testthat)
here <- normalizePath(file.path(getwd(), if (basename(getwd()) == "tests") ".." else
                                  if (basename(getwd()) == "worker") "." else "worker"))
Sys.setenv(WORKER_SOURCE_ONLY = "1", WORKER_COMPONENTS_DIR = here)
source(file.path(here, "worker_curveR.R"), local = TRUE)

fake <- function(vals, cli = list()) {
  P <- cli; attr(P, "supplied") <- names(cli)
  list(sget = function(cid, param, default = NULL) vals[[param]] %||% default, pick = make_pick(P))
}

test_that("mode, zero probability and minimum samples validate and default safely", {
  expect_identical(.valid_posterior_estimates(NULL), "none"); expect_identical(.valid_posterior_estimates(" ON "), "on")
  expect_identical(.valid_posterior_estimates("yes"), "none"); expect_identical(.valid_posterior_estimates(NA), "none")
  expect_equal(.valid_posterior_zero_prob("0.1"), 0.1); expect_equal(.valid_posterior_zero_prob(0), 0)
  for (bad in c("-0.1", "0.6", "abc", NA)) expect_equal(.valid_posterior_zero_prob(bad), 0.05)
  expect_identical(.valid_posterior_min_samples("30"), 30L)
  for (bad in c("4", "501", "abc", NA)) expect_identical(.valid_posterior_min_samples(bad), 20L)
})

test_that("the cascade resolves the mode, and the command line wins", {
  f <- fake(list(posterior_estimates = "on"))
  expect_identical(.valid_posterior_estimates(f$pick("posterior_estimates", f$sget(1, "posterior_estimates", NULL), "none")), "on")
  f <- fake(list(posterior_estimates = "on"), cli = list(posterior_estimates = "none"))
  expect_identical(.valid_posterior_estimates(f$pick("posterior_estimates", f$sget(1, "posterior_estimates", NULL), "none")), "none")
  f <- fake(list()); expect_identical(.valid_posterior_estimates(f$pick("posterior_estimates", f$sget(1, "posterior_estimates", NULL), "none")), "none")
})

test_that("what was applied is recorded in the run and group params", {
  expect_true("posterior_run" %in% .GROUP_PARAM_KEYS)
  mp <- list(meta = list(posterior_run = list(mode = "on", zero_prob = 0.05, min_samples = 20L, rule = "post-1.1",
                                              prior = list(location = 2.1, sd = 0.7, zero_prob = 0.05)), seed = 1))
  j <- jsonlite::fromJSON(.meta_json(mp), simplifyVector = FALSE)
  expect_identical(j$posterior_run$mode, "on"); expect_equal(j$posterior_run$prior$sd, 0.7); expect_identical(j$posterior_run$rule, "post-1.1")
  g <- jsonlite::fromJSON(.with_group_record(.meta_json(mp), c(1, 2)), simplifyVector = FALSE)$groups[[1]]
  expect_identical(g$posterior_run$mode, "on")
})

test_that("the migration creates the twelve columns the worker writes", {
  sql <- paste(readLines(file.path(here, "migrations", "017_posterior_estimates.sql"), warn = FALSE), collapse = "\n")
  cols <- c("post_mean", "post_mean_below_lloq", "post_q_lo", "post_q_med", "post_q_hi", "post_p_below_lloq", "post_status",
            "prior_source", "prior_location", "prior_sd", "prior_zero_prob", "noise_factor")
  for (cn in cols) expect_true(grepl(paste0("ADD COLUMN IF NOT EXISTS ", cn, " "), sql, fixed = TRUE), info = cn)
  for (p in c("posterior_estimates", "posterior_zero_prob", "posterior_min_samples")) expect_true(grepl(p, sql, fixed = TRUE), info = p)
  flat <- paste(readLines(file.path(here, "flatten_and_save.R"), warn = FALSE), collapse = "\n")
  for (cn in cols) expect_true(grepl(paste0(cn, " *= *[.]col[(]sm[$]", cn), flat), info = cn)
})

skip_if_not(requireNamespace("curveRbayes", quietly = TRUE) && .curverbayes_has_posterior(), "curveRbayes >= 0.9.1 not installed")
skip_if_not(requireNamespace("cmdstanr", quietly = TRUE), "cmdstanr not available")
saved <- NULL
open_conn <- function() NULL; save_calib <- function(conn, flat, ...) saved <<- flat; verify_saved <- function(...) list(ok = TRUE)
gid <- "cccccccc-0000-0000-0000-000000000017"; dil <- 3^(0:9)
sim_group <- function(n_plates, seed = 16) {
  set.seed(seed); conc <- 1000 / dil
  sg <- do.call(rbind, lapply(seq_len(n_plates), function(p) { mu <- 0.05 + (2.8 - 0.05) / (1 + (conc / (60 * 1.05^p))^-1.1)
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "S", sampleid = sprintf("STD_%02d", 1:10), well = sprintf("S%d", 1:10),
               source = "Std1", dilution = dil, mfi = mu * exp(rnorm(10, 0, 0.02)), masked = FALSE, stringsAsFactors = FALSE) }))
  bg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "B", sampleid = "BLANK", well = c("B1", "B2"), source = "Std1", dilution = 1, mfi = c(0.04, 0.05), masked = FALSE, stringsAsFactors = FALSE)))
  smg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "X", sampleid = sprintf("s%d_%d", p, 1:4), well = sprintf("X%d", 1:4), patientid = sprintf("P%d", 1:4), timeperiod = "t1", agroup = "A", dilution = 1, mfi = c(0.1, 0.4, 1.0, 2.0), stringsAsFactors = FALSE)))
  list(sg = sg, bg = bg, smg = smg, cg = NULL)
}
bundle <- function(d, mode) list(gid = gid, sg = d$sg, bg = d$bg, smg = d$smg, cg = d$cg, antigen = "PT", feature = "IgG", n_grp = length(unique(d$sg$curve_id)), tag = "test-group",
  study_params = list(is_log_response = TRUE, is_log_independent = TRUE, apply_prozone = FALSE), models = "logistic4", pcov_th = 20, inc_me = TRUE, decision_cutoff = NULL,
  n_interval_draws = 200L, b_chains = 2L, b_warmup = 300L, b_samp = 300L, b_adapt = 0.9, persist_draws = FALSE, bayes_single_plate = FALSE, sc = 1000, bo = "ignored", noise_model = "constant",
  hook = list(handling = "none", source = "test", mask_sd = 1, max_levels = 0L), low_end = list(handling = "none", args = list()),
  group_scale = list(rule = "none", max_plates = 5L),
  posterior = list(mode = mode, zero_prob = 0.05, min_samples = 20L))
run <- function(gb) { saved <<- NULL; r <- fit_one_group(gb, "bayesian", TRUE, seed = 7L, job_id = "t", per_fit = 1L); if (!is.null(r$fail)) stop(r$fail$msg); saved }
test_that("end to end: posterior on writes the twelve columns and records the prior; none leaves them empty", {
  on  <- run(bundle(sim_group(2), "on")); off <- run(bundle(sim_group(2), "none"))
  cols <- c("post_mean", "post_q_lo", "post_q_med", "post_q_hi", "post_p_below_lloq", "post_status", "prior_source", "prior_location", "prior_sd", "prior_zero_prob", "noise_factor")
  expect_true(all(cols %in% names(on$samples))); expect_true(all(is.na(off$samples$prior_source)))
  expect_true(all(on$samples$prior_source == "default"))       # 8 samples: fewer than 20, no stored prior
  expect_true(any(on$samples$post_status == "ok")); expect_true(all(on$samples$prior_sd == 2))
  m <- jsonlite::fromJSON(on$run$params[1], simplifyVector = FALSE); g <- (m$groups[[1]] %||% m)$posterior_run %||% m$posterior_run
  expect_identical(g$mode, "on"); expect_identical(g$rule, curveRcore::POSTERIOR_RULE_VERSION)
})
