-- 77_access_snapshot_application_logo_PROPOSED.sql
-- STATUS: PROPOSED. Not applied to live. Never `supabase db push`.
--
-- WHY: admin.fn_current_identity_and_access(bigint) builds each application object without `logo_path`, so the launcher cards and the
--   application switcher cannot show an application's logo even when admin.application.logo_path is set (DTSATS: 11/logo.png in the public
--   `application-logos` bucket). The frontend (access.service.ts, product-catalog.ts, ProductLauncher.tsx, context-switcher-lists.tsx) already
--   reads `logo_path` and falls back to the icon when it is absent, so this migration and the frontend can ship in either order.
-- WHAT: exactly one additive key, 'logo_path', a.logo_path, in the application object, directly after 'is_navigable'. Nothing else changes.
-- HOW:  the 10 KB function body is NOT retyped. The migration reads the live definition, refuses unless it is the reviewed one
--   (md5 f6066a1d..., length 10098, taken 2026-11-13), inserts the one key at an anchor that must occur exactly once, re-creates the
--   function, and refuses unless the result has the expected md5 (efdda97a..., length 10124). CREATE OR REPLACE keeps owner and
--   EXECUTE grants; the migration also asserts owner, SECURITY DEFINER, search_path and ACL are unchanged. Any drift raises (55000)
--   and the whole transaction rolls back, so a changed function is re-reviewed, never overwritten.
-- ROLLBACK: supabase/rollbacks/77_access_snapshot_application_logo_PROPOSED_rollback.sql (exact inverse; restores md5 f6066a1d...).
begin;

do $m$
declare
  c_fn     constant regprocedure := 'admin.fn_current_identity_and_access(bigint)'::regprocedure;
  c_before constant text := 'f6066a1dae961e7c7279001ccad436dd';
  c_after  constant text := 'efdda97aa8f8132f0dfe19e9cf16549f';
  c_anchor constant text := '''route'', a.route, ''display_order'', a.display_order, ''is_navigable'', coalesce(a.is_navigable, true),';
  c_key    constant text := ' ''logo_path'', a.logo_path,';
  c_acl    constant text := '{postgres=X/postgres,service_role=X/postgres,authenticated=X/postgres}';
  c_cfg    constant text := '{"search_path=admin, wfo, auth, pg_temp"}';
  v_def    text;
  v_new    text;
  v_owner  text;
  v_secdef boolean;
  v_cfg    text;
  v_acl    text;
begin
  v_def := pg_get_functiondef(c_fn);
  if md5(v_def) <> c_before then
    raise exception '77: admin.fn_current_identity_and_access is not the reviewed definition (md5 %). Re-review before applying.', md5(v_def) using errcode = '55000';
  end if;
  if (length(v_def) - length(replace(v_def, c_anchor, ''))) / length(c_anchor) <> 1 then
    raise exception '77: the application-object anchor does not occur exactly once.' using errcode = '55000';
  end if;
  select pg_get_userbyid(p.proowner), p.prosecdef, p.proconfig::text, p.proacl::text into v_owner, v_secdef, v_cfg, v_acl from pg_proc p where p.oid = c_fn;
  if v_owner <> 'postgres' or not v_secdef or v_cfg is distinct from c_cfg or v_acl is distinct from c_acl then
    raise exception '77: owner, SECURITY DEFINER, search_path or ACL differ from the reviewed function.' using errcode = '55000';
  end if;

  v_new := replace(v_def, c_anchor, c_anchor || c_key);
  if md5(v_new) <> c_after then
    raise exception '77: the rewritten definition does not match the reviewed result (md5 %).', md5(v_new) using errcode = '55000';
  end if;
  execute v_new;

  -- postcheck: the live function is now exactly the reviewed result, and nothing but the body changed
  if md5(pg_get_functiondef(c_fn)) <> c_after then
    raise exception '77: postcheck failed: the live definition is not the expected one.' using errcode = '55000';
  end if;
  select pg_get_userbyid(p.proowner), p.prosecdef, p.proconfig::text, p.proacl::text into v_owner, v_secdef, v_cfg, v_acl from pg_proc p where p.oid = c_fn;
  if v_owner <> 'postgres' or not v_secdef or v_cfg is distinct from c_cfg or v_acl is distinct from c_acl then
    raise exception '77: postcheck failed: owner, SECURITY DEFINER, search_path or ACL changed.' using errcode = '55000';
  end if;
end
$m$;

commit;
