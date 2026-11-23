#!/usr/bin/env bash
# C16 — two-session race: migration-run sign-off (C14b-5) vs. an opening-item import commit (C14 / C14b-3) in the same run.
#
# ⚠️ RUN AGAINST A SUPABASE BRANCH DATABASE ONLY — NEVER PRODUCTION. It COMMITS data (a customer, opening invoices, a
#    completed / reopened migration run) into the database it is pointed at. It refuses the production project
#    (ftvphmlllttgtpmmgzvp) and asks for CONFIRM_BRANCH=yes. Throw the branch away afterwards.
#
# WHY (C16_DRIFT C2): the commit takes the per-organization IMPORT advisory lock and reads the run WITHOUT a row lock
# (fn_mfin_import_center_job_params); sign-off (fn_mfin_migration_complete) takes the MIGRATION-RUN advisory lock and the
# run row FOR UPDATE. They share no lock. From the source, both orders look unsafe:
#   A. commit in flight, then sign-off: the Compare cannot see the uncommitted invoice, so the run is signed off on a
#      Compare without it; the commit then lands in a COMPLETED run.
#   B. sign-off in flight, then commit: the opening-import lock trigger reads the run as still IN_PROGRESS (the sign-off
#      is uncommitted), so the commit goes through; the sign-off then commits a Compare without it.
# AFTER C16-3 (mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql) both orders must print SAFE: the opening write takes
# the migration-run lock, so in A the sign-off waits for the commit, and in B the commit waits and is then refused.
# Run it once before C16-3 (expect RACE) and once after (expect SAFE) on the same branch.
# This script runs both orders with real overlap (each first session holds its transaction open with pg_sleep) and
# says, for each, whether a COMPLETED run ended up holding an opening import committed after — or invisible to — its
# signed Compare.
#
# Needs: psql 14+, bash. Inputs (environment):
#   DB_URL         the branch's direct Postgres connection string (postgres role)
#   CONFIRM_BRANCH must be "yes"
#   ORG_ID         organization id (bigint) with an IN_PROGRESS migration run
#   COMMITTER      auth user uuid with IMPORT on MFIN_ADM_IMPORT, MFIN_MI_CUSTOMER and MFIN_MI_INVOICE, active org = ORG_ID
#   SIGNER         a DIFFERENT auth user uuid with IMPORT and APPROVE on MFIN_ADM_IMPORT, active org = ORG_ID
#   HOLD_SECONDS   optional, default 8: how long the first session holds its transaction open
#
# Example:
#   CONFIRM_BRANCH=yes DB_URL='postgresql://postgres:…@db.<branch-ref>.supabase.co:5432/postgres' ORG_ID=180 \
#     COMMITTER=<uuid> SIGNER=<uuid> ./mfin_c16_race_signoff_vs_commit.sh
#
# Output: a log per session in ./race-out-<tag>/ and a VERDICT line per order:
#   SAFE   the second session waited for the first, or was refused, and the run's Compare matches what was committed
#   RACE   a COMPLETED run holds an opening import that its signed Compare did not include
set -euo pipefail

: "${DB_URL:?Set DB_URL to the BRANCH database connection string.}"
: "${ORG_ID:?Set ORG_ID.}"; : "${COMMITTER:?Set COMMITTER.}"; : "${SIGNER:?Set SIGNER.}"
HOLD="${HOLD_SECONDS:-8}"
if [[ "$DB_URL" == *ftvphmlllttgtpmmgzvp* ]]; then echo "REFUSED: that is the PRODUCTION project. Use a branch database." >&2; exit 2; fi
if [[ "${CONFIRM_BRANCH:-}" != "yes" ]]; then echo "REFUSED: set CONFIRM_BRANCH=yes to confirm DB_URL is a throwaway branch database." >&2; exit 2; fi
if [[ "$COMMITTER" == "$SIGNER" ]]; then echo "REFUSED: COMMITTER and SIGNER must be different users (C14b-5: a committer cannot sign off)." >&2; exit 2; fi

