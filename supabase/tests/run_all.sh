#!/usr/bin/env bash
# Scratch-only runner against the local ats-pg container. Never points at a real project.
# 73_ats_commands_VERIFY.sql runs twice: before 74 (authenticated executes fn_reserve_vendor_quota) and at the end,
# after 74 (it must not). The verify picks its expectation from to_regclass('ats.audit_event').
# MIG_COMMANDS / MIG_GAPS / MIG_FIXES / MIG_RATES override the command and rate-visibility migrations (mutation checks).
# MIG_WRITE_PATHS overrides 79. Main DB: 79 is rolled back WITH 79 audit rows present (functions dropped, CHECKs stay
# widened), ats_write_paths_rollback_test.sql checks that, 79 re-applies + re-verifies, is rolled back again, then 78's.
# Second DB ${DB}_ro: rollback order (78 first fails 2BP01; 79 then restores the exact 74 CHECK; then 78).
# Gate 1 (90-93, PROPOSED): two MORE scratch DBs, so the 73-79 runs above are byte-for-byte what they were.
#   ${DB}_g1   pristine fixtures -> pre-snapshot -> 90, 91, 92, 93 each: apply, VERIFY, test -> rollbacks 93,92,91,90 WITH
#              91/92 audit rows present (objects gone, audit CHECKs stay widened, no audit row touched) -> re-apply all
#              four + VERIFY (idempotent on the widened CHECKs) -> tests/concurrency/run_release_quota.sh (two real sessions).
#   ${DB}_g1ro no Gate 1 audit rows: apply all four -> rollbacks -> state EQUALS the pre-90 snapshot (79 CHECK text
#              included) -> re-apply -> VERIFY.
#   MIG_VENDOR_LIST / MIG_IV_CANCEL / MIG_RTR_QUOTA / MIG_FREEZE override 90 / 91 / 92 / 93 (mutation checks).
# 99 (PROPOSED; send refuses a revoked RTR + fn_withdraw_ready_submission): two MORE scratch DBs, so the Gate 1 runs
# above stay byte-for-byte what they were (99 audit rows would keep its widened CHECKs and 92 could not re-apply).
#   ${DB}_g99   pristine -> 90, 91, 92, 93 (apply, VERIFY, test) -> pre-99 snapshot -> 99 + VERIFY -> 99 test -> 99 rollback WITH 99 audit rows -> rollback test -> 99 re-apply + VERIFY
#              -> tests/concurrency/run_revoke_rtr.sh (two real sessions on fn_revoke_rtr).
#   ${DB}_g99ro no 99 audit rows: 90-93 -> pre-99 snapshot -> 99 + VERIFY -> 99 rollback -> state EQUALS pre-99 (92 CHECK
#              text, 74 send body) -> 99 + VERIFY -> rollbacks 99, 93, 92, 91, 90 -> ats_g1_rollback_test.sql (pre-90).
#   MIG_SEND_GUARD overrides 99 (mutation checks); MIG_RTR_QUOTA also reaches the revoke race.
# Gate 2 (94 interview panel; PROPOSED): two MORE scratch DBs so every earlier run stays byte-for-byte what it was.
#   ${DB}_g2   pristine -> 90-93, 99 (apply, VERIFY, test) -> pre-94 snapshot -> 94 + VERIFY -> 94 test -> 94 rollback WITH
#              INTERVIEW_PANEL_SET audit rows -> rollback test (action CHECK stays widened, audit rows untouched) -> 94 re-apply + VERIFY.
#   ${DB}_g2ro no audit rows at all (no tests): 90-93, 99 -> pre-94 snapshot -> 94 + VERIFY -> 94 rollback -> state EQUALS pre-94 (99 CHECK text,
#              74 scorecard body) -> 94 + VERIFY -> rollbacks 94, 99, 93, 92, 91, 90 -> ats_g1_rollback_test.sql (pre-90).
#   MIG_PANEL overrides 94 (mutation checks).
# Gate 2 (95 private bucket ats-documents; PROPOSED): two MORE scratch DBs with the storage stub (tests/06_stub_storage.sql).
#   ${DB}_g3   90-93, 99, 94 (apply, VERIFY, test) -> stub + pre-95 snapshot -> 95 + VERIFY -> 95 test -> 95 rollback with objects in
#              the bucket (bucket stays, objects untouched) -> rollback test -> 95 re-apply + VERIFY.
#   ${DB}_g3ro no objects, no audit rows: 90-93, 99, 94 -> stub + snapshot -> 95 + VERIFY -> rollback (empty bucket deleted, state
#              EQUALS pre-95) -> 95 + VERIFY -> rollbacks 95, 94, 99, 93, 92, 91, 90 -> ats_g1_rollback_test.sql (pre-90).
#   MIG_DOCS overrides 95 (mutation checks).
# Gate 2 (96 SLA out of 79; PROPOSED, DESTRUCTIVE): two MORE scratch DBs.
#   ${DB}_g4   90-93, 99, 94 -> real SLA clocks created through the commands (ats_sla_out_pre_test.sql) -> pre-96 snapshot ->
#              96 REFUSED (rows exist, no confirmation; nothing changes) -> 96 applied WITH the confirmation (a generated wrapper that
#              runs set_config first) + VERIFY + test (audit CHECKs stay widened, audit rows untouched) -> 96 rollback + test (table
#              back EMPTY, state equals pre-96) -> 96 re-apply (no rows, no confirmation needed) + VERIFY.
#   ${DB}_g4ro no SLA data: 90-93, 99, 94 -> snapshot -> 96 + VERIFY + test (CHECKs narrowed) -> rollback + test -> 96 + VERIFY ->
#              rollbacks 96, 94, 99, 93, 92, 91, 90 -> ats_g1_rollback_test.sql (pre-90).
#   MIG_SLA_OUT overrides 96 (mutation checks).
# 97 handoff + 98 submission message / duplicate check (APPLIED live 2026-11-16): two MORE scratch DBs.
#   ${DB}_g5   90-93, 99, 94 (with their tests) -> 95 (storage stub) -> 96 -> wfo stub (07) + pre-97 snapshot -> 97 + VERIFY + test
#              -> pre-98 snapshot -> 98 + VERIFY + test -> 98 rollback WITH SUBMISSION_MESSAGE_SET rows + test (action CHECK
#              stays widened, rows untouched) -> 98 re-apply + VERIFY -> 98 rollback -> 97 rollback WITH HANDOFF rows + test
#              (CHECKs stay widened, handoff data stays). 97 is NOT re-applied here: the kept 98 text blocks its preflight.
#   ${DB}_g5ro no 97/98 audit rows: same base without tests -> 97 -> 98 -> 98 rollback (state EQUALS pre-98) -> 98 ->
#              rollbacks 98, 97 (state EQUALS pre-97) -> 97 -> 98 -> rollbacks 98, 97, 96, 95, 94, 99, 93, 92, 91, 90
#              -> ats_g1_rollback_test.sql (pre-90).
#   MIG_HANDOFF / MIG_MSG_DUP override 97 / 98 (mutation checks).
# 100 retrieved jobs (job_source + retrieved_job queue + fn_retrieval_plan / fn_stage_retrieved_jobs; PROPOSED, not applied): two MORE scratch DBs.
#   ${DB}_g6   same base as g5 up to 98 (no 97/98 tests) -> pre-100 snapshot -> 100 + VERIFY + test -> 100 rollback WITH sources and queued jobs
#              + test -> 100 re-apply + VERIFY.
#   ${DB}_g6ro no data: base -> pre-100 snapshot -> 100 -> rollback (state EQUALS pre-100) -> 100 -> rollback.   MIG_JOBS overrides 100; VERIFY_JOBS overrides its VERIFY.
# 101 company master + 102 RTR policy + 103 interviews without a submission (PROPOSED, not applied): two MORE scratch DBs.
#   ${DB}_g7   same base as g6 (to 98) -> pre-101 snapshot (+ an unreferenced finance vendor) -> 101 + VERIFY + test -> pre-102 snapshot -> 102 + VERIFY + test -> pre-103 snapshot -> 103 + VERIFY + test
#              -> 103 rollback REFUSED while candidate-only interviews exist -> cleanup -> 103 rollback + test (state EQUALS pre-103) -> 102 rollback WITH policy rows + test (EQUALS pre-102)
#              -> 101 rollback REFUSED while ATS-created companies are referenced (nothing changes).
#   ${DB}_g7ro no data: base -> snapshots + 101, 102, 103 (+ VERIFY) -> rollbacks 103, 102, 101 each followed by its EQUALS-pre test -> re-apply all three + VERIFY -> rollbacks 103, 102, 101.
#   MIG_COMPANY / MIG_RTR_POLICY / MIG_CAND_IV override 101 / 102 / 103 (mutation checks).
set -euo pipefail
cd "$(dirname "$0")/.."

