-- C14b-5 — rolled-back test of migration completion, sign-off, the locks and reopening.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-5 must be applied. The primary book must have no migration run yet and an OPEN period covering
-- today (else STOPPED, nothing done). Three people are chosen:
--   COMMITTER  imports opening invoices and bills in the run. Needs IMPORT on MFIN_ADM_IMPORT, the customer, vendor and
--              both invoice screens, and CREATE on both invoice screens; one who also holds APPROVE on Import is preferred
--              (only then is "a committer cannot sign off differences" exercised). OWNER/ACCOUNTANT/CONTROLLER rank first,
--              else MFIN_ADMIN, and the message says which was skipped and why.
--   SIGNER     another user with APPROVE on Import (a CONTROLLER first, else FINAD, else MFIN_ADMIN). If nobody usable
--              exists — org 221 has only Riley, and its CONTROLLER has a password change pending — a SECOND USER is created
--              inside this rolled-back test as a copy of the committer (auth.users, admin.user_context,
--              user_organization, and the committer's user_role rows in this organization that production's own rule —
--              admin.fn_is_valid_user_role_assignment, behind trg_validate_user_role_assignment — accepts for the copy;
--              columns read from the catalog) and rolled back with everything else. If the copy cannot be made, the
--              different-signer steps are reported as not exercised, with the condition that failed.
--   NO-APPROVE a usable OWNER or ACCOUNTANT (IMPORT, no APPROVE), to show differences cannot be signed by them; optional.
-- STEP 2: the committer starts a run (cut-over today), types totals with AR deliberately wrong (999), maps old AR/AP
-- codes, sets the source trial balance, and commits a customer, a vendor, an opening invoice (30) and an opening bill (30)
-- in the run. With differences: completion without APPROVE refused; by the committer refused; by the signer without a
-- note refused; by the signer with a note COMPLETED. While completed: staging into the run refused; an opening invoice
-- outside the run refused by the lock; reversal of an opening journal refused (if the book has one). Reopen without a
-- reason refused; with a reason REOPENED; then an opening invoice and bill commit in the run again (lock lifted). The
-- typed totals are corrected; if the book had no other activity the Compare is now exactly 0.00 and the run is completed WITHOUT a note by
-- an IMPORT holder (the no-APPROVE user if there is one, else the committer) — otherwise that step is reported as not
-- exercised.
--   ERROR: C14b-5 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-5 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-5 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b5t.target', 'ZAPPOS', true);

create function pg_temp.c14b5t_usable(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ADM_IMPORT'], 'READ') then return 'no READ on MFIN_ADM_IMPORT'; end if;
  return null;
end $$;

create function pg_temp.c14b5t_has(p_uid uuid, p_org bigint, p_codes text[], p_priv text)
returns boolean
language plpgsql
as $$
declare c text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  foreach c in array p_codes loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], p_priv) then return false; end if;
  end loop;
  return true;
end $$;

