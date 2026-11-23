#!/usr/bin/env bash
# psql-based variant of README-local.md (the build session used local_run.mjs because psql was not installed). Runs the payroll SQL tests against a LOCAL Postgres only. Usage: PGURL=postgres://localhost/payroll_test bash run_payroll_suite.sh
# Refuses anything that looks like the live project. Not executed in the build session (no local Postgres was available).
set -u
: "${PGURL:?set PGURL to a local database}"
case "$PGURL" in *supabase.co*|*ftvphmlllttgtpmmgzvp*) echo "refusing: PGURL looks like the live project"; exit 2;; esac
command -v psql >/dev/null || { echo "psql not found: tests NOT executed"; exit 3; }
dir="$(cd "$(dirname "$0")" && pwd)"
for t in 13_payroll_functions_TEST.sql 18_template_type_TEST.sql 20_download_TEST.sql; do
  [ -f "$dir/$t" ] || { echo "SKIP $t (not written yet)"; continue; }
  if psql "$PGURL" -v ON_ERROR_STOP=1 -q -f "$dir/$t" 2>&1 | tee /dev/stderr | grep -q "FAIL"; then echo "FAIL $t"; else echo "PASS $t"; fi
done
