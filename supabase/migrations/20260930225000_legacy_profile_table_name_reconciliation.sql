-- STAGE 0 (PROPOSED -- needs an explicit decision before it is applied anywhere): give the legacy profile table its name back.
--
-- NOT APPLIED to any database. Sorts BEFORE 20260930230000 on purpose: every later migration in this repository (230000 onwards) creates an
-- index, a trigger and dozens of function bodies against `admin.app_user`, and cannot run on a database where that name does not exist.
-- ROLLBACK: supabase/rollbacks/20260930225000_legacy_profile_table_name_reconciliation_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   On 2026-09-26 a read-only look at the live DruthionOne database found that `admin.app_user` had been RENAMED to `admin.app_user_old`
--   (a plain table rename made outside the migration system: the table's index, primary key and sequence still carry the `app_user_*` names, and no
--   file in any branch of this repository mentions `app_user_old`). A rename follows dependencies by OID, so every foreign key, view and RLS policy
--   kept working -- but function BODIES are text and resolve the name when they run. 39 functions name `admin.app_user`; among them the resolvers
--   every privilege check and 24 RLS policies on 21 tables call (`admin.fn_caller_user_id()` now raises "relation admin.app_user does not exist").
--   The full inventory is docs/LEGACY-PROFILE-TABLE-AUDIT.md.
--
--   The staged retirement (Auth UUID backfill -> employee/admin backfill -> migrate callers -> remove legacy writes -> validate -> archive) reaches
--   its LAST step, "archive", first. This file puts the table back to where the retirement currently stands -- Stage 0 -- so that the migrations for
--   Stages 1 and 2 (this repository's 230000 ... 320000) can be rehearsed and applied in order. The ARCHIVE rename is a deliberate, reviewed change at
--   the END of the retirement (docs/LEGACY-PROFILE-TABLE-AUDIT.md, Stage 6), not a side effect that arrives before the callers have moved.
--
-- ============================================================================================
-- WHAT THIS FILE DOES -- and does not do
-- ============================================================================================
--   * If `admin.app_user` already exists: NOTHING. A database that never saw the rename is unaffected.
--   * If only `admin.app_user_old` exists: `ALTER TABLE admin.app_user_old RENAME TO app_user` and a comment recording that it did. One statement, no data
--     is read, moved, copied or deleted; the table, its rows, keys, indexes, sequence, policies, triggers and grants are the same objects.
--   * If BOTH exist, or NEITHER: it stops. A second table with that name is somebody else's data; guessing which is the real one is not a decision a
--     migration may make.
--   * It never drops, truncates, copies or renames anything else, and never touches a row.
--   The rollback renames the table back, but ONLY if this migration is what renamed it (the comment marker), so it cannot undo a rename someone else made.

begin;

do $$
declare
  v_new regclass := to_regclass('admin.app_user');
  v_old regclass := to_regclass('admin.app_user_old');
  v_kind "char";
  v_pk   boolean;
  v_rows bigint;
begin
  if v_new is not null and v_old is null then
    raise notice '20260930225000: admin.app_user exists; nothing to reconcile.';
    return;
  end if;
  if v_new is not null and v_old is not null then
    raise exception '20260930225000: BOTH admin.app_user and admin.app_user_old exist. Refusing to guess which one is the profile table; decide by hand (docs/LEGACY-PROFILE-TABLE-AUDIT.md).';
  end if;
  if v_new is null and v_old is null then
    raise exception '20260930225000: neither admin.app_user nor admin.app_user_old exists.';
  end if;

  -- Only the table we expect: an ordinary (or partitioned) table with the profile key and the Auth link.
  select c.relkind into v_kind from pg_class c where c.oid = v_old;
  if v_kind not in ('r', 'p') then
    raise exception '20260930225000: admin.app_user_old is not a table (relkind %).', v_kind;
  end if;
  select exists (select 1 from pg_index i where i.indrelid = v_old and i.indisprimary) into v_pk;
  if not v_pk
     or not exists (select 1 from pg_attribute a where a.attrelid = v_old and a.attname = 'user_id' and not a.attisdropped)
     or not exists (select 1 from pg_attribute a where a.attrelid = v_old and a.attname = 'auth_user_id' and not a.attisdropped)
     or not exists (select 1 from pg_attribute a where a.attrelid = v_old and a.attname = 'email' and not a.attisdropped) then
    raise exception '20260930225000: admin.app_user_old does not have the shape of the legacy profile table (primary key, user_id, auth_user_id, email).';
  end if;

  execute format('select count(*) from %s', v_old) into v_rows;
  alter table admin.app_user_old rename to app_user;
  execute format('comment on table admin.app_user is %L',
    'RENAMED BACK from admin.app_user_old by migration 20260930225000 (Stage 0 of the legacy profile-table retirement); rows at the time: ' || v_rows);
  raise notice '20260930225000: renamed admin.app_user_old to admin.app_user (% rows, unchanged).', v_rows;
end $$;

-- POST-CONDITIONS -- the transaction rolls back if any is false.
do $$
begin
  if to_regclass('admin.app_user') is null then
    raise exception 'Post-condition failed: admin.app_user does not exist.';
  end if;
  if to_regclass('admin.app_user_old') is not null then
    raise exception 'Post-condition failed: admin.app_user_old still exists.';
  end if;
  -- The resolvers every policy calls must work again (they raised 42P01 while the name was missing).
  perform admin.fn_caller_user_id();
end $$;

commit;
