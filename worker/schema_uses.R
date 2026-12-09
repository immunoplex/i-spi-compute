# =============================================================================
# schema_uses.R -- the tables and columns the worker uses, declared once.
#
# curveRcore owns the database schema (its snapshot: core_schema.sql, then
# calib_schema.sql). A program that uses that schema declares what it uses, and
# curveRcore::check_schema() checks the declaration against a database built from the
# snapshot of the pinned release (CI: .github/workflows/schema-check.yml; locally:
# worker/tests/check_schema_uses.R). Rename or drop a table or column in curveRcore and
# this check fails here before an image is built.
#
# Where curveRcore's data contract describes a table, its columns, types and
# nullability are checked as well (`calib_contract()`); other tables are checked for
# existence, and `curve_lookup` for the columns the worker reads.
# =============================================================================

worker_schema_uses <- function() {
  contract_tables <- c("calib_weights", "calib_weights_fit", "calib_controls",
                       "calib_standards", "control_reference")
  uses <- lapply(stats::setNames(contract_tables, contract_tables),
                 function(t) curveRcore::calib_contract(t)$column)
  # written or read by the worker; checked for existence
  other <- c("calib_run", "calib_fit", "calib_param", "calib_gate", "calib_grid",
             "calib_samples", "calib_diagnostics", "calib_loo", "calib_hyperparam",
             "calib_draws", "calib_fit_diag", "calib_blanks", "calib_settings",
             "calib_settings_meta", "schema_version")
  for (t in other) uses[[t]] <- character(0)
  # the registry every result row joins to: the columns the worker reads
  uses[["curve_lookup"]] <- c(curve_id = "bigint", multiplate_group_id = "uuid", project_id = "integer",
                              study_accession = "varchar(15)", experiment_accession = "varchar(15)",
                              antigen = "varchar(64)", feature = "varchar(15)", source = "varchar(25)")
  uses
}

# Views and a function the worker reads; check_schema() looks at tables only, so CI
# checks these by name (see schema-check.yml).
worker_schema_objects <- function() {
  list(views = c("standard_for_fit", "blank_for_fit", "sample_for_fit", "control_for_fit"),
       functions = "resolve_settings_batch")
}
