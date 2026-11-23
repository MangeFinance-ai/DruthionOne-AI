#!/usr/bin/env python3
"""Machine-generated dependency inventory for the decommissioning of admin.app_user (READ-ONLY).

  python3 supabase/audits/app_user_dependency_inventory.py [out.md]      (needs the Supabase CLI linked to the project; only SELECTs are sent)

Re-run it at Stage 9 (quarantine) and again in the final-drop preflight: the final migration is allowed only when every runtime section is empty.
pg_depend alone is NOT enough -- PL/pgSQL and dynamic SQL reference tables only in function SOURCE, so this scans pg_proc.prosrc as well as
pg_policies, views, triggers, foreign keys, column defaults, the frontend, the Edge Functions and the tests.
Historical migrations are counted, never rewritten.
"""
import json, re, subprocess, sys, pathlib, datetime
ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / 'docs' / 'APP-USER-DECOMMISSION-INVENTORY.md'

def q(sql):
    r = subprocess.run(['supabase', 'db', 'query', '--linked', '-o', 'json', sql], capture_output=True, text=True, cwd=ROOT)
    o = r.stdout
    try: return json.loads(o[o.index('{'):o.rindex('}') + 1])['rows']
    except Exception: sys.exit('query failed: ' + (r.stdout + r.stderr)[-300:])

TOK = r"app_user|fn_caller_user_id|fn_legacy_user_id_for|fn_is_active_app_user|app_user_id|fn_user_holds_admin_role\(p_user_id"
SYS = "('pg_catalog','information_schema','extensions','auth','storage','realtime','vault','graphql','graphql_public','pgsodium','supabase_functions','net','cron')"
fk = q("select conrelid::regclass::text tbl, a.attname col, c.confdeltype del from pg_constraint c join pg_attribute a on a.attrelid=c.conrelid and a.attnum=c.conkey[1] where c.contype='f' and c.confrelid='admin.app_user'::regclass order by 1,2")
fn = q(f"""select n.nspname sch, p.proname, pg_get_function_identity_arguments(p.oid) args, p.prosrc ~* 'execute' dyn,
  p.prosrc ~* 'admin\\.app_user|from app_user|join app_user|update app_user|insert into app_user' a, p.prosrc ~* 'fn_caller_user_id' c, p.prosrc ~* 'fn_legacy_user_id_for' l,
  p.prosrc ~* 'fn_is_active_app_user' i, p.prosrc ~* 'app_user_id' u, has_function_privilege('authenticated',p.oid,'execute') b
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname not in {SYS} and p.prosrc ~ '{TOK}' order by 1,2""")
pol = q(f"select schemaname sch, tablename tbl, policyname pol from pg_policies where coalesce(qual,'')||coalesce(with_check,'') ~ '{TOK}' order by 1,2,3")
view = q(f"select schemaname sch, viewname name from pg_views where definition ~ '{TOK}' union all select schemaname, matviewname from pg_matviews where definition ~ '{TOK}'")
trg = q("select c.relnamespace::regnamespace::text sch, c.relname tbl, t.tgname from pg_trigger t join pg_class c on c.oid=t.tgrelid join pg_proc p on p.oid=t.tgfoid where not t.tgisinternal and (p.prosrc ~* 'app_user|fn_caller_user_id|fn_legacy_user_id_for' or c.oid='admin.app_user'::regclass) order by 1,2")
cols = q("select table_schema sch, table_name tbl, column_name col from information_schema.columns where table_schema in ('admin','wfo','mfin','app_audit','public') and (column_name in ('user_id','app_user_id') or column_name ~ '(_by|_by_user_id|actor_user_id|target_user_id|requested_by|approved_by|manager_user_id)$') and data_type in ('bigint','integer') order by 1,2,3")
deflt = q("select table_schema sch, table_name tbl, column_name col from information_schema.columns where column_default ~* 'fn_caller_user_id|fn_legacy_user_id_for|app_user' and table_schema not in ('pg_catalog','information_schema')")
rows = q("select (select count(*) from admin.app_user) n, (select count(*) from admin.app_user where auth_user_id is null) no_uuid")[0]

def grep(pattern, *paths, tests=None):
    out = []
    for p in paths:
        for f in sorted((ROOT / p).rglob('*')):
            if not f.is_file() or f.suffix not in ('.ts', '.tsx', '.sql', '.mjs', '.sh', '.py') or 'node_modules' in f.parts: continue
            is_test = bool(re.search(r'\.test\.|/tests/|/rehearsal/', str(f)))
            if tests is not None and is_test != tests: continue
            if re.search(pattern, f.read_text(errors='ignore')): out.append(str(f.relative_to(ROOT)))
    return out
PAT = r"app_user|AppUser|getAppUserByAuthId|\.user_id\b|\buser_id:|appUserId|app_user_id"
src_rt = grep(PAT, 'src', tests=False); src_t = grep(PAT, 'src', tests=True)
edge_rt = grep(PAT, 'supabase/functions', tests=False); edge_t = grep(PAT, 'supabase/functions', tests=True)
sql_tests = grep(r'app_user', 'supabase/tests', 'supabase/rehearsal')
hist = len([f for f in (ROOT / 'supabase/migrations').glob('*.sql') if 'app_user' in f.read_text(errors='ignore')])

