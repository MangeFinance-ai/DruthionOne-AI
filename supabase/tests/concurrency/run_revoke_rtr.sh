#!/usr/bin/env bash
# Scratch-only REAL two-session race on ats.fn_revoke_rtr (92) against the local ats-pg container. Never a real project.
# Usage: ATS_DB=<db with 73-79 + 92 loaded> bash run_revoke_rtr.sh <tag 1-9>      (run_all.sh calls it with ${DB}_g99, tag 8)
# Reuses setup.sql (fresh rows per tag) and session.sql; adds, as postgres, one unrevoked RTR ...80 on application ...31.
# S1 revokes it ('reason S1') and holds its transaction open for 4 s. S2 (another user, another psql process) starts
# 1 s later and revokes the SAME RTR ('reason S2'). Expected, and asserted below (exit 1 otherwise):
#   S1  OK, "replayed": false
#   S2  blocks on the application row lock until S1 commits (elapsed >= 2 s), then re-reads the RTR -> OK, "replayed": true
#   final: revoked_reason = 'reason S1' (S1 only), revoked_at set, exactly ONE RTR_REVOKED audit row for the RTR
set -uo pipefail
cd "$(dirname "$0")"
C=${ATS_CONTAINER:-ats-pg}; DB=${ATS_DB:-ats_c}; T=${1:-8}
P="0000000c-0000-0000-0${T}00-0000000000"
U1=aaaaaaaa-0000-0000-0000-000000000001; U2=aaaaaaaa-0000-0000-0000-000000000004
stamp() { L="$1" perl -MTime::HiRes=time -ne '$|=1; printf "%.3f %s| %s", time, $ENV{L}, $_'; }
sess() { # label uid call sleep
  docker exec -i "$C" psql -U postgres -d "$DB" -X -A -v label="$1" -v uid="$2" -v call="$3" -v sleep="$4" < session.sql 2>&1 | stamp "$1"
}
docker exec -i "$C" psql -U postgres -d "$DB" -X -q -t -A -v ON_ERROR_STOP=1 -v tag="$T" < setup.sql || exit 1
docker exec -i "$C" psql -U postgres -d "$DB" -X -q -t -A -v ON_ERROR_STOP=1 -c \
  "insert into ats.rtr_authorization (id, organization_id, application_id, consent_version, consent_text_sha256, signer_legal_name,
                                      signature_method, signed_at, evidence_sha256, correlation_id, recorded_by)
   values ('${P}80', 1, '${P}31', 'v1', repeat('a', 64), 'Conc One', 'TYPED_NAME', now(), repeat('b', 64), gen_random_uuid(), '$U1')" || exit 1
LOG=$(mktemp)
{ sess S1 $U1 "select ats.fn_revoke_rtr('${P}80','reason S1')" 4 & sleep 1; sess S2 $U2 "select ats.fn_revoke_rtr('${P}80','reason S2')" 0 & wait; } | tee "$LOG"
echo "---- final state (postgres) tag $T ----"
FINAL=$(docker exec -i "$C" psql -U postgres -d "$DB" -X -t -A -c \
  "select coalesce(revoked_reason, '-') || ' revoked ' || (revoked_at is not null) || ' audit ' ||
          (select count(*) from ats.audit_event where entity_id = r.id and action = 'RTR_REVOKED')
     from ats.rtr_authorization r where id = '${P}80'")
echo "rtr ${P}80: $FINAL"
rc=0
grep -q 'S1| S1|OK .*"replayed": false' "$LOG" || { echo "ASSERT FAILED: S1 did not revoke"; rc=1; }
grep -q 'S2| S2|OK .*"replayed": true' "$LOG" || { echo "ASSERT FAILED: S2 did not return replayed=true"; rc=1; }
EL=$(grep 'S2| S2|after call' "$LOG" | sed -E 's/.*\|00:00:0?([0-9]+)\.[0-9]+$/\1/')
[ -n "$EL" ] && [ "$EL" -ge 2 ] 2>/dev/null || { echo "ASSERT FAILED: S2 did not block behind S1 (elapsed '${EL}' s)"; rc=1; }
[ "$FINAL" = "reason S1 revoked true audit 1" ] || { echo "ASSERT FAILED: final state '$FINAL' is not 'reason S1 revoked true audit 1'"; rc=1; }
rm -f "$LOG"
[ $rc = 0 ] && echo "revoke_rtr concurrency OK"
exit $rc
