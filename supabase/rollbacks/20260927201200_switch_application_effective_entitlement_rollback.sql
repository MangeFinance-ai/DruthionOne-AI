-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201200  switch application: effective entitlement  (M-H1)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   admin.fn_switch_application(bigint)   e0ede75e048b → 7b900266c814
--   The CAPTURED LIVE BODY, verbatim, Platform Administrator ceiling included.
--
-- ⚠️ THE TARGET IS 7b900266c814, NOT 307a1779bc09. The stale seed body in
--    seeds/schema_admin_tables_creation.sql has NO Platform Administrator ceiling —
--    it admits an administrator through `v_is_admin or v_is_authorized`, which would
--    hand Platform Root MFIN and WFO. Restoring it would be a privilege escalation
--    dressed as a rollback. It is not used anywhere in this file.
--
-- ⚠️ THIS REOPENS THE ORDINARY-USER FAIL-OPEN ON PURPOSE. The restored gate asks only
--    whether an active organization_application row exists, so from the moment this
--    commits a descendant whose TENANT ROOT's entitlement has been revoked can switch
--    into the application again — its raw row is still active by M-H's design, and
--    that gate reads nothing else. Measured on this exact body before M-H1 was
--    written: effective = false, switch = ALLOWED.
--
--    The Platform Administrator path is unaffected either way: its own branch is
--    strictly stronger than the gate, and every administrator case the gate would
--    have let through was already refused by the ceiling.
--
--    M-H's WRITE guard stays in force regardless, so no NEW row can be created
--    outside the ceiling. What comes back is the read path trusting a raw row that
--    M-H deliberately leaves behind.
--
-- ⚠️ AFTERWARDS fn_effective_organization_application HAS NO CONSUMER AT ALL, which
--    is also why M-H's own rollback stops refusing (its guard R2 counts consumers).
--    Roll M-H back only after this, and only deliberately.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _mh1_rb_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _mh1_rb_pre_ctx on commit drop as
select user_id, active_organization_id, active_application_id from admin.user_context;

do $$
declare
  v_sig text := 'admin.fn_switch_application(bigint)';
  v_txt text;
  v_n   integer;
begin
  -- ── R1. The fix is actually in effect ─────────────────────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from 'e0ede75e048b' then
    raise exception 'ROLLBACK GUARD R1 FAILED: fn_switch_application is % , expected the post-M-H1 body e0ede75e048b.', coalesce(v_txt, 'ABSENT');
  end if;

  -- ── R2. The posture the restored body needs ───────────────────────────────
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_sig);
  if v_txt <> '' then
    raise exception 'ROLLBACK GUARD R2 FAILED: %', v_txt;
  end if;

  -- ── R3. Say out loud how much reopens ─────────────────────────────────────
  select count(*) into v_n
  from admin.organization_application oa
  where oa.status = true
    and not admin.fn_effective_organization_application(oa.organization_id, oa.application_id);
  raise notice 'Guards passed. % active provisioning row(s) are currently NOT effectively entitled; every one becomes switchable again by an ordinary role-holder the moment this commits.', v_n;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- RESTORE — the captured live body, verbatim, ceiling included.
-- CREATE OR REPLACE, never DROP.
-- ═══════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION admin.fn_switch_application(p_application_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  -- Unchanged, and deliberately ahead of the branch: an application that is not provisioned to
  -- the active organization is refused for everyone, Platform Root included.
  if not exists (
    select 1 from admin.organization_application
    where organization_id = v_active_org_id and application_id = p_application_id and status = true
  ) then
    raise exception 'Application % is not provisioned to the active organization.', p_application_id;
  end if;

  if admin.fn_is_confirmed_administrator() then
    -- ⚠️ A CEILING, NOT AN EXTRA ARM. See the header: the ADMIN role holds role_application rows
    --    for ROOT, MFIN and WFO, so an `or` against the ordinary path below would re-admit both
    --    products. Platform Root gets ROOT or nothing, and only from within the control plane.
    v_authorized :=
      admin.fn_is_confirmed_administrator_in_org(v_active_org_id)
      and exists (
        select 1 from admin.application a
        where a.application_id = p_application_id
          and a.application_code = 'ROOT'
          and a.status = true
      );

    if not v_authorized then
      raise exception 'Platform administrators use the Administration application from Druthion Platform Operations.';
    end if;
  else
    select exists (
      select 1
      from admin.user_role ur
      join admin.organization_role orole
        on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
      join admin.role_application ra
        on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
      where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
    ) into v_authorized;

    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$
;

comment on function admin.fn_switch_application(bigint) is
  'Sets the active application for the caller''s active organization. Requires an active organization_application row for that organization; a confirmed Platform Administrator may then use ROOT only, and only where they are confirmed in that organization; otherwise the caller must hold an active role in that organization carrying that application.';

do $$
declare
  v_sig text := 'admin.fn_switch_application(bigint)';
  v_txt text;
  v_bad text;
  v_n   integer;
begin
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from '7b900266c814' then
    raise exception 'ROLLBACK POST-CONDITION FAILED: fn_switch_application is % , expected the captured live body 7b900266c814.', coalesce(v_txt, 'ABSENT');
  end if;

  -- ⚠️ AND THE CEILING CAME BACK WITH IT. A restore that produced a body without
  --    these would be the stale seed shape, which hands Platform Root MFIN and WFO.
  select string_agg(c.frag, ' | ' order by c.frag) into v_bad
  from (values
    ('admin.fn_is_confirmed_administrator_in_org(v_active_org_id)'),
    ('a.application_code = ''ROOT'''),
    ('Platform administrators use the Administration application from Druthion Platform Operations.')
  ) c(frag)
  where position(c.frag in regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')) = 0;
  if v_bad is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the restored body is missing the Platform Administrator ceiling: %', v_bad;
  end if;

  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mh1_rb_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where (a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl)
      and a.signature <> v_sig
    order by a.signature) q;
  if v_bad is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: definitions or ACLs changed that this rollback does not touch: %', v_bad;
  end if;

  select count(*) into v_n from (
    (select user_id, active_organization_id, active_application_id from admin.user_context
     except all select user_id, active_organization_id, active_application_id from _mh1_rb_pre_ctx)
    union all
    (select user_id, active_organization_id, active_application_id from _mh1_rb_pre_ctx
     except all select user_id, active_organization_id, active_application_id from admin.user_context)) d;
  if v_n <> 0 then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % user_context row(s) differ. This rollback must not write data.', v_n;
  end if;

  raise warning 'M-H1 rolled back to the captured live body 7b900266c814, Platform Administrator ceiling included. An ordinary role-holder in a descendant whose tenant root was revoked can switch again: the gate trusts a raw provisioning row alone. M-H''s write guard still prevents NEW out-of-ceiling rows.';
end $$;

commit;

notify pgrst, 'reload schema';
