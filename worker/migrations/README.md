# Database migrations

All objects live in the `madi_results` schema. Apply by hand (`psql -f`), as the
table owner, in the order below. Every file is idempotent, so re-running one is a
no-op.

| Order | File | What it does | Status |
|---|---|---|---|
| 001 | `../../db/calib_schema_v1.sql` | Creates the core `calib_*` tables | Required |
| 002 | `002_pareto_asymmetry.sql` | `bayes_pareto_k` + asymmetry columns on `bayes_curves` | **Legacy** (old batch calculator; the curveR worker does not use it) |
| 003 | `003_calib_samples_agroup.sql` | `calib_samples.agroup`; adds `agroup` to `sample_for_fit` | Required |
| 004 | `004_calib_weights.sql` | `calib_weights`, `calib_weights_fit` | Required |
| 005 | `005_standard_dilution_reference.sql` | Settings meta row `standard_dilution_reference` | Required |
| 006 | `006_compute_cluster.sql` | Settings meta row `compute_cluster` (compute-clone routing) | Required |
| 007 | `007_standard_dilution_reference_description.sql` | Backfills the description for 005 | Required for installs that ran 005 before 2026-10-09 |
| 008 | `008_calib_samples_censoring.sql` | Censoring / predictive-interval columns; `decision_cutoff`, `n_interval_draws` settings | Required (curveR >= 0.5.0) |
| 009 | `009_calib_draws_scope_key.sql` | `calib_draws` key gains `param_scope`; CHECKs | Required (curveRfreq >= 0.5.0) |
| 010 | `010_calib_weights_model.sql` | `model` + additive-model columns on the weights tables | Required (curveRweights >= 0.3.0) |
| 011 | `011_point_estimates_reference_manifest.sql` | `calib_controls`; estimate columns + `recovery_pct` on `calib_standards`; `control_reference` + `calib_controls_qc`; `calib_run.manifest`; `schema_version`; `control_for_fit` view | Required (curveRcore >= 0.7.0) |
| 012 | `012_calib_weights_fit_options.sql` | `calib_weights_fit.fit_options` (options of the additive weights fit) and six fit-diagnostic columns for both models (`rhat_max`, `n_divergent`, `ess_min`, `ident_sd_ratio`, `resid_sd`, `resid_sd_ratio`); records calib_schema 0.7.1 | Required (curveRcore >= 0.7.1) before additive weights jobs |
| 013 | `013_noise_model_setting.sql` | Settings row + meta for `noise_model` (`constant` default, `add_prop`); no table changes | Required (curveRbayes / curveRfreq >= 0.6.0) before offering the setting in I-SPI |
| 014 | `014_hook_handling_setting.sql` | Settings rows + meta for `hook_handling` (system default `mask`), `hook_mask_sd` (1) and `hook_mask_max_levels` (0 = no cap); pins every study with stored fits to its own `apply_prozone` mapped to `correct`/`none` (`param_user = '__migration_014__'`); no table changes | Required (curveRcore >= 0.9.0, i-spi-compute >= 1.4.0) when rolling the 1.4.0 worker; without it the worker maps `apply_prozone` (no masking) |
| 015 | `015_low_end_handling_setting.sql` | Settings rows + meta for `low_end_handling` (system default `flag`), `low_end_sd` (4), `low_end_min_sd` (0.03), `low_end_levels` (3), `low_end_sides` (both), `low_end_max_per_curve` (2), `low_end_min_plates` (6); no pinning (flag changes no fit); no table changes (`exclusion_reason` gains the value `low_spike`) | Required (curveRcore >= 0.12.0, i-spi-compute >= 1.6.0) when rolling the 1.6.0 worker; without it the worker uses the same defaults from code |
| 016 | `016_group_scale_rule_setting.sql` | Settings rows + meta for `group_scale_rule` (system default `none`) and `group_scale_max_plates` (5); no pinning (none changes no fit); no table changes | Required (curveRbayes >= 0.8.0, i-spi-compute >= 1.7.0) to set the rule per project, study or experiment; without it the worker uses `none` |
| 017 | `017_posterior_estimates.sql` | Twelve nullable columns on `calib_samples` (`post_*`, `prior_*`, `noise_factor`); settings rows + meta for `posterior_estimates` (system default `none`), `posterior_zero_prob` (0.05) and `posterior_min_samples` (20); records calib_schema 0.8.0 | Required (curveRcore >= 0.14.0, curveRbayes >= 0.9.1, i-spi-compute >= 1.8.0) before the worker is given `posterior_estimates = on`; without it the worker drops the columns on append and the setting has no effect |
| — | `bayes_keying_migration.sql` | Re-keys `bayes_ensemble` / `bayes_pareto_k` | **Legacy** (old batch calculator) |

## After 011: one-off backfill

Curves fitted before 011 have no control rows and no standard estimates.
`worker/backfill_point_estimates.R` fills them from the stored fits (nothing is
refitted; fit rows are not changed), so readers need only stored values. Run it
once, from a worker container or any machine with curveRcore >= 0.7.0 and the
`DB_*` environment:

```sh
Rscript backfill_point_estimates.R --dry-run          # report what it would do
Rscript backfill_point_estimates.R                    # all curves still missing values
```

It is resumable (a stopped run continues where it left off) and each batch is one
transaction. `--curve_ids`, `--method`, `--batch` and `--limit` narrow a run. How
close the backfilled values are to what the engine would have stored is in
curveRcore's `calib_points_SPEC.md` ("Backfill"); `worker/tests/e2e_backfill_pg.sh`
checks it against the real engines on a throwaway PostgreSQL.

New fits need no backfill: the worker computes the same values right after each
fit and saves them with it (`worker/point_estimates.R`, shared by the worker and
the backfill, so both give identical values; the e2e test checks this). If that
step fails for a group, the fit is still saved without them and the backfill
fills them later. Against a database without 011 the worker still runs; the new
values are just not stored.

Prerequisites these files do **not** create: `curve_lookup` (with
`multiplate_group_id`), the `xmap_*` tables, the `*_unmasked` and `*_for_fit`
views, `calib_settings` / `calib_settings_meta` and the `resolve_settings*`
functions. Some `calib_*` tables written by the worker (`calib_draws`,
`calib_hyperparam`, `calib_fit_diag`, `calib_standards`, `calib_blanks`) are
defined in curveRcore's `R/calib_schema.sql`. Migration 011 also needs
`xmap_control` and `xmap_header`. A complete, curated DDL for a fresh
install is planned for the i-spi-deployment repository.
