-- Druthion One -- PILOT UUID-TWIN BACKFILL (project ftvphmlllttgtpmmgzvp, pilot/test only). Runs AFTER 20261009100000_pilot_identity_integrity_bridge.sql (which adds the empty twin columns).
-- SCOPE (decided from the local rehearsal): ONLY the three audit tables whose rows are untouched by triggers (app_audit.user_login_session, admin.user_activation_event, admin.organization_deletion_manifest = 630 rows).
-- EXCLUDED, on purpose: 12 columns / 28 rows on admin.role and 6 wfo tables (wfo_project, wfo_employee_personal, wfo_employee_project, wfo_employee_manager_history, wfo_process_template). Their BEFORE UPDATE triggers
-- either REFUSE the update (admin.role: system roles need a Platform Administrator session; wfo_process_template / stamp-audit: no session) or ACCEPT it but overwrite updated_at and set the legacy updated_by to NULL --
-- i.e. they would destroy the history this backfill exists to keep. The original migration avoided that with session_replication_role=replica, which is not used here. Those rows keep their legacy values and empty twins.
-- WHY: 20261007100000 backfilled each numeric actor/audit id to its Auth UUID from admin.app_user, which the pilot's ad-hoc phases dropped. 15 legacy columns still hold 658 populated ids with no twin.
-- SOURCE OF THE MAP (no email matching, no guessing): the surviving rows of admin.user_organization, admin.user_role and admin.user_context that carry BOTH user_id and auth_user_id. A legacy id is used ONLY if it pairs to
-- exactly ONE auth_user_id across all three tables. A row whose id has no such pair (or more than one) is left alone: legacy value kept, twin empty.
-- NO session_replication_role / trigger / FK / RLS bypass: the rows are updated under their normal triggers (the rehearsal reports their effect).
-- Every twin it fills is recorded (table, legacy column, twin column, primary key, value) in app_audit.twin_backfill_20261009110000, so the rollback nulls exactly those and nothing else.
begin;

do $pre$ declare c record; v_missing text; begin
  if to_regclass('admin.app_user') is not null then raise exception 'backfill: admin.app_user exists -- use the original 20261007100000 backfill instead. Nothing was changed.'; end if;
  if to_regclass('app_audit.twin_backfill_20261009110000') is not null then raise exception 'backfill: already applied (tracking table exists). Nothing was changed.'; end if;
  select string_agg(t || '.' || tw, ', ') into v_missing from (values
      ('app_audit.user_login_session', 'app_user_id', 'auth_user_id'),
      ('admin.user_activation_event', 'app_user_id', 'auth_user_id'),
      ('admin.organization_deletion_manifest', 'actor_user_id', 'actor_auth_user_id')
    ) v(t, l, tw) where not exists (select 1 from information_schema.columns i where i.table_schema = split_part(v.t, '.', 1) and i.table_name = split_part(v.t, '.', 2) and i.column_name = v.tw);
  if v_missing is not null then raise exception 'backfill: twin column(s) missing (run the bridge first): %. Nothing was changed.', v_missing; end if;
end $pre$;

create table app_audit.twin_backfill_20261009110000 (
  table_name text not null, legacy_col text not null, twin_col text not null, row_pk jsonb not null, twin_value uuid not null, filled_at timestamptz not null default now(),
  primary key (table_name, twin_col, row_pk)
);
alter table app_audit.twin_backfill_20261009110000 enable row level security;
revoke all on app_audit.twin_backfill_20261009110000 from public, anon, authenticated;

create temporary table _pairs on commit drop as
  select user_id, min(auth_user_id::text)::uuid as auth_user_id from (
    select user_id, auth_user_id from admin.user_organization where user_id is not null and auth_user_id is not null
    union select user_id, auth_user_id from admin.user_role where user_id is not null and auth_user_id is not null
    union select user_id, auth_user_id from admin.user_context where user_id is not null and auth_user_id is not null
  ) s group by user_id having count(distinct auth_user_id) = 1;

do $bf$
declare c record; v_pk text; v_candidates bigint; v_filled bigint; v_total bigint := 0; v_left bigint;
begin
  for c in select * from (values
      ('app_audit.user_login_session', 'app_user_id', 'auth_user_id'),
      ('admin.user_activation_event', 'app_user_id', 'auth_user_id'),
      ('admin.organization_deletion_manifest', 'actor_user_id', 'actor_auth_user_id')
    ) v(t, l, tw) loop
    select string_agg(format('%L, x.%I', a.attname, a.attname), ', ' order by a.attnum) into v_pk
      from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey) where i.indrelid = c.t::regclass and i.indisprimary;
    if v_pk is null then raise exception 'backfill: % has no primary key, cannot record the rows. Rolling back.', c.t; end if;
    execute format('select count(*) from %s x join _pairs p on p.user_id = x.%I where x.%I is null', c.t, c.l, c.tw) into v_candidates;
    execute format('with u as (update %s x set %I = p.auth_user_id from _pairs p where p.user_id = x.%I and x.%I is null returning jsonb_build_object(%s) as pk, p.auth_user_id as val)
                    insert into app_audit.twin_backfill_20261009110000 (table_name, legacy_col, twin_col, row_pk, twin_value) select %L, %L, %L, pk, val from u', c.t, c.tw, c.l, c.tw, v_pk, c.t, c.l, c.tw);
    get diagnostics v_filled = row_count;
    if v_filled <> v_candidates then raise exception 'backfill: % filled % of % mappable rows. Rolling back.', c.t || '.' || c.tw, v_filled, v_candidates; end if;
    execute format('select count(*) from %s x join _pairs p on p.user_id = x.%I where x.%I is null', c.t, c.l, c.tw) into v_left;
    if v_left <> 0 then raise exception 'backfill: % still has % mappable row(s) without a twin. Rolling back.', c.t || '.' || c.tw, v_left; end if;
    v_total := v_total + v_filled;
    raise notice 'backfill % -> %: % row(s) filled', c.t || '.' || c.l, c.tw, v_filled;
  end loop;
  raise notice 'backfill: % twin value(s) written in total (rows whose id has no exact pair were left untouched).', v_total;
end $bf$;
notify pgrst, 'reload schema';
commit;