C=${ATS_CONTAINER:-ats-pg}
DB=${ATS_DB:-ats_t}
MIG_CORE=migrations/20261113224424_ats_core_schema.sql
MIG_COMMANDS=${MIG_COMMANDS:-ats-adoption/73_ats_commands_PROPOSED.sql}
MIG_GAPS=${MIG_GAPS:-ats-adoption/74_ats_commands_gaps_PROPOSED.sql}
MIG_FIXES=${MIG_FIXES:-ats-adoption/75_ats_commands_fixes_PROPOSED.sql}
MIG_RATES=${MIG_RATES:-ats-adoption/78_ats_rate_visibility_PROPOSED.sql}
MIG_WRITE_PATHS=${MIG_WRITE_PATHS:-ats-adoption/79_ats_write_paths_PROPOSED.sql}
MIG_VENDOR_LIST=${MIG_VENDOR_LIST:-ats-adoption/90_ats_vendor_list_PROPOSED.sql}
MIG_IV_CANCEL=${MIG_IV_CANCEL:-ats-adoption/91_ats_interview_cancel_reschedule_PROPOSED.sql}
MIG_RTR_QUOTA=${MIG_RTR_QUOTA:-ats-adoption/92_ats_rtr_revoke_quota_release_PROPOSED.sql}
MIG_FREEZE=${MIG_FREEZE:-ats-adoption/93_ats_candidate_identity_freeze_PROPOSED.sql}
MIG_SEND_GUARD=${MIG_SEND_GUARD:-ats-adoption/99_ats_send_guard_withdraw_ready_PROPOSED.sql}
MIG_PANEL=${MIG_PANEL:-ats-adoption/94_ats_interview_panel_PROPOSED.sql}
MIG_DOCS=${MIG_DOCS:-ats-adoption/95_ats_documents_bucket_PROPOSED.sql}
MIG_SLA_OUT=${MIG_SLA_OUT:-ats-adoption/96_ats_sla_out_of_79_PROPOSED.sql}
MIG_HANDOFF=${MIG_HANDOFF:-ats-adoption/97_ats_handoff_commands_PROPOSED.sql}
MIG_MSG_DUP=${MIG_MSG_DUP:-ats-adoption/98_ats_submission_message_duplicates_PROPOSED.sql}
MIG_JOBS=${MIG_JOBS:-ats-adoption/100_ats_retrieved_jobs_PROPOSED.sql}
MIG_COMPANY=${MIG_COMPANY:-ats-adoption/101_ats_company_master_PROPOSED.sql}
MIG_RTR_POLICY=${MIG_RTR_POLICY:-ats-adoption/102_ats_rtr_policy_PROPOSED.sql}
MIG_CAND_IV=${MIG_CAND_IV:-ats-adoption/103_ats_candidate_interviews_PROPOSED.sql}
VERIFY_JOBS=${VERIFY_JOBS:-ats-adoption/100_ats_retrieved_jobs_VERIFY.sql}   # override only to run the behaviour tests without the static pins
OUT=$(mktemp -d)
psql_f() { docker exec -i "$C" psql -U postgres -d "$1" -X -q -t -A -v ON_ERROR_STOP=1 < "$2"; }