TAG="RACE$(date +%H%M%S)"
OUT="./race-out-$TAG"; mkdir -p "$OUT"
PSQL=(psql "$DB_URL" -X -q -At -v ON_ERROR_STOP=1 -v org="$ORG_ID" -v committer="$COMMITTER" -v signer="$SIGNER" -v tag="$TAG" -v hold="$HOLD")

echo "Database: $("${PSQL[@]}" -c "select current_database() || ' @ ' || coalesce(inet_server_addr()::text, 'local')")"
echo "Tag: $TAG   Output: $OUT"

# ── Setup (committed): a customer, and the IN_PROGRESS run ──────────────────────────────────────────────────────────
"${PSQL[@]}" > "$OUT/setup.log" <<'SQL'
\set ON_ERROR_STOP 1
select set_config('request.jwt.claims', json_build_object('sub', :'committer', 'role', 'authenticated')::text, false),
       set_config('request.jwt.claim.sub', :'committer', false);
set role authenticated;
select mfin.fn_mfin_import_commit(jsonb_build_object('jobId',
  mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows',
    jsonb_build_array(jsonb_build_object('code', :'tag' || '-C', 'name', :'tag' || ' race customer'))))->'jobId'))->>'outcome';
reset role;
select 'run ' || id || ' version ' || version || ' cutover ' || cutover_date from mfin.migration_run
where organization_id = :org and status = 'IN_PROGRESS';
SQL
RUN_ID=$("${PSQL[@]}" -c "select id from mfin.migration_run where organization_id = $ORG_ID and status = 'IN_PROGRESS'")
if [[ -z "$RUN_ID" ]]; then echo "STOPPED: org $ORG_ID has no IN_PROGRESS migration run. Start one in the Import screen first." >&2; exit 3; fi
echo "Run: $RUN_ID"

# Stage one opening invoice into the run (staged only — committed by the race). Echoes the job id.
stage_open_ar() {
  local ref="$1"
  "${PSQL[@]}" -v run="$RUN_ID" -v ref="$ref" <<'SQL'
select set_config('request.jwt.claims', json_build_object('sub', :'committer', 'role', 'authenticated')::text, false),
       set_config('request.jwt.claim.sub', :'committer', false) \gset x_
set role authenticated;
select mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', :'run', 'rows', jsonb_build_array(
  jsonb_build_object('customerCode', :'tag' || '-C', 'reference', :'ref', 'invoiceDate', (select cutover_date from mfin.migration_run where id = :'run'),
                     'dueDate', (select cutover_date from mfin.migration_run where id = :'run'), 'amount', '123.45'))))->>'jobId';
SQL
}
run_version() { "${PSQL[@]}" -c "select version from mfin.migration_run where id = '$RUN_ID'"; }

# The two sessions, fed on stdin (psql's :variables and \gset do not work in -c strings).
# COMMIT_SQL commits job :job; SIGN_SQL completes the run at :ver. Each logs clock_timestamp() at
# every step; the FIRST session of each order sleeps :hold seconds before COMMIT so the second runs inside its window.
COMMIT_SQL=$(cat <<'SQL'
select 'commit: start ' || clock_timestamp();
begin;
select set_config('request.jwt.claims', json_build_object('sub', :'committer', 'role', 'authenticated')::text, true),
       set_config('request.jwt.claim.sub', :'committer', true) \gset x_
set local role authenticated;
select 'commit: result ' || (mfin.fn_mfin_import_commit(jsonb_build_object('jobId', :'job'))->>'outcome') || ' at ' || clock_timestamp();
select pg_sleep(:sleep) \gset x_
commit;
select 'commit: COMMITTED ' || clock_timestamp();
SQL
)
SIGN_SQL=$(cat <<'SQL'
select 'signoff: start ' || clock_timestamp();
begin;
select set_config('request.jwt.claims', json_build_object('sub', :'signer', 'role', 'authenticated')::text, true),
       set_config('request.jwt.claim.sub', :'signer', true) \gset x_
set local role authenticated;
select 'signoff: result ' || (mfin.fn_mfin_migration_complete(jsonb_build_object('runId', :'run', 'expectedVersion', :ver,
  'note', 'C16 race test ' || :'tag'))->>'status') || ' at ' || clock_timestamp();
select pg_sleep(:sleep) \gset x_
commit;
select 'signoff: COMMITTED ' || clock_timestamp();
SQL
)

