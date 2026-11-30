# Top Standard Concentration (standard_curve_concentration) only sets the
# units of the concentration axis: concentration = top concentration / dilution
# (curveRcore::compute_concentration). Multiplying it by k must multiply every
# concentration the worker stores by exactly k and leave everything on the
# response side, the precision (pcov) and every classification unchanged.
#   Rscript -e 'testthat::test_file("worker/tests/test-standard_concentration_scaling.R")'
# No database. Stan only for the Bayesian case (skipped with E2E_SKIP_BAYES=1).
#
# Origin: Radboud StandardQC_test (2026-11-30). The layout upload stored 100000
# instead of 10000 for every antigen x feature; after correcting the setting
# and refitting, every concentration should come back at exactly 1/10.

library(testthat)

here <- normalizePath(file.path(getwd(), if (basename(getwd()) == "tests") ".." else
                                  if (basename(getwd()) == "worker") "." else "worker"))
Sys.setenv(WORKER_SOURCE_ONLY = "1", WORKER_COMPONENTS_DIR = here)
source(file.path(here, "worker_curveR.R"), local = TRUE)   # overrides below must be found

saved <- NULL
open_conn    <- function() NULL
save_calib   <- function(conn, flat, ...) saved <<- flat
verify_saved <- function(...) list(ok = TRUE)

K   <- 10        # 10000 -> 100000, the Radboud case
SC1 <- 10000
gid <- "aaaaaaaa-0000-0000-0000-00000000105a"
MODELS <- c("logistic5", "loglogistic5", "logistic4", "loglogistic4", "gompertz4")

# Bead-array-like group: log10 MFI, 12-point 2-fold standard from 1:16 (as on
# the Radboud plates), samples and controls spread over the curve, one control
# below the lowest standard and one sample above the top.
sim_group <- function(n_plates = 2, seed = 105) {
  set.seed(seed)
  dil <- 16 * 2^(0:11)
  x <- log10(SC1 / dil)
  resp <- function(x, p) 3.3 + (4.7 - 3.3) / (1 + exp(-1.2 * (x - (2.2 + 0.05 * p))))
  sg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(
    curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
    stype = "S", sampleid = sprintf("STD%d", 1:12), well = sprintf("B%d", 1:12),
    source = "NIBSC", dilution = dil, mfi = 10^(resp(x, p) + rnorm(12, 0, 0.02)),
    masked = FALSE, stringsAsFactors = FALSE)))
  bg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(
    curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
    stype = "B", sampleid = "BLANK", well = c("H1", "H2"), source = "NIBSC",
    dilution = 1, mfi = c(1900, 2050), masked = FALSE, stringsAsFactors = FALSE)))
  smg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(
    curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
    stype = "X", sampleid = sprintf("s%d_%d", p, 1:6), well = sprintf("X%d", 1:6),
    patientid = sprintf("P%d", 1:6), timeperiod = "t1", agroup = "A", dilution = 100,
    mfi = c(2600, 5000, 12000, 25000, 40000, 60000), stringsAsFactors = FALSE)))
  cg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(
    curve_id = p, well = c("E9", "E10", "E11"), sampleid = c("QC1", "QC2", "QC3"),
    control_source = "IMMFACT", dilution = 100, mfi = c(1990, 29000, 13000),
    masked = FALSE, mask_reason = NA_character_, stringsAsFactors = FALSE)))
  list(sg = sg, bg = bg, smg = smg, cg = cg)
}

bundle <- function(d, sc, models = MODELS) list(
  gid = gid, sg = d$sg, bg = d$bg, smg = d$smg, cg = d$cg, antigen = "PT", feature = "IgG",
  n_grp = length(unique(d$sg$curve_id)), tag = "scaling",
  study_params = list(is_log_response = TRUE, is_log_independent = TRUE, apply_prozone = FALSE),
  hook = list(handling = "none"),
  models = models, pcov_th = 20, inc_me = TRUE, decision_cutoff = NULL,
  n_interval_draws = 300L, b_chains = 2L, b_warmup = 400L, b_samp = 400L, b_adapt = 0.9,
  persist_draws = FALSE, bayes_single_plate = FALSE, sc = sc, bo = "ignored",
  noise_model = "constant")

run_group <- function(gb, method) {
  saved <<- NULL
  r <- fit_one_group(gb, method, identical(method, "bayesian"), seed = 7L, job_id = "t", per_fit = 1L)
  if (!is.null(r$fail)) stop(r$fail$msg)
  saved
}

