# Unit + end-to-end tests for the hierarchical group-scale rule in the curveR worker (no database).
#   Rscript -e 'testthat::test_file("worker/tests/test-group_scale.R")'
# The end-to-end test needs curveRbayes >= 0.8.0 and CmdStan; it skips otherwise.
library(testthat)
here <- normalizePath(file.path(getwd(), if (basename(getwd()) == "tests") ".." else
                                  if (basename(getwd()) == "worker") "." else "worker"))
Sys.setenv(WORKER_SOURCE_ONLY = "1", WORKER_COMPONENTS_DIR = here)
source(file.path(here, "worker_curveR.R"), local = TRUE)

fake <- function(vals, cli = list()) {
  P <- cli; attr(P, "supplied") <- names(cli)
  list(sget = function(cid, param, default = NULL) vals[[param]] %||% default, pick = make_pick(P))
}

test_that("rule and size limit validate and default to production", {
  expect_identical(.valid_group_scale_rule(NULL), "none"); expect_identical(.valid_group_scale_rule("PLATE_COUNT "), "plate_count")
  expect_identical(.valid_group_scale_rule("collapse"), "none"); expect_identical(.valid_group_scale_rule(NA), "none")
  expect_identical(.valid_group_scale_max_plates("5"), 5L); expect_identical(.valid_group_scale_max_plates("3"), 3L)
  for (bad in c("1", "0", "99", "abc", NA)) expect_identical(.valid_group_scale_max_plates(bad), 5L)
  f <- fake(list(group_scale_rule = "plate_count")); expect_identical(.valid_group_scale_rule(f$pick("group_scale_rule", f$sget(1, "group_scale_rule", NULL), "none")), "plate_count")
  f <- fake(list(group_scale_rule = "plate_count"), cli = list(group_scale_rule = "none"))      # CLI over cascade
  expect_identical(.valid_group_scale_rule(f$pick("group_scale_rule", f$sget(1, "group_scale_rule", NULL), "none")), "none")
  f <- fake(list()); expect_identical(.valid_group_scale_rule(f$pick("group_scale_rule", f$sget(1, "group_scale_rule", NULL), "none")), "none")
})

test_that("recorded in the run-params group keys", {
  expect_true("group_scale" %in% .GROUP_PARAM_KEYS)
})

skip_if_not(requireNamespace("curveRbayes", quietly = TRUE) && .curverbayes_has_group_scale(), "curveRbayes >= 0.8.0 not installed")
skip_if_not(requireNamespace("cmdstanr", quietly = TRUE), "cmdstanr not available")

saved <- NULL
open_conn <- function() NULL; save_calib <- function(conn, flat, ...) saved <<- flat; verify_saved <- function(...) list(ok = TRUE)
gid <- "cccccccc-0000-0000-0000-000000000016"; dil <- 3^(0:9)
sim_group <- function(n_plates, seed = 16) {
  set.seed(seed); conc <- 1000 / dil
  sg <- do.call(rbind, lapply(seq_len(n_plates), function(p) { mu <- 0.05 + (2.8 - 0.05) / (1 + (conc / (60 * 1.05^p))^-1.1)
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "S", sampleid = sprintf("STD_%02d", 1:10), well = sprintf("S%d", 1:10),
               source = "Std1", dilution = dil, mfi = mu * exp(rnorm(10, 0, 0.02)), masked = FALSE, stringsAsFactors = FALSE) }))
  bg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "B", sampleid = "BLANK", well = c("B1", "B2"), source = "Std1", dilution = 1, mfi = c(0.04, 0.05), masked = FALSE, stringsAsFactors = FALSE)))
  smg <- do.call(rbind, lapply(seq_len(n_plates), function(p) data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG", stype = "X", sampleid = sprintf("s%d_%d", p, 1:4), well = sprintf("X%d", 1:4), patientid = sprintf("P%d", 1:4), timeperiod = "t1", agroup = "A", dilution = 1, mfi = c(0.1, 0.4, 1.0, 2.0), stringsAsFactors = FALSE)))
  list(sg = sg, bg = bg, smg = smg, cg = NULL)
}
bundle <- function(d, rule) list(gid = gid, sg = d$sg, bg = d$bg, smg = d$smg, cg = d$cg, antigen = "PT", feature = "IgG", n_grp = length(unique(d$sg$curve_id)), tag = "test-group",
  study_params = list(is_log_response = TRUE, is_log_independent = TRUE, apply_prozone = FALSE), models = "logistic4", pcov_th = 20, inc_me = TRUE, decision_cutoff = NULL,
  n_interval_draws = 200L, b_chains = 2L, b_warmup = 300L, b_samp = 300L, b_adapt = 0.9, persist_draws = FALSE, bayes_single_plate = FALSE, sc = 1000, bo = "ignored", noise_model = "constant",
  hook = list(handling = "none", source = "test", mask_sd = 1, max_levels = 0L), low_end = list(handling = "none", args = list()),
  group_scale = list(rule = rule, max_plates = 5L))
run <- function(gb) { saved <<- NULL; r <- fit_one_group(gb, "bayesian", TRUE, seed = 7L, job_id = "t", per_fit = 1L); if (!is.null(r$fail)) stop(r$fail$msg); saved }
gs_of <- function(flat) { m <- jsonlite::fromJSON(flat$run$params[1], simplifyVector = FALSE); (m$groups[[1]] %||% m)$group_scale %||% m$group_scale }

test_that("end to end: 1 plate collapsed, 3 plates medium, 'none' production, recorded", {
  g1 <- gs_of(run(bundle(sim_group(1), "plate_count"))); g3 <- gs_of(run(bundle(sim_group(3), "plate_count"))); g0 <- gs_of(run(bundle(sim_group(1), "none")))
  expect_identical(g1$variant, "collapsed"); expect_equal(g1$n_plates, 1); expect_identical(g1$rule, "plate_count")
  expect_identical(g3$variant, "medium"); expect_identical(g0$variant, "production"); expect_identical(g0$rule, "none")
})
