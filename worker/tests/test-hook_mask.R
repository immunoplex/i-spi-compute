# Unit tests for hook (prozone) handling in the curveR worker (no database).
#   Rscript -e 'testthat::test_file("worker/tests/test-hook_mask.R")'
# Needs curveRcore >= 0.9.0, curveRfreq >= 0.6.2.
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

gid <- "bbbbbbbb-0000-0000-0000-000000000014"
dil <- 3^(0:9)
# Six plates, ONE well per level (as on multiplex plates). Plates 1-3 hook: the
# two most concentrated levels fall 20% and 40% below the third.
sim_group <- function(n_plates = 6, hooked = 1:3, seed = 14) {
  set.seed(seed)
  conc <- 1000 / dil
  sg <- do.call(rbind, lapply(seq_len(n_plates), function(p) {
    mu <- 0.05 + (2.8 - 0.05) / (1 + (conc / (60 * 1.05^p))^-1.1)   # top not saturated
    if (p %in% hooked) mu[1:2] <- mu[3] * c(0.6, 0.8)
    data.frame(curve_id = p, multiplate_group_id = gid, antigen = "PT", feature = "IgG",
               stype = "S", sampleid = sprintf("STD_%02d", 1:10), well = sprintf("S%d", 1:10),
               source = "Std1", dilution = dil,
               mfi = mu * exp(rnorm(10, 0, 0.02)),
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
bundle <- function(d, hook = NULL, apply_prozone = FALSE) {
  b <- list(
    gid = gid, sg = d$sg, bg = d$bg, smg = d$smg, cg = d$cg, antigen = "PT", feature = "IgG",
    n_grp = length(unique(d$sg$curve_id)), tag = "test-group",
    study_params = list(is_log_response = TRUE, is_log_independent = TRUE,
                        apply_prozone = apply_prozone),
    models = c("logistic4", "gompertz4"), pcov_th = 20, inc_me = TRUE, decision_cutoff = NULL,
    n_interval_draws = 200L, b_chains = 2L, b_warmup = 300L, b_samp = 300L, b_adapt = 0.9,
    persist_draws = FALSE, bayes_single_plate = FALSE, sc = 1000, bo = "ignored",
    noise_model = "constant")
  b$hook <- hook
  b
}
run_group <- function(gb, method = "frequentist") {
  saved <<- NULL
  r <- fit_one_group(gb, method, identical(method, "bayesian"), seed = 7L, job_id = "t", per_fit = 1L)
  if (!is.null(r$fail)) stop(r$fail$msg)
  saved
}
meta_of <- function(flat) jsonlite::fromJSON(flat$run$params[1], simplifyVector = TRUE)
mask_hook <- list(handling = "mask", source = "hook_handling", mask_sd = 1, max_levels = 0L)

# Fake cascade: values and tiers per parameter; pick() with optional CLI keys.
fake <- function(vals, tiers, cli = list()) {
  P <- cli; attr(P, "supplied") <- names(cli)
  list(sget  = function(cid, param, default = NULL) vals[[param]] %||% default,
       stier = function(cid, param) tiers[[param]] %||% NA_integer_,
       pick  = make_pick(P))
}
res <- function(f) resolve_hook_settings(1, f$sget, f$stier, f$pick)

test_that("hook_handling resolves from the cascade, honouring a more specific apply_prozone", {
  # new study: system defaults only
  r <- res(fake(list(hook_handling = "mask", apply_prozone = "true"),
                list(hook_handling = 0L, apply_prozone = 0L)))
  expect_identical(r$handling, "mask"); expect_identical(r$source, "hook_handling")
  # pinned study (tier 2) whose person set apply_prozone = false on an antigen (tier 5)
  r <- res(fake(list(hook_handling = "correct", apply_prozone = "false"),
                list(hook_handling = 2L, apply_prozone = 5L)))
  expect_identical(r$handling, "none"); expect_identical(r$source, "apply_prozone")
  # same tier: hook_handling wins
  r <- res(fake(list(hook_handling = "mask", apply_prozone = "false"),
                list(hook_handling = 2L, apply_prozone = 2L)))
  expect_identical(r$handling, "mask")
  # database before migration 014: map apply_prozone
  expect_identical(res(fake(list(apply_prozone = "true"), list(apply_prozone = 0L)))$handling, "correct")
  expect_identical(res(fake(list(apply_prozone = "false"), list(apply_prozone = 1L)))$handling, "none")
  # nothing at all: legacy default (apply_prozone TRUE)
  expect_identical(res(fake(list(), list()))$handling, "correct")
  # an unknown value is ignored
  expect_identical(res(fake(list(hook_handling = "reflect", apply_prozone = "false"),
                            list(hook_handling = 3L, apply_prozone = 0L)))$handling, "none")
  # CLI wins over everything
  r <- res(fake(list(hook_handling = "mask"), list(hook_handling = 4L),
                cli = list(hook_handling = "none")))
  expect_identical(r$handling, "none"); expect_identical(r$source, "cli")
})

test_that("threshold and cap are validated", {
  r <- res(fake(list(hook_handling = "mask", hook_mask_sd = "1.5", hook_mask_max_levels = "2"),
                list(hook_handling = 0L)))
  expect_equal(r$mask_sd, 1.5); expect_identical(r$max_levels, 2L)
  r <- res(fake(list(hook_handling = "mask", hook_mask_sd = "0.1", hook_mask_max_levels = "-3"),
                list(hook_handling = 0L)))
  expect_equal(r$mask_sd, 1); expect_identical(r$max_levels, 0L)
  r <- res(fake(list(hook_handling = "mask", hook_mask_sd = "abc"), list(hook_handling = 0L)))
  expect_equal(r$mask_sd, 1); expect_identical(r$max_levels, 0L)
})

test_that(".max_n_params follows the largest model", {
  expect_identical(.max_n_params(c("logistic4", "gompertz4")), 4L)
  expect_identical(.max_n_params(c("logistic5", "logistic4")), 5L)
  expect_identical(.max_n_params(c("loglogistic5")), 5L)
})

test_that("mask: hooked top levels saved as 'prozone', run params record the rule", {
  d <- sim_group()
  flat <- run_group(bundle(d, mask_hook))
  st <- flat$standards
  top2 <- st$dilution %in% dil[1:2]
  hooked <- st$curve_id %in% 1:3
  expect_true(all(!st$included[top2 & hooked]))
  expect_true(all(st$exclusion_reason[top2 & hooked] == "prozone"))
  expect_true(all(st$included[!(top2 & hooked)]))
  expect_true(all(st$exclusion_reason[!(top2 & hooked)] == "none"))
  m <- meta_of(flat)$hook
  expect_identical(m$handling, "mask")
  expect_equal(m$hook_mask_sd, 1)
  expect_identical(m$rule_version, "1")
  expect_identical(m$n_params, 4L)
  expect_identical(m$noise$noise_model, "add_prop")       # model noise, not replicate SD
  cv <- m$curves
  expect_equal(nrow(cv), 6L)
  expect_equal(cv$n_masked[order(cv$curve_id)], c(2, 2, 2, 0, 0, 0))
  expect_true(all(cv$sd_source == "model"))
  expect_false(any(cv$unresolved))
})

test_that("mask with a cap of 1 masks the top level only and flags the curve", {
  flat <- run_group(bundle(sim_group(), modifyList(mask_hook, list(max_levels = 1L))))
  st <- flat$standards
  expect_equal(sum(st$exclusion_reason == "prozone"), 3L)
  cv <- meta_of(flat)$hook$curves
  expect_true(all(cv$unresolved[cv$curve_id %in% 1:3]))
  expect_true(all(cv$guard[cv$curve_id %in% 1:3] == "cap"))
})

test_that("manual masks stay 'masked' and are never undone", {
  d <- sim_group()
  d$sg$masked[d$sg$curve_id == 1 & d$sg$dilution == dil[1]] <- TRUE   # user masked the top
  d$sg$masked[d$sg$curve_id == 5 & d$sg$dilution == dil[8]] <- TRUE   # and a low level
  st <- run_group(bundle(d, mask_hook))$standards
  r <- function(cid, k) st$exclusion_reason[st$curve_id == cid & st$dilution == dil[k]]
  expect_identical(r(1, 1), "masked")
  expect_identical(r(1, 2), "prozone")
  expect_identical(r(5, 8), "masked")
})

test_that("correct and none: no prozone masks; legacy bundles still run", {
  d <- sim_group()
  f1 <- run_group(bundle(d, list(handling = "correct", source = "apply_prozone",
                                 mask_sd = 1, max_levels = 0L)))
  expect_false(any(f1$standards$exclusion_reason == "prozone"))
  expect_identical(meta_of(f1)$hook$handling, "correct")
  expect_null(meta_of(f1)$hook$curves)
  # a bundle without $hook (older callers) maps study_params$apply_prozone
  f2 <- run_group(bundle(d, NULL, apply_prozone = FALSE))
  expect_identical(meta_of(f2)$hook$handling, "none")
  expect_identical(meta_of(f2)$hook$source, "study_params")
  expect_true(all(f2$standards$included))
  f3 <- run_group(bundle(d, NULL, apply_prozone = TRUE))
  expect_identical(meta_of(f3)$hook$handling, "correct")
})