# Column roles in the flattened tables. Linear concentrations scale by K,
# log10 concentrations shift by log10(K), the rest must not change.
LIN_CONC <- c("concentration", "final_concentration",
              "censor_lower", "censor_upper", "conc_q_lo", "conc_q_med", "conc_q_hi",
              "lloq_conc", "uloq_conc", "shape_lloq_conc", "shape_uloq_conc",
              "lower_lod_conc", "upper_lod_conc", "mdc_lower_conc", "mdc_upper_conc",
              "rdl_lower_conc", "rdl_upper_conc")
LOG_CONC <- c("log10_concentration", "predicted_log10_concentration",
              "lloq_log10", "uloq_log10", "shape_lloq_log10", "shape_uloq_log10",
              "inflect_x", "inflect_x_lower", "inflect_x_upper",
              "lower_lod_log10_conc", "upper_lod_log10_conc",
              "mdc_lower_log10", "mdc_upper_log10", "rdl_lower_log10", "rdl_upper_log10")
SAME <- c("se_concentration",   # SE of log10 concentration: unchanged
          "response_model", "assay_response_raw", "predicted_response", "ci_lower", "ci_upper",
          "inflect_y", "lower_lod_response", "upper_lod_response",
          "pcov", "pcov_rmse", "pcov_pass", "pcov_gate_class", "censor_class", "censor_type",
          "included", "exclusion_reason", "recovery_pct",
          "p_below_lloq", "p_above_uloq", "frac_draws_below_a", "frac_draws_above_d",
          "converged", "eligible", "is_best", "selection_score", "selection_weight",
          "dynamic_range_log10", "n_params", "passed")

# How exactly each quantity can follow the axis (measured: 2026-11-30).
#   exact  - parameters and everything computed from them directly (the
#            inverse curve, limits of detection, quantiles of the draws):
#            agree to the optimiser's tolerance (< 1e-5 seen).
#   grid   - the limits of quantitation are found on the prediction grid,
#            which runs from a FIXED 1e-4 up to the top concentration
#            (curveRcore::generate_prediction_grid), so its spacing changes
#            with the setting: up to 0.1% seen. Censoring bounds come from
#            those limits, and the shares of draws beyond them move by a draw.
#   numeric - precision from the numerical Hessian (se_concentration, pcov):
#            up to 0.12% seen.
TOL_GRID <- c("lloq_conc", "uloq_conc", "shape_lloq_conc", "shape_uloq_conc",
              "lloq_log10", "uloq_log10", "shape_lloq_log10", "shape_uloq_log10",
              "censor_lower", "censor_upper", "dynamic_range_log10")
TOL_NUMERIC <- c("se_concentration", "pcov", "pcov_rmse")
TOL_DRAWS <- c("p_below_lloq", "p_above_uloq")
tol_for <- function(cn) {
  if (cn %in% TOL_GRID) 5e-3 else if (cn %in% TOL_NUMERIC) 1e-2 else 1e-4
}

keys_of <- function(tb) intersect(c("curve_id", "model_name", "well", "sampleid", "point_index",
                                     "gate", "term"), names(tb))

# Compare one flattened table between the two fits: scaled columns by
# relative error, shifted and unchanged numeric columns by tolerance.
compare_table <- function(f1, f2, tb) {
  a <- f1[[tb]]; b <- f2[[tb]]
  if (is.null(a) || !nrow(a)) return(invisible(character(0)))
  k <- keys_of(a)
  a <- a[do.call(order, a[k]), , drop = FALSE]; b <- b[do.call(order, b[k]), , drop = FALSE]
  expect_identical(nrow(a), nrow(b), label = paste(tb, "rows"))
  expect_equal(a[k], b[k], ignore_attr = TRUE, label = paste(tb, "keys"))
  checked <- character(0)
  for (cn in intersect(names(a), c(LIN_CONC, LOG_CONC, SAME))) {
    x <- a[[cn]]; y <- b[[cn]]
    expect_identical(is.na(x), is.na(y), label = sprintf("%s.%s missing pattern", tb, cn))
    ok <- !is.na(x) & !is.na(y)
    if (!any(ok)) next
    x <- x[ok]; y <- y[ok]
    lab <- sprintf("%s.%s", tb, cn)
    if (cn %in% LIN_CONC) {
      expect_equal(y, K * x, tolerance = tol_for(cn), label = lab)
    } else if (cn %in% LOG_CONC) {
      expect_lt(max(abs(y - x - log10(K))), tol_for(cn), label = lab)
    } else if (cn %in% TOL_DRAWS) {
      expect_lt(max(abs(y - x)), 0.01, label = lab)             # a few draws of 300
    } else if (is.numeric(x)) {
      expect_equal(y, x, tolerance = tol_for(cn), label = lab)
    } else {
      expect_identical(y, x, label = lab)
    }
    checked <- c(checked, cn)
  }
  invisible(checked)
}

