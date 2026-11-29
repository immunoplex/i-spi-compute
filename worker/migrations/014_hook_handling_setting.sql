-- =============================================================================
-- Migration 014: hook (prozone) handling settings (curveRcore >= 0.9.0,
-- i-spi-compute >= 1.4.0)
--
-- Registers three settings-cascade parameters:
--   hook_handling         none | correct | mask
--                         none     no correction, no masking
--                         correct  the legacy prozone reflection (= apply_prozone TRUE)
--                         mask     detect the hook per curve and mask the
--                                  affected top standard levels
--                                  (calib_standards.exclusion_reason = 'prozone')
--                         SYSTEM DEFAULT: mask (new studies).
--   hook_mask_sd          detection threshold in noise SDs (default 1; 0.5-5)
--   hook_mask_max_levels  most levels masked per curve (default 0 = no cap)
--
-- Existing studies WITH STORED FITS are pinned so their results reproduce: a
-- study-scope hook_handling row (param_user '__migration_014__') holding that
-- study's own apply_prozone mapped TRUE -> correct, FALSE -> none. Studies
-- without fits get the new default. A study that already has a study-scope
-- hook_handling row is left alone.
--
-- apply_prozone is kept. The worker lets a person-set apply_prozone at a MORE
-- specific scope (experiment / feature / antigen) than hook_handling win, mapped
-- the same way, so earlier fine-grained settings keep their effect.
--
-- No table changes ('prozone' is already in the exclusion_reason vocabulary),
-- so calib_schema is not bumped. Run order: after 001-013. Idempotent. Run as
-- the table owner.
-- =============================================================================

BEGIN;

-- ── system defaults ──────────────────────────────────────────────────────────
INSERT INTO madi_results.calib_settings
  (project_id, study_accession, experiment_accession, feature, antigen,
   param_name, param_data_type, param_integer_value, param_numeric_value,
   param_boolean_value, param_character_value, param_group, param_user)
VALUES
  (-1,'__none__','__none__','__none__','__none__','hook_handling','character',
   NULL,NULL,NULL,'mask','calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','hook_mask_sd','numeric',
   NULL,1.0,NULL,NULL,'calibration','__seed__'),
  (-1,'__none__','__none__','__none__','__none__','hook_mask_max_levels','integer',
   0,NULL,NULL,NULL,'calibration','__seed__')
ON CONFLICT ON CONSTRAINT calib_settings_scope_param_uniq DO NOTHING;

-- ── pin existing studies that have stored fits ───────────────────────────────
INSERT INTO madi_results.calib_settings
  (project_id, study_accession, experiment_accession, feature, antigen,
   param_name, param_data_type, param_integer_value, param_numeric_value,
   param_boolean_value, param_character_value, param_group, param_user)
SELECT s.project_id, s.study_accession, '__none__', '__none__', '__none__',
       'hook_handling', 'character', NULL, NULL, NULL,
       CASE WHEN lower(coalesce(r.value_text, 'true')) IN ('true','t','1','yes')
            THEN 'correct' ELSE 'none' END,
       'calibration', '__migration_014__'
  FROM (SELECT DISTINCT cl.project_id, cl.study_accession
          FROM madi_results.calib_fit f
          JOIN madi_results.curve_lookup cl ON cl.curve_id = f.curve_id
         WHERE cl.project_id IS NOT NULL AND cl.study_accession IS NOT NULL) s
  LEFT JOIN LATERAL (
        SELECT rs.value_text
          FROM madi_results.resolve_settings(s.project_id, s.study_accession,
                                             '__none__', '__none__', '__none__') rs
         WHERE rs.param_name = 'apply_prozone') r ON TRUE
ON CONFLICT ON CONSTRAINT calib_settings_scope_param_uniq DO NOTHING;

-- ── meta (labels, controls, descriptions for Change Study Settings) ──────────
INSERT INTO madi_results.calib_settings_meta
  (param_name, param_group, param_label, param_data_type,
   param_control_type, param_choices_list, param_description)
VALUES
  ('hook_handling', 'calibration', 'Hook (prozone) handling', 'character',
   'radioButtons', 'none,correct,mask',
   'What to do when the signal falls again at the highest standard '
   || 'concentrations (hook or prozone effect). mask (default): find the '
   || 'standard levels that fall clearly below the peak and leave them out of '
   || 'the fit. correct: the older prozone correction, which replaces points '
   || 'past the peak with rising values (kept so earlier results reproduce). '
   || 'none: use every standard as measured. Manual masks are always kept.'),
  ('hook_mask_sd', 'calibration', 'Hook detection threshold (noise SDs)', 'numeric',
   'numericInput', '0.5,5',
   'With hook handling = mask: how far below the peak, in noise standard '
   || 'deviations, a more concentrated standard level must fall to count as '
   || 'hooked. Default 1. Higher values mask only deeper hooks.'),
  ('hook_mask_max_levels', 'calibration', 'Hook masking cap (levels)', 'integer',
   'numericInput', '0,10',
   'With hook handling = mask: the most standard levels masked on one curve. '
   || 'Default 0 = no cap (mask every hooked level). The rule never masks the '
   || 'peak and always keeps enough levels to fit the largest model.')
ON CONFLICT (param_name) DO NOTHING;

COMMIT;

-- ── VERIFY ───────────────────────────────────────────────────────────────────
-- SELECT param_name, param_character_value, param_numeric_value, param_integer_value
--   FROM madi_results.calib_settings
--  WHERE param_name LIKE 'hook_%' AND project_id = -1;
-- SELECT project_id, study_accession, param_character_value
--   FROM madi_results.calib_settings
--  WHERE param_name = 'hook_handling' AND param_user = '__migration_014__'
--  ORDER BY 1, 2;
-- SELECT * FROM madi_results.calib_settings_meta WHERE param_name LIKE 'hook_%';
