#!/usr/bin/env bash
# Scratch-only REAL two-session race on ats.fn_release_quota (92) against the local ats-pg container. Never a real project.
# Usage: ATS_DB=<db with 73-79 + 90-93 loaded> bash run_release_quota.sh <tag 1-9>      (run_all.sh calls it with ${DB}_g1)
# Reuses setup.sql (fresh rows per tag: quota ...40 with quota_limit 2, consumed_count 1) and session.sql.
# S1 releases 1 and holds its transaction open for 4 s. S2 (another user, another psql process) starts 1 s later and
# releases 1 too: together 2 > consumed_count 1. Expected, and asserted below (exit 1 otherwise):
#   S1  OK, consumed 0
#   S2  blocks on the quota row lock until S1 commits (elapsed > 2 s), then re-reads consumed_count = 0 -> 55000
#   final: consumed_count 0, revision 2, exactly ONE QUOTA_RELEASED audit row
set -uo pipefail
cd "$(dirname "$0")"
C=${ATS_CONTAINER:-ats-pg}; DB=${ATS_DB:-ats_c}; T=${1:-7}
P="0000000c-0000-0000-0${T}00-0000000000"
U1=aaaaaaaa-0000-0000-0000-000000000001; U2=aaaaaaaa-0000-0000-0000-000000000004
stamp() { L="$1" perl -MTime::HiRes=time -ne '$|=1; printf "%.3f %s| %s", time, $ENV{L}, $_'; }
sess() { # label uid call sleep
  docker exec -i "$C" psql -U postgres -d "$DB" -X -A -v label="$1" -v uid="$2" -v call="$3" -v sleep="$4" < session.sql 2>&1 | stamp "$1"
}
docker exec -i "$C" psql -U postgres -d "$DB" -X -q -t -A -v ON_ERROR_STOP=1 -v tag="$T" < setup.sql || exit 1
CALL="select ats.fn_release_quota('${P}10','0000000a-0000-0000-0000-000000000001',1,'concurrent release')"
LOG=$(mktemp)
{ sess S1 $U1 "$CALL" 4 & sleep 1; sess S2 $U2 "$CALL" 0 & wait; } | tee "$LOG"
echo "---- final state (postgres) tag $T ----"
FINAL=$(docker exec -i "$C" psql -U postgres -d "$DB" -X -t -A -c \
  "select consumed_count || '/' || quota_limit || ' rev ' || revision || ' audit ' ||
          (select count(*) from ats.audit_event where entity_id = q.id and action = 'QUOTA_RELEASED')
     from ats.vendor_requisition_quota q where id = '${P}40'")
echo "quota ${P}40: $FINAL"
rc=0
grep -q 'S1| S1|OK ' "$LOG" || { echo "ASSERT FAILED: S1 did not succeed"; rc=1; }
grep -q 'S2| S2|ERROR SQLSTATE=55000 MESSAGE=Cannot release 1 when only 0' "$LOG" || { echo "ASSERT FAILED: S2 did not get 55000 on the re-read count"; rc=1; }
EL=$(grep 'S2| S2|after call' "$LOG" | sed -E 's/.*\|00:00:0?([0-9]+)\.[0-9]+$/\1/')
[ -n "$EL" ] && [ "$EL" -ge 2 ] 2>/dev/null || { echo "ASSERT FAILED: S2 did not block behind S1 (elapsed '${EL}' s)"; rc=1; }
[ "$FINAL" = "0/2 rev 2 audit 1" ] || { echo "ASSERT FAILED: final state '$FINAL' is not '0/2 rev 2 audit 1'"; rc=1; }
rm -f "$LOG"
[ $rc = 0 ] && echo "release_quota concurrency OK"
exit $rc
