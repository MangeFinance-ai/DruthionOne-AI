-- LOCAL DATABASE ONLY. Stand-ins for the two live mfin helpers file 37 stands on. NOT the live bodies (neither is in the repo).
-- fn_mfin_bank_decrypt: the counterpart of the stub encrypt in people_stubs.sql.
-- fn_mfin_can_reveal_bank: stubbed with EXACTLY the rule the owner described: true for a usable session account holding an active ORG_ADMIN or FINAD role in that organization.
create or replace function mfin.fn_mfin_bank_decrypt(p bytea) returns text language sql security definer set search_path to 'pg_temp' as $$ select reverse(substr(convert_from(p, 'UTF8'), 5)) $$;
revoke all on function mfin.fn_mfin_bank_decrypt(bytea) from public, anon, authenticated;
insert into admin.role (role_code, role_name, application_id) select 'FINAD', 'finance admin', 4 where not exists (select 1 from admin.role where role_code = 'FINAD');
create or replace function mfin.fn_mfin_can_reveal_bank(p_organization_id bigint, p_owner_type text) returns boolean language sql stable security definer set search_path to 'admin', 'pg_temp' as $$
  select admin.fn_session_account_usable() and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.auth_user_id = auth.uid() and ur.organization_id = p_organization_id and ur.status and r.status and r.role_code in ('ORG_ADMIN', 'FINAD')) $$;
revoke all on function mfin.fn_mfin_can_reveal_bank(bigint, text) from public, anon;
grant execute on function mfin.fn_mfin_can_reveal_bank(bigint, text) to authenticated;
