-- Druthion One / MFin v2 Sprint 7.5, migration E — the repair function fn_mfin_post_pending_for_organization is not callable by a client role.
-- Forward-only. Rollback: supabase/rollbacks/20261109150000_mfin_post_pending_not_client_callable_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. APPLY ORDER IS A, C, D, B, THEN E. Rollback order is E, B, D, C, A.
--    E has no dependency on A to D (it touches no held-invoice object) but is applied after B so the held-invoice switch is the first thing on.
--
-- WHY. fn_mfin_post_pending_for_organization(p_organization_id) posts every ACTIVE document that has no journal entry, with NO hold test, so
-- it would post (and so lock) a held invoice (GAPS G43). It is not scheduled and no screen calls it. Callers in the repository, searched in
-- src/, supabase/functions/, e2e/ and supabase/ (the same search as docs/mfin-v2/SPRINT75-MAP.md, finding 4): NONE from a client. The only
-- SQL callers are fn_mfin_post_pending_documents() (SECURITY DEFINER: it runs as its owner, so it does not need the caller to hold EXECUTE
-- here) and 20260930231000's own BACKLOG loop (runs as postgres). So taking EXECUTE away from the client roles removes nothing that works.
--
-- WHAT IT DOES. For EVERY overload of mfin.fn_mfin_post_pending_for_organization (the live signature is not known to the repository: the
-- 20260930231000 text says (bigint), a UUID-native database may differ), it
--   1. records which of PUBLIC, anon and authenticated held EXECUTE, and whether with grant option, in mfin.migration_acl_backup_20261109150000;
--   2. revokes EXECUTE from PUBLIC, anon and authenticated (PUBLIC is included on purpose: a grant to PUBLIC reaches every role, so revoking
--      only anon and authenticated would change nothing).
-- Nothing else is touched. The owner of the function, postgres and service_role keep what they had. It is idempotent: a second run finds
-- nothing granted, records nothing new (the first record is kept) and revokes nothing.
--
-- ⚠️ KNOWN ISSUE (not fixed here, not authorised): fn_mfin_post_pending_documents() — the session RPC that the hard close message points to
--    ("Accounting → Post pending") — stays executable by authenticated and calls this function for the caller's organization, so a user with
--    CREATE on MFIN_ACC_BATCH can still post every unposted document, held invoices included, through it. E closes the direct door only.
--    GAPS G43 and the merge checklist say so.

begin;

create table if not exists mfin.migration_acl_backup_20261109150000 (
  function_signature text not null,
  grantee text not null,                       -- 'PUBLIC', 'anon' or 'authenticated'
  is_grantable boolean not null default false,
  saved_at timestamptz not null default now(),
  primary key (function_signature, grantee)
);
alter table mfin.migration_acl_backup_20261109150000 enable row level security;
revoke all on mfin.migration_acl_backup_20261109150000 from public, anon, authenticated;
comment on table mfin.migration_acl_backup_20261109150000 is
  'MFin v2 Sprint 7.5 migration E: who held EXECUTE on fn_mfin_post_pending_for_organization before it was revoked. Read by the rollback, which drops it.';

do $e$
declare r record; v_n int := 0; v_role text;
begin
  for r in
    select p.oid, p.oid::regprocedure::text as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_post_pending_for_organization'
  loop
    v_n := v_n + 1;
    -- A NULL ACL means the default: EXECUTE for PUBLIC (and the owner). aclexplode of the default shows exactly that.
    insert into mfin.migration_acl_backup_20261109150000 (function_signature, grantee, is_grantable)
    select r.sig, case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end, a.is_grantable
    from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    where p.oid = r.oid and a.privilege_type = 'EXECUTE'
      and (a.grantee = 0 or pg_get_userbyid(a.grantee) in ('anon', 'authenticated'))
    on conflict (function_signature, grantee) do nothing;

    execute format('revoke execute on function %s from public', r.sig);
    foreach v_role in array array['anon', 'authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('revoke execute on function %s from %I', r.sig, v_role);
      end if;
    end loop;
  end loop;
  if v_n = 0 then
    raise notice 'migration E: mfin.fn_mfin_post_pending_for_organization does not exist in this database; nothing to revoke.';
  end if;
end $e$;

notify pgrst, 'reload schema';

commit;
