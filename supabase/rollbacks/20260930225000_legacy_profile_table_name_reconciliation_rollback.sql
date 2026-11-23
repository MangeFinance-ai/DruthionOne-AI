-- Rollback for 20260930225000_legacy_profile_table_name_reconciliation.sql.
--
-- WHAT THIS REVERSES: the single rename. It renames admin.app_user back to admin.app_user_old -- but ONLY when the comment marker written by that
-- migration is on the table, i.e. when THIS migration is what renamed it. A database that never had the rename (the migration was a no-op there), or
-- one where somebody else renamed the table, is left alone with a notice.
--
-- READ BEFORE RUNNING: after this rollback `admin.app_user` does not exist again, and every function body that names it (39 on the live database,
-- among them the resolvers behind 24 RLS policies) fails at run time until the table is renamed forward again. Do not roll this back while any
-- later migration (230000 and up) is applied: they all assume the name.
--
-- Safe to run when the migration was never applied: nothing happens.

begin;

do $$
declare
  v_comment text;
begin
  if to_regclass('admin.app_user') is null then
    raise notice 'Rollback 20260930225000: admin.app_user does not exist; nothing to do.';
    return;
  end if;
  if to_regclass('admin.app_user_old') is not null then
    raise exception 'Rollback 20260930225000: admin.app_user_old already exists; refusing to rename onto it.';
  end if;
  select obj_description('admin.app_user'::regclass, 'pg_class') into v_comment;
  if v_comment is null or v_comment not like 'RENAMED BACK from admin.app_user_old by migration 20260930225000%' then
    raise notice 'Rollback 20260930225000: admin.app_user was not renamed by this migration; left as it is.';
    return;
  end if;
  if to_regprocedure('admin.fn_auth_user_is_active(uuid)') is not null then
    raise exception 'Rollback order: 20260930230000 (and everything after it) is applied and assumes admin.app_user. Roll those back first.';
  end if;
  alter table admin.app_user rename to app_user_old;
  comment on table admin.app_user_old is null;
  raise notice 'Rollback 20260930225000: admin.app_user renamed back to admin.app_user_old.';
end $$;

do $$
begin
  -- Either it is back to the old name, or it was never ours to touch; in no case may BOTH names exist.
  if to_regclass('admin.app_user') is not null and to_regclass('admin.app_user_old') is not null then
    raise exception 'Post-condition failed: both admin.app_user and admin.app_user_old exist.';
  end if;
end $$;

commit;
