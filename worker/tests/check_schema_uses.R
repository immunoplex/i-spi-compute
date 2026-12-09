#!/usr/bin/env Rscript
# =============================================================================
# check_schema_uses.R -- check what the worker declares it uses (worker/schema_uses.R)
# against a database built from the curveRcore schema snapshot, and check that the views
# and the function it reads exist.
#
# Run from the repository root, with a database named by PGDATABASE (and PGHOST, PGPORT,
# PGUSER, PGPASSWORD) that was loaded from the snapshot of the pinned curveRcore release:
#   PGDATABASE=worker_check Rscript worker/tests/check_schema_uses.R
# Needs curveRcore (the pinned release), DBI and RPostgres. Exit status 1 on any problem.
# =============================================================================
suppressMessages({ library(DBI); library(RPostgres); library(curveRcore) })
source("worker/schema_uses.R")

db <- Sys.getenv("PGDATABASE")
if (!nzchar(db)) stop("set PGDATABASE to the database loaded from the schema snapshot")
con <- dbConnect(RPostgres::Postgres(), dbname = db)
on.exit(dbDisconnect(con), add = TRUE)

cat("curveRcore", as.character(utils::packageVersion("curveRcore")), "| schema", calib_schema_version(), "\n")
res <- check_schema(con, worker_schema_uses(), error = FALSE)
print(res)
bad <- nrow(res)

obj <- worker_schema_objects()
have_views <- dbGetQuery(con, "SELECT viewname FROM pg_views WHERE schemaname = 'madi_results'")$viewname
have_fns <- dbGetQuery(con, "SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'madi_results'")$proname
for (v in setdiff(obj$views, have_views)) { cat("view missing:", v, "\n"); bad <- bad + 1L }
for (f in setdiff(obj$functions, have_fns)) { cat("function missing:", f, "\n"); bad <- bad + 1L }
cat(sprintf("%d table(s) declared, %d view(s), %d function(s); %d problem(s)\n",
            length(worker_schema_uses()), length(obj$views), length(obj$functions), bad))
quit(status = if (bad) 1L else 0L)