status=0
# run_list <db> <file>... : fresh DB, files in order, stop at the first failure.
# DEPFAIL:<file> must FAIL with SQLSTATE 2BP01 (dependent objects; psql run with VERBOSITY=verbose to print it).
run_list() {
  local db=$1 f log rc pass want; shift
  # ONLY=_g7 runs just the scratch databases whose name contains it (iterating on one gate); unset = everything
  if [ -n "${ONLY:-}" ] && [[ "$db" != *"$ONLY"* ]]; then return 0; fi
  docker exec "$C" dropdb -U postgres --if-exists "$db"
  docker exec "$C" createdb -U postgres "$db"
  for f in "$@"; do
    log="$OUT/$db-$(basename "$f").log"
    if [ "${f#DEPFAIL:}" != "$f" ]; then
      if ! docker exec -i "$C" psql -U postgres -d "$db" -X -q -t -A -v ON_ERROR_STOP=1 -v VERBOSITY=verbose < "${f#DEPFAIL:}" > "$log" 2>&1 \
         && grep -q '2BP01' "$log"; then rc=ok; else rc=FAILED; status=1; fi
      echo "$f: $rc (expected 2BP01) $(grep -m1 'ERROR' "$log" || true)"
      if [ "$rc" = FAILED ]; then tail -n 5 "$log"; return; fi
      continue
    fi
    if [ "${f#REFUSE:}" != "$f" ]; then   # must fail with the named precondition error (55000), changing nothing
      if ! docker exec -i "$C" psql -U postgres -d "$db" -X -q -t -A -v ON_ERROR_STOP=1 < "${f#REFUSE:}" > "$log" 2>&1 && grep -Eq 'ATS96_PRECONDITION|ATS10[123]_ROLLBACK_BLOCKED' "$log"; then rc=ok; else rc=FAILED; status=1; fi
      echo "$f: $rc (expected a named refusal) $(grep -m1 'ERROR' "$log" || true)"
      if [ "$rc" = FAILED ]; then tail -n 5 "$log"; return; fi
      continue
    fi
    if psql_f "$db" "$f" > "$log" 2>&1; then rc=ok; else rc=FAILED; status=1; fi
    case "$f" in
      *_test.sql)
        pass=$(grep -c '^PASS:' "$log" || true)
        want=$(grep -c '^-- @test' "$f" || true)
        echo "$f: $pass pass / $((want - pass)) fail (of $want) [$rc]";;
      *) echo "$f: $rc $(grep -h 'verify OK' "$log" || true)";;
    esac
    if [ "$rc" = FAILED ]; then tail -n 5 "$log"; return; fi
  done
}