def classify(r):
    n = r['proname']
    if n in ('fn_is_active_app_user', 'fn_mfin_is_active_app_user', 'fn_caller_user_id', 'fn_legacy_user_id_for', 'fn_auth_user_is_active', 'fn_user_holds_admin_role',
             'fn_switch_organization', 'fn_switch_application', 'fn_record_login_event', 'fn_record_logout_event', 'fn_record_activity_ping', 'fn_update_own_profile',
             'fn_has_any_interface_privilege', 'fn_is_valid_user_organization', 'fn_is_valid_user_role_assignment', 'fn_mfin_privileged_orgs'):
        return 'Runtime blocker (login, session or active-account predicate)'
    if re.search(r'app_user|user_creation_request|eligible_app_users|link_employee_login|hire_employee|signup_register|complete_organization_onboarding|login_profile', n):
        return 'Requires replacement (the app_user-shaped provisioning workflow)'
    if re.search(r'assign|remove_access|role|effective|authority|can_|has_|is_valid|grant|materialize|sync|provision|membership|impersonation|employee_access|onboard|organization', n):
        return 'Authorization dependency'
    if re.search(r'stamp_audit|_guard|record_status_history|record_history|assert_identity|validate_primary|protect_', n):
        return 'Compatibility / audit-only (actor stamping)'
    return 'Authorization dependency'

groups = {}
for r in fn: groups.setdefault(classify(r), []).append(r)
actor = [f for f in fk if re.search(r'(_by|actor|target|requested|approved|rejected|provisioned|manager|changed|designated|removed|verified|submitted|reviewed|completed|initiator)', f['col'])]
keyfk = [f for f in fk if f not in actor]
fmt = lambda r: f"{r['sch']}.{r['proname']}({r['args']})" + (' [dynamic SQL]' if r['dyn'] else '') + (' [browser-callable]' if r['b'] else '')

L = [f"# admin.app_user dependency inventory", '',
     f"Generated {datetime.date.today()} by `supabase/audits/app_user_dependency_inventory.py` against the linked project. **Read-only.** `admin.app_user`: {rows['n']} rows, {rows['no_uuid']} without `auth_user_id`.", '',
     "| Surface | Count |", "|---|---|",
     f"| Foreign keys onto `admin.app_user(user_id)` | {len(fk)} ({len(keyfk)} identity-key, {len(actor)} actor/audit) |",
     f"| Functions whose SOURCE references app_user / legacy-id helpers | {len(fn)} ({sum(1 for r in fn if r['b'])} callable by `authenticated`, {sum(1 for r in fn if r['dyn'])} using dynamic SQL) |",
     f"| RLS policies referencing them | {len(pol)} |", f"| Views / materialized views | {len(view)} |", f"| Triggers (on app_user or calling a referencing function) | {len(trg)} |",
     f"| Numeric user/actor columns in admin, wfo, mfin, app_audit, public | {len(cols)} |", f"| Column defaults calling a legacy helper | {len(deflt)} |",
     f"| Frontend source files (non-test) | {len(src_rt)} |", f"| Frontend test files | {len(src_t)} |", f"| Edge Functions (non-test) | {len(edge_rt)} |", f"| Edge Function tests | {len(edge_t)} |",
     f"| SQL test / rehearsal files | {len(sql_tests)} |", f"| Historical migration files mentioning app_user (not rewritten) | {hist} |", '']
for title in ['Runtime blocker (login, session or active-account predicate)', 'Authorization dependency', 'Requires replacement (the app_user-shaped provisioning workflow)', 'Compatibility / audit-only (actor stamping)']:
    L += [f"## {title} — functions ({len(groups.get(title, []))})", ''] + [f"- `{fmt(r)}`" for r in groups.get(title, [])] + ['']
L += [f"## Runtime blocker — RLS policies ({len(pol)})", ''] + [f"- `{p['sch']}.{p['tbl']}` — {p['pol']}" for p in pol] + ['']
L += [f"## Runtime blocker — views ({len(view)})", ''] + [f"- `{v['sch']}.{v['name']}`" for v in view] + ['']
L += [f"## Triggers ({len(trg)})", ''] + [f"- `{t['sch']}.{t['tbl']}` — {t['tgname']}" for t in trg] + ['']
L += [f"## Foreign keys — identity keys ({len(keyfk)}) — must be replaced by auth_user_id before the table can go", ''] + [f"- `{f['tbl']}.{f['col']}`" for f in keyfk] + ['']
L += [f"## Foreign keys — actor / audit columns ({len(actor)}) — need UUID equivalents (Stage 1) before the numeric columns are dropped", ''] + [f"- `{f['tbl']}.{f['col']}` (ON DELETE {dict(a='NO ACTION',r='RESTRICT',c='CASCADE',n='SET NULL',d='SET DEFAULT').get(f['del'], f['del'])})" for f in actor] + ['']
nofk = [c for c in cols if f"{c['sch']}.{c['tbl']}" not in {f['tbl'] for f in fk} or not any(f['tbl'].endswith(c['tbl']) and f['col'] == c['col'] for f in fk)]
L += [f"## Numeric user/actor columns WITHOUT a foreign key to app_user ({len(nofk)}) — still legacy ids, still need UUID equivalents", ''] + [f"- `{c['sch']}.{c['tbl']}.{c['col']}`" for c in nofk] + ['']
L += [f"## Frontend source files ({len(src_rt)})", ''] + [f"- {f}" for f in src_rt] + ['', f"## Edge Functions ({len(edge_rt)})", ''] + [f"- {f}" for f in edge_rt] + ['']
L += ["## Safe to remove / historical", '', f"- {hist} historical migration files mention `app_user`; they are history and are not rewritten.",
      f"- {len(src_t)} frontend tests, {len(edge_t)} Edge Function tests and {len(sql_tests)} SQL test/rehearsal files will be rewritten together with the code they cover.", '']
OUT.write_text('\n'.join(L))
print('wrote', OUT, 'runtime-blocker fns:', len(groups.get('Runtime blocker (login, session or active-account predicate)', [])))
