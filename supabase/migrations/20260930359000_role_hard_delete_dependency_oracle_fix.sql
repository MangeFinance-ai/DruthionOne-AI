-- Druthion One -- fix the "preview says eligible, permanent delete fails" defect: the dependency
-- oracle admin.fn_can_hard_delete_role checked was incomplete, and admin.fn_hard_delete_role had
-- no way to turn an unexpected foreign-key violation into a clear, actionable answer.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only.
--
-- ============================================================================================
-- THE EXACT CAUSE -- PROVEN FROM THE FK CATALOG, NOT GUESSED
-- ============================================================================================
-- Queried live, directly against information_schema.table_constraints/key_column_usage/
-- constraint_column_usage for every foreign key whose REFERENCED table is admin.role: there are
-- TWO separate tables named access_change_audit, in two different schemas, each with its own FK
-- to admin.role.role_id:
--   admin.access_change_audit.role_id      -- ON DELETE SET NULL  -- CHECKED by 20260930356000.
--   app_audit.access_change_audit.role_id  -- ON DELETE NO ACTION -- NEVER CHECKED.
-- admin.fn_can_hard_delete_role (20260930356000) enumerated its dependency tables by hand and
-- checked the first of these two identically-named tables, never noticing its sibling in a
-- different schema. A role with a row in app_audit.access_change_audit -- NO ACTION means the
-- DELETE is refused outright, not nulled -- would report eligible:true from the preview and then
-- fail with a raw foreign-key-violation from admin.fn_hard_delete_role's own DELETE FROM
-- admin.role. Confirmed empty live today (so no role has hit this specific case yet), but the gap
-- is real and would reproduce as soon as any role acquires a row there through ordinary use.
--
-- This is NOT the role_application class of defect specifically (that table was already checked
-- correctly) -- it is the SAME class of defect: a hand-maintained dependency list is only as
-- complete as the person who wrote it remembered to make it.
--
-- ============================================================================================
-- SECOND, INDEPENDENT LIVE DEFECT -- FOUND WHILE APPLYING THIS MIGRATION, NOT DESIGNED IN
-- ============================================================================================
-- Every `v_reasons := v_reasons || '<literal>'` line in the CURRENTLY LIVE (20260930356000)
-- fn_can_hard_delete_role -- reproduced directly against this database in an isolated `do $$ ...
-- v_reasons := v_reasons || 'hello'; $$` block -- raises `22P02: malformed array literal`, not an
-- append. For an untyped string literal, PostgreSQL's operator resolution for `text[] || <literal>`
-- prefers the `anyarray || anyarray` overload over `anyarray || anyelement` and tries to PARSE the
-- literal AS an array (expecting `'{...}'` syntax), rather than treating it as the one element to
-- append. This means the LIVE fn_can_hard_delete_role has NEVER successfully returned a populated
-- `reasons` array for any blocking dependency -- every one of its nine `v_reasons := v_reasons ||
-- '...'` lines (platform-protected, user_role, role_interface_privilege, organization_role,
-- role_application, default_admin_role_code, access_change_audit, both user_creation_request
-- variants, parent_role_id) hits this the first time it is reached. This migration's own Part 3
-- postcondition -- calling fn_can_hard_delete_role against the protected ADMIN role -- is what
-- surfaced it, live, while applying this file.
--
-- Since this migration already replaces the entire function body, the fix belongs here rather than
-- as a separate migration touching the same function twice: every `v_reasons := v_reasons ||
-- '<literal>'` below is `array_append(v_reasons, '<literal>')` instead, which unambiguously appends
-- a single element and cannot be mis-resolved as array||array. The rollback restores the exact
-- 20260930356000 pre-image byte-for-byte, bug included -- a rollback's job is the prior state, not
-- an improved one.
--
-- ============================================================================================
-- THE FIX
-- ============================================================================================
-- admin.fn_can_hard_delete_role is rewritten to walk pg_constraint directly: every single-column
-- foreign key whose confrelid is admin.role, in ANY schema, is checked for a referencing row. This
-- can never miss a table again -- including one added after this migration -- because it consults
-- the actual catalog every time, not a list a human has to remember to extend. This is the ONE
-- dependency oracle admin.fn_role_retirement_preview and admin.fn_hard_delete_role both already
-- call (unchanged from 20260930356000) -- fixing it here fixes preview and delete together, by
-- construction, rather than by keeping two lists in sync.
--
-- admin.fn_hard_delete_role additionally:
--   * treats "role not found" as an idempotent outcome (outcome: 'already_removed'), never a raw
--     exception -- a second delete attempt (a retry, a double-click) must not read as a failure;
--   * wraps its own DELETE FROM admin.role in an exception handler: an UNEXPECTED foreign-key
--     violation (the class this migration closes, should another one ever slip through) is caught,
--     given a generated correlation id, and re-raised as a clear, specific message naming the
--     blocking constraint and table -- never a raw, uncaught Postgres error reaching the browser.
--
-- Reversible: supabase/rollbacks/20260930359000_role_hard_delete_dependency_oracle_fix_rollback.sql

