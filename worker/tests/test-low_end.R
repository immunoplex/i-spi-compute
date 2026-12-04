# Unit tests for low-end spike/dip handling in the curveR worker (no database).
#   Rscript -e 'testthat::test_file("worker/tests/test-low_end.R")'
# Needs curveRcore >= 0.12.0, curveRfreq >= 0.6.2.
#
# The whole per-group pipeline runs through fit_one_group(), with the database
# calls replaced so the flattened rows that would be saved can be inspected.

library(testthat)

here <- normalizePath(file.path(getwd(), if (basename(getwd()) == "tests") ".." else
                                  if (basename(getwd()) == "worker") "." else "worker"))
Sys.setenv(WORKER_SOURCE_ONLY = "1", WORKER_COMPONENTS_DIR = here)
source(file.path(here, "worker_curveR.R"), local = TRUE)

saved <- NULL
open_conn    <- function() NULL
save_calib   <- function(conn, flat, ...) saved <<- flat
verify_saved <- function(...) list(ok = TRUE)

gid <- "bbbbbbbb-0000-0000-0000-000000000015"
dil <- 3^(0:9)
# Six plates, ONE well per level (as on multiplex plates). Plates 1-3 hook: the
# two most concentrated levels fall 20% and 40% below the third.
sim_group <- function(n_plates = 8, spike_plate = 2, spike_x = 3, seed = 15) {
  set.seed(seed)
  conc <- 1000 / dil
  sg <- do.call(rbind, lapply(seq_len(n_plates), function(p) {
    mu <- 0.05 + (2.8 - 0.05) / (1 + (conc / (60 * 1.05^p))^-1.1)   # top not saturated
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
               stype = "S", sampleid = sprintf("STD_%02d", 1:10), well = sprintf("S%d", 1:10),
               source = "Std1", dilution = dil,
               mfi = { v <- mu * exp(rnorm(10, 0, 0.02)); if (p %in% spike_plate) v[10] <- v[10] * spike_x; v },
               masked = FALSE, stringsAsFactors = FALSE)
  }))
  bg <- do.call(rbind, lapply(seq_len(n_plates), function(p)
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
               stype = "B", sampleid = "BLANK", well = c("B1", "B2"), source = "Std1",
               dilution = 1, mfi = c(0.04, 0.05), masked = FALSE, stringsAsFactors = FALSE)))
  smg <- do.call(rbind, lapply(seq_len(n_plates), function(p)
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
               stype = "X", sampleid = sprintf("s%d_%d", p, 1:4), well = sprintf("X%d", 1:4),
               patientid = sprintf("P%d", 1:4), timeperiod = "t1", agroup = "A",
               dilution = 1, mfi = c(0.1, 0.4, 1.0, 2.0), stringsAsFactors = FALSE)))
  cg <- do.call(rbind, lapply(seq_len(n_plates), function(p)
    data.frame(curve_id = p, well = c("C1", "C2"), sampleid = c("NC", "PC"),
               control_source = "Ctl", dilution = 1, mfi = c(0.06, 1.4),
               masked = FALSE, mask_reason = NA, stringsAsFactors = FALSE)))
  list(sg = sg, bg = bg, smg = smg, cg = cg)
}
bundle <- function(d, low_end = NULL, apply_prozone = FALSE) {
  b <- list(
    gid = gid, sg = d$sg, bg = d$bg, smg = d$smg, cg = d$cg, antigen = "PT", feature = "IgG",
    n_grp = length(unique(d$sg$curve_id)), tag = "test-group",
    study_params = list(is_log_response = TRUE, is_log_independent = TRUE,
                        apply_prozone = apply_prozone),
    models = c("logistic4", "gompertz4"), pcov_th = 20, inc_me = TRUE, decision_cutoff = NULL,
    n_interval_draws = 200L, b_chains = 2L, b_warmup = 300L, b_samp = 300L, b_adapt = 0.9,
    persist_draws = FALSE, bayes_single_plate = FALSE, sc = 1000, bo = "ignored",
    noise_model = "constant")
  b$hook <- list(handling = "none", source = "test", mask_sd = 1, max_levels = 0L)
  b$low_end <- low_end
  b
}
run_group <- function(gb, method = "frequentist") {
  saved <<- NULL
  r <- fit_one_group(gb, method, identical(method, "bayesian"), seed = 7L, job_id = "t", per_fit = 1L)
  if (!is.null(r$fail)) stop(r$fail$msg)
  saved
}
meta_of <- function(flat) jsonlite::fromJSON(flat$run$params[1], simplifyVector = TRUE)

