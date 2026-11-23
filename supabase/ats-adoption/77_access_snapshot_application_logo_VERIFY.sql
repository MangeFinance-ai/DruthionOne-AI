-- READ-ONLY verification of 77_access_snapshot_application_logo_PROPOSED.sql. Every row: check, result (OK / FAIL), detail.
-- Run it right after 77. It proves the catalog state; the end-to-end proof is manual (see the last comment).
with f as (
  select p.oid, pg_get_functiondef(p.oid) as def, pg_get_userbyid(p.proowner) as owner, p.prosecdef, p.proconfig::text as cfg, p.proacl::text as acl
  from pg_proc p where p.oid = 'admin.fn_current_identity_and_access(bigint)'::regprocedure)
select 'definition_is_the_reviewed_post_77_one' as check,
       case when md5(def) = 'efdda97aa8f8132f0dfe19e9cf16549f' and length(def) = 10124 then 'OK' else 'FAIL' end as result,
       md5(def) || ' len ' || length(def) as detail from f
union all
select 'application_object_emits_logo_path',
       case when position('''is_navigable'', coalesce(a.is_navigable, true), ''logo_path'', a.logo_path,' in def) > 0 then 'OK' else 'FAIL' end, '' from f
union all
select 'owner_postgres_security_definer', case when owner = 'postgres' and prosecdef then 'OK' else 'FAIL' end, owner || ' secdef=' || prosecdef from f
union all
select 'search_path_unchanged', case when cfg = '{"search_path=admin, wfo, auth, pg_temp"}' then 'OK' else 'FAIL' end, coalesce(cfg, '<null>') from f
union all
select 'acl_unchanged', case when acl = '{postgres=X/postgres,service_role=X/postgres,authenticated=X/postgres}' then 'OK' else 'FAIL' end, coalesce(acl, '<null>') from f
union all
select 'anon_cannot_execute_authenticated_can',
       case when not has_function_privilege('anon', oid, 'EXECUTE') and has_function_privilege('authenticated', oid, 'EXECUTE') then 'OK' else 'FAIL' end, '' from f
union all
select 'applications_with_a_logo_set (information)', 'OK',
       coalesce((select string_agg(application_code || '=' || logo_path, ', ' order by application_id) from admin.application where logo_path is not null), 'none')
union all
select 'logo_object_exists_in_public_bucket',
       case when not exists (select 1 from admin.application a where a.logo_path is not null
                              and not exists (select 1 from storage.objects o where o.bucket_id = 'application-logos' and o.name = a.logo_path))
             and (select public from storage.buckets where id = 'application-logos') then 'OK' else 'FAIL' end, '';
-- MANUAL end-to-end proof (after 76 and 77 are both applied, signed in as an org admin of an organization that has DTSATS):
--   the application list returned by admin.fn_current_identity_and_access(<org id>) contains an object with application_code DTSATS and
--   logo_path = '11/logo.png'. Until 76 is applied the DTSATS object is absent for everyone, so the logo has nothing to attach to.
