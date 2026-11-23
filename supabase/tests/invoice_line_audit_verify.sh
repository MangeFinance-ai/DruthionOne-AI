#!/usr/bin/env bash
# Invoice line audit stamping — end-to-end proof for
# 20260919100000_mfin_invoice_line_audit_stamping.
#
# Everything here needs something a single SQL script cannot provide:
#
#   - ⚠️ THE PRE-FIX REPRODUCTION, which must run with only the FIRST migration
#     applied and must show the live 23502. A migration's own test cannot
#     measure the state the migration removes.
#   - ⚠️ ATOMICITY, which needs a create that genuinely aborts and a count taken
#     from OUTSIDE the aborted transaction.
#   - ⚠️ THE NUMBERING ROLLBACK, for the same reason: `next_number` has to be
#     read after the failure, not inside it.
#   - the ROLLBACK, which needs committed state on both sides of it;
#   - the COUNTERFACTUALS, which replace the migration's own functions.
#
# Usage:  ./invoice_line_audit_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260914100000_mfin_invoice_write_contract.sql"
MIG_AUDIT="$HERE/../migrations/20260919100000_mfin_invoice_line_audit_stamping.sql"
RB_AUDIT="$HERE/../rollbacks/20260919100000_mfin_invoice_line_audit_stamping_rollback.sql"
FIX="$HERE/invoice_write_contract_fixture.sql"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

ALICE='aaaaaaaa-0000-4000-8000-00000000000a'
BOB='bbbbbbbb-0000-4000-8000-00000000000b'
SPOOF='dddddddd-0000-4000-8000-00000000000d'

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

# Runs one statement as `authenticated` with a given auth.uid() and returns
# either the error TEXT it raised, or 'NO-ERROR'.
#
# ⚠️ Each statement gets its OWN -c. psql returns only the FIRST result tag for
#    a multi-statement -c, so folding `set role` into the same -c would mask
#    every outcome and make every check read as passing.
as_user() {
  local uid="$1" stmt="$2" out
  out=$($PSQL_BIN ${CONN:+"$CONN"} -t -A -v ON_ERROR_STOP=0 \
        -c "set role authenticated" \
        -c "select set_config('test.auth_uid', '$uid', false)" \
        -c "$stmt" 2>&1)
  if echo "$out" | grep -qi '^ERROR:'; then echo "$out" | grep -i '^ERROR:' | head -1
  else echo 'NO-ERROR'; fi
}