# Fake cascade: values and tiers per parameter; pick() with optional CLI keys.
fake <- function(vals, tiers, cli = list()) {
  P <- cli; attr(P, "supplied") <- names(cli)
  list(sget  = function(cid, param, default = NULL) vals[[param]] %||% default,
       stier = function(cid, param) tiers[[param]] %||% NA_integer_,
       pick  = make_pick(P))
}
res <- function(f) resolve_hook_settings(1, f$sget, f$stier, f$pick)


# Fake cascade: values per parameter; pick() with optional CLI keys.
fake <- function(vals, cli = list()) {
  P <- cli; attr(P, "supplied") <- names(cli)
  list(sget = function(cid, param, default = NULL) vals[[param]] %||% default, pick = make_pick(P))
}
res <- function(f) resolve_low_end_settings(1, f$sget, f$pick)
le <- function(h) list(handling = h, args = list())

test_that("settings resolve with the measured defaults and validate", {
  r <- res(fake(list()))
  expect_identical(r$handling, "flag")
  expect_equal(r$args$low_end_sd, 4); expect_equal(r$args$low_end_min_sd, 0.03)
  expect_identical(r$args$low_end_levels, 3L); expect_identical(r$args$low_end_sides, "both")
  expect_identical(r$args$low_end_max_per_curve, 2L); expect_identical(r$args$low_end_min_plates, 6L)
  r <- res(fake(list(low_end_handling = "MASK", low_end_sd = "3", low_end_sides = "high",
                     low_end_levels = "4", low_end_max_per_curve = "0")))
  expect_identical(r$handling, "mask"); expect_equal(r$args$low_end_sd, 3)
  expect_identical(r$args$low_end_sides, "high"); expect_identical(r$args$low_end_levels, 4L)
  expect_identical(r$args$low_end_max_per_curve, 0L)
  r <- res(fake(list(low_end_handling = "drop", low_end_sd = "99", low_end_sides = "up",
                     low_end_levels = "1", low_end_min_plates = "abc")))
  expect_identical(r$handling, "flag"); expect_equal(r$args$low_end_sd, 4)
  expect_identical(r$args$low_end_sides, "both"); expect_identical(r$args$low_end_levels, 3L)
  expect_identical(r$args$low_end_min_plates, 6L)
  r <- res(fake(list(low_end_handling = "flag"), cli = list(low_end_handling = "none")))
  expect_identical(r$handling, "none")
})

test_that("flag: fit unchanged, flags recorded in the run params", {
  d <- sim_group()
  flat <- run_group(bundle(d, res(fake(list()))))
  st <- flat$standards
  expect_true(all(st$included)); expect_true(all(st$exclusion_reason == "none"))
  m <- meta_of(flat)$low_end
  expect_identical(m$handling, "flag"); expect_identical(m$rule_version, "1")
  expect_equal(m$n_flagged_wells, 1L); expect_equal(m$n_masked_wells, 0L)
  expect_equal(m$flags$curve_id, 2); expect_identical(m$flags$side, "high")
  expect_false(m$flags$masked)
})

test_that("mask: the spiked well is saved as low_spike and the fit differs", {
  d <- sim_group()
  f0 <- run_group(bundle(d, le("none")))
  expect_null(meta_of(f0)$low_end)
  fm <- run_group(bundle(d, list(handling = "mask", args = list())))
  st <- fm$standards
  bad <- st$curve_id == 2 & st$dilution == dil[10]
  expect_false(st$included[bad]); expect_identical(st$exclusion_reason[bad], "low_spike")
  expect_true(all(st$included[!bad]))
  expect_equal(meta_of(fm)$low_end$n_masked_wells, 1L)
})

test_that("clean data: nothing flagged", {
  flat <- run_group(bundle(sim_group(spike_plate = integer(0)), res(fake(list()))))
  expect_equal(meta_of(flat)$low_end$n_flagged_wells, 0L)
})

test_that("low_end goes into the per-group record (params.groups), not only the top level", {
  flat <- run_group(bundle(sim_group(), res(fake(list()))))
  pj <- .with_group_record(flat$run$params[1], c(1, 2, 3))
  g <- jsonlite::fromJSON(pj, simplifyVector = FALSE)$groups[[1]]
  expect_identical(g$low_end$handling, "flag")
  expect_equal(g$low_end$n_flagged_wells, 1)
  expect_equal(sort(unlist(g$curve_ids)), c(1, 2, 3))
})