run_list "$DB" tests/00_stub_platform.sql "$MIG_CORE" "$MIG_COMMANDS" ats-adoption/73_ats_commands_VERIFY.sql "$MIG_GAPS" "$MIG_FIXES" "$MIG_RATES" "$MIG_WRITE_PATHS" \
         tests/10_fixtures.sql tests/ats_commands_test.sql tests/ats_commands_gaps_test.sql ats-adoption/74_ats_commands_gaps_VERIFY.sql \
         tests/ats_mutation_gaps_test.sql tests/ats_commands_fixes_test.sql ats-adoption/75_ats_commands_fixes_VERIFY.sql \
         ats-adoption/73_ats_commands_VERIFY.sql ats-adoption/78_ats_rate_visibility_VERIFY.sql tests/ats_rate_visibility_test.sql \
         ats-adoption/79_ats_write_paths_VERIFY.sql tests/ats_write_paths_test.sql \
         rollbacks/79_ats_write_paths_PROPOSED_rollback.sql tests/ats_write_paths_rollback_test.sql \
         "$MIG_WRITE_PATHS" ats-adoption/79_ats_write_paths_VERIFY.sql rollbacks/79_ats_write_paths_PROPOSED_rollback.sql \
         rollbacks/78_ats_rate_visibility_PROPOSED_rollback.sql tests/ats_rate_visibility_rollback_test.sql
# Rollback order on a second scratch DB (no 79 audit rows): 78's rollback first must fail (2BP01) and leave 78 intact;
# then 79's rollback restores the exact 74 CHECK text; then 78's rollback succeeds.
[ $status = 0 ] && run_list "${DB}_ro" tests/00_stub_platform.sql "$MIG_CORE" "$MIG_COMMANDS" "$MIG_GAPS" "$MIG_FIXES" "$MIG_RATES" "$MIG_WRITE_PATHS" \
         ats-adoption/79_ats_write_paths_VERIFY.sql DEPFAIL:rollbacks/78_ats_rate_visibility_PROPOSED_rollback.sql \
         rollbacks/79_ats_write_paths_PROPOSED_rollback.sql tests/ats_write_paths_rollback_test.sql \
         rollbacks/78_ats_rate_visibility_PROPOSED_rollback.sql

