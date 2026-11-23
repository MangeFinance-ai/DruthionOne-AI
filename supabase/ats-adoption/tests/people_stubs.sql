-- LOCAL DATABASE ONLY. Extra stand-ins for files 27/28 (run after local_stubs.sql). Never run against the live project.
-- Mirrors what the live discovery shows: RLS + the 5 policies on wfo_employee_compensation (roles public), mfin bank helpers (REAL ones are pgcrypto/HMAC, stubbed here), department table.
create schema if not exists mfin;
alter table wfo.wfo_employee add column if not exists department_id bigint, add column if not exists hire_date date;
create table wfo.wfo_department (department_id bigint primary key, organization_id bigint not null, department_name text not null);
-- stub "encryption": proves the ciphertext is not the number; the real helper is pgp_sym_encrypt with a key from mfin.fn_mfin_bank_key()
create function mfin.fn_mfin_bank_encrypt(p text) returns bytea language sql security definer set search_path to 'pg_temp' as $$ select convert_to('ENC:' || reverse(p), 'UTF8') $$;
create function mfin.fn_mfin_bank_fingerprint(p text) returns text language sql security definer set search_path to 'pg_temp' as $$ select md5('fp:' || p) $$;
revoke all on function mfin.fn_mfin_bank_encrypt(text), mfin.fn_mfin_bank_fingerprint(text) from public, anon, authenticated;
grant usage on schema wfo, admin, mfin, auth to authenticated;  -- live: usage on wfo/admin for authenticated; mfin helpers are NOT executable (revoked above)
grant execute on all functions in schema admin to authenticated;
grant select on wfo.wfo_employee, wfo.wfo_department, wfo.wfo_employee_compensation to authenticated;
grant insert, update, delete on wfo.wfo_employee_compensation to authenticated;   -- live: table API is open to authenticated, RLS is the gate
alter table wfo.wfo_employee_compensation enable row level security;
create policy active_organization_only on wfo.wfo_employee_compensation as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id()))) with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_employee_compensation as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_employee_compensation_select on wfo.wfo_employee_compensation for select using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMP_COMPENSATION'::text], 'READ'::text));
create policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMP_COMPENSATION'::text], 'CREATE'::text));
create policy wfo_employee_compensation_update on wfo.wfo_employee_compensation for update using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMP_COMPENSATION'::text], 'UPDATE'::text)) with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMP_COMPENSATION'::text], 'UPDATE'::text));
create policy wfo_employee_compensation_delete on wfo.wfo_employee_compensation for delete using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMP_COMPENSATION'::text], 'DELETE'::text));
-- live: the privilege check is SECURITY DEFINER (it reads role tables the caller cannot)
alter function admin.fn_has_interface_privilege_in_org(bigint, text[], text) security definer set search_path to 'admin', 'pg_temp';