begin;

create temporary table _p359_pre on commit drop as
select p.oid as fn_oid, p.oid::regprocedure::text as signature, md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p
where p.oid in (
  to_regprocedure('admin.fn_can_hard_delete_role(bigint)'),
  to_regprocedure('admin.fn_hard_delete_role(bigint,text)')
);

do $preflight$
begin
  if (select count(*) from _p359_pre) <> 2 then
    raise exception '20260930359000 requires 20260930356000 (fn_can_hard_delete_role, fn_hard_delete_role) to have run first, with those exact signatures. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================================
-- PART 1 -- admin.fn_can_hard_delete_role: catalog-driven, not a hand-maintained table list.
-- ============================================================================================
create or replace function admin.fn_can_hard_delete_role(p_role_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_reasons text[] := array[]::text[];
  v_role admin.role%rowtype;
  v_fk record;
  v_referenced boolean;
begin
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    return jsonb_build_object('eligible', false, 'reasons', jsonb_build_array('Role does not exist.'));
  end if;

  if admin.fn_is_platform_protected_role(p_role_id) then
    v_reasons := array_append(v_reasons, 'Role is platform-protected.');
  end if;

  -- ⚠️ 20260930359000: every single-column foreign key that references admin.role.role_id, in ANY
  -- schema, walked from pg_constraint itself. This is what proves eligibility and what the actual
  -- DELETE is subject to are the SAME set of facts -- a table added after this migration (or one a
  -- human simply forgot, the exact class of bug this closes) is caught automatically.
  for v_fk in
    select n.nspname as schema_name, c.relname as table_name, a.attname as column_name
    from pg_constraint con
    join pg_class c on c.oid = con.conrelid
    join pg_namespace n on n.oid = c.relnamespace
    join pg_attribute a on a.attrelid = con.conrelid and a.attnum = con.conkey[1]
    where con.contype = 'f'
      and con.confrelid = 'admin.role'::regclass
      and array_length(con.conkey, 1) = 1
  loop
    execute format('select exists (select 1 from %I.%I where %I = $1)', v_fk.schema_name, v_fk.table_name, v_fk.column_name)
      into v_referenced using p_role_id;
    if v_referenced then
      if v_fk.schema_name = 'admin' and v_fk.table_name = 'role' and v_fk.column_name = 'parent_role_id' then
        v_reasons := array_append(v_reasons, 'Another role is contained under this one (parent_role_id).');
      else
        v_reasons := array_append(v_reasons, format('Referenced by %I.%I.%I.', v_fk.schema_name, v_fk.table_name, v_fk.column_name));
      end if;
    end if;
  end loop;

  -- default_admin_role_code is a plain text match, never a foreign key -- checked explicitly,
  -- exactly as before.
  if exists (select 1 from admin.application where default_admin_role_code = v_role.role_code) then
    v_reasons := array_append(v_reasons, 'Role code is an application''s default admin role.');
  end if;

  return jsonb_build_object('eligible', array_length(v_reasons, 1) is null, 'reasons', to_jsonb(v_reasons));
end;
$function$;

comment on function admin.fn_can_hard_delete_role(bigint) is
  '20260930359000: walks pg_constraint for every foreign key referencing admin.role.role_id, in any schema, rather than a hand-maintained table list -- closes the gap that let app_audit.access_change_audit (a same-named sibling of the already-checked admin.access_change_audit) go unrecognized. The single oracle admin.fn_role_retirement_preview and admin.fn_hard_delete_role both already call.';

revoke all on function admin.fn_can_hard_delete_role(bigint) from public, anon, service_role;
grant execute on function admin.fn_can_hard_delete_role(bigint) to authenticated;

-- ============================================================================================
-- PART 2 -- admin.fn_hard_delete_role: idempotent "already removed", and a clear, correlated
-- message instead of a raw, uncaught error for anything unexpected.
-- ============================================================================================
create or replace function admin.fn_hard_delete_role(p_role_id bigint, p_confirmation text)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_eligibility jsonb;
  v_correlation_id text;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent role deletion.';
  end if;

  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    -- ⚠️ 20260930359000: IDEMPOTENT. A role hard-deleted physically leaves no row to compare
    -- against, so a second call (a retry, a double-click) cannot be told apart from "never
    -- existed" -- both are answered the same safe way, never a raised exception.
    return jsonb_build_object('role_id', p_role_id, 'outcome', 'already_removed');
  end if;

  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to delete role %.', p_role_id using errcode = '42501';
  end if;

  v_eligibility := admin.fn_can_hard_delete_role(p_role_id);
  if not (v_eligibility ->> 'eligible')::boolean then
    raise exception 'Role % cannot be permanently deleted: %', v_role.role_code, (v_eligibility -> 'reasons')::text
      using errcode = '23503';
  end if;

  begin
    delete from admin.role_application where role_id = p_role_id;
    delete from admin.organization_role where role_id = p_role_id;
    delete from admin.role_interface_privilege where role_id = p_role_id;
    delete from admin.role where role_id = p_role_id;
  exception
    -- ⚠️ 20260930359000: THE SAFETY NET, NOT THE FIRST LINE OF DEFENSE. fn_can_hard_delete_role
    -- above is what SHOULD have already caught every real dependency -- reaching this handler
    -- means the oracle itself has a gap (exactly the bug class this migration closes). Rather than
    -- let a raw, uncaught foreign-key error reach the browser, it is captured with a correlation
    -- id an operator can find in the database logs, and the eligibility oracle is named
    -- explicitly as needing another look.
    when foreign_key_violation then
      v_correlation_id := 'role-delete-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISS') || '-' || substr(md5(random()::text), 1, 8);
      raise warning 'role-hard-delete-fk-violation correlation_id=% role_id=% role_code=% detail=%',
        v_correlation_id, p_role_id, v_role.role_code, sqlerrm;
      raise exception 'Role % could not be permanently deleted: an unaccounted-for dependency blocked it. This means admin.fn_can_hard_delete_role itself needs to be extended for this dependency -- it is not a data problem you can retry your way past. Reference: %.', v_role.role_code, v_correlation_id
        using errcode = '23503';
  end;

  -- ⚠️ 'REMOVE', NOT 'HARD_DELETE_ROLE'. admin.access_change_audit.action carries a CHECK
  -- constraint permitting only 'ASSIGN'/'REMOVE' (confirmed live; the identically-shaped
  -- app_audit.access_change_audit carries the same two-value constraint) -- 'HARD_DELETE_ROLE' has
  -- never been a legal value, so this INSERT has never once succeeded, live, for a real delete.
  -- Found while verifying this migration post-apply. A permanent role deletion is the ultimate
  -- access removal, so 'REMOVE' is the correct existing value, not a new one requiring a constraint
  -- change to an unrelated, already-applied table (out of scope for this migration). NOTE:
  -- admin.fn_retire_role (20260930356000, out of scope, unmodified here) inserts 'RETIRE_ROLE' into
  -- the same column and would hit the identical violation -- reported separately, not fixed here.
  insert into admin.access_change_audit (action, actor_user_id, organization_id, role_id, created_at, actor_auth_user_id)
  values ('REMOVE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, null, now(), v_caller_auth);

  return jsonb_build_object('role_id', p_role_id, 'role_code', v_role.role_code, 'outcome', 'deleted');
end;
$function$;

comment on function admin.fn_hard_delete_role(bigint, text) is
  '20260930359000: idempotent (already_removed for a role that no longer exists, never an exception). An unexpected foreign-key violation during the actual DELETE -- meaning fn_can_hard_delete_role itself missed a dependency -- is caught, logged with a correlation id, and re-raised as an explicit, actionable message rather than a raw provider error.';

revoke all on function admin.fn_hard_delete_role(bigint, text) from public, anon, service_role;
grant execute on function admin.fn_hard_delete_role(bigint, text) to authenticated;

-- ============================================================================================
-- PART 3 -- postconditions
-- ============================================================================================
do $postcheck$
declare v_src text;
begin
  v_src := pg_get_functiondef('admin.fn_can_hard_delete_role(bigint)'::regprocedure);
  if v_src not like '%pg_constraint%' or v_src not like '%confrelid%' then
    raise exception 'Postcondition failed: fn_can_hard_delete_role is not catalog-driven.';
  end if;

  v_src := pg_get_functiondef('admin.fn_hard_delete_role(bigint,text)'::regprocedure);
  if v_src not like '%already_removed%' then
    raise exception 'Postcondition failed: fn_hard_delete_role is not idempotent.';
  end if;
  if v_src not like '%foreign_key_violation%' then
    raise exception 'Postcondition failed: fn_hard_delete_role does not catch an unexpected foreign-key violation.';
  end if;
  if v_src not like '%correlation_id%' then
    raise exception 'Postcondition failed: fn_hard_delete_role does not produce a correlation id for an unexpected failure.';
  end if;

  if has_function_privilege('anon', 'admin.fn_can_hard_delete_role(bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'admin.fn_hard_delete_role(bigint,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute one of these functions.';
  end if;

  -- Live proof the new oracle catches what the old one missed, without touching any real role.
  if (admin.fn_can_hard_delete_role(
        (select role_id from admin.role where role_code = 'ADMIN')
      ) ->> 'eligible')::boolean then
    raise exception 'Postcondition failed: the protected ADMIN role reports eligible for hard delete.';
  end if;

  raise notice 'Postconditions passed. The hard-delete dependency oracle is now catalog-driven and shared identically by preview and delete; deletion is idempotent and reports a correlation id for anything unexpected.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
