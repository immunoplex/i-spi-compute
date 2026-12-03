-- =============================================================================
-- Migration 015: low-end (dilute-end) calibrator spike/dip settings
-- (curveRcore >= 0.12.0, i-spi-compute >= 1.6.0)
--
-- Registers seven settings-cascade parameters:
--   low_end_handling       none | flag | mask
--                          none  no detection
--                          flag  detect and record, change nothing (SYSTEM DEFAULT)
--                          mask  also leave the flagged wells out of the fit
--                                (calib_standards.exclusion_reason = 'low_spike')
--   low_end_sd             threshold in robust SDs (default 4; 2-10)
--   low_end_min_sd         floor of the SD, log10 units (default 0.03; 0-1)
--   low_end_levels         most dilute levels examined (default 3; 3-6)
--   low_end_sides          both | high | low (default both)
--   low_end_max_per_curve  most wells flagged per curve (default 2; 0 = no cap)
--   low_end_min_plates     plates a fit group needs for the cross-plate rule
--                          (default 6); smaller groups use a within-curve fallback
--
-- Existing studies need no pinning: the default is flag, which changes no fit.
-- No table changes ('low_spike' fits calib_standards.exclusion_reason, which is
-- varchar(20) without a CHECK), so calib_schema is not bumped. Run order: after
-- 001-014. Idempotent. Run as the table owner.
-- =============================================================================

BEGIN;

INSERT INTO madi_results.calib_settings
  (project_id, study_accession, experiment_accession, feature, antigen,
   param_name, param_data_type, param_integer_value, param_numeric_value,
   param_boolean_value, param_character_value, param_group, param_user)
VALUES
  (-1,'__none__','__none__','__none__','__none__','low_end_handling','character',
   NULL,NULL,NULL,'flag','calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_sd','numeric',
   NULL,4.0,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_min_sd','numeric',
   NULL,0.03,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_levels','integer',
   3,NULL,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_sides','character',
   NULL,NULL,NULL,'both','calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_max_per_curve','integer',
   2,NULL,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','low_end_min_plates','integer',
   6,NULL,NULL,NULL,'calibration','__seed__')
ON CONFLICT ON CONSTRAINT calib_settings_scope_param_uniq DO NOTHING;

INSERT INTO madi_results.calib_settings_meta
  (param_name, param_group, param_label, param_data_type,
   param_control_type, param_choices_list, param_description)
VALUES
  ('low_end_handling', 'calibration', 'Low-end calibrator outliers', 'character',
   'radioButtons', 'none,flag,mask',
   'Single calibrator wells at the most dilute levels that sit far from the same '
   || 'wells on the other plates of the same fit group (a spike or a dip). flag '
   || '(default): find them and mark them in Explore fits, change nothing in the '
   || 'fit. mask: also leave them out of the fit. none: do not look. Manual masks '
   || 'are always kept.'),
  ('low_end_sd', 'calibration', 'Low-end threshold (robust SDs)', 'numeric',
   'numericInput', '2,10',
   'How far a dilute-end calibrator must sit from its expected value, in robust '
   || 'standard deviations, to be flagged. Default 4 (about 1 chance flag per '
   || '12,000 wells). 3 flags about twice as many curves, mostly mild deviations.'),
  ('low_end_min_sd', 'calibration', 'Low-end minimum SD (log10)', 'numeric',
   'numericInput', '0,1',
   'Smallest standard deviation used for the low-end rule, in log10 units. '
   || 'Default 0.03. Stops a group of unusually tight plates from flagging tiny '
   || 'differences.'),
  ('low_end_levels', 'calibration', 'Low-end levels examined', 'integer',
   'numericInput', '3,6',
   'How many of the most dilute calibrator levels are examined. Default 3.'),
  ('low_end_sides', 'calibration', 'Low-end sides', 'character',
   'radioButtons', 'both,high,low',
   'both (default): flag spikes (too high) and dips (too low). high or low: one '
   || 'direction only.'),
  ('low_end_max_per_curve', 'calibration', 'Low-end cap (wells per curve)', 'integer',
   'numericInput', '0,10',
   'Most dilute-end wells flagged on one curve, largest deviation first. Default '
   || '2; 0 = no cap. The rule always keeps enough levels to fit the largest model.'),
  ('low_end_min_plates', 'calibration', 'Low-end minimum plates', 'integer',
   'numericInput', '3,50',
   'Plates a fit group needs for the cross-plate rule. Default 6. Smaller groups '
   || 'use a stricter within-curve check that finds fewer outliers.')
ON CONFLICT (param_name) DO NOTHING;

COMMIT;

-- ── VERIFY ───────────────────────────────────────────────────────────────────
-- SELECT param_name, param_character_value, param_numeric_value, param_integer_value
--   FROM madi_results.calib_settings
--  WHERE param_name LIKE 'low_end_%' AND project_id = -1;
-- SELECT param_name, param_label FROM madi_results.calib_settings_meta
--  WHERE param_name LIKE 'low_end_%';