# Parameters: the asymptotes, slopes and asymmetry are on the response side
# and do not change; the location parameter c moves with the axis by
# log10(K) (every model form is fitted on log10 concentration).
compare_params <- function(f1, f2, tol) {
  a <- f1$param; b <- f2$param
  k <- c("curve_id", "model_name", "term")
  a <- a[do.call(order, a[k]), ]; b <- b[do.call(order, b[k]), ]
  expect_equal(a[k], b[k], ignore_attr = TRUE)
  fin <- is.finite(a$estimate) & is.finite(b$estimate)
  loc <- a$term == "c"
  expect_equal(b$estimate[fin & !loc], a$estimate[fin & !loc], tolerance = tol,
               label = "response-side parameters")
  for (i in which(fin & loc)) {
    shift <- b$estimate[i] - a$estimate[i]
    expect_lt(abs(shift - log10(K)), tol,
              label = sprintf("%s c on plate %s: shift %.7f", a$model_name[i], a$curve_id[i], shift))
  }
}

d <- sim_group()

test_that("frequentist: every stored concentration scales by K, nothing else changes", {
  f1 <- run_group(bundle(d, SC1), "frequentist")
  f2 <- run_group(bundle(d, K * SC1), "frequentist")
  expect_identical(sort(unique(f2$fit$model_name)), sort(unique(f1$fit$model_name)))
  expect_gte(length(unique(f1$fit$model_name)), 4L)

  # the standards' x axis is exactly top concentration / dilution
  expect_equal(f1$standards$concentration * f1$standards$dilution, rep(SC1, nrow(f1$standards)))
  expect_equal(f2$standards$concentration * f2$standards$dilution, rep(K * SC1, nrow(f2$standards)))

  # same best model on every plate
  b1 <- f1$fit[f1$fit$is_best, c("curve_id", "model_name")]
  b2 <- f2$fit[f2$fit$is_best, c("curve_id", "model_name")]
  expect_equal(b1[order(b1$curve_id), ], b2[order(b2$curve_id), ], ignore_attr = TRUE)

  for (tb in c("standards", "controls", "samples", "diagnostics", "fit", "gate"))
    compare_table(f1, f2, tb)
  compare_params(f1, f2, tol = 1e-5)

  # The prediction grid is not rescaled: it runs from a fixed 1e-4 to the top
  # concentration, so a larger top concentration adds grid at the top and
  # keeps the same floor. This pins that behaviour (see TOL_GRID).
  for (f in list(list(f1, SC1), list(f2, K * SC1))) {
    g <- f[[1]]$grid
    expect_equal(range(g$concentration), c(1e-4, f[[2]]))
    expect_equal(min(g$concentration), 1e-4)
  }

  # the Radboud QC1 pattern: a control below the lowest standard is censored
  # the same way at both settings, with its bound scaled
  q1 <- f1$controls[f1$controls$sampleid == "QC1", ]; q2 <- f2$controls[f2$controls$sampleid == "QC1", ]
  expect_identical(q2$censor_class, q1$censor_class)
  expect_equal(q2$censor_upper, K * q1$censor_upper, tolerance = tol_for("censor_upper"))
})