# ---- Gate 1: 90-93 ----
G1_BASE=(tests/00_stub_platform.sql tests/05_stub_mfin_vendor_columns.sql "$MIG_CORE" "$MIG_COMMANDS" "$MIG_GAPS" "$MIG_FIXES" "$MIG_RATES" "$MIG_WRITE_PATHS"
         tests/10_fixtures.sql tests/ats_g1_pre_snapshot.sql)
G1_APPLY=("$MIG_VENDOR_LIST" ats-adoption/90_ats_vendor_list_VERIFY.sql "$MIG_IV_CANCEL" ats-adoption/91_ats_interview_cancel_reschedule_VERIFY.sql
          "$MIG_RTR_QUOTA" ats-adoption/92_ats_rtr_revoke_quota_release_VERIFY.sql "$MIG_FREEZE" ats-adoption/93_ats_candidate_identity_freeze_VERIFY.sql)
G1_ROLLBACK=(rollbacks/93_ats_candidate_identity_freeze_PROPOSED_rollback.sql rollbacks/92_ats_rtr_revoke_quota_release_PROPOSED_rollback.sql
             rollbacks/91_ats_interview_cancel_reschedule_PROPOSED_rollback.sql rollbacks/90_ats_vendor_list_PROPOSED_rollback.sql
             tests/ats_g1_rollback_test.sql)
[ $status = 0 ] && run_list "${DB}_g1" "${G1_BASE[@]}" \
         "$MIG_VENDOR_LIST" ats-adoption/90_ats_vendor_list_VERIFY.sql tests/ats_vendor_list_test.sql \
         "$MIG_IV_CANCEL" ats-adoption/91_ats_interview_cancel_reschedule_VERIFY.sql tests/ats_interview_cancel_reschedule_test.sql \
         "$MIG_RTR_QUOTA" ats-adoption/92_ats_rtr_revoke_quota_release_VERIFY.sql tests/ats_rtr_revoke_quota_release_test.sql \
         "$MIG_FREEZE" ats-adoption/93_ats_candidate_identity_freeze_VERIFY.sql tests/ats_candidate_identity_freeze_test.sql \
         "${G1_ROLLBACK[@]}" "${G1_APPLY[@]}"
# Real two-session race on fn_release_quota (asserts its own outcome; transcript in $OUT/g1-release-quota-concurrency.log).
if [ $status = 0 ] && [ -z "${ONLY:-}" ]; then
  if ATS_CONTAINER="$C" ATS_DB="${DB}_g1" bash tests/concurrency/run_release_quota.sh 7 > "$OUT/g1-release-quota-concurrency.log" 2>&1; then
    echo "tests/concurrency/run_release_quota.sh: ok $(grep -h 'concurrency OK' "$OUT/g1-release-quota-concurrency.log")"
  else
    echo "tests/concurrency/run_release_quota.sh: FAILED"; grep -E 'ASSERT|S[12]\| S[12]\|(OK|ERROR)|quota ' "$OUT/g1-release-quota-concurrency.log" || tail -n 5 "$OUT/g1-release-quota-concurrency.log"; status=1
  fi
fi
[ $status = 0 ] && run_list "${DB}_g1ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" "${G1_ROLLBACK[@]}" "${G1_APPLY[@]}"

# ---- 99 ----
G99_APPLY=("$MIG_SEND_GUARD" ats-adoption/99_ats_send_guard_withdraw_ready_VERIFY.sql)
G99_ROLLBACK=(rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql tests/ats_send_guard_withdraw_ready_rollback_test.sql)
[ $status = 0 ] && run_list "${DB}_g99" "${G1_BASE[@]}" \
         "$MIG_VENDOR_LIST" ats-adoption/90_ats_vendor_list_VERIFY.sql tests/ats_vendor_list_test.sql \
         "$MIG_IV_CANCEL" ats-adoption/91_ats_interview_cancel_reschedule_VERIFY.sql tests/ats_interview_cancel_reschedule_test.sql \
         "$MIG_RTR_QUOTA" ats-adoption/92_ats_rtr_revoke_quota_release_VERIFY.sql tests/ats_rtr_revoke_quota_release_test.sql \
         "$MIG_FREEZE" ats-adoption/93_ats_candidate_identity_freeze_VERIFY.sql tests/ats_candidate_identity_freeze_test.sql \
         tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" tests/ats_send_guard_withdraw_ready_test.sql "${G99_ROLLBACK[@]}" "${G99_APPLY[@]}"
