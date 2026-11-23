-- Druthion One -- STAGE 10: FINAL DROP of the retired admin.app_user table.
--
-- SEPARATELY INVOKED ONLY. This file deliberately lives outside migrations/ so an
-- ordinary unattended migration deployment cannot execute it. Run it in one
-- database session after the logical backup restoration test, client cutover,
-- controlled-login gate and quarantine observation are complete.
--
-- Required confirmations in that same session:
--   set druthion.app_user_backup_confirmed = 'yes';
--   set druthion.cutover_clients_confirmed = 'yes';
--   set druthion.controlled_logins_confirmed = 'yes';
--   set druthion.quarantine_observation_confirmed = 'yes';
--
-- The fourth confirmation means the operator inspected database/API/Edge Function
-- logs for the documented observation interval and found no attempted access to
-- admin.app_user_quarantine_20261007. The database cannot infer that external-log
-- fact by itself, so it is an explicit operator assertion, not a guessed signal.
begin;

do $pre$
declare
  v text;
  v_admin uuid;
  v_expected_admin uuid;
  v_n bigint;
begin
  if coalesce(current_setting('druthion.app_user_backup_confirmed', true), '') <> 'yes' then
    raise exception 'Backup not confirmed. Create and restore-test the logical recovery backup, then set druthion.app_user_backup_confirmed = ''yes'' in this session. Nothing was changed.';
  end if;
  if coalesce(current_setting('druthion.cutover_clients_confirmed', true), '') <> 'yes' then
    raise exception 'Clients not confirmed. Deploy the UUID/wfo_employee frontend and Edge Functions, then set druthion.cutover_clients_confirmed = ''yes'' in this session. Nothing was changed.';
  end if;
  if coalesce(current_setting('druthion.controlled_logins_confirmed', true), '') <> 'yes' then
    raise exception 'Controlled logins not confirmed. Complete every required persona login, then set druthion.controlled_logins_confirmed = ''yes'' in this session. Nothing was changed.';
  end if;
  if coalesce(current_setting('druthion.quarantine_observation_confirmed', true), '') <> 'yes' then
    raise exception 'Quarantine observation not confirmed. Inspect runtime logs for legacy-table access, then set druthion.quarantine_observation_confirmed = ''yes'' in this session. Nothing was changed.';
  end if;
  if to_regclass('admin.app_user_quarantine_20261007') is null then
    raise exception 'The quarantine table is not present. Nothing was changed.';
  end if;
  if to_regclass('admin.app_user') is not null then
    raise exception 'admin.app_user still exists under its active name. Nothing was changed.';
  end if;

  select count(*) into v_n
  from auth.users
  where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  if v_n <> 1 then
    raise exception 'Administrator verification failed: expected exactly one active admin@druthion.com Auth UUID, found %. Nothing was changed.', v_n;
  end if;
  select id into v_admin
  from auth.users
  where lower(email::text) = 'admin@druthion.com' and deleted_at is null;
  select (row_data ->> 'administrator_auth_user_id')::uuid into v_expected_admin
  from app_audit.cutover_deleted_row_archive
  where migration = '20261007102000'
    and table_name = 'verification.20261007102000';
  if v_expected_admin is null or v_admin is distinct from v_expected_admin
     or not exists (
       select 1 from admin.user_role ur
       join admin.role ro on ro.role_id = ur.role_id
       where ur.auth_user_id = v_admin and ur.status
         and ro.role_code = 'ADMIN' and ro.organization_id is null and ro.status)
     or (select count(*) from wfo.wfo_employee e where e.auth_user_id = v_admin) <> 1 then
    raise exception 'Administrator verification failed: cleanup-archived exact Auth UUID -> one WFO employee -> active global ADMIN. Nothing was changed.';
  end if;

  -- First zero-dependency inventory, while the table retains its quarantine name.
  select string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') into v
  from pg_constraint c
  where c.contype = 'f' and c.confrelid = 'admin.app_user_quarantine_20261007'::regclass
    and c.conrelid <> 'admin.app_user_quarantine_20261007'::regclass;
  if v is not null then raise exception 'Foreign keys still reference the quarantine table: %. Nothing was changed.', v; end if;

  select string_agg(distinct p.oid::regprocedure::text, ', ') into v
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where p.prokind in ('f', 'p')
    and n.nspname not in ('pg_catalog', 'information_schema', 'extensions', 'auth', 'storage', 'realtime', 'vault', 'graphql', 'graphql_public', 'pgsodium', 'supabase_functions', 'net', 'cron')
    and regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '/\*.*?\*/', '', 'g') ~ '\yapp_user(_quarantine_20261007)?\y|fn_caller_user_id|fn_legacy_user_id_for|fn_is_active_app_user';
  if v is not null then raise exception 'Functions still reference the legacy table or helpers: %. Nothing was changed.', v; end if;

  select string_agg(schemaname || '.' || tablename || ' ' || policyname, ', ') into v
  from pg_policies where coalesce(qual, '') || coalesce(with_check, '') ~ '\yapp_user(_quarantine_20261007)?\y';
  if v is not null then raise exception 'Policies still reference the legacy table: %. Nothing was changed.', v; end if;

  select string_agg(schemaname || '.' || viewname, ', ') into v
  from (select schemaname, viewname, definition from pg_views union all select schemaname, matviewname, definition from pg_matviews) x
  where schemaname not in ('pg_catalog', 'information_schema') and definition ~ '\yapp_user(_quarantine_20261007)?\y';
  if v is not null then raise exception 'Views still reference the legacy table: %. Nothing was changed.', v; end if;

  select string_agg(distinct c.relnamespace::regnamespace::text || '.' || c.relname || ' ' || t.tgname, ', ') into v
  from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_proc p on p.oid = t.tgfoid
  where not t.tgisinternal and c.oid <> 'admin.app_user_quarantine_20261007'::regclass
    and p.prosrc ~ '\yapp_user(_quarantine_20261007)?\y';
  if v is not null then raise exception 'Triggers still use the legacy table: %. Nothing was changed.', v; end if;

  select string_agg(table_schema || '.' || table_name || '.' || column_name, ', ') into v
  from information_schema.columns
  where column_default ~* 'app_user|fn_caller_user_id|fn_legacy_user_id_for'
    and table_schema not in ('pg_catalog', 'information_schema');
  if v is not null then raise exception 'Column defaults still use the legacy table: %. Nothing was changed.', v; end if;

  select count(*) into v_n
  from admin.app_user_quarantine_20261007 q
  join auth.users u on u.id = q.auth_user_id and u.deleted_at is null
    and (u.banned_until is null or u.banned_until <= now())
  where q.status
    and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = q.auth_user_id)
    and not admin.fn_global_admin_principal(q.auth_user_id);
  if v_n > 0 then
    raise exception '% active login identities have no canonical employee record and are not global administrators. Nothing was changed.', v_n;
  end if;
