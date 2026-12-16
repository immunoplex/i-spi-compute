# =============================================================================
# Worker Dockerfile — R + curveR ecosystem + CmdStan + Python supervisor
#
# Replaces the old rstan/stanassay image. The worker now runs worker_curveR.R,
# which uses the curveR packages (curveRcore / curveRfreq / curveRbayes) and the
# cmdstanr -> CmdStan backend instead of rstan + stanassay.
#
# CmdStan is installed at build time and the curveRbayes Stan models are
# precompiled into an image layer, so container start is instant and the worker
# prints "Model executable is up to date!" rather than compiling per job.
#
# Results are written to PostgreSQL (madi_results.calib_*); no output files.
#
# Build:
#   docker compose build worker
# =============================================================================

# Pinned (was :latest) so every CI build gets the same R. Must be R >= 4.4:
# curveRfreq relies on base R's `%||%`, which first shipped in R 4.4.0.
# 4.5.2 is the R the curveR 0.5.0 release set was tested on.
FROM rocker/tidyverse:4.5.2

LABEL org.opencontainers.image.source=https://github.com/immunoplex/i-spi-compute
LABEL org.opencontainers.image.description="i-spi-compute — Worker (curveR)"

# ── System dependencies ──────────────────────────────────────────────────────
# build-essential + g++/make are needed by CmdStan to compile Stan models.
# git/ca-certificates are needed by remotes::install_github. libpq-dev = RPostgres.
RUN apt-get update && apt-get install -y --no-install-recommends \
    libpq-dev \
    python3 python3-pip python3-venv \
    build-essential g++ make \
    git ca-certificates curl zip \
    && rm -rf /var/lib/apt/lists/*

# ── Python dependencies (venv avoids externally-managed-environment) ─────────
RUN python3 -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
COPY requirements.txt /tmp/py-requirements.txt
RUN pip install --no-cache-dir -r /tmp/py-requirements.txt

# ── R dependencies for the worker + curveR ───────────────────────────────────
RUN R -e "install.packages(c('remotes','DBI','RPostgres','jsonlite','loo','R6'), repos='https://cloud.r-project.org/')"

# ── CmdStan backend ──────────────────────────────────────────────────────────
# Install cmdstanr from the Stan R-universe, then install CmdStan itself. Do this
# BEFORE curveRbayes so its Stan models can compile against a present CmdStan.
# A stable 'current' symlink lets CMDSTAN point at the install regardless of
# version or the runtime user's HOME.
#
# CMDSTAN_VERSION is pinned so two builds of the same tag compile the Stan models
# with the same CmdStan (the default, "latest", changes under a fixed tag). With
# an explicit version, install_cmdstan() downloads the release tarball directly
# and skips the api.github.com "latest release" lookup, which unauthenticated CI
# builds can be refused (seen 2026-11-17). 2.40.0 is what the v1.0.0 images got.
ARG CMDSTAN_VERSION=2.40.0
LABEL io.immunoplex.cmdstan.version="${CMDSTAN_VERSION}"
RUN R -e "install.packages('cmdstanr', repos=c('https://stan-dev.r-universe.dev', getOption('repos')))"
RUN mkdir -p /opt/cmdstan \
    && R -e "options(timeout = 600); cmdstanr::install_cmdstan(dir='/opt/cmdstan', version='${CMDSTAN_VERSION}', cores=parallel::detectCores())" \
    && ln -sfn /opt/cmdstan/cmdstan-${CMDSTAN_VERSION} /opt/cmdstan/current \
    && test -x /opt/cmdstan/current/bin/stanc
ENV CMDSTAN=/opt/cmdstan/current

# ── curveR ecosystem ─────────────────────────────────────────────────────────
# Install the packages EXPLICITLY in dependency order (not the meta-package,
# which treats curveRbayes/curveRweights as optional and can leave them out).
# Installed after CmdStan so curveRbayes' Stan build succeeds.
#
# Each package has its OWN ref build-arg so it can be pinned independently. All
# four packages (curveRcore / curveRfreq / curveRbayes / curveRweights) and curveRpatterns are now
# pinned to release tags by CI (see build-worker.yml) for reproducible builds.
# curveRweights was previously left tracking 'main' and left out of the hard-
# verify list below (it was installed but never actually loaded by any worker
# script). It is now pinned (v0.2.1) AND load-bearing: worker_weights.R's
# weights_bayesian/weights_frequentist jobs library(curveRweights) for real, so
# it now joins the hard-verify list too. The defaults below match the current
# release set so a bare `docker build` (no --build-arg overrides) still builds
# something coherent; CI overrides all four explicitly via --build-arg
# regardless.
#
# Each ref is interpolated into its RUN command text, so changing any single ref
# cache-busts ONLY that layer (and the layers after it). force=TRUE additionally
# guarantees the fitters are recompiled against the curveRcore just installed,
# even when a DESCRIPTION Version string is unchanged.
ARG CURVERCORE_REF=v0.17.1
ARG CURVERFREQ_REF=v0.6.2
ARG CURVERBAYES_REF=v0.9.2
ARG CURVERWEIGHTS_REF=v0.3.1
ARG CURVERPATTERNS_REF=v0.6.0

# Record the package versions in the image (CI also sets these as labels).
LABEL io.immunoplex.curvercore.ref="${CURVERCORE_REF}" \
      io.immunoplex.curverfreq.ref="${CURVERFREQ_REF}" \
      io.immunoplex.curverbayes.ref="${CURVERBAYES_REF}" \
      io.immunoplex.curverweights.ref="${CURVERWEIGHTS_REF}" \
      io.immunoplex.curverpatterns.ref="${CURVERPATTERNS_REF}"

# curveRcore first — the fitters build against it.
# R's download.file() default timeout is 60s (getOption("timeout")). The
# tarball transfer from codeload.github.com has been observed at ~670 KB/s
# on this network path (34.5 MB in ~51s) -- slow but NOT broken. That sits
# right at the edge of the 60s default, so installs fail intermittently
# depending on momentary network conditions. Raise the timeout well above
# the slowest observed transfer so a working-but-slow download isn't killed
# prematurely. Does not fix the underlying slowness (likely proxy/DPI
# throttling on large binary transfers) -- just stops it from masquerading
# as a hard failure.
RUN --mount=type=secret,id=github_pat,required=false \
    if [ -s /run/secrets/github_pat ]; then export GITHUB_PAT="$(cat /run/secrets/github_pat)"; fi; \
    R -e "options(timeout = 300); remotes::install_github('immunoplex/curveRcore@${CURVERCORE_REF}', upgrade='never', force=TRUE)"

# Fitters, each pinned, FORCED to rebuild against the curveRcore just installed.
# curveRbayes compiles Stan; it stays after CmdStan (installed above).
RUN --mount=type=secret,id=github_pat,required=false \
    if [ -s /run/secrets/github_pat ]; then export GITHUB_PAT="$(cat /run/secrets/github_pat)"; fi; \
    R -e "message('installing fitters against curveRcore ', packageVersion('curveRcore')); \
          options(timeout = 300); \
          remotes::install_github(c( \
            'immunoplex/curveRfreq@${CURVERFREQ_REF}', \
            'immunoplex/curveRbayes@${CURVERBAYES_REF}', \
            'immunoplex/curveRweights@${CURVERWEIGHTS_REF}'), upgrade='never', force=TRUE)"

# curveRpatterns (fit-pattern findings) needs curveRcore >= 0.17.1 and is installed
# after it. worker_patterns.R (the `patterns` job type) calls it; it only reads stored
# fits and writes the calib_diag_* tables, so it cannot affect a fit.
RUN --mount=type=secret,id=github_pat,required=false \
    if [ -s /run/secrets/github_pat ]; then export GITHUB_PAT="$(cat /run/secrets/github_pat)"; fi; \
    R -e "options(timeout = 300); \
          remotes::install_github('immunoplex/curveRpatterns@${CURVERPATTERNS_REF}', upgrade='never', force=TRUE)"

# Hard verify: fail the BUILD (loudly) if any required package can't load, so a
# silent partial install can never reach runtime again. curveRweights is in
# this list now (see note above) -- it backs worker_weights.R for real.
RUN R -e "pkgs <- c('curveRcore','curveRfreq','curveRbayes','curveRweights','curveRpatterns'); \
          ok <- vapply(pkgs, requireNamespace, logical(1), quietly=TRUE); \
          if (!all(ok)) { cat('MISSING:', paste(pkgs[!ok], collapse=', '), '\n'); quit(status=1) }; \
          for (p in pkgs) cat(sprintf('  %s %s\n', p, as.character(packageVersion(p)))); \
          cat('curveR packages OK\n')"

# curveRpatterns 0.6.0: the exported functions of the release (read, table and write API; the group part is
# stored once; fit_diag_no_fits is signalled for an experiment without fits, which the patterns worker skips;
# a new package release finds the published card library unchanged: 0.3.1 did not, and stopped every evaluation;
# 0.4.0: the unit's own pattern results are stored in calib_diag_group.group_json;
# 0.5.0: rule version cards-1.1 publishes two curated settings lists with the card library;
# 0.6.0: rule version cards-1.2, every cited reference links to a literature note).
# Fail the BUILD if an older package or a different one slipped in.
RUN R -e "if (packageVersion('curveRpatterns') < '0.6.0') { cat('need curveRpatterns >= 0.6.0\n'); quit(status=1) }; \
          if (packageVersion('curveRcore') < '0.17.1') { cat('need curveRcore >= 0.17.1 (calib_diag_group)\n'); quit(status=1) }; \
          fns <- c('fit_diag_fetch','schema_uses','check_fetch_schema','cards_docs_build', \
                   'fit_diag_stamps','fit_diag_input_hash','fit_diag_report','fit_diag_tables', \
                   'fit_diag_lock','fit_diag_publish_rules','fit_diag_insert_run','fit_diag_promote_run', \
                   'fit_diag_prune','fit_diag_record_failure','fit_diag_current_run','fit_diag_curve_status'); \
          miss <- fns[!fns %in% getNamespaceExports('curveRpatterns')]; \
          if (length(miss)) { cat('curveRpatterns missing:', paste(miss, collapse=', '), '\n'); quit(status=1) }; \
          cat('curveRpatterns contract OK:', as.character(packageVersion('curveRpatterns')), '\n')"

# Contract verify: worker_curveR.R calls the curveR 0.5.0 API (censoring,
# predictive intervals, decision_cutoff / n_interval_draws / interval_seed).
# Fail the BUILD if an older package slipped in (e.g. a stale cached layer),
# instead of every job failing at runtime with 'could not find function'.
RUN R -e "need <- c(curveRcore = '0.5.0', curveRfreq = '0.5.0', curveRbayes = '0.5.0'); \
          old <- names(need)[vapply(names(need), function(p) packageVersion(p) < need[[p]], logical(1))]; \
          if (length(old)) { cat('TOO OLD (need >= 0.5.0):', paste(old, collapse=', '), '\n'); quit(status=1) }; \
          fns <- c('classify_censoring_multiplate','summarize_conc_draws','invert_with_bounds'); \
          miss <- fns[!vapply(fns, exists, logical(1), envir = asNamespace('curveRcore'))]; \
          if (length(miss)) { cat('curveRcore missing:', paste(miss, collapse=', '), '\n'); quit(status=1) }; \
          if (!all(c('decision_cutoff','n_interval_draws','interval_seed') %in% \
                   names(formals(curveRfreq::fit_calibration_freq_multiplate)))) \
            { cat('curveRfreq lacks the 0.5.0 arguments\n'); quit(status=1) }; \
          if (!'decision_cutoff' %in% names(formals(curveRbayes::fit_calibration_bayes))) \
            { cat('curveRbayes lacks decision_cutoff\n'); quit(status=1) }; \
          cat('curveR 0.5.0 contract OK\n')"

# curveRcore 0.7.0: release manifest (written per job) and the backfill function.
RUN R -e "if (packageVersion('curveRcore') < '0.7.0') { cat('curveRcore < 0.7.0\n'); quit(status=1) }; \
          fns <- c('release_manifest','manifest_json','estimate_points_from_stored','validate_point_estimates'); \
          miss <- fns[!fns %in% getNamespaceExports('curveRcore')]; \
          if (length(miss)) { cat('curveRcore missing:', paste(miss, collapse=', '), '\n'); quit(status=1) }; \
          cat('curveRcore 0.7.0 contract OK, calib schema', curveRcore::calib_schema_version(), '\n')"

# curveRcore 0.12.0: low-end spike/dip rule inside preprocess_standards().
RUN R -e "if (packageVersion('curveRcore') < '0.12.0' || \
              !'low_end_handling' %in% names(formals(curveRcore::preprocess_standards))) \
            { cat('need curveRcore >= 0.12.0 (low-end rule)\n'); quit(status=1) }; \
          cat('low-end contract OK: curveRcore', as.character(packageVersion('curveRcore')), '\n')"

# curveRcore 0.12.1: validate_point_estimates() accepts exclusion_reason 'low_spike'.
# Without it every group with a low-end mask skips its standard and control
# estimates. Fail the BUILD if the installed curveRcore still rejects it.
RUN R -e "x <- data.frame(curve_id = 1, method = 'bayesian', well = 'B1', dilution = 2, \
              included = FALSE, exclusion_reason = 'low_spike', recovery_pct = 98.5); \
          r <- tryCatch({ curveRcore::validate_point_estimates(x, 'standards'); TRUE }, error = function(e) FALSE); \
          if (!isTRUE(r)) { cat('curveRcore rejects exclusion_reason low_spike: need >= 0.12.1\n'); quit(status=1) }; \
          cat('low_spike contract OK: curveRcore', as.character(packageVersion('curveRcore')), '\n')"

# curveRcore 0.10.0 + curveRbayes 0.7.0: LOO tie rule (simplest of the
# virtually tied models). Fail the BUILD if either package is older.
RUN R -e "if (packageVersion('curveRcore') < '0.10.0' || packageVersion('curveRbayes') < '0.7.0') \
            { cat('need curveRcore >= 0.10.0 and curveRbayes >= 0.7.0\n'); quit(status=1) }; \
          if (!'model_n_params' %in% getNamespaceExports('curveRcore') || \
              !'tie_threshold' %in% names(formals(curveRcore::select_best_eligible)) || \
              !'loo_tie_threshold' %in% names(formals(curveRbayes::fit_calibration_bayes))) \
            { cat('LOO tie rule API missing\n'); quit(status=1) }; \
          cat('LOO tie rule contract OK: curveRcore', as.character(packageVersion('curveRcore')), \
              'curveRbayes', as.character(packageVersion('curveRbayes')), '\n')"

# curveRbayes 0.8.0: plate-count rule for the hierarchical group scales (setting
# group_scale_rule, default "none"; migration 016). Fail the BUILD if older.
RUN R -e "if (packageVersion('curveRbayes') < '0.8.0' || \
              !'group_scale_rule' %in% names(formals(curveRbayes::fit_calibration_bayes))) \
            { cat('need curveRbayes >= 0.8.0 (group-scale rule)\n'); quit(status=1) }; \
          cat('group-scale contract OK: curveRbayes', as.character(packageVersion('curveRbayes')), '\n')"

# ── Precompile curveRbayes Stan models into the image ────────────────────────
# Bakes compiled model executables into a layer so containers start instantly
# ("Model executable is up to date!") instead of compiling on the first job.
# Uses curveRbayes' own exported compile_stan_model() (README-documented), which
# knows the inst/stan/ -> stan/ file mapping and the reduce_sum/NCP compile flags.
# Compiles all five shipped families, each in its production form and in the
# collapsed and medium group-scale forms (curveRbayes >= 0.8.0), so the
# group_scale_rule setting needs no first-job compile; try()-guarded so a build
# isn't blocked by one model. CMDSTAN is already set above.
RUN R -e "for (m in c('logistic4','logistic5','loglogistic4','loglogistic5','gompertz4')) \
            for (v in c('production','collapsed','medium')) \
              try(curveRbayes::compile_stan_model(m, v))" || true

# ── Copy worker scripts ─────────────────────────────────────────────────────
# worker_curveR.R sources flatten_and_save.R and verify_saved.R as SIBLINGS at
# runtime — they must live in the same directory or the worker aborts on load.
# worker_weights.R sources flatten_and_save.R too (for .append()), same reason.
WORKDIR /app
COPY supervisor.py entrypoint.sh \
     worker_curveR.R worker_weights.R worker_patterns.R flatten_and_save.R verify_saved.R \
     point_estimates.R backfill_point_estimates.R \
     ./
RUN chmod +x entrypoint.sh

# The image's own release and commit, recorded in every job's manifest
# (calib_run.manifest, migration 011). CI passes the tag (or branch) and SHA.
ARG WORKER_VERSION=dev
ARG WORKER_COMMIT=unknown
ENV ISPI_COMPUTE_VERSION=${WORKER_VERSION} \
    ISPI_COMPUTE_COMMIT=${WORKER_COMMIT}
LABEL org.opencontainers.image.version="${WORKER_VERSION}" \
      org.opencontainers.image.revision="${WORKER_COMMIT}"

# ── Environment defaults ─────────────────────────────────────────────────────
# Credentials come from K8s secrets / docker-compose env at runtime.
# OUTPUT_DIR is legacy (results now go to madi_results.calib_*); kept only
# because the supervisor still creates/passes it and the worker ignores it.
ENV REDIS_HOST=redis \
    REDIS_PORT=6379 \
    REDIS_DB=0 \
    DB_NAME=local_madi_ispi \
    DB_HOST=localhost \
    DB_PORT=5432 \
    DB_USER=postgres \
    DB_SSLMODE=disable \
    OUTPUT_DIR=/data/calib \
    PROGRESS_DIR=/tmp

# ── Entrypoint ───────────────────────────────────────────────────────────────
CMD ["/app/entrypoint.sh"]