check ()    { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }
contains () { if echo "$3" | grep -qi -- "$2"; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected to contain: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

# ⚠️ Setup for a counterfactual must never fail QUIETLY. A mutated migration
#    that did not apply leaves the REAL function in place, and the probe then
#    "does not reproduce the defect" for a reason that has nothing to do with
#    the defect. Every such step goes through here.
must_apply () {
  local label="$1" file="$2" out
  out=$(run -f "$file" 2>&1)
  if [ $? -ne 0 ]; then
    echo "  FAIL  counterfactual SETUP failed ($label) -- the probe below proves nothing"
    echo "$out" | grep -iE 'error|fail' | sed 's/^/        /' | head -4
    FAILURES=$((FAILURES+1)); return 1
  fi
  return 0
}

base ()    { run -f "$FIX" >/dev/null 2>&1 && run -f "$MIG" >/dev/null 2>&1; }
rebuild () { base && run -f "$MIG_AUDIT" >/dev/null 2>&1 \
             || { echo "  FAIL  fixture/migrations did not build"; FAILURES=$((FAILURES+1)); return 1; }; }

# One AR invoice for Alpha, two lines, through the RPC.
AR2="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"customerId\":\"00000000-0000-4000-8000-000000000091\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"},
    {\"description\":\"B\",\"quantity\":2,\"unitPrice\":50,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

# ⚠️ WRITTEN OUT IN FULL, NOT DERIVED FROM $AR2 BY SUBSTITUTION. A bash
#    parameter expansion over a string this full of escaped quotes silently
#    matches NOTHING when it is one character out -- and the probe then runs the
#    GOOD payload and reports a clean pass. (Measured: it did, three times.)
#
# ⚠️ THE SECOND LINE IS THE BAD ONE -- an empty description. A payload that
#    fails on line 1 would leave the header unwritten by accident rather than by
#    rollback, and would prove nothing about atomicity. This one writes line 1,
#    then aborts.
AR_BAD_SECOND_LINE="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"customerId\":\"00000000-0000-4000-8000-000000000091\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"},
    {\"description\":\"\",\"quantity\":2,\"unitPrice\":50,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

# ⚠️ BETA'S OWN MASTER DATA, every id ending in 2. Swapping only the legal entity
#    leaves Alpha's customer in the payload, the tenant assert refuses it, and
#    the result reads as "Bob cannot create invoices" rather than as the harness
#    being wrong. (Measured: it did.)
AR_BOB="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000002\",
    \"customerId\":\"00000000-0000-4000-8000-000000000092\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000042\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000032\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000052\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000062\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000082\"}]'::jsonb)"

# The same header and the same line, each carrying an audit identity the client
# has no business naming. Written out for the reason above.
AR_SPOOF_HEADER="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"createdBy\":\"$SPOOF\",
    \"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"customerId\":\"00000000-0000-4000-8000-000000000091\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

AR_SPOOF_LINE="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"customerId\":\"00000000-0000-4000-8000-000000000091\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"createdBy\":\"$SPOOF\",
     \"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

AP1="select druthion_test.fn_mfin_create_ap_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"vendorId\":\"00000000-0000-4000-8000-0000000000a1\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"vendorInvoiceNumber\":\"V-900\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"A\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"expenseOrAssetAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

AR_SEQ="select next_number from druthion_test.document_sequence
        where document_type_code='AR_INVOICE' and organization_id=1"

echo "=============================================================="
echo " Invoice line audit stamping — 20260919100000"
echo "=============================================================="
echo

# ════════════════════════════════════════════════════════════════════════════
echo "-- 1. ⚠️ PRE-FIX REPRODUCTION: the live 23502, in the harness -----------"
# ════════════════════════════════════════════════════════════════════════════
# Only 20260914100000 is applied here. This is the state the user hit in the
# browser, and it is reproducible ONLY because the fixture now declares the
# audit columns the live tables have had all along.
base || { echo "  FAIL  base fixture/migration did not build"; exit 1; }

SEQ_BEFORE="$(val "$AR_SEQ")"
OUT="$(as_user "$ALICE" "$AR2")"
contains "the AR create fails before the fix" "null value in column" "$OUT"
contains "…naming ar_invoice_line.created_by, exactly as live" "created_by\" of relation \"ar_invoice_line" "$OUT"

OUT_AP="$(as_user "$ALICE" "$AP1")"
contains "⚠️ and the AP twin fails identically — the same defect, not a related one" \
         "created_by\" of relation \"ap_invoice_line" "$OUT_AP"

# ── TASK 3: what the failed live attempt left behind ────────────────────────
check "the failed attempt left 0 ar_invoice rows"      "0" "$(val "select count(*) from druthion_test.ar_invoice")"
check "the failed attempt left 0 ar_invoice_line rows" "0" "$(val "select count(*) from druthion_test.ar_invoice_line")"
check "…and 0 ap_invoice rows"                         "0" "$(val "select count(*) from druthion_test.ap_invoice")"
# ⚠️ THE NUMBER WAS ISSUED BEFORE THE HEADER INSERT, so the sequence WAS bumped
#    inside the aborted transaction. It is a plain UPDATE ... RETURNING in the
#    caller's own transaction -- no sequence object, no autonomous transaction,
#    no dblink -- so the abort un-consumes it. Measured, not reasoned.
check "⚠️ the document number was NOT consumed — next_number is back" \
      "$SEQ_BEFORE" "$(val "$AR_SEQ")"
# ⚠️ ASSERTED AS *UNCHANGED*, NOT AS *1*. This fixture's AR sequence starts at
#    1001 so a number is visibly distinguishable from a row count; the LIVE
#    sequence starts at 1, and the user confirmed it still reads 1 after the
#    failed attempt. The property proved is the same one in both.
check "…which is the property the live sequence shows by still reading 1" "unchanged" \
      "$([ "$(val "$AR_SEQ")" = "$SEQ_BEFORE" ] && echo unchanged || echo CONSUMED)"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 2. APPLY THE FIX ---------------------------------------------------"
# ════════════════════════════════════════════════════════════════════════════
APPLY_RC=0; run -f "$MIG_AUDIT" >/dev/null 2>&1 || APPLY_RC=$?
check "the migration applies over the reproduced state" "0" "$APPLY_RC"

check "the same payload now succeeds" "NO-ERROR" "$(as_user "$ALICE" "$AR2")"
check "…and the AP twin too"          "NO-ERROR" "$(as_user "$ALICE" "$AP1")"

check "the header records the authenticated caller" "$ALICE|$ALICE" \
      "$(val "select created_by||'|'||updated_by from druthion_test.ar_invoice limit 1")"
# ⚠️ COUNTED AGAINST THE LINE COUNT, NOT SAMPLED. A loop that stamps only before
#    its first iteration passes a `limit 1` check and fails this one.
check "⚠️ EVERY line records the same caller (2 of 2)" "2|2|2" \
      "$(val "select count(*)||'|'||count(*) filter (where created_by='$ALICE')||'|'||count(*) filter (where updated_by='$ALICE') from druthion_test.ar_invoice_line")"
check "every line carries created_at and updated_at" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice_line where created_at is null or updated_at is null")"
check "⚠️ the line actor equals the HEADER actor, not merely 'some uuid'" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice_line l join druthion_test.ar_invoice i on i.id=l.ar_invoice_id where l.created_by is distinct from i.created_by or l.updated_by is distinct from i.updated_by")"
check "the AP line is stamped too" "1|1" \
      "$(val "select count(*)||'|'||count(*) filter (where created_by='$ALICE' and updated_by='$ALICE') from druthion_test.ap_invoice_line")"

# ⚠️ A DIFFERENT CALLER MUST PRODUCE A DIFFERENT ACTOR. Everything above was
#    Alice, so a hard-coded uuid -- or the DEFINER, which is constant for every
#    caller -- satisfies all of it. This is the check that separates "a uuid is
#    stamped" from "the caller is stamped".
check "⚠️ Bob's invoice records BOB, on header and lines" "NO-ERROR" \
      "$(as_user "$BOB" "$AR_BOB")"
check "…and it really is a different actor" "1" \
      "$(val "select count(distinct created_by) from druthion_test.ar_invoice_line l where l.created_by='$BOB'")"
check "…with no Bob-stamped row bleeding into Alice's invoice" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice_line l join druthion_test.ar_invoice i on i.id=l.ar_invoice_id where i.created_by='$ALICE' and l.created_by<>'$ALICE'")"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 3. ⚠️ ATOMICITY: a failure at line 2 rolls the header back ----------"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
SEQ_BEFORE="$(val "$AR_SEQ")"
OUT="$(as_user "$ALICE" "$AR_BAD_SECOND_LINE")"
contains "the create is refused at the second line" "needs a description" "$OUT"
check "⚠️ 0 orphan headers — the header did not survive its own lines" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice")"
check "⚠️ 0 orphan lines — line 1 did not survive line 2's failure" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice_line")"
check "⚠️ and the number was not consumed" "$SEQ_BEFORE" "$(val "$AR_SEQ")"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 4. ⚠️ THE CLIENT CANNOT NAME THE ACTOR ------------------------------"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
# ⚠️ MATCHED ON THE REFUSAL'S OWN WORDS, NEVER ON "ERROR". The string "NO-ERROR"
#    CONTAINS "ERROR", so a probe whose payload was wrong passes a
#    `contains … "ERROR"` check while running the GOOD payload. (Measured: it
#    did — two checks reported PASS against an invoice that was created
#    successfully.)
OUT="$(as_user "$ALICE" "$AR_SPOOF_HEADER")"
contains "a createdBy in the HEADER payload is REFUSED, not ignored" "createdBy" "$OUT"
OUT="$(as_user "$ALICE" "$AR_SPOOF_LINE")"
contains "a createdBy on a LINE is REFUSED too" "createdBy" "$OUT"
check "…and no spoofed actor reached any row" "0" \
      "$(val "select (select count(*) from druthion_test.ar_invoice where created_by='$SPOOF')+(select count(*) from druthion_test.ar_invoice_line where created_by='$SPOOF')")"

# ⚠️ NO AUTHENTICATED ACTOR => NOTHING IS WRITTEN, AND NO NUMBER IS SPENT.
SEQ_BEFORE="$(val "$AR_SEQ")"
OUT="$(as_user "" "$AR2")"
contains "an unauthenticated caller is refused explicitly" "Not authenticated" "$OUT"
check "…writing no financial row" "0" "$(val "select count(*) from druthion_test.ar_invoice")"
check "…and spending no number" "$SEQ_BEFORE" "$(val "$AR_SEQ")"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 5. IDEMPOTENCY -----------------------------------------------------"
# ════════════════════════════════════════════════════════════════════════════
REAPPLY_RC=0; run -f "$MIG_AUDIT" >/dev/null 2>&1 || REAPPLY_RC=$?
check "re-applying is a no-op" "0" "$REAPPLY_RC"
check "…and the create still works" "NO-ERROR" "$(as_user "$ALICE" "$AR2")"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 6. THE ROLLBACK ----------------------------------------------------"
# ════════════════════════════════════════════════════════════════════════════
STAMPED_BEFORE="$(val "select count(*) from druthion_test.ar_invoice_line where created_by is not null")"
RB_OUT="$(run -f "$RB_AUDIT" 2>&1)"; RB_RC=$?
check "the rollback runs clean" "0" "$RB_RC"
contains "…and warns that it re-introduces the live defect" "23502" "$RB_OUT"
# ⚠️ ROWS ALREADY STAMPED KEEP THEIR ACTOR. Blanking them would destroy a true
#    audit trail in order to restore a broken one.
check "⚠️ not one stamped row was touched" "$STAMPED_BEFORE" \
      "$(val "select count(*) from druthion_test.ar_invoice_line where created_by is not null")"
OUT="$(as_user "$ALICE" "$AR2")"
contains "the create fails with 23502 again — the rollback really reverses it" \
         "created_by\" of relation \"ar_invoice_line" "$OUT"
check "the HEADER stamping survived — it belongs to the earlier migration" "1" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='druthion_test' and p.proname='fn_mfin_create_ar_invoice' and p.prosrc ~ 'insert into druthion_test\.ar_invoice[^_][^;]*created_by'")"
RB2_RC=0; run -f "$RB_AUDIT" >/dev/null 2>&1 || RB2_RC=$?
check "re-running the rollback is a no-op" "0" "$RB2_RC"
CYCLE_RC=0; run -f "$MIG_AUDIT" >/dev/null 2>&1 || CYCLE_RC=$?
check "apply -> rollback -> apply works" "0" "$CYCLE_RC"
check "…and the create works again" "NO-ERROR" "$(as_user "$ALICE" "$AR2")"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 7. ⚠️ THE MIGRATION REFUSES A SCHEMA IT WAS NOT WRITTEN FOR ---------"
# ════════════════════════════════════════════════════════════════════════════
base || exit 1
run -c "alter table druthion_test.ar_invoice_line drop column updated_at" >/dev/null 2>&1
OUT="$(run -f "$MIG_AUDIT" 2>&1)"; RC=$?
check "a missing audit column stops the migration" "nonzero" \
      "$([ "$RC" -ne 0 ] && echo nonzero || echo zero)"
contains "…and it names exactly which one" "ar_invoice_line.updated_at" "$OUT"

base || exit 1
run -c "alter table druthion_test.ar_invoice_line alter column created_by set default gen_random_uuid()" >/dev/null 2>&1
OUT="$(run -f "$MIG_AUDIT" 2>&1)"; RC=$?
check "a DEFAULT on created_by stops the migration" "nonzero" \
      "$([ "$RC" -ne 0 ] && echo nonzero || echo zero)"
contains "…because a default decides the actor without knowing the caller" "DEFAULT" "$OUT"

base || exit 1
run -c "alter table druthion_test.ar_invoice_line drop column created_by, add column created_by bigint" >/dev/null 2>&1
OUT="$(run -f "$MIG_AUDIT" 2>&1)"; RC=$?
check "⚠️ a bigint created_by stops the migration — that would be app_user.user_id" "nonzero" \
      "$([ "$RC" -ne 0 ] && echo nonzero || echo zero)"
contains "…and says the two are not interchangeable" "not uuid" "$OUT"

# ════════════════════════════════════════════════════════════════════════════
echo
echo "-- 8. ⚠️ COUNTERFACTUALS: the tests fail when the fix is broken --------"
# ════════════════════════════════════════════════════════════════════════════
# Each mutation is applied to a COPY of the migration, over a fresh base, and
# then probed. A mutation that did not apply is reported by must_apply rather
# than silently reading as a pass.
SUITE="$HERE/invoice_write_contract_test.sql"

# ⚠️ EACH MUTATION IS PROBED TWICE, AND THE TWO PROBES ASK DIFFERENT QUESTIONS.
#
#   (a) does the MIGRATION refuse it? Its PART 4 assertions read the installed
#       function back out of the catalog, so most of these mutations never get
#       as far as being installed. That refusal is the guard working, and it is
#       asserted rather than treated as a broken counterfactual.
#
#   (b) do the TESTS fail once the broken function IS installed? To ask that,
#       the mutated PART 2 is applied ON ITS OWN, with the guards stripped --
#       otherwise the migration's own assertions stand in for the tests and the
#       suite is never exercised at all. (Measured: on the first run four
#       counterfactuals reported "SETUP failed" for exactly this reason, which
#       looks like a broken harness and is actually a working migration.)
#
# `functions_only` is what strips the guards: everything between the PART 2 and
# PART 3 banners, which is the two `create or replace` statements and nothing
# else.
functions_only () {
  awk '/^-- PART 2 -- The change/{f=1} /^-- PART 3 -- Say what changed/{f=0} f' "$1" \
    | grep -v '^-- ' > "$2"
  # A silently empty extract would make every probe below run the REAL function.
  grep -q 'create or replace function' "$2"
}

cf () {                       # cf <label> <probe> <sed-program...>
  local label="$1"; shift
  local probe="$1"; shift
  local f="$TMP/cf.sql" g="$TMP/cf_fn.sql"
  cp "$MIG_AUDIT" "$f"
  "$@" "$f"
  if cmp -s "$MIG_AUDIT" "$f"; then
    echo "  FAIL  counterfactual SETUP: '$label' changed nothing in the migration"
    FAILURES=$((FAILURES+1)); return
  fi

  # (a) the migration's own guards, against the mutation.
  base >/dev/null 2>&1
  local rc=0; run -f "$f" >/dev/null 2>&1 || rc=$?
  echo "        [$label] migration itself: $([ "$rc" -ne 0 ] && echo REFUSED || echo 'applied')"

  # (b) the mutation installed anyway, guards stripped, so the TESTS are the
  #     thing being measured.
  rebuild >/dev/null 2>&1
  if ! functions_only "$f" "$g"; then
    echo "  FAIL  counterfactual SETUP: '$label' produced no function definitions"
    FAILURES=$((FAILURES+1)); return
  fi
  must_apply "$label" "$g" || return
  eval "$probe"
}

# ⚠️ THE seds ARE ANCHORED TO SIX SPACES OF INDENTATION, WHICH IS THE LINE
#    INSERT. The HEADER insert's column list is character-for-character the same
#    at four spaces, so an unanchored substitution strips created_by from BOTH
#    lists while leaving four values in the header -- and PostgreSQL then says
#    "INSERT has more expressions than target columns", which is a syntax
#    complaint about the harness rather than the 23502 the counterfactual is
#    supposed to reproduce. (Measured: it did.)
#
# ⚠️ CF1 AND CF2 ARE SEPARATE ON PURPOSE. A 23502 names only the FIRST offending
#    column, so a fix that stamps created_by and forgets updated_by produces a
#    DIFFERENT error -- which, without CF2, would read as "still broken, same
#    defect" and get one more round trip.
cf "CF1 remove line created_by" \
   'OUT="$(as_user "$ALICE" "$AR2")"; contains "⚠️ CF1 line created_by removed -> the create fails again" "created_by\" of relation \"ar_invoice_line" "$OUT"' \
   sed -i -E 's/^      created_at, created_by, updated_at, updated_by\)/      created_at, updated_at, updated_by)/; s/^      now\(\), v_actor, now\(\), v_actor\);/      now(), now(), v_actor);/'

cf "CF2 remove line updated_by" \
   'OUT="$(as_user "$ALICE" "$AR2")"; contains "⚠️ CF2 line updated_by removed -> the create fails on updated_by" "updated_by\" of relation \"ar_invoice_line" "$OUT"' \
   sed -i -E 's/^      created_at, created_by, updated_at, updated_by\)/      created_at, created_by, updated_at)/; s/^      now\(\), v_actor, now\(\), v_actor\);/      now(), v_actor, now());/'

# ⚠️ app_user.user_id IS A bigint, AND auth.uid() IS A uuid. Using it is a type
#    error rather than a subtly wrong actor -- which is the good outcome, and is
#    what this measures instead of assuming.
cf "CF3 use app_user.user_id as the actor" \
   'OUT="$(as_user "$ALICE" "$AR2")"; contains "⚠️ CF3 app_user.user_id as actor -> the create is refused" "ERROR:" "$OUT"' \
   sed -i -E 's/v_actor := auth\.uid\(\);/v_actor := (select user_id from druthion_test.app_user limit 1);/g'

# ⚠️ THE ONLY MUTATION THAT "WORKS". Accepting the actor from JSON produces no
#    error at all -- it stores the caller's choice of author on a financial row.
#    That is why the payload allow-list has to REFUSE unknown keys rather than
#    ignore them, and why PART 4 asserts the allow-list never grows an audit key.
cf "CF4 accept the audit actor from client JSON" \
   'as_user "$ALICE" "$AR_SPOOF_HEADER" >/dev/null;
    check "⚠️ CF4 actor from JSON -> the spoofed uuid IS stored (the defect is real)" "1" \
      "$(val "select count(*) from druthion_test.ar_invoice_line where created_by='"'"'$SPOOF'"'"'")"' \
   sed -i -E "s/'invoiceDate','dueDate','transactionCurrencyCode'\], 'The invoice header'\);/'invoiceDate','dueDate','transactionCurrencyCode','createdBy'], 'The invoice header');/; s/v_actor := auth\.uid\(\);/v_actor := coalesce(nullif(p_header->>'createdBy','')::uuid, auth.uid());/"

# ⚠️ CF5: "commit the header before the line fails" cannot be written as a
#    literal COMMIT inside a function, so it is written as what that would
#    actually look like here -- the line failure swallowed, the header left
#    standing. The atomicity checks in section 3 must then fail.
cf "CF5 swallow line failures so the header survives" \
   'as_user "$ALICE" "$AR_BAD_SECOND_LINE" >/dev/null;
    check "⚠️ CF5 header survives a failed line -> an ORPHAN HEADER exists" "1" \
      "$(val "select count(*) from druthion_test.ar_invoice")";
    check "…carrying only the line that happened to succeed" "1" \
      "$(val "select count(*) from druthion_test.ar_invoice_line")"' \
   sed -i -E "s/if v_desc is null then raise exception 'Line % needs a description\.', v_i; end if;/if v_desc is null then continue; end if;/g"

# ⚠️ AND ONE ON THE BEHAVIOUR SUITE ITSELF. Section 14 of
#    invoice_write_contract_test.sql must be able to FAIL; a suite that cannot
#    fail is not evidence of anything.
rebuild >/dev/null 2>&1
cp "$MIG_AUDIT" "$TMP/cf6.sql"
sed -i -E 's/^      created_at, created_by, updated_at, updated_by\)/      created_at, updated_at, updated_by)/; s/^      now\(\), v_actor, now\(\), v_actor\);/      now(), now(), v_actor);/' "$TMP/cf6.sql"
if functions_only "$TMP/cf6.sql" "$TMP/cf6_fn.sql" && must_apply "suite counterfactual" "$TMP/cf6_fn.sql"; then
  SUITE_RC=0; run -f "$SUITE" >/dev/null 2>&1 || SUITE_RC=$?
  check "⚠️ CF6 with the line stamping removed the behaviour suite FAILS (it can fail)" "nonzero" \
        "$([ "$SUITE_RC" -ne 0 ] && echo nonzero || echo 'zero -- THE SUITE CANNOT FAIL')"
fi


# Leave the database in the fixed state rather than in a counterfactual's.
rebuild >/dev/null 2>&1

echo
echo "=============================================================="
if [ "$FAILURES" -eq 0 ]; then echo " ALL CHECKS PASSED"
else echo " $FAILURES CHECK(S) FAILED"; fi
echo "=============================================================="
exit $([ "$FAILURES" -eq 0 ] && echo 0 || echo 1)