# Run one order: $1 = which goes first (commit|signoff), $2 = staged job id.
race() {
  local first="$1" job="$2" ver; ver=$(run_version)
  local c_sleep=0 s_sleep=0; [[ "$first" == commit ]] && c_sleep="$HOLD" || s_sleep="$HOLD"
  if [[ "$first" == commit ]]; then
    "${PSQL[@]}" -v job="$job" -v sleep="$c_sleep" <<< "$COMMIT_SQL" > "$OUT/$first-first.commit.log" 2>&1 & local p1=$!
    sleep 2
    "${PSQL[@]}" -v run="$RUN_ID" -v ver="$ver" -v sleep="$s_sleep" <<< "$SIGN_SQL" > "$OUT/$first-first.signoff.log" 2>&1 & local p2=$!
  else
    "${PSQL[@]}" -v run="$RUN_ID" -v ver="$ver" -v sleep="$s_sleep" <<< "$SIGN_SQL" > "$OUT/$first-first.signoff.log" 2>&1 & local p1=$!
    sleep 2
    "${PSQL[@]}" -v job="$job" -v sleep="$c_sleep" <<< "$COMMIT_SQL" > "$OUT/$first-first.commit.log" 2>&1 & local p2=$!
  fi
  wait "$p1" || true; wait "$p2" || true
  echo "── $first first ─────────────────────────"
  cat "$OUT/$first-first.commit.log" "$OUT/$first-first.signoff.log" | sed 's/^/  /'
  # Verdict: is the run COMPLETED while holding a committed opening import that its signed Compare did not see?
  "${PSQL[@]}" -v run="$RUN_ID" -v job="$job" -v first="$first" <<'SQL'
select case
  when r.status = 'COMPLETED' and j.status = 'COMMITTED' and j.committed_at > r.completed_at
    then 'VERDICT (' || :'first' || ' first): RACE — the run was signed off at ' || r.completed_at || ' and the opening import committed at '
         || j.committed_at || ', after it: a COMPLETED run holds an import its signed Compare did not include.'
  when r.status = 'COMPLETED' and j.status = 'COMMITTED'
    then 'VERDICT (' || :'first' || ' first): CHECK — both committed, the import first (' || j.committed_at || ' < ' || r.completed_at
         || '). SAFE only if the sign-off WAITED for it (see the timestamps: its result must come after the commit''s COMMITTED line).'
  else 'VERDICT (' || :'first' || ' first): SAFE — run ' || r.status || ', job ' || j.status || ' (the second session was refused or waited; see its log).'
end
from mfin.migration_run r, mfin.import_stage_job j where r.id = :'run' and j.id = :'job';
SQL
}

# Reopen between the orders (as the signer: APPROVE + a reason), if the first order completed the run.
reopen() {
  "${PSQL[@]}" -v run="$RUN_ID" <<'SQL' > /dev/null
select set_config('request.jwt.claims', json_build_object('sub', :'signer', 'role', 'authenticated')::text, false),
       set_config('request.jwt.claim.sub', :'signer', false) \gset x_
set role authenticated;
select mfin.fn_mfin_migration_reopen(jsonb_build_object('runId', :'run', 'expectedVersion', (select version from mfin.migration_run where id = :'run'),
  'reason', 'C16 race test ' || :'tag' || ': reopened between orders'))
where (select status from mfin.migration_run where id = :'run') = 'COMPLETED';
SQL
}

JOB_A=$(stage_open_ar "$TAG-A" | tail -1); echo "Staged (order A): $JOB_A"
race commit "$JOB_A"
reopen
JOB_B=$(stage_open_ar "$TAG-B" | tail -1); echo "Staged (order B): $JOB_B"
race signoff "$JOB_B"

echo
echo "Logs: $OUT. Data written to the BRANCH under tag $TAG (customer $TAG-C, invoices $TAG-A / $TAG-B, run completions/reopens)."
