-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930235000  —  MFIN SECURITY HARDENING
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- FINDINGS (fixture rebuilt from the live DDL; see the verify probe)
--   F1  Licence not enforced in the data layer. Every MFIN policy and RPC asks
--       admin.fn_has_interface_privilege_in_org — which knows about roles, not
--       about whether the organization still HOLDS MFIN. Revoke MFIN from an
--       organization (or switch the organization off) and its users' leftover
--       grants still read and write its books through the API.
--   F2  A deactivated app user keeps RLS read access: the oracle joins app_user
--       without looking at app_user.status. (The RPCs check it; policies do not.)
--   F3  `anon` holds SELECT on every mfin table and EXECUTE on the seed-spec
--       functions. RLS currently hides the rows — defence in depth says the grant
--       should not exist at all.
--   F4  `authenticated` holds INSERT/UPDATE/DELETE on ledger tables that have no
--       write policy (journal_entry, journal_entry_line, posting_batch,
--       account_period_balance, currency, service_item, legal_entity_currency,
--       project_vendor). Today RLS refuses; one careless FOR ALL policy later and
--       the ledger is writable from the browser.
--   F5  Administration screens may UPDATE/DELETE reference rows the ledger
--       depends on: a used number series can be wound back (duplicate invoice
--       numbers), a period with postings can have its dates moved or be deleted,
--       an account with postings can change type (every historical report moves),
--       a legal entity with postings can change functional currency.
--
-- WHAT THIS DOES
--   PART 1  mfin.fn_mfin_org_entitled(org) — the org is active and MFIN is
--           EFFECTIVELY provisioned to it (admin.fn_effective_organization_application).
--           mfin.fn_mfin_has_privilege(org, codes, privilege) — entitled AND an
--           active app user AND admin.fn_has_interface_privilege_in_org(...).
--   PART 2  Every mfin policy and every mfin routine that called
--           admin.fn_has_interface_privilege_in_org now calls
--           mfin.fn_mfin_has_privilege instead (same arguments). The originals are
--           kept in mfin.security_hardening_backup for the rollback. (F1, F2)
--   PART 3  Grants: nothing for anon in schema mfin; no table write for
--           authenticated where no write policy exists. (F3, F4)
--   PART 4  Guard triggers on document_sequence, accounting_period, account,
--           legal_entity. (F5)
--   PART 5  Post-conditions.
--
-- NOT CHANGED, DELIBERATELY: the Platform Root arm of the privilege oracle. A
-- provider administrator reads and administers descendant tenants by design
-- (docs/AUTH-AND-RBAC.md); the write RPCs still act only in the caller's active
-- organization.
--
-- APPLY:    after 20260930234000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930235000_mfin_security_hardening_rollback.sql
-- VERIFY:   supabase/probes/mfin_security_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.fn_effective_organization_application is missing.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is null then
    raise exception 'PREFLIGHT P2 FAILED: apply 20260930234000 first.';
  end if;
  if not exists (select 1 from admin.application where application_code = 'MFIN') then
    raise exception 'PREFLIGHT P3 FAILED: no MFIN application row.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — the entitlement-aware privilege check
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_org_entitled(p_organization_id bigint)
returns boolean
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select coalesce(admin.fn_effective_organization_application(
           p_organization_id, (select a.application_id from admin.application a where a.application_code = 'MFIN' limit 1)), false)
$$;

