-- =============================================================================
-- Migration 016: hierarchical group-scale rule for the Bayesian engine
-- (curveRbayes >= 0.8.0, i-spi-compute >= 1.7.0)
--
-- Registers two settings-cascade parameters:
--   group_scale_rule        none | plate_count
--                           none         production hierarchy for every fit group
--                                        (SYSTEM DEFAULT; no existing fit changes)
--                           plate_count  1 plate: collapsed model (no plate-level
--                                        scales); 2 to group_scale_max_plates
--                                        plates: scales of a, d, b and c (log c)
--                                        shrunk to 0.3 x their prior; larger
--                                        groups: production
--   group_scale_max_plates  largest fit group that gets the medium form
--                           (default 5; 2-50)
--
-- Why: with one plate the between-plate scales cannot be identified and the
-- sampler diverges (simulation: 59 of 60 one-plate fits); the rule removed the
-- divergences in 1 to 5 plate groups of all five model families with the same
-- interval coverage. The form each group used is recorded in
-- calib_run.params.groups[].group_scale.
--
-- No table changes, so calib_schema is not bumped. Run order: after 001-015.
-- Idempotent. Run as the table owner.
-- =============================================================================

BEGIN;

INSERT INTO madi_results.calib_settings
  (project_id, study_accession, experiment_accession, feature, antigen,
   param_name, param_data_type, param_integer_value, param_numeric_value,
   param_boolean_value, param_character_value, param_group, param_user)
VALUES
  (-1,'__none__','__none__','__none__','__none__','group_scale_rule','character',
   NULL,NULL,NULL,'none','calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','group_scale_max_plates','integer',
   5,NULL,NULL,NULL,'calibration','__seed__')
ON CONFLICT ON CONSTRAINT calib_settings_scope_param_uniq DO NOTHING;

INSERT INTO madi_results.calib_settings_meta
  (param_name, param_group, param_label, param_data_type,
   param_control_type, param_choices_list, param_description)
VALUES
  ('group_scale_rule', 'calibration', 'Bayesian group-scale rule', 'character',
   'radioButtons', 'none,plate_count',
   'How the Bayesian hierarchy treats the plate-to-plate spread of the curve '
   || 'parameters in small fit groups. none (default): the standard model for '
   || 'every group. plate_count: a single plate gets a model without the '
   || 'plate-to-plate spread (it cannot be estimated from one plate), groups of '
   || '2 to 5 plates get a tighter prior on it, larger groups the standard model. '
   || 'Removes the divergent transitions of small groups; estimates and interval '
   || 'coverage were unchanged in simulation. Bayesian engine only.'),
  ('group_scale_max_plates', 'calibration', 'Group-scale rule: largest group', 'integer',
   'numericInput', '2,50',
   'Largest fit group (plates) that still gets the tighter plate-to-plate prior '
   || 'when the rule is plate_count. Default 5.')
ON CONFLICT (param_name) DO NOTHING;

COMMIT;

-- ── VERIFY ───────────────────────────────────────────────────────────────────
-- SELECT param_name, param_character_value, param_integer_value
--   FROM madi_results.calib_settings
--  WHERE param_name LIKE 'group_scale_%' AND project_id = -1;
-- SELECT param_name, param_label FROM madi_results.calib_settings_meta
--  WHERE param_name LIKE 'group_scale_%';