end $pre$;

-- Return the quarantined table to its canonical name only inside this transaction;
-- no application session can observe the rename before the transaction commits.
alter table admin.app_user_quarantine_20261007 rename to app_user;

-- Re-run the zero-dependency inventory immediately before the exact plain DROP.
do $immediate_inventory$
declare v text;
begin
  select string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') into v
  from pg_constraint c
  where c.contype = 'f' and c.confrelid = 'admin.app_user'::regclass
    and c.conrelid <> 'admin.app_user'::regclass;
  if v is not null then raise exception 'Immediate pre-drop inventory found foreign keys: %.', v; end if;

  select string_agg(distinct p.oid::regprocedure::text, ', ') into v
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where p.prokind in ('f', 'p')
    and n.nspname in ('admin', 'wfo', 'mfin', 'app_audit', 'public')
    and regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '/\*.*?\*/', '', 'g') ~ '\yapp_user\y';
  if v is not null then raise exception 'Immediate pre-drop inventory found functions: %.', v; end if;

  if exists (select 1 from pg_policies where coalesce(qual, '') || coalesce(with_check, '') ~ '\yapp_user\y')
     or exists (select 1 from pg_views where schemaname in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and definition ~ '\yapp_user\y') then
    raise exception 'Immediate pre-drop inventory found a policy or view reference.';
  end if;
end $immediate_inventory$;

drop table admin.app_user;

commit;
notify pgrst, 'reload schema';
