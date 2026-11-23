#!/usr/bin/env bash
# Scratch-only two-session concurrency scenarios against the local ats-pg container (never a real project).
# Usage: ATS_DB=ats_c bash run_concurrency.sh <scenario a|b_seq|b_conc|c> <tag 1-9>
# The DB must already be loaded (e.g. ATS_DB=ats_c bash ../run_all.sh). Each tag builds a fresh row set.
set -uo pipefail
cd "$(dirname "$0")"
C=${ATS_CONTAINER:-ats-pg}; DB=${ATS_DB:-ats_c}; S=$1; T=$2
P="0000000c-0000-0000-0${T}00-0000000000"
U1=aaaaaaaa-0000-0000-0000-000000000001; U2=aaaaaaaa-0000-0000-0000-000000000004
KEY1="${T}1111111-1111-1111-1111-111111111111"; KEY2="${T}2222222-2222-2222-2222-222222222222"
stamp() { L="$1" perl -MTime::HiRes=time -ne '$|=1; printf "%.3f %s| %s", time, $ENV{L}, $_'; }
sess() { # label uid call sleep
  docker exec -i "$C" psql -U postgres -d "$DB" -X -A -v label="$1" -v uid="$2" -v call="$3" -v sleep="$4" < session.sql 2>&1 | stamp "$1"
}
docker exec -i "$C" psql -U postgres -d "$DB" -X -q -t -A -v ON_ERROR_STOP=1 -v tag="$T" < setup.sql || exit 1
send() { echo "select ats.fn_send_submission('$1',1,'$2')"; }
accept() { echo "select ats.fn_decide_offer('$1',1,'ACCEPTED')"; }
case "$S" in
  a)      sess S1 $U1 "$(send ${P}71 $KEY1)" 4 & sleep 1; sess S2 $U2 "$(send ${P}72 $KEY2)" 0 & wait;;
  b_seq)  sess S1 $U1 "$(send ${P}71 $KEY1)" 0; sess S2 $U2 "$(send ${P}71 $KEY1)" 0;;
  b_conc) sess S1 $U1 "$(send ${P}71 $KEY1)" 4 & sleep 1; sess S2 $U2 "$(send ${P}71 $KEY1)" 0 & wait;;
  c)      sess S1 $U1 "$(accept ${P}51)" 4 & sleep 1; sess S2 $U2 "$(accept ${P}52)" 0 & wait;;
  *) echo "unknown scenario $S"; exit 2;;
esac
echo "---- final state (postgres) tag $T ----"
docker exec -i "$C" psql -U postgres -d "$DB" -X -v tag="$T" < final_state.sql
