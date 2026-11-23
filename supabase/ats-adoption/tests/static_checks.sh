#!/usr/bin/env bash
# Grep-based checks for the payroll build (no database). Run from the repo root: bash supabase/ats-adoption/tests/static_checks.sh
set -u
fail=0
bad() { echo "FAIL: $*"; fail=1; }
A=supabase/ats-adoption

# Granted functions only: files 13 and 20 define them; helpers are revoked from authenticated and are skipped.
for f in 13_payroll_stage2_functions_PROPOSED.sql 20_payslip_download_PROPOSED.sql; do
  p="$A/$f"
  python3 - "$p" <<'PY' || fail=1
import re, sys
s = open(sys.argv[1]).read()
ok = True
for m in re.finditer(r'CREATE OR REPLACE FUNCTION (wfo\.\w+)\((.*?)\)\s*RETURNS.*?\$function\$(.*?)\$function\$;', s, re.S):
    name, body = m.group(1), m.group(3)
    head = s[m.start():m.start() + 600]
    granted = re.search(r'GRANT EXECUTE ON FUNCTION ' + re.escape(name) + r'\(', s) is not None
    if 'SECURITY DEFINER' not in head or 'SET search_path' not in head:
        print(f'FAIL: {name} lacks SECURITY DEFINER or a fixed search_path'); ok = False
    if not re.search(r'REVOKE ALL ON FUNCTION ' + re.escape(name) + r'\(.*?FROM PUBLIC, anon', s):
        print(f'FAIL: {name} lacks REVOKE FROM PUBLIC, anon'); ok = False
    if granted:
        if 'fn_session_must_change_password' not in body or 'fn_caller_organization_id' not in body:
            print(f'FAIL: granted function {name} lacks the password-change or organization check'); ok = False
sys.exit(0 if ok else 1)
PY
done

for n in 12_payroll_stage1_interface_registration 13_payroll_stage2_functions 16_payroll_export_privilege 19_payroll_template_preset 20_payslip_download; do
  p="$A/${n}_PROPOSED.sql"
  [ -f "$p" ] || { bad "$p missing"; continue; }
  grep -qi '^begin;' "$p" || bad "$p has no begin"
  grep -qi '^commit;' "$p" || bad "$p has no commit"
  grep -q 'postcheck' "$p" || bad "$p has no postcheck"
  grep -q "notify pgrst" "$p" || bad "$p has no notify pgrst"
  [ -f "$A/rollbacks/${n}_PROPOSED_rollback.sql" ] || bad "$n has no rollback"
done


# Files 24 and 26 (RBAC): every function is SECURITY DEFINER with a fixed search_path; one transaction; postcheck; notify; ledger row; rollback and VERIFY exist.
for n in 24_org_admin_full_access_REVIEW 26_org_admin_full_access_lock_REVIEW; do
  p="$A/${n}.sql"
  [ -f "$p" ] || { bad "$p missing"; continue; }
  grep -qi '^begin;' "$p" || bad "$p has no begin"
  grep -qi '^commit;' "$p" || bad "$p has no commit"
  grep -q 'postcheck' "$p" || bad "$p has no postcheck"
  grep -q "notify pgrst" "$p" || bad "$p has no notify pgrst"
  grep -q "schema_migrations" "$p" || bad "$p records no ledger row"
  [ -f "$A/rollbacks/${n}_rollback.sql" ] || bad "$n has no rollback"
  python3 - "$p" <<'PY' || fail=1
import re, sys
s = open(sys.argv[1]).read()
ok = True
for m in re.finditer(r'create or replace function (admin\.\w+)\(', s, re.I):
    head = s[m.start():m.start() + 900]
    head = head.split('$$')[0] if '$$' in head else head
    if 'security definer' not in head.lower() or 'set search_path' not in head.lower():
        print(f'FAIL: {m.group(1)} lacks SECURITY DEFINER or a fixed search_path'); ok = False
sys.exit(0 if ok else 1)
PY
done
[ -f "$A/24_org_admin_full_access_VERIFY.sql" ] || bad "24 VERIFY missing"
[ -f "$A/26_org_admin_full_access_lock_VERIFY.sql" ] || bad "26 VERIFY missing"

# Frontend: payroll code never reads a payroll table, no legal entity, no browser storage, invoices filtered, no 'older payslip' control.
PAYROLL_SRC="src/features/wfo src/features/mfin/screens/MonthlyPayrollScreen.tsx src/features/mfin/screens/PayslipDetailDrawer.tsx src/features/mfin/pages/AdminMonthlyPayrollPage.tsx"
nontest() { grep -rIl --include='*.ts' --include='*.tsx' "$1" $PAYROLL_SRC 2>/dev/null | grep -v '\.test\.' ; }
for t in wfo_payslip wfo_payroll_run wfo_payslip_earning wfo_payslip_deduction; do
  for f in $(grep -rIl --include='*.ts' --include='*.tsx' -E "dbFrom\(['\"]$t['\"]" $PAYROLL_SRC 2>/dev/null | grep -v '\.test\.'); do bad "$f reads $t directly"; done
done
for f in $(nontest legalEntityId); do bad "$f still uses legalEntityId"; done
for f in $(grep -rIl --include='*.ts' --include='*.tsx' -E "localStorage|sessionStorage" src/features/wfo/payslip src/features/mfin/screens/MonthlyPayrollScreen.tsx src/features/mfin/screens/PayslipDetailDrawer.tsx src/features/wfo/pages/MyPayslipsPage.tsx src/features/wfo/services/wfo-payroll.service.ts 2>/dev/null | grep -v '\.test\.'); do bad "$f uses browser storage"; done
for f in $(nontest "Request an older payslip"); do bad "$f has the 'Request an older payslip' text"; done
if grep -q "template_type" src/features/mfin/services/mfin-invoice-render.ts; then :; else echo "NOTE: listInvoiceTemplates has no INVOICE filter yet (add it in the same change that applies file 18)."; fi

[ $fail -eq 0 ] && echo "static checks passed" || exit 1