# Real two-session race on fn_revoke_rtr (asserts its own outcome; transcript in $OUT/g99-revoke-rtr-concurrency.log).
if [ $status = 0 ] && [ -z "${ONLY:-}" ]; then
  if ATS_CONTAINER="$C" ATS_DB="${DB}_g99" bash tests/concurrency/run_revoke_rtr.sh 8 > "$OUT/g99-revoke-rtr-concurrency.log" 2>&1; then
    echo "tests/concurrency/run_revoke_rtr.sh: ok $(grep -h 'concurrency OK' "$OUT/g99-revoke-rtr-concurrency.log")"
  else
    echo "tests/concurrency/run_revoke_rtr.sh: FAILED"; grep -E 'ASSERT|S[12]\| S[12]\|(OK|ERROR)|rtr ' "$OUT/g99-revoke-rtr-concurrency.log" || tail -n 5 "$OUT/g99-revoke-rtr-concurrency.log"; status=1
  fi
fi
[ $status = 0 ] && run_list "${DB}_g99ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" \
         "${G99_ROLLBACK[@]}" "${G99_APPLY[@]}" rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql "${G1_ROLLBACK[@]}"

# ---- Gate 2: 94 ----
G2_PRE=("${G1_BASE[@]}"
        "$MIG_VENDOR_LIST" ats-adoption/90_ats_vendor_list_VERIFY.sql tests/ats_vendor_list_test.sql
        "$MIG_IV_CANCEL" ats-adoption/91_ats_interview_cancel_reschedule_VERIFY.sql tests/ats_interview_cancel_reschedule_test.sql
        "$MIG_RTR_QUOTA" ats-adoption/92_ats_rtr_revoke_quota_release_VERIFY.sql tests/ats_rtr_revoke_quota_release_test.sql
        "$MIG_FREEZE" ats-adoption/93_ats_candidate_identity_freeze_VERIFY.sql tests/ats_candidate_identity_freeze_test.sql
        tests/ats_g99_pre_snapshot.sql "$MIG_SEND_GUARD" ats-adoption/99_ats_send_guard_withdraw_ready_VERIFY.sql tests/ats_send_guard_withdraw_ready_test.sql
        tests/ats_g94_pre_snapshot.sql)
G94_APPLY=("$MIG_PANEL" ats-adoption/94_ats_interview_panel_VERIFY.sql)
G94_ROLLBACK=(rollbacks/94_ats_interview_panel_PROPOSED_rollback.sql tests/ats_interview_panel_rollback_test.sql)
[ $status = 0 ] && run_list "${DB}_g2" "${G2_PRE[@]}" "${G94_APPLY[@]}" tests/ats_interview_panel_test.sql "${G94_ROLLBACK[@]}" "${G94_APPLY[@]}"
[ $status = 0 ] && run_list "${DB}_g2ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" tests/ats_g94_pre_snapshot.sql "${G94_APPLY[@]}" "${G94_ROLLBACK[@]}" "${G94_APPLY[@]}" \
         rollbacks/94_ats_interview_panel_PROPOSED_rollback.sql rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql "${G1_ROLLBACK[@]}"

# ---- Gate 2: 95 ----
G3_PRE=("${G2_PRE[@]:0:${#G2_PRE[@]}-1}" "${G94_APPLY[@]}" tests/06_stub_storage.sql tests/ats_g95_pre_snapshot.sql)
G95_APPLY=("$MIG_DOCS" ats-adoption/95_ats_documents_bucket_VERIFY.sql)
G95_ROLLBACK=(rollbacks/95_ats_documents_bucket_PROPOSED_rollback.sql tests/ats_documents_bucket_rollback_test.sql)
[ $status = 0 ] && run_list "${DB}_g3" "${G3_PRE[@]}" "${G95_APPLY[@]}" tests/ats_documents_bucket_test.sql "${G95_ROLLBACK[@]}" "${G95_APPLY[@]}"
[ $status = 0 ] && run_list "${DB}_g3ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" "${G94_APPLY[@]}" \
         tests/06_stub_storage.sql tests/ats_g95_pre_snapshot.sql "${G95_APPLY[@]}" "${G95_ROLLBACK[@]}" "${G95_APPLY[@]}" \
         rollbacks/95_ats_documents_bucket_PROPOSED_rollback.sql rollbacks/94_ats_interview_panel_PROPOSED_rollback.sql \
         rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql "${G1_ROLLBACK[@]}"