create or replace function mfin.fn_mfin_has_privilege(p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select mfin.fn_mfin_is_active_app_user()
     and mfin.fn_mfin_org_entitled(p_organization_id)
     and admin.fn_has_interface_privilege_in_org(p_organization_id, p_interface_codes, p_privilege_code)
$$;

-- The same answer for EVERY organization at once: the organizations in which the
-- caller holds the privilege, for policies. A policy that calls a per-row
-- predicate runs the (heavy) privilege oracle once per ROW — measured on the
-- fixture at ~1.8 ms a row, 3.6 s to count 2,000 customers. As
--     organization_id = any ((select mfin.fn_mfin_privileged_orgs(...)))
-- the scalar sub-select is an InitPlan: evaluated ONCE per statement, for the
-- handful of organizations the caller could possibly hold a grant in.
create or replace function mfin.fn_mfin_privileged_orgs(p_interface_codes text[], p_privilege_code text default 'READ')
returns bigint[]
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  with me as (select au.user_id from admin.app_user au where au.auth_user_id = auth.uid() and au.status = true limit 1),
  candidates as (
    -- arms 1-2 of the oracle need a user_role row in the organization; arm 3
    -- (Platform Root) reaches every organization
    select distinct ur.organization_id from admin.user_role ur join me on me.user_id = ur.user_id where ur.status = true
    union
    select o.organization_id from admin.organization o, me where admin.fn_user_holds_admin_role(me.user_id))
  select coalesce(array_agg(c.organization_id order by c.organization_id), '{}'::bigint[])
  from candidates c
  where mfin.fn_mfin_org_entitled(c.organization_id)
    and admin.fn_has_interface_privilege_in_org(c.organization_id, p_interface_codes, p_privilege_code)
$$;

-- Rewrites every `admin.fn_has_interface_privilege_in_org(X, codes, priv)` in a
-- policy expression into `(X = ANY ((SELECT mfin.fn_mfin_privileged_orgs(codes, priv))))`.
-- A small scanner (quotes and nesting aware) — dropped at the end of this file.
create or replace function mfin.fn_mfin_tmp_route_policy_expr(p_expr text)
returns text
language plpgsql
immutable
as $$
declare
  v_needle constant text := 'admin.fn_has_interface_privilege_in_org(';
  v_out text := ''; v_rest text := p_expr; v_at int; v_i int; v_depth int; v_q boolean; v_ch text;
  v_args text; v_split int; v_first text; v_tail text;
begin
  if p_expr is null then return null; end if;
  loop
    v_at := strpos(v_rest, v_needle);
    exit when v_at = 0;
    v_out := v_out || substr(v_rest, 1, v_at - 1);
    v_rest := substr(v_rest, v_at + length(v_needle));
    -- find the matching close paren, and the first depth-0 comma
    v_depth := 0; v_q := false; v_split := 0; v_i := 0;
    loop
      v_i := v_i + 1;
      if v_i > length(v_rest) then raise exception 'Internal: unbalanced policy expression: %', p_expr; end if;
      v_ch := substr(v_rest, v_i, 1);
      if v_ch = '''' then v_q := not v_q;
      elsif not v_q then
        if v_ch = '(' then v_depth := v_depth + 1;
        elsif v_ch = ')' then
          exit when v_depth = 0;
          v_depth := v_depth - 1;
        elsif v_ch = ',' and v_depth = 0 and v_split = 0 then v_split := v_i;
        end if;
      end if;
    end loop;
    v_args := substr(v_rest, 1, v_i - 1);
    if v_split = 0 then raise exception 'Internal: privilege call without arguments in: %', p_expr; end if;
    v_first := btrim(substr(v_args, 1, v_split - 1));
    v_tail := btrim(substr(v_args, v_split + 1));
    v_out := v_out || format('(%s = ANY ((SELECT mfin.fn_mfin_privileged_orgs(%s))::bigint[]))', v_first, v_tail);
    v_rest := substr(v_rest, v_i + 1);
  end loop;
  return v_out || v_rest;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — route every MFIN check through it (originals kept for the rollback)
-- ═══════════════════════════════════════════════════════════════════════════════
create table if not exists mfin.security_hardening_backup (
  kind text not null check (kind in ('policy','function')),
  object_name text not null,
  using_expr text,
  check_expr text,
  definition text,
  saved_at timestamptz not null default now(),
  primary key (kind, object_name)
);
alter table mfin.security_hardening_backup enable row level security;
revoke all on mfin.security_hardening_backup from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on mfin.security_hardening_backup from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'revoke all on mfin.security_hardening_backup from authenticated'; end if;
end $$;

do $route$
declare r record; v_def text; v_n_pol int := 0; v_n_fn int := 0;
begin
  for r in
    select p.schemaname, p.tablename, p.policyname, p.qual, p.with_check
    from pg_policies p
    where p.schemaname = 'mfin'
      and (coalesce(p.qual, '') like '%admin.fn_has_interface_privilege_in_org(%'
           or coalesce(p.with_check, '') like '%admin.fn_has_interface_privilege_in_org(%')
  loop
    insert into mfin.security_hardening_backup (kind, object_name, using_expr, check_expr)
    values ('policy', r.tablename || '.' || r.policyname, r.qual, r.with_check)
    on conflict (kind, object_name) do nothing;
    if r.qual is not null and r.with_check is not null then
      execute format('alter policy %I on mfin.%I using (%s) with check (%s)', r.policyname, r.tablename,
        mfin.fn_mfin_tmp_route_policy_expr(r.qual), mfin.fn_mfin_tmp_route_policy_expr(r.with_check));
    elsif r.qual is not null then
      execute format('alter policy %I on mfin.%I using (%s)', r.policyname, r.tablename,
        mfin.fn_mfin_tmp_route_policy_expr(r.qual));
    else
      execute format('alter policy %I on mfin.%I with check (%s)', r.policyname, r.tablename,
        mfin.fn_mfin_tmp_route_policy_expr(r.with_check));
    end if;
    v_n_pol := v_n_pol + 1;
  end loop;

  for r in
    select p.oid, p.oid::regprocedure::text sig
    from pg_proc p
    where p.pronamespace = 'mfin'::regnamespace
      and p.prosrc like '%admin.fn_has_interface_privilege_in_org(%'
      and p.proname not in ('fn_mfin_has_privilege', 'fn_mfin_privileged_orgs', 'fn_mfin_tmp_route_policy_expr')
  loop
    v_def := pg_get_functiondef(r.oid);
    insert into mfin.security_hardening_backup (kind, object_name, definition)
    values ('function', r.sig, v_def)
    on conflict (kind, object_name) do nothing;
    execute replace(v_def, 'admin.fn_has_interface_privilege_in_org(', 'mfin.fn_mfin_has_privilege(');
    v_n_fn := v_n_fn + 1;
  end loop;
  raise notice 'ROUTED: % policies, % routines now check MFIN entitlement.', v_n_pol, v_n_fn;
end $route$;

drop function mfin.fn_mfin_tmp_route_policy_expr(text);

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — grants
-- ═══════════════════════════════════════════════════════════════════════════════
do $grants$
declare r record; v_writes text[];
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on all tables in schema mfin from anon';
    execute 'revoke all on all sequences in schema mfin from anon';
    execute 'revoke all on all functions in schema mfin from anon';
    execute 'alter default privileges in schema mfin revoke all on tables from anon';
    execute 'alter default privileges in schema mfin revoke all on functions from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    for r in
      select c.relname from pg_class c
      where c.relnamespace = 'mfin'::regnamespace and c.relkind in ('r','p')
    loop
      select array_agg(distinct upper(p.cmd)) into v_writes from pg_policies p
      where p.schemaname = 'mfin' and p.tablename = r.relname and 'authenticated' = any(p.roles) and p.cmd <> 'SELECT';
      if v_writes is null or not ('INSERT' = any(v_writes) or 'ALL' = any(v_writes)) then
        execute format('revoke insert on mfin.%I from authenticated', r.relname);
      end if;
      if v_writes is null or not ('UPDATE' = any(v_writes) or 'ALL' = any(v_writes)) then
        execute format('revoke update on mfin.%I from authenticated', r.relname);
      end if;
      if v_writes is null or not ('DELETE' = any(v_writes) or 'ALL' = any(v_writes)) then
        execute format('revoke delete on mfin.%I from authenticated', r.relname);
      end if;
      execute format('revoke truncate, references, trigger on mfin.%I from authenticated', r.relname);
    end loop;
  end if;
end $grants$;

-- the routines this migration adds are internal
do $acl$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_org_entitled(bigint)', 'mfin.fn_mfin_has_privilege(bigint,text[],text)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('revoke all on function %s from %I', v_sig, v_role); end if;
    end loop;
  end loop;
  -- ⚠️ POLICIES RUN AS THE CALLER, so the policy predicate must be executable by
  --    `authenticated` — exactly as admin.fn_has_interface_privilege_in_org is. It
  --    answers only "may I, in org X", about the caller; it reveals nothing the
  --    oracle it wraps did not already answer.
  execute 'revoke all on function mfin.fn_mfin_privileged_orgs(text[],text) from public';
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function mfin.fn_mfin_privileged_orgs(text[],text) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function mfin.fn_mfin_has_privilege(bigint,text[],text) to authenticated';
    execute 'grant execute on function mfin.fn_mfin_privileged_orgs(text[],text) to authenticated';
  end if;
end $acl$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — the ledger's reference data cannot be changed out from under it
-- ═══════════════════════════════════════════════════════════════════════════════

-- A number series that has issued numbers may not go backwards, change its
-- prefix or year, or be deleted. (Duplicate invoice numbers are a legal problem.)
create or replace function mfin.fn_mfin_guard_document_sequence()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    if old.next_number > 1 then
      raise exception 'Numbering % (%) has issued numbers and cannot be deleted. Deactivate it instead.',
        old.document_type_code, old.prefix using errcode = '42501';
    end if;
    return old;
  end if;
  if old.next_number > 1 then
    if new.next_number < old.next_number then
      raise exception 'Numbering % cannot be wound back from % to %: numbers already issued would be issued again.',
        old.document_type_code, old.next_number, new.next_number using errcode = '42501';
    end if;
    if new.prefix is distinct from old.prefix or new.fiscal_year_id is distinct from old.fiscal_year_id
       or new.document_type_code is distinct from old.document_type_code or new.legal_entity_id is distinct from old.legal_entity_id
       or new.padding_length is distinct from old.padding_length then
      raise exception 'Numbering % has issued numbers; its prefix, year, type, entity and padding are fixed. Create a new series instead.',
        old.document_type_code using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_mfin_guard_document_sequence on mfin.document_sequence;
create trigger trg_mfin_guard_document_sequence before update or delete on mfin.document_sequence
  for each row execute function mfin.fn_mfin_guard_document_sequence();

-- A period with journal entries keeps its dates and cannot be deleted.
create or replace function mfin.fn_mfin_guard_accounting_period()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if exists (select 1 from mfin.journal_entry je where je.accounting_period_id = old.id) then
    if tg_op = 'DELETE' then
      raise exception 'Period % has journal entries and cannot be deleted.', old.period_name using errcode = '42501';
    end if;
    if new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date
       or new.fiscal_year_id is distinct from old.fiscal_year_id then
      raise exception 'Period % has journal entries; its dates and year are fixed.', old.period_name using errcode = '42501';
    end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

drop trigger if exists trg_mfin_guard_accounting_period on mfin.accounting_period;
create trigger trg_mfin_guard_accounting_period before update or delete on mfin.accounting_period
  for each row execute function mfin.fn_mfin_guard_accounting_period();

-- An account with postings keeps its type, normal balance and chart.
create or replace function mfin.fn_mfin_guard_account()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if (new.account_type_code is distinct from old.account_type_code
      or new.normal_balance_code is distinct from old.normal_balance_code
      or new.chart_of_accounts_id is distinct from old.chart_of_accounts_id
      or new.account_code is distinct from old.account_code)
     and exists (select 1 from mfin.journal_entry_line l where l.account_id = old.id) then
    raise exception 'Account % has postings; its code, type, normal balance and chart are fixed. Create a new account and move future postings to it.',
      old.account_code using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists trg_mfin_guard_account on mfin.account;
create trigger trg_mfin_guard_account before update on mfin.account
  for each row execute function mfin.fn_mfin_guard_account();

-- A legal entity with postings keeps its functional currency.
create or replace function mfin.fn_mfin_guard_legal_entity()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if new.functional_currency_code is distinct from old.functional_currency_code
     and exists (select 1 from mfin.journal_entry je join mfin.accounting_book ab on ab.id = je.accounting_book_id
                 where ab.legal_entity_id = old.id) then
    raise exception 'Legal entity % has postings in %; its functional currency is fixed.', old.legal_entity_code,
      old.functional_currency_code using errcode = '42501';
  end if;
  if new.organization_id is distinct from old.organization_id then
    raise exception 'A legal entity cannot move to another organization.' using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists trg_mfin_guard_legal_entity on mfin.legal_entity;
create trigger trg_mfin_guard_legal_entity before update on mfin.legal_entity
  for each row execute function mfin.fn_mfin_guard_legal_entity();

do $acl2$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_guard_document_sequence()', 'mfin.fn_mfin_guard_accounting_period()',
                               'mfin.fn_mfin_guard_account()', 'mfin.fn_mfin_guard_legal_entity()'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('revoke all on function %s from %I', v_sig, v_role); end if;
    end loop;
  end loop;
end $acl2$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — post-conditions
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_bad text;
begin
  select string_agg(tablename || '.' || policyname, ', ') into v_bad from pg_policies
  where schemaname = 'mfin' and (coalesce(qual, '') like '%admin.fn_has_interface_privilege_in_org(%'
                                 or coalesce(with_check, '') like '%admin.fn_has_interface_privilege_in_org(%');
  if v_bad is not null then raise exception 'POST Q1 FAILED: policies still bypass the entitlement check: %', v_bad; end if;

  select string_agg(oid::regprocedure::text, ', ') into v_bad from pg_proc
  where pronamespace = 'mfin'::regnamespace and prosrc like '%admin.fn_has_interface_privilege_in_org(%'
    and proname not in ('fn_mfin_has_privilege', 'fn_mfin_privileged_orgs');
  if v_bad is not null then raise exception 'POST Q2 FAILED: routines still bypass the entitlement check: %', v_bad; end if;

  if exists (select 1 from pg_roles where rolname = 'anon') then
    select string_agg(distinct table_name, ', ') into v_bad from information_schema.role_table_grants
    where table_schema = 'mfin' and grantee = 'anon';
    if v_bad is not null then raise exception 'POST Q3 FAILED: anon still holds table grants: %', v_bad; end if;
    select string_agg(p.oid::regprocedure::text, ', ') into v_bad from pg_proc p
    where p.pronamespace = 'mfin'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE');
    if v_bad is not null then raise exception 'POST Q4 FAILED: anon can execute: %', v_bad; end if;
  end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated')
     and (has_table_privilege('authenticated', 'mfin.journal_entry', 'INSERT,UPDATE,DELETE')
          or has_table_privilege('authenticated', 'mfin.journal_entry_line', 'INSERT,UPDATE,DELETE')
          or has_table_privilege('authenticated', 'mfin.posting_batch', 'INSERT,UPDATE,DELETE')) then
    raise exception 'POST Q5 FAILED: the ledger is writable by authenticated.';
  end if;

  if (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_document_sequence','trg_mfin_guard_accounting_period',
        'trg_mfin_guard_account','trg_mfin_guard_legal_entity') and tgenabled = 'O') <> 4 then
    raise exception 'POST Q6 FAILED: guard triggers missing.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