-- Copy one user's rows to a new user id, so a rolled-back second signer exists. Production's identity tables only —
-- what the session checks read (admin.fn_session_account_usable / fn_auth_account_usable: auth.users;
-- admin.fn_caller_organization_id: user_context, then user_organization; admin.fn_has_interface_privilege_in_org: user_role):
--   auth.users            keyed on id; email-like columns get a unique test address, phone and the *_token / *_change
--                         columns are cleared, so no unique index refuses the copy;
--   admin.user_context    keyed on auth_user_id;
--   admin.user_organization, admin.user_role   keyed on auth_user_id, and only rows of p_org; user_role only the active
--                         rows production's own rule (admin.fn_is_valid_user_role_assignment, behind
--                         trg_validate_user_role_assignment) accepts for the new user.
-- Every table is optional (skipped if it does not exist). EVERY PRIMARY-KEY column is regenerated, never copied: the one
-- that names the user (auth.users.id; user_context's auth_user_id) gets the new id; any other key column takes its own
-- default — gen_random_uuid() (user_organization_id, a uuid), identity (user_role_id), a sequence — and a key column with no
-- default gets gen_random_uuid() if it is a uuid (else the copy stops and says so). Generated columns and other identity /
-- sequence-default columns are left out too. Legacy numeric user_id columns are set to NULL when nullable (20261007130000
-- made them so): they name the OLD profile table, not this user. No ON CONFLICT: a row that cannot be copied fails the copy
-- with the database's own reason.
create function pg_temp.c14b5t_clone(p_from uuid, p_to uuid, p_org bigint)
returns text
language plpgsql
as $$
declare t text; k text; v_cols text; v_sel text; v_where text; v_n int; v_done text := '';
begin
  foreach t in array array['auth.users', 'admin.user_context', 'admin.user_organization', 'admin.user_role'] loop
    if to_regclass(t) is null then v_done := v_done || t || ':absent '; continue; end if;
    k := case when t = 'auth.users' then 'id' else 'auth_user_id' end;
    -- A primary-key column other than k with no default of its own, and not a uuid, cannot be regenerated: stop.
    select string_agg(a.attname, ', ') into v_cols
    from pg_attribute a join pg_index i on i.indrelid = a.attrelid and i.indisprimary and a.attnum = any (i.indkey)
    left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
    where a.attrelid = t::regclass and a.attname <> k and a.attidentity = '' and d.adbin is null and a.atttypid <> 'uuid'::regtype;
    if v_cols is not null then raise exception 'cannot regenerate the primary key of % (%): no default and not a uuid', t, v_cols; end if;
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(case when a.attname = k then quote_literal(p_to) || '::uuid'
                           when pk.attnum is not null then 'gen_random_uuid()'   -- a uuid key with no default (others are left out below)
                           when t = 'auth.users' and a.atttypid in ('text'::regtype, 'varchar'::regtype) and a.attname = 'email'
                             then quote_literal('c14b5-' || p_to || '@example.invalid')
                           when t = 'auth.users' and (a.attname = 'phone' or a.attname like '%token%' or a.attname like '%\_change%')
                             then case when a.attnotnull then quote_literal('') else 'null' end
                           when t <> 'auth.users' and a.attname = 'user_id' and not a.attnotnull then 'null'
                           else quote_ident(a.attname) end, ', ' order by a.attnum)
      into v_cols, v_sel
    from pg_attribute a left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
    left join lateral (select a.attnum from pg_index i where i.indrelid = a.attrelid and i.indisprimary and a.attnum = any (i.indkey)) pk on true
    where a.attrelid = t::regclass and a.attnum > 0 and not a.attisdropped and a.attidentity = '' and a.attgenerated = ''
      and coalesce(pg_get_expr(d.adbin, d.adrelid), '') not like 'nextval(%'
      -- a primary-key column (other than k) that has a default is LEFT OUT, so the default makes a fresh key
      and not (pk.attnum is not null and a.attname <> k and d.adbin is not null);
    v_where := format('%I = %L', k, p_from);
    if t in ('admin.user_organization', 'admin.user_role') then v_where := v_where || format(' and organization_id = %s and status', p_org); end if;
    if t = 'admin.user_role' and to_regprocedure('admin.fn_is_valid_user_role_assignment(uuid,bigint,bigint,bigint,bigint,bigint)') is not null then
      execute format('select count(*) from admin.user_role where %s and not admin.fn_is_valid_user_role_assignment(%L::uuid, role_id, organization_id, application_id, module_id, interface_id)', v_where, p_to) into v_n;
      if v_n > 0 then v_done := v_done || format('user_role rows failing today''s rule, left out: %s; ', v_n); end if;
      v_where := v_where || format(' and admin.fn_is_valid_user_role_assignment(%L::uuid, role_id, organization_id, application_id, module_id, interface_id)', p_to);
    end if;
    execute format('insert into %s (%s) select %s from %s where %s', t, v_cols, v_sel, t, v_where);
    get diagnostics v_n = row_count;
    v_done := v_done || format('%s:%s ', t, v_n);
  end loop;
  return v_done;
end $$;

-- Why a copied user is not usable, condition by condition (production's rule names none of them). Dynamic SQL only, so a
-- table that does not exist here is reported, never a crash.
create function pg_temp.c14b5t_clone_why(p_to uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v text := ''; n int; b boolean;
begin
  if to_regclass('auth.users') is null then
    v := v || 'auth.users absent; ';
  else
    execute 'select count(*) from auth.users where id = $1' into n using p_to;
    if n = 0 then v := v || 'no auth.users row; '; end if;
  end if;
  if to_regprocedure('admin.fn_auth_account_usable(uuid)') is not null then
    execute 'select admin.fn_auth_account_usable($1)' into b using p_to;
    if not coalesce(b, false) then v := v || 'auth account not usable; '; end if;
  end if;
  if to_regclass('admin.user_context') is not null then
    execute 'select count(*) from admin.user_context where auth_user_id = $1 and active_organization_id = $2' into n using p_to, p_org;
    if n = 0 then v := v || 'no user_context with this organization active; '; end if;
  end if;
  if to_regclass('admin.user_organization') is not null then
    execute 'select count(*) from admin.user_organization where auth_user_id = $1 and organization_id = $2 and status' into n using p_to, p_org;
    if n = 0 then v := v || 'no active membership; '; end if;
  end if;
  if to_regclass('admin.user_role') is not null then
    execute 'select count(*) from admin.user_role where auth_user_id = $1 and organization_id = $2 and status' into n using p_to, p_org;
    if n = 0 then v := v || 'no role rows copied; '; end if;
  end if;
  return nullif(v, '');
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b5t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_period text; v_base jsonb; c record; v_reason text;
  v_imp_codes text[] := array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE'];
  v_committer uuid; v_c_roles text; v_c_approve boolean; v_signer uuid; v_s_roles text; v_noapp uuid; v_n_roles text;
  v_skipped text := ''; v_clone text;
begin
  if v_org is null then raise exception 'C14b-5 TEST FAILED: c14b5t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is null then raise exception 'C14b-5 TEST FAILED: C14b-5 is not applied.'; end if;
  -- ⚠️ NOT fn_mfin_resolve_book: since 20261013200000 it refuses (42501) any organization that is not the CALLER's
  --    active one, and this step runs as postgres with no session. The same rule as its no-code branch, read directly:
  --    the organization's oldest ACTIVE book.
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-5 TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  if exists (select 1 from mfin.migration_run where accounting_book_id = v_book) then
    raise exception 'C14b-5 TEST STOPPED (rolled back, nothing saved): book % already has a migration run (one per book), so this test cannot start one. Nothing was done.', v_book;
  end if;
  select ap.status_code into v_period from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_period is distinct from 'OPEN' then
    raise exception 'C14b-5 TEST STOPPED (rolled back, nothing saved): the period covering today is %; the test posts as of today. Nothing was done.', coalesce(v_period, 'missing');
  end if;
  select coalesce(jsonb_object_agg(g.account_code, g.bal) filter (where g.bal <> 0), '{}'::jsonb) into v_base
  from (select account_code, round(sum(coalesce(debit, 0) - coalesce(credit, 0)), 2) as bal from mfin.fn_mfin_gl_lines(v_book, null, current_date) group by 1) g;

  -- Rank everyone in the organization once.
  create temp table c14b5t_people on commit drop as
  select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
         bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT', 'CONTROLLER')) as preferred, bool_or(ro.role_code::text = 'CONTROLLER') as controller,
         bool_or(ro.role_code::text = 'FINAD') as finad, null::text as why, false as importer, false as approver
  from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
  where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1;
  for c in select uid from c14b5t_people loop
    v_reason := pg_temp.c14b5t_usable(c.uid, v_org);
    update c14b5t_people set why = v_reason,
      importer = v_reason is null and pg_temp.c14b5t_has(c.uid, v_org, v_imp_codes, 'IMPORT') and pg_temp.c14b5t_has(c.uid, v_org, array['MFIN_MI_INVOICE', 'MFIN_MO_INVOICE'], 'CREATE'),
      approver = v_reason is null and pg_temp.c14b5t_has(c.uid, v_org, array['MFIN_ADM_IMPORT'], 'APPROVE')
    where uid = c.uid;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);

  select uid, roles, approver into v_committer, v_c_roles, v_c_approve from c14b5t_people where importer
  order by approver desc, preferred desc, uid limit 1;
  if v_committer is null then
    raise exception 'C14b-5 TEST STOPPED (rolled back, nothing saved): nobody in org % can import opening invoices and bills: %', v_org,
      coalesce((select string_agg(format('%s (%s): %s', uid, roles, coalesce(why, 'lacks IMPORT/CREATE on the import screens')), '; ') from c14b5t_people), 'no users');
  end if;
  if not exists (select 1 from c14b5t_people where importer and preferred and approver) then
    v_skipped := v_skipped || 'committer: no OWNER/ACCOUNTANT/CONTROLLER both imports and holds APPROVE on Import ('
      || coalesce((select string_agg(format('%s %s: %s', uid, roles, coalesce(why, case when not importer then 'cannot import' else 'no APPROVE' end)), '; ')
                   from c14b5t_people where preferred), 'none in this organization') || ')' || case when v_c_approve then ', so ' || v_c_roles || ' was used; ' else '; ' end;
  end if;
  if not v_c_approve then v_skipped := v_skipped || '"a committer cannot sign off differences" NOT exercised (no importer holds APPROVE); '; end if;

  select uid, roles into v_signer, v_s_roles from c14b5t_people where approver and uid <> v_committer
  order by controller desc, finad desc, preferred desc, uid limit 1;
  if v_signer is null then
    v_skipped := v_skipped || 'signer: no other usable APPROVE holder ('
      || coalesce((select string_agg(format('%s %s: %s', uid, roles, coalesce(why, 'no APPROVE on Import')), '; ') from c14b5t_people where uid <> v_committer), 'nobody else in this organization')
      || '); ';
    if v_c_approve then
      v_signer := gen_random_uuid();
      begin
        v_clone := pg_temp.c14b5t_clone(v_committer, v_signer, v_org);
        if pg_temp.c14b5t_usable(v_signer, v_org) is not null or not pg_temp.c14b5t_has(v_signer, v_org, array['MFIN_ADM_IMPORT'], 'APPROVE') then
          raise exception 'the copy is not usable: % (%; copied: %)', coalesce(pg_temp.c14b5t_usable(v_signer, v_org), 'no APPROVE on MFIN_ADM_IMPORT'),
            coalesce(pg_temp.c14b5t_clone_why(v_signer, v_org), 'every row is in place'), btrim(v_clone);
        end if;
        v_s_roles := v_c_roles || ' (a second test user copied from the committer, rolled back: ' || btrim(v_clone) || ')';
        v_skipped := v_skipped || 'so a second user was created inside this rolled-back test; ';
      exception when others then
        v_skipped := v_skipped || 'and a second test user could not be created (' || sqlerrm
          || case when sqlerrm like 'Invalid user role assignment%' then ' — ' || coalesce(pg_temp.c14b5t_clone_why(v_signer, v_org), 'the identity rows are in place; a role row failed the rule') else '' end
          || '), so signing differences by another user is NOT exercised; ';
        v_signer := null;
      end;
      perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
    else
      v_skipped := v_skipped || 'signing differences NOT exercised; ';
    end if;
  end if;
  select uid, roles into v_noapp, v_n_roles from c14b5t_people where importer and not approver and preferred order by uid limit 1;
  if v_noapp is null and v_c_approve then
    select uid, roles into v_noapp, v_n_roles from c14b5t_people where why is null and not approver order by preferred desc, uid limit 1;
  end if;
  if v_noapp is null and not v_c_approve then v_noapp := v_committer; v_n_roles := v_c_roles; end if;
  if v_noapp is null then v_skipped := v_skipped || '"differences need APPROVE" NOT exercised (no usable user without APPROVE on Import); '; end if;

  perform set_config('c14b5t.org', v_org::text, true);
  perform set_config('c14b5t.book', v_book::text, true);
  perform set_config('c14b5t.base', v_base::text, true);
  perform set_config('c14b5t.committer', v_committer::text, true);
  perform set_config('c14b5t.c_roles', v_c_roles, true);
  perform set_config('c14b5t.c_approve', v_c_approve::text, true);
  perform set_config('c14b5t.signer', coalesce(v_signer::text, ''), true);
  perform set_config('c14b5t.s_roles', coalesce(v_s_roles, ''), true);
  perform set_config('c14b5t.noapp', coalesce(v_noapp::text, ''), true);
  perform set_config('c14b5t.n_roles', coalesce(v_n_roles, ''), true);
  perform set_config('c14b5t.n_imports', coalesce((select importer from c14b5t_people where uid = v_noapp), false)::text, true);
  perform set_config('c14b5t.skipped', v_skipped, true);
  perform set_config('c14b5t.ob', coalesce((select je.id::text from mfin.journal_entry je where je.accounting_book_id = v_book and je.source_document_type = 'OPENING_BALANCE' limit 1), ''), true);
  perform set_config('c14b5t.tag', 'C14B5-' || upper(left(md5(random()::text), 5)), true);
end $$;

create function pg_temp.c14b5t_as(p_uid text)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid, true);
end $$;

-- Expect a refusal containing p_like; returns the message.
create function pg_temp.c14b5t_refused(p_sql text, p_like text, p_what text)
returns text
language plpgsql
as $$
declare r jsonb;
begin
  execute p_sql into r;
  if r->>'outcome' = 'REFUSED' and position(p_like in coalesce(r->'refusal'->>'message', '') || ' ' || coalesce(r::text, '')) > 0 then return r->'refusal'->>'message'; end if;
  raise exception 'C14b-5 TEST FAILED: % was not refused: %', p_what, r;
exception when others then
  if sqlerrm like 'C14b-5 TEST FAILED%' then raise; end if;
  if position(p_like in sqlerrm) = 0 then raise exception 'C14b-5 TEST FAILED: % refused for the wrong reason: %', p_what, sqlerrm; end if;
  return sqlerrm;
end $$;
grant execute on function pg_temp.c14b5t_as(text), pg_temp.c14b5t_refused(text, text, text) to authenticated;

set local role authenticated;
do $$
declare
  t text := current_setting('c14b5t.tag'); v_day text := current_date::text; v_c text := current_setting('c14b5t.committer');
  v_s text := nullif(current_setting('c14b5t.signer'), ''); v_n text := nullif(current_setting('c14b5t.noapp'), '');
  v_c_approve boolean := current_setting('c14b5t.c_approve')::boolean;
  r jsonb; s jsonb; v_run uuid; v_ver int; v_refused jsonb := '{}'::jsonb; v_done jsonb := '{}'::jsonb; v_zero boolean;
begin
  perform pg_temp.c14b5t_as(v_c);
  r := mfin.fn_mfin_migration_start(jsonb_build_object('cutoverDate', v_day));
  v_run := (r->>'runId')::uuid;
  r := mfin.fn_mfin_migration_update(jsonb_build_object('runId', v_run, 'expectedVersion', r->'version', 'sourceTbDebits', 30, 'sourceTbCredits', 30, 'sourceArTotal', 999, 'sourceApTotal', 30));
  perform mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(
    jsonb_build_object('sourceCode', t || '-AR', 'accountCode', '1100'), jsonb_build_object('sourceCode', t || '-AP', 'accountCode', '2000'))));
  r := mfin.fn_mfin_migration_set_source_tb(jsonb_build_object('runId', v_run, 'expectedVersion', r->'version', 'lines', jsonb_build_array(
    jsonb_build_object('sourceCode', t || '-AR', 'debit', 30), jsonb_build_object('sourceCode', t || '-AP', 'credit', 30))));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', 'C14b-5 customer'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'vendor', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-V', 'name', 'C14b-5 vendor'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run,
         'rows', jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV1', 'invoiceDate', v_day, 'amount', '30.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-5 TEST FAILED: open-ar in the run: %.', r; end if;
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ap', 'migrationRunId', v_run,
         'rows', jsonb_build_array(jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-BILL1', 'invoiceDate', v_day, 'amount', '30.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-5 TEST FAILED: open-ap in the run: %.', r; end if;
  v_ver := (mfin.fn_mfin_migration_get(jsonb_build_object('runId', v_run))->'run'->>'version')::int;
  if (mfin.fn_mfin_migration_compare(jsonb_build_object('runId', v_run))->>'allZero')::boolean then
    raise exception 'C14b-5 TEST FAILED: typed AR 999 against 30 of open invoices still compares as all zero.';
  end if;

  -- With differences.
  if v_n is not null then
    perform pg_temp.c14b5t_as(v_n);
    v_refused := v_refused || jsonb_build_object('differencesWithoutApprove', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_migration_complete(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'note', 'accepted')), 'needs APPROVE', 'completion with differences by a user without APPROVE'));
  end if;
  if v_c_approve then
    perform pg_temp.c14b5t_as(v_c);
    v_refused := v_refused || jsonb_build_object('committerSignsDifferences', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_migration_complete(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'note', 'accepted')), 'you cannot sign off', 'sign-off of differences by the committer'));
  end if;
  if v_s is not null then
    perform pg_temp.c14b5t_as(v_s);
    v_refused := v_refused || jsonb_build_object('differencesWithoutNote', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_migration_complete(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'note', '   ')), 'a note is required', 'completion with differences and no note'));
    v_refused := v_refused || jsonb_build_object('staleVersion', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_migration_complete(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver - 1, 'note', 'x')), 'changed by someone else', 'completion with a stale version'));
    r := mfin.fn_mfin_migration_complete(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'note', 'C14b-5 test: AR typed wrong on purpose'));
    if r->>'outcome' <> 'COMPLETED' or r->>'status' <> 'COMPLETED' or (r->>'signed_off_with_differences')::boolean is not true then
      raise exception 'C14b-5 TEST FAILED: the signer''s completion returned %.', r;
    end if;
    v_ver := (r->>'version')::int; v_done := v_done || jsonb_build_object('completedWithDifferencesBy', v_s);

    -- Locked.
    perform pg_temp.c14b5t_as(v_c);
    v_refused := v_refused || jsonb_build_object('stageIntoCompletedRun', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_import_stage(%L)', jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run,
        'rows', jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV2', 'invoiceDate', v_day, 'amount', '5')))), 'COMPLETED', 'staging into a completed run'));
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar',
           'rows', jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV3', 'invoiceDate', v_day, 'amount', '5'))));
    v_refused := v_refused || jsonb_build_object('openInvoiceWhileLocked', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_import_commit(%L)', jsonb_build_object('jobId', s->'jobId')), 'migration of this book is complete', 'an opening invoice outside the run while the book is locked'));
    perform set_config('c14b5t.lockjob', s->>'jobId', true);

    -- Reopen.
    perform pg_temp.c14b5t_as(v_s);
    v_refused := v_refused || jsonb_build_object('reopenWithoutReason', pg_temp.c14b5t_refused(
      format('select mfin.fn_mfin_migration_reopen(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'reason', '')), 'A reason is required', 'reopening without a reason'));
    if v_n is not null then
      perform pg_temp.c14b5t_as(v_n);
      v_refused := v_refused || jsonb_build_object('reopenWithoutApprove', pg_temp.c14b5t_refused(
        format('select mfin.fn_mfin_migration_reopen(%L)', jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'reason', 'x')), 'permission', 'reopening without APPROVE'));
      perform pg_temp.c14b5t_as(v_s);
    end if;
    r := mfin.fn_mfin_migration_reopen(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'reason', 'C14b-5 test: fix the AR total'));
    if r->>'outcome' <> 'REOPENED' or r->>'status' <> 'IN_PROGRESS' or (r->>'reopen_count')::int <> 1 or r->>'completed_at' is not null then
      raise exception 'C14b-5 TEST FAILED: reopen returned %.', r;
    end if;
    v_ver := (r->>'version')::int;

    -- Lock lifted: an opening invoice and an opening bill (5 each, so 3900 stays at zero) commit in the run again; the typed
    -- totals and the source trial balance are then corrected to match.
    perform pg_temp.c14b5t_as(v_c);
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run,
           'rows', jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV4', 'invoiceDate', v_day, 'amount', '5'))));
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-5 TEST FAILED: after reopening, an opening invoice in the run was not committed: %.', r; end if;
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ap', 'migrationRunId', v_run,
           'rows', jsonb_build_array(jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-BILL4', 'invoiceDate', v_day, 'amount', '5'))));
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-5 TEST FAILED: after reopening, an opening bill in the run was not committed: %.', r; end if;
    r := mfin.fn_mfin_migration_update(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'sourceTbDebits', 35, 'sourceTbCredits', 35, 'sourceArTotal', 35, 'sourceApTotal', 35));
    r := mfin.fn_mfin_migration_set_source_tb(jsonb_build_object('runId', v_run, 'expectedVersion', r->'version', 'lines', jsonb_build_array(
      jsonb_build_object('sourceCode', t || '-AR', 'debit', 35), jsonb_build_object('sourceCode', t || '-AP', 'credit', 35))));
    v_ver := (r->>'version')::int;
  else
    -- Without a second signer: correct AR so that the zero path can still be tried.
    r := mfin.fn_mfin_migration_update(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'sourceArTotal', 30));
    v_ver := (r->>'version')::int;
  end if;

  -- Zero path (only when the book had no other activity).
  v_zero := (mfin.fn_mfin_migration_compare(jsonb_build_object('runId', v_run))->>'allZero')::boolean;
  if v_zero then
    if v_n is not null and current_setting('c14b5t.n_imports')::boolean then perform pg_temp.c14b5t_as(v_n); else perform pg_temp.c14b5t_as(v_c); end if;
    r := mfin.fn_mfin_migration_complete(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver));
    if r->>'outcome' <> 'COMPLETED' or (r->>'signed_off_with_differences')::boolean is not false or r->>'completion_note' is not null then
      raise exception 'C14b-5 TEST FAILED: the zero-difference completion returned %.', r;
    end if;
    v_done := v_done || jsonb_build_object('completedWithoutDifferencesBy', current_setting('request.jwt.claim.sub'));
  end if;
  perform set_config('c14b5t.result', jsonb_build_object('run', v_run, 'zero', v_zero, 'refused', v_refused, 'done', v_done)::text, true);
end $$;

reset role;
do $$
declare
  v_res jsonb := current_setting('c14b5t.result')::jsonb; v_run uuid := (v_res->>'run')::uuid; v_ob text := nullif(current_setting('c14b5t.ob'), '');
  v_s boolean := current_setting('c14b5t.signer') <> ''; v_zero boolean := (v_res->>'zero')::boolean; v_base jsonb := current_setting('c14b5t.base')::jsonb;
  v_lock text := 'not exercised (the book has no opening journal)'; v_events int; v_expect int;
begin
  if v_s and exists (select 1 from mfin.import_stage_job where id = nullif(current_setting('c14b5t.lockjob', true), '')::uuid and status = 'COMMITTED') then
    raise exception 'C14b-5 TEST FAILED: the import refused by the lock is marked COMMITTED.';
  end if;
  -- Reversal of the opening journal while locked: lock the book again for a moment (inside a subtransaction) and try it.
  if v_ob is not null then
    begin
      update mfin.migration_run set status = 'COMPLETED', completed_at = now(), completed_by = current_setting('c14b5t.committer')::uuid,
             completion_compare = '{}'::jsonb, signed_off_with_differences = false where id = v_run and status = 'IN_PROGRESS';
      update mfin.journal_entry set reversal_journal_entry_id = id where id = v_ob::uuid;
      raise exception 'C14b-5 TEST FAILED: the opening journal of a locked book could be marked reversed.';
    exception when others then
      if sqlerrm like 'C14b-5 TEST FAILED%' or position('migration of this book is complete' in sqlerrm) = 0 then raise exception 'C14b-5 TEST FAILED: reversal lock: %', sqlerrm; end if;
      v_lock := sqlerrm;
    end;
  end if;
  if v_zero is distinct from (v_base = '{}'::jsonb) then
    raise exception 'C14b-5 TEST FAILED: allZero after the correction is %, but the book % other activity: %.', v_zero, case when v_base = '{}'::jsonb then 'had no' else 'has' end, v_base;
  end if;
  select count(*) into v_events from mfin.audit_event where entity_id = v_run and event_type in ('MIGRATION_COMPLETED', 'MIGRATION_REOPENED');
  v_expect := case when v_s then 2 else 0 end + case when v_zero then 1 else 0 end;
  if v_events <> v_expect then raise exception 'C14b-5 TEST FAILED: % completion/reopen audit events, expected %.', v_events, v_expect; end if;
  raise exception 'C14b-5 TEST PASSED (rolled back, nothing saved): committer % (%), signer % (%), no-APPROVE user % (%). Differences: %. Locks: %. Reversal lock: %. Zero path: %.% REPORT: %',
    current_setting('c14b5t.committer'), current_setting('c14b5t.c_roles'),
    coalesce(nullif(current_setting('c14b5t.signer'), ''), 'none'), coalesce(nullif(current_setting('c14b5t.s_roles'), ''), '-'),
    coalesce(nullif(current_setting('c14b5t.noapp'), ''), 'none'), coalesce(nullif(current_setting('c14b5t.n_roles'), ''), '-'),
    case when v_s then 'refused without APPROVE / to the committer / without a note, then completed by the signer with a note; reopen refused without a reason, then reopened' else 'NOT exercised (no second signer)' end,
    case when v_s then 'staging into the completed run and an opening invoice outside it refused; after reopening an opening invoice committed' else 'NOT exercised' end,
    v_lock,
    case when v_zero then 'completed without a note by an IMPORT holder' else 'NOT exercised (the book has other activity, so the Compare cannot be exactly 0.00)' end,
    case when current_setting('c14b5t.skipped') = '' then '' else ' Skipped: ' || current_setting('c14b5t.skipped') end,
    jsonb_pretty(v_res);
end $$;

rollback;
