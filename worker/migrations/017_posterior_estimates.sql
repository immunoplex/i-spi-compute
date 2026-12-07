-- =============================================================================
-- Migration 017: prior-based posterior summaries for samples
-- (curveRcore >= 0.14.0, curveRbayes >= 0.9.1, i-spi-compute >= 1.8.0)
--
-- 1. calib_samples gains twelve nullable columns (curveRcore calib_schema 0.8.0):
--      post_mean, post_mean_below_lloq, post_q_lo, post_q_med, post_q_hi,
--      post_p_below_lloq, post_status, prior_source, prior_location, prior_sd,
--      prior_zero_prob, noise_factor
--    Existing columns and rows are unchanged; rows fitted before this migration
--    have NULL in all twelve.
--
-- 2. Settings-cascade parameters:
--      posterior_estimates     none | on
--                              none  no prior-based columns (SYSTEM DEFAULT; no
--                                    existing output changes)
--                              on    the Bayesian engine adds the twelve columns
--      posterior_zero_prob     probability of exactly zero in the prior (0.05)
--      posterior_min_samples   fewest samples to fit a prior on the group (20);
--                              below it a stored prior or the default prior is used
--
-- Why: concentrations below the LLOQ are reported as an interval and a probability
-- under a stated prior; see dev/curve_ends_guides/PLAN_posterior_implementation_
-- 2026-12-07.md (I-SPI refactor repository). The prior source is recorded per row
-- (fitted, stored, default or none).
--
-- Run order: after 001-016. Idempotent. Run as the table owner.
-- =============================================================================

BEGIN;

ALTER TABLE madi_results.calib_samples
    ADD COLUMN IF NOT EXISTS post_mean double precision,
    ADD COLUMN IF NOT EXISTS post_mean_below_lloq double precision,
    ADD COLUMN IF NOT EXISTS post_q_lo double precision,
    ADD COLUMN IF NOT EXISTS post_q_med double precision,
    ADD COLUMN IF NOT EXISTS post_q_hi double precision,
    ADD COLUMN IF NOT EXISTS post_p_below_lloq double precision,
    ADD COLUMN IF NOT EXISTS post_status text,
    ADD COLUMN IF NOT EXISTS prior_source text,
    ADD COLUMN IF NOT EXISTS prior_location double precision,
    ADD COLUMN IF NOT EXISTS prior_sd double precision,
    ADD COLUMN IF NOT EXISTS prior_zero_prob double precision,
    ADD COLUMN IF NOT EXISTS noise_factor double precision;

INSERT INTO madi_results.calib_settings
  (project_id, study_accession, experiment_accession, feature, antigen,
   param_name, param_data_type, param_integer_value, param_numeric_value,
   param_boolean_value, param_character_value, param_group, param_user)
VALUES
  (-1,'__none__','__none__','__none__','__none__','posterior_estimates','character',
   NULL,NULL,NULL,'none','calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','posterior_zero_prob','numeric',
   NULL,0.05,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','posterior_min_samples','integer',
   20,NULL,NULL,NULL,'calibration','__seed__')
ON CONFLICT ON CONSTRAINT calib_settings_scope_param_uniq DO NOTHING;

INSERT INTO madi_results.calib_settings_meta
  (param_name, param_group, param_label, param_data_type,
   param_control_type, param_choices_list, param_description)
VALUES
  ('posterior_estimates', 'calibration', 'Prior-based estimates below the LLOQ', 'character',
   'radioButtons', 'none,on',
   'Adds, beside the existing estimates, an interval and a probability for every '
   || 'sample under a stated prior: most samples are likely to be small or zero, '
   || 'and this is used to say what a reading near or below the LLOQ means. none '
   || '(default): the existing columns only. on: the Bayesian engine also writes '
   || 'post_mean, post_q_lo, post_q_med, post_q_hi, post_p_below_lloq and the prior '
   || 'used (prior_source: fitted on this group, stored, default or none). Bayesian '
   || 'engine only; it does not change the existing columns.'),
  ('posterior_zero_prob', 'calibration', 'Prior probability of exactly zero', 'numeric',
   'numericInput', '0,0.5',
   'Probability that a sample has exactly zero analyte in the prior used for the '
   || 'prior-based estimates. Default 0.05. It is fixed and not fitted, because '
   || 'fitting it was unreliable in simulation.'),
  ('posterior_min_samples', 'calibration', 'Fewest samples to fit a prior', 'integer',
   'numericInput', '5,500',
   'A fit group with at least this many samples fits its own prior. A smaller group '
   || 'uses a stored prior from larger runs if one exists, and otherwise the wide '
   || 'default prior (prior_source = default). Default 20.')
ON CONFLICT (param_name) DO NOTHING;

INSERT INTO madi_results.schema_version (component, version, description)
VALUES ('calib_schema', '0.8.0',
        'curveRcore calib_* contract: calib_samples posterior columns (post_*, prior_*, noise_factor)')
ON CONFLICT (component, version) DO NOTHING;

COMMIT;
