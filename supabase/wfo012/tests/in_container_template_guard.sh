#!/usr/bin/env bash
# Runs INSIDE the throwaway container started by run_template_guard_test.sh.
set -euo pipefail
initdb -D /tmp/d -A trust >/dev/null
pg_ctl -D /tmp/d -o "-k /tmp -c listen_addresses=" -l /tmp/log -w start >/dev/null
P() { psql -X -q -v ON_ERROR_STOP=1 -h /tmp -U postgres -d postgres "$@"; }
P -f /wfo/tests/00_fixture.sql
P -f /wfo/01_wfo_document_type.sql
P -f /wfo/03_wfo_process_template.sql && echo "PASS 03 loads"
P -f /wfo/tests/20_template_guard.sql
