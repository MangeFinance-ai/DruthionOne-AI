-- 20261104220000 — Employees can upload their task documents; the evidence-scope rule is restrictive again.
--
-- Found live (2026-11-04): authenticated has SELECT but not INSERT on wfo.wfo_employee_document, so every My Tasks
-- upload fails with "permission denied for table wfo_employee_document". The fix written for that (10_..._insert_acl)
-- refused to run because a policy has drifted: wfo_employee_document_evidence_scope is PERMISSIVE on the live
-- database, though WFO-012/02 created it RESTRICTIVE. As a permissive policy its "document_type_id IS NULL OR ..."
-- branch would admit a resume-type row for ANY employee of the organization -- harmless today only because INSERT
-- is not granted at all. Granting INSERT without fixing it would open that hole.
--
-- This file:
--   1. re-creates wfo_employee_document_evidence_scope AS RESTRICTIVE, with the live check unchanged
--      (resume rows pass; evidence rows need WFO_MY_TASK CREATE on the caller's own employee record);
--   2. grants INSERT on the table to authenticated.
-- Every insert must then pass: active organization, temporary-password guard, the evidence scope, AND one
-- permissive rule -- wfo_employee_document_task_insert (own evidence, WFO_MY_TASK CREATE) or
-- wfo_employee_document_self_insert (own resume, WFO_MY_RESUME CREATE). The guard and supersede triggers stay.
-- Supersedes 10_wfo_employee_document_insert_acl_PROPOSED.sql (do not run that file).
-- Rollback: rollbacks/20261104220000_..._rollback.sql.

begin;

do $pre$
declare v_check text;
begin
  if to_regclass('wfo.wfo_employee_document') is null then raise exception 'wfo.wfo_employee_document is missing. Nothing was changed.'; end if;
  if not exists (select 1 from pg_class where oid = 'wfo.wfo_employee_document'::regclass and relrowsecurity) then
    raise exception 'RLS is not enabled on wfo.wfo_employee_document. Nothing was changed.';
  end if;
  if has_table_privilege('anon', 'wfo.wfo_employee_document', 'INSERT') then raise exception 'Drift: anon can INSERT. Nothing was changed.'; end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
        and ((policyname = 'active_organization_only' and permissive = 'RESTRICTIVE' and cmd = 'ALL')
          or (policyname = 'must_change_password_guard' and permissive = 'RESTRICTIVE' and cmd = 'ALL'))) <> 2 then
    raise exception 'The organization / temporary-password restrictive policies are missing. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
        and policyname = 'wfo_employee_document_task_insert' and cmd = 'INSERT'
        and with_check ilike '%document_type_id IS NOT NULL%' and with_check ilike '%WFO_MY_TASK%' and with_check ilike '%auth.uid()%') then
    raise exception 'wfo_employee_document_task_insert is missing or has changed. Nothing was changed.';
  end if;
  select with_check into v_check from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
    and policyname = 'wfo_employee_document_evidence_scope' and cmd = 'INSERT';
  if v_check is null or v_check not ilike '%document_type_id IS NULL%' or v_check not ilike '%WFO_MY_TASK%' or v_check not ilike '%auth.uid()%' then
    raise exception 'wfo_employee_document_evidence_scope is missing or has changed. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_trigger where tgrelid = 'wfo.wfo_employee_document'::regclass
        and tgname = 'trg_wfo_employee_document_guard' and not tgisinternal and tgenabled <> 'D') then
    raise exception 'The evidence guard trigger is missing or disabled. Nothing was changed.';
  end if;
end $pre$;

-- 1. Evidence scope back to RESTRICTIVE, same condition as live.
drop policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document;
create policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document as restrictive for insert to authenticated
  with check (document_type_id is null
    or (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TASK'], 'CREATE')
        and exists (select 1 from wfo.wfo_employee e
                     where e.organization_id = wfo_employee_document.organization_id
                       and e.employee_id = wfo_employee_document.employee_id
                       and e.auth_user_id = auth.uid())));

-- 2. The table permission PostgREST needs before any of the policies above are evaluated.
grant insert on table wfo.wfo_employee_document to authenticated;

do $post$
begin
  if not has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') then raise exception 'Postcheck failed: authenticated cannot INSERT.'; end if;
  if has_table_privilege('anon', 'wfo.wfo_employee_document', 'INSERT') then raise exception 'Postcheck failed: anon can INSERT.'; end if;
  if not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
        and policyname = 'wfo_employee_document_evidence_scope' and permissive = 'RESTRICTIVE' and cmd = 'INSERT') then
    raise exception 'Postcheck failed: evidence scope is not restrictive.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;

-- Verify (read-only):
-- select policyname, permissive, cmd from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document' order by 1;
-- select has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT');
