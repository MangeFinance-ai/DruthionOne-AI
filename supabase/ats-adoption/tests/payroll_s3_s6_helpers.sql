-- LOCAL DATABASE ONLY. Shared helpers for the S3 to S6 SQL tests (files 35 to 39). Chain: runall.sh (12..20b), people_stubs.sql, 27, 28, 31, THIS FILE, then each file and its TEST.
-- Never run against the live project. Test org 190 (currency EUR on purpose: nothing may default to a currency) and org 191.
create function public.t_ok(p_name text, p_cond boolean) returns void language plpgsql as $$ begin
  if p_cond is not true then raise exception 'FAIL: %', p_name; end if; raise notice 'PASS: %', p_name; end $$;
create function public.t_err(p_name text, p_sql text, p_state text, p_like text default null) returns void language plpgsql as $$
declare s text; m text; begin
  begin execute p_sql; exception when others then get stacked diagnostics s = returned_sqlstate, m = message_text;
    if s <> p_state or (p_like is not null and position(p_like in m) = 0) then raise exception 'FAIL: % (got % "%")', p_name, s, m; end if;
    raise notice 'PASS: %', p_name; return; end;
  raise exception 'FAIL: % (no error raised)', p_name; end $$;
create function public.as_user(p_user text, p_org bigint, p_must boolean default false) returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', p_user, false); perform set_config('app.org', p_org::text, false); perform set_config('app.must_change', p_must::text, false); end $$;
grant execute on function public.t_ok(text, boolean), public.t_err(text, text, text, text), public.as_user(text, bigint, boolean) to authenticated;
grant usage on schema public to authenticated;
create or replace function admin.fn_session_account_usable() returns boolean language sql stable as $$ select true $$;   -- live: the Auth account is usable

insert into admin.organization (organization_id, organization_code, organization_name, currency_code, status) values (190, 'T190', 'Test org 190', 'EUR', true), (191, 'T191', 'Test org 191', 'USD', true);
-- one role per privilege shape, all application 4 (MFIN); interfaces are added by each slice's test through the real INSERT, then this helper grants below
insert into admin.role (role_code, role_name, application_id) values ('T_RO', 'read only', 4), ('T_FULL', 'all privileges', 4), ('T_NOEXPORT', 'read + update, no export', 4);
-- f1 read-only, f2 full, f3 read + update without export or download, f4 an organization admin of org 191 (a different organization)
create function public.grant_test_roles(p_codes text[]) returns void language plpgsql as $$ begin
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW' from admin.role r cross join admin.application_interface i cross join admin.privilege p
  where i.interface_code = any (p_codes)
    and ((r.role_code = 'T_RO' and p.privilege_code = 'READ')
      or (r.role_code = 'T_FULL' and p.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE', 'APPROVE', 'PUBLISH', 'DOWNLOAD', 'EXPORT'))
      or (r.role_code = 'T_NOEXPORT' and p.privilege_code in ('READ', 'UPDATE', 'CREATE')))
  on conflict do nothing;
  insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select u.id::uuid, u.org, r.role_id, i.interface_id from (values
    ('00000000-0000-0000-0000-0000000000f1', 190, 'T_RO'), ('00000000-0000-0000-0000-0000000000f2', 190, 'T_FULL'),
    ('00000000-0000-0000-0000-0000000000f3', 190, 'T_NOEXPORT'), ('00000000-0000-0000-0000-0000000000f4', 191, 'T_FULL')) u(id, org, rc)
  join admin.role r on r.role_code = u.rc cross join admin.application_interface i where i.interface_code = any (p_codes)
  and not exists (select 1 from admin.user_role x where x.auth_user_id = u.id::uuid and x.organization_id = u.org and x.role_id = r.role_id and x.interface_id = i.interface_id);
end $$;
