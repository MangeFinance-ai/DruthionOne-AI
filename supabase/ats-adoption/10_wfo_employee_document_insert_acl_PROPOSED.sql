-- SUPERSEDED by 20261104220000_wfo_employee_document_insert_fix_PROPOSED.sql (live evidence-scope policy had drifted to PERMISSIVE). Do not run this file.
-- PROPOSED -- NOT APPLIED. Restores the table-level INSERT permission that PostgREST needs
-- before the existing wfo_employee_document INSERT RLS policies can evaluate an evidence upload.
--
-- This does not grant an interface privilege, change a role, or weaken RLS. An authenticated
-- caller still has to pass all existing restrictive policies, including active organization,
-- temporary-password guard, WFO_MY_TASK CREATE, and own-employee identity.
--
-- On owner approval, promote this file byte-for-byte to
-- supabase/migrations/20261018160000_wfo_employee_document_insert_acl.sql and promote its paired
-- rollback. Do not run supabase db push; the owner applies the promoted file in SQL Editor.

begin;

do $preflight$
declare
  v_policy_count integer;
begin
  if to_regclass('wfo.wfo_employee_document') is null then
    raise exception 'wfo.wfo_employee_document is missing. Nothing was changed.';
  end if;
  if not exists (
    select 1 from pg_class c
    where c.oid = 'wfo.wfo_employee_document'::regclass and c.relrowsecurity
  ) then
    raise exception 'RLS is not enabled on wfo.wfo_employee_document. Refusing to grant INSERT.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'authenticated already has INSERT on wfo.wfo_employee_document; 10 is already applied or this error has another cause. Nothing was changed.';
  end if;
  if has_table_privilege('anon', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'Drift: anon can INSERT wfo.wfo_employee_document. Nothing was changed.';
  end if;
  if exists (
    select 1 from supabase_migrations.schema_migrations
    where version = '20261018160000'
  ) then
    raise exception 'Migration ledger version 20261018160000 already exists. Nothing was changed.';
  end if;

  select count(*) into v_policy_count
  from pg_policies p
  where p.schemaname = 'wfo'
    and p.tablename = 'wfo_employee_document'
    and (
      (p.policyname = 'active_organization_only' and p.permissive = 'RESTRICTIVE' and p.cmd = 'ALL')
      or (p.policyname = 'must_change_password_guard' and p.permissive = 'RESTRICTIVE' and p.cmd = 'ALL')
      or (p.policyname = 'wfo_employee_document_evidence_scope' and p.permissive = 'RESTRICTIVE'
          and p.cmd = 'INSERT' and p.with_check ilike '%WFO_MY_TASK%')
      or (p.policyname = 'wfo_employee_document_task_insert' and p.permissive = 'PERMISSIVE'
          and p.cmd = 'INSERT' and p.with_check ilike '%WFO_MY_TASK%')
    );
  if v_policy_count <> 4 then
    raise exception 'Required employee-document organization, password, own-employee or WFO_MY_TASK INSERT policies have drifted. Nothing was changed.';
  end if;
  if not exists (
    select 1 from pg_trigger t
    where t.tgrelid = 'wfo.wfo_employee_document'::regclass
      and t.tgname = 'trg_wfo_employee_document_guard'
      and not t.tgisinternal
      and t.tgenabled <> 'D'
  ) then
    raise exception 'The employee-document evidence guard trigger is missing or disabled. Nothing was changed.';
  end if;
end $preflight$;

grant insert on table wfo.wfo_employee_document to authenticated;

do $postcheck$
begin
  if not has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'Postcondition failed: authenticated cannot INSERT wfo.wfo_employee_document.';
  end if;
  if has_table_privilege('anon', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'Postcondition failed: anon can INSERT wfo.wfo_employee_document.';
  end if;
  if not exists (
    select 1 from pg_class c
    where c.oid = 'wfo.wfo_employee_document'::regclass and c.relrowsecurity
  ) then
    raise exception 'Postcondition failed: RLS is not enabled on wfo.wfo_employee_document.';
  end if;
end $postcheck$;

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018160000', 'wfo_employee_document_insert_acl');

notify pgrst, 'reload schema';

commit;

-- Read-only verification after owner application:
-- select has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') as authenticated_can_insert,
--        has_table_privilege('anon', 'wfo.wfo_employee_document', 'INSERT') as anon_can_insert,
--        c.relrowsecurity as rls_enabled
-- from pg_class c
-- where c.oid = 'wfo.wfo_employee_document'::regclass;
--
-- select policyname, permissive, cmd, roles, with_check
-- from pg_policies
-- where schemaname = 'wfo' and tablename = 'wfo_employee_document'
--   and policyname in ('active_organization_only', 'must_change_password_guard',
--                      'wfo_employee_document_evidence_scope', 'wfo_employee_document_task_insert')
-- order by policyname;