# Bayesian: one model, so the test is about the scaling and not about model
# choice. With all five forms the LOO scores of the candidates sit within about
# 0.7 elpd of each other here (far inside their standard errors), and which one
# wins flips with any perturbation of the chains -- changing the setting is
# enough (measured 2026-11-30: logistic5 at 10000, loglogistic5 at 100000 on
# both plates, while a seed change at 10000 kept logistic5). That instability
# is a model-selection issue, not a scaling one: each model's own posterior
# moves with the axis.
test_that("bayesian: one model's posterior moves with the axis, within Monte Carlo error", {
  skip_if(identical(Sys.getenv("E2E_SKIP_BAYES"), "1"), "E2E_SKIP_BAYES=1")
  skip_if_not_installed("curveRbayes")
  f1 <- run_group(bundle(d, SC1, models = "logistic4"), "bayesian")
  f2 <- run_group(bundle(d, K * SC1, models = "logistic4"), "bayesian")
  expect_identical(unique(f1$fit$model_name), "logistic4")
  expect_equal(f2$standards$concentration * f2$standards$dilution, rep(K * SC1, nrow(f2$standards)))

  # parameters: response side unchanged, c shifted by log10(K)
  pa <- f1$param; pb <- f2$param
  k <- c("curve_id", "model_name", "term")
  pa <- pa[do.call(order, pa[k]), ]; pb <- pb[do.call(order, pb[k]), ]
  ok <- is.finite(pa$q_med) & is.finite(pb$q_med)
  side <- ok & pa$term %in% c("a", "b", "d")
  expect_lt(max(abs(pb$q_med[side] - pa$q_med[side])), 0.03, label = "a, b, d posterior medians")
  loc <- ok & pa$term == "c"
  expect_lt(max(abs(pb$q_med[loc] - pa$q_med[loc] - log10(K))), 0.03, label = "c shift")

  # concentrations: log10 shift of 1 within Monte Carlo error; inside the
  # curve tightly, outside it (extrapolated, saturated) only on average
  for (tb in c("standards", "controls", "samples")) {
    a <- f1[[tb]]; b <- f2[[tb]]
    kk <- keys_of(a)
    a <- a[do.call(order, a[kk]), ]; b <- b[do.call(order, b[kk]), ]
    err <- b$predicted_log10_concentration - a$predicted_log10_concentration - log10(K)
    inside <- is.finite(err) & a$censor_class %in% "quantified"
    if (any(inside)) expect_lt(max(abs(err[inside])), 0.05, label = paste(tb, "quantified, max log10 error"))
    expect_lt(stats::median(abs(err), na.rm = TRUE), 0.03, label = paste(tb, "median log10 error"))
    expect_gte(mean(a$censor_class == b$censor_class, na.rm = TRUE), 0.9)
  }
})

# With all five forms the Bayesian candidates are virtual ties (LOO within
# about 0.7 elpd). curveRbayes >= 0.7.0 resolves such ties to the simplest
# model, so the choice -- and with it every concentration -- no longer depends
# on Monte Carlo noise or on the units of the axis.
test_that("bayesian, all models: the LOO tie rule picks the same model at both settings", {
  skip_if(identical(Sys.getenv("E2E_SKIP_BAYES"), "1"), "E2E_SKIP_BAYES=1")
  skip_if_not_installed("curveRbayes", minimum_version = "0.7.0")
  f1 <- run_group(bundle(d, SC1), "bayesian")
  f2 <- run_group(bundle(d, K * SC1), "bayesian")
  b1 <- f1$fit[f1$fit$is_best, c("curve_id", "model_name", "criterion")]
  b2 <- f2$fit[f2$fit$is_best, c("curve_id", "model_name", "criterion")]
  expect_equal(b2[order(b2$curve_id), ], b1[order(b1$curve_id), ], ignore_attr = TRUE)
  expect_true(all(grepl("parsimony", b1$criterion)))
  expect_true(all(curveRcore::model_n_params(b1$model_name) == 4L))   # a 4-parameter model wins the tie
  for (tb in c("standards", "controls", "samples")) {
    a <- f1[[tb]]; b <- f2[[tb]]
    kk <- keys_of(a)
    a <- a[do.call(order, a[kk]), ]; b <- b[do.call(order, b[kk]), ]
    err <- b$predicted_log10_concentration - a$predicted_log10_concentration - log10(K)
    inside <- is.finite(err) & a$censor_class %in% "quantified"
    if (any(inside)) expect_lt(max(abs(err[inside])), 0.05, label = paste(tb, "quantified, max log10 error"))
    expect_lt(stats::median(abs(err), na.rm = TRUE), 0.03, label = paste(tb, "median log10 error"))
  }
})

# The value the worker fits with comes from the settings cascade resolved at
# the curve's full key; a feature + antigen override (tier 5, what the layout
# upload writes) beats the system default.
test_that("the worker takes the top concentration from the resolved cascade", {
  resolved <- data.frame(
    curve_id = c(1, 2), param_name = "standard_curve_concentration",
    param_data_type = "numeric", value_text = c("100000", "10000"), tier_rank = c(5L, 0L),
    stringsAsFactors = FALSE)
  sget  <- make_settings_accessor(resolved)
  stier <- make_settings_tier(resolved)
  expect_identical(.as_num(sget(1, "standard_curve_concentration", NULL), NA_real_), 1e5)
  expect_identical(.as_num(sget(2, "standard_curve_concentration", NULL), NA_real_), 1e4)
  expect_identical(stier(1, "standard_curve_concentration"), 5L)
  expect_true(is.na(.as_num(sget(3, "standard_curve_concentration", NULL), NA_real_)))
})
