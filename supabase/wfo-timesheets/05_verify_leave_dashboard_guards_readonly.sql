-- Read-only verification of the proposed fn_my_leave_dashboard hardening.
-- The applied aggregate fix source was fingerprinted 3866931f5e2c2fa52a59e04163c8dc06.
select md5(pg_get_functiondef(p.oid)) as live_md5,
       p.prosecdef as security_definer, p.proconfig as function_settings,
       pg_get_functiondef(p.oid) as live_definition
from pg_proc p
where p.oid = to_regprocedure('wfo.fn_my_leave_dashboard()');

select coalesce(r.rolname, 'PUBLIC') as grantee, a.privilege_type, a.is_grantable
from pg_proc p
cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
left join pg_roles r on r.oid = a.grantee
where p.oid = to_regprocedure('wfo.fn_my_leave_dashboard()')
order by grantee;