# ---- Gate 2: 96 ----
G96_APPLY=("$MIG_SLA_OUT" ats-adoption/96_ats_sla_out_of_79_VERIFY.sql)
G96_ROLLBACK=(rollbacks/96_ats_sla_out_of_79_PROPOSED_rollback.sql tests/ats_sla_out_of_79_rollback_test.sql)
G4_BASE=("${G2_PRE[@]:0:${#G2_PRE[@]}-1}" "${G94_APPLY[@]}")
{ echo "select set_config('ats.confirm_drop_sla_clock', 'yes', false);"; cat "$MIG_SLA_OUT"; } > "$OUT/96_confirmed.sql"
[ $status = 0 ] && run_list "${DB}_g4" "${G4_BASE[@]}" tests/ats_sla_out_pre_test.sql tests/ats_g96_pre_snapshot.sql \
         "REFUSE:$MIG_SLA_OUT" tests/ats_sla_out_refused_test.sql "$OUT/96_confirmed.sql" ats-adoption/96_ats_sla_out_of_79_VERIFY.sql tests/ats_sla_out_of_79_test.sql \
         "${G96_ROLLBACK[@]}" "${G96_APPLY[@]}"
[ $status = 0 ] && run_list "${DB}_g4ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" "${G94_APPLY[@]}" \
         tests/ats_g96_pre_snapshot.sql "${G96_APPLY[@]}" tests/ats_sla_out_of_79_ro_test.sql "${G96_ROLLBACK[@]}" "${G96_APPLY[@]}" \
         rollbacks/96_ats_sla_out_of_79_PROPOSED_rollback.sql rollbacks/94_ats_interview_panel_PROPOSED_rollback.sql \
         rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql "${G1_ROLLBACK[@]}"

# ---- 97 + 98 ----
G97_APPLY=("$MIG_HANDOFF" ats-adoption/97_ats_handoff_commands_VERIFY.sql)
G98_APPLY=("$MIG_MSG_DUP" ats-adoption/98_ats_submission_message_duplicates_VERIFY.sql)
G97_ROLLBACK=(rollbacks/97_ats_handoff_commands_PROPOSED_rollback.sql tests/ats_handoff_commands_rollback_test.sql)
G98_ROLLBACK=(rollbacks/98_ats_submission_message_duplicates_PROPOSED_rollback.sql tests/ats_submission_message_duplicates_rollback_test.sql)
G5_TAIL=(tests/06_stub_storage.sql "${G95_APPLY[@]}" "${G96_APPLY[@]}" tests/07_stub_wfo_employee_org.sql tests/ats_g97_pre_snapshot.sql)
[ $status = 0 ] && run_list "${DB}_g5" "${G4_BASE[@]}" "${G5_TAIL[@]}" "${G97_APPLY[@]}" tests/ats_handoff_commands_test.sql \
         tests/ats_g98_pre_snapshot.sql "${G98_APPLY[@]}" tests/ats_submission_message_duplicates_test.sql "${G98_ROLLBACK[@]}" "${G98_APPLY[@]}" \
         rollbacks/98_ats_submission_message_duplicates_PROPOSED_rollback.sql "${G97_ROLLBACK[@]}"
[ $status = 0 ] && run_list "${DB}_g5ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" "${G94_APPLY[@]}" "${G5_TAIL[@]}" \
         "${G97_APPLY[@]}" tests/ats_g98_pre_snapshot.sql "${G98_APPLY[@]}" "${G98_ROLLBACK[@]}" "${G98_APPLY[@]}" \
         rollbacks/98_ats_submission_message_duplicates_PROPOSED_rollback.sql "${G97_ROLLBACK[@]}" "${G97_APPLY[@]}" "${G98_APPLY[@]}" \
         rollbacks/98_ats_submission_message_duplicates_PROPOSED_rollback.sql rollbacks/97_ats_handoff_commands_PROPOSED_rollback.sql \
         rollbacks/96_ats_sla_out_of_79_PROPOSED_rollback.sql rollbacks/95_ats_documents_bucket_PROPOSED_rollback.sql \
         rollbacks/94_ats_interview_panel_PROPOSED_rollback.sql rollbacks/99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql "${G1_ROLLBACK[@]}"
# ---- 100 ----
G100_APPLY=("$MIG_JOBS" "$VERIFY_JOBS")
G100_ROLLBACK=(rollbacks/100_ats_retrieved_jobs_PROPOSED_rollback.sql tests/ats_retrieved_jobs_rollback_test.sql)
[ $status = 0 ] && run_list "${DB}_g6" "${G4_BASE[@]}" "${G5_TAIL[@]}" "${G97_APPLY[@]}" "${G98_APPLY[@]}" tests/ats_g100_pre_snapshot.sql \
         "${G100_APPLY[@]}" tests/ats_retrieved_jobs_test.sql "${G100_ROLLBACK[@]}" "${G100_APPLY[@]}"
[ $status = 0 ] && run_list "${DB}_g6ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" "${G94_APPLY[@]}" "${G5_TAIL[@]}" \
         "${G97_APPLY[@]}" "${G98_APPLY[@]}" tests/ats_g100_pre_snapshot.sql "${G100_APPLY[@]}" "${G100_ROLLBACK[@]}" "${G100_APPLY[@]}" rollbacks/100_ats_retrieved_jobs_PROPOSED_rollback.sql
# ---- 101 + 102 + 103 ----
G101_APPLY=("$MIG_COMPANY" ats-adoption/101_ats_company_master_VERIFY.sql)
G102_APPLY=("$MIG_RTR_POLICY" ats-adoption/102_ats_rtr_policy_VERIFY.sql)
G103_APPLY=("$MIG_CAND_IV" ats-adoption/103_ats_candidate_interviews_VERIFY.sql)
RB101=rollbacks/101_ats_company_master_PROPOSED_rollback.sql
RB102=rollbacks/102_ats_rtr_policy_PROPOSED_rollback.sql
RB103=rollbacks/103_ats_candidate_interviews_PROPOSED_rollback.sql
[ $status = 0 ] && run_list "${DB}_g7" "${G4_BASE[@]}" "${G5_TAIL[@]}" "${G97_APPLY[@]}" "${G98_APPLY[@]}" \
         tests/ats_g101_pre_snapshot.sql "${G101_APPLY[@]}" tests/ats_company_master_test.sql \
         tests/ats_g102_pre_snapshot.sql "${G102_APPLY[@]}" tests/ats_rtr_policy_test.sql \
         tests/ats_g103_pre_snapshot.sql "${G103_APPLY[@]}" tests/ats_candidate_interviews_test.sql \
         REFUSE:$RB103 tests/ats_g103_cleanup.sql $RB103 tests/ats_g103_rollback_test.sql "$RB102" tests/ats_g102_rollback_test.sql REFUSE:$RB101
[ $status = 0 ] && run_list "${DB}_g7ro" "${G1_BASE[@]}" "${G1_APPLY[@]}" tests/ats_g99_pre_snapshot.sql "${G99_APPLY[@]}" "${G94_APPLY[@]}" "${G5_TAIL[@]}" \
         "${G97_APPLY[@]}" "${G98_APPLY[@]}" tests/ats_g101_pre_snapshot.sql "${G101_APPLY[@]}" tests/ats_g102_pre_snapshot.sql "${G102_APPLY[@]}" tests/ats_g103_pre_snapshot.sql "${G103_APPLY[@]}" \
         $RB103 tests/ats_g103_rollback_test.sql $RB102 tests/ats_g102_rollback_test.sql $RB101 tests/ats_g101_rollback_test.sql \
         "${G101_APPLY[@]}" "${G102_APPLY[@]}" "${G103_APPLY[@]}" $RB103 $RB102 $RB101
echo "transcripts: $OUT"
exit $status
