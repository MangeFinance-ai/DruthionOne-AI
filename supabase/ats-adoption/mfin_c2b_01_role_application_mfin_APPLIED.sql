-- Druthion One / MFin Build Playbook C2b — role_application rows for the four C2 roles on MFIN.
-- ⚠️ ALREADY APPLIED TO PRODUCTION, by hand in the Supabase SQL Editor, by the owner (recorded 2026-10-23).
--    Result row reported by the owner: roles_authorized_for_mfin = ACCOUNTANT, AUDITOR, CONTROLLER, OWNER;
--    outcome = C2b LIVE. Do not run it again (it would add nothing, but it is not a migration to replay).
-- Rollback: supabase/ats-adoption/rollbacks/mfin_c2b_01_role_application_mfin_APPLIED_rollback.sql
--
-- Everything below the line is byte-for-byte the file that was run
-- (c2b_role_application_mfin.sql, 5009 bytes, md5 8e55fb11de43381a51eab28e3b42464d).
-- It records no ledger row: it was not applied as a migration.
-- ----------------------------------------------------------------------------------------------------
-- C2b: authorize the four roles C2 created (ACCOUNTANT, CONTROLLER, OWNER, AUDITOR)
-- for the MFIN application, so they can actually be assigned to users.
--
-- Why: admin.fn_is_valid_user_role_assignment requires an active admin.role_application
-- row (role -> application). C2 created the roles, enabled them in 7 organizations and
-- granted them screen privileges, but never added role_application rows for MFIN, so
-- every assignment of these four roles is rejected ("Invalid user role assignment").
--
-- How: copies MFIN_ADMIN's existing active role_application row for the MFIN app and
-- changes only role_id (timestamps set to now()). Columns are read from the catalog, so
-- nothing is guessed. Only adds rows that are missing. One transaction.
-- Rollback: delete from admin.role_application where application_id = <MFIN id> and
--           role_id in (the four roles) -- only if nothing has been assigned with them yet.

begin;

do $$
declare
  v_app      bigint;
  v_template bigint;
  v_cols     text;
  v_sel      text;
  v_bad      text;
  v_added    int;
begin
  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  if v_app is null then raise exception 'C2b: MFIN application not found. Nothing was changed.'; end if;

  select r.role_id into v_template from admin.role r where r.role_code::text = 'MFIN_ADMIN';
  if not exists (select 1 from admin.role_application ra where ra.role_id = v_template and ra.application_id = v_app and ra.status = true) then
    raise exception 'C2b: no active MFIN_ADMIN role_application row for MFIN to copy from. Nothing was changed.';
  end if;

  if (select count(*) from admin.role where role_code::text in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR') and status = true) <> 4 then
    raise exception 'C2b: expected the 4 active roles ACCOUNTANT, CONTROLLER, OWNER, AUDITOR. Nothing was changed.';
  end if;

  -- A primary-key column with no default and no identity can't be copied safely: stop.
  select string_agg(a.attname, ', ') into v_bad
  from pg_index i
  join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
  where i.indrelid = 'admin.role_application'::regclass and i.indisprimary
    and a.attidentity = '' and not a.atthasdef
    and a.attname not in ('role_id', 'application_id');
  if v_bad is not null then
    raise exception 'C2b: primary key column(s) % have no default; tell Claude so it can write this by hand. Nothing was changed.', v_bad;
  end if;

  -- Columns to insert: all except identity/defaulted primary-key columns.
  select string_agg(quote_ident(c.column_name), ', ' order by c.ordinal_position),
         string_agg(case
                      when c.column_name = 'role_id' then 'r.role_id'
                      when c.column_name in ('created_at', 'updated_at', 'assigned_at', 'activated_at') then 'now()'
                      else 't.' || quote_ident(c.column_name)
                    end, ', ' order by c.ordinal_position)
    into v_cols, v_sel
  from information_schema.columns c
  where c.table_schema = 'admin' and c.table_name = 'role_application'
    and not (c.is_identity = 'YES'
             or (c.column_default is not null
                 and c.column_name in (select a.attname from pg_index i
                                       join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
                                       where i.indrelid = 'admin.role_application'::regclass and i.indisprimary)));

  execute format(
    'insert into admin.role_application (%s)
     select %s
     from admin.role_application t
     cross join admin.role r
     where t.role_id = %s and t.application_id = %s and t.status = true
       and r.role_code::text in (''ACCOUNTANT'', ''CONTROLLER'', ''OWNER'', ''AUDITOR'')
       and not exists (select 1 from admin.role_application x where x.role_id = r.role_id and x.application_id = %s)',
    v_cols, v_sel, v_template, v_app, v_app);
  get diagnostics v_added = row_count;

  if (select count(*) from admin.role_application ra join admin.role r on r.role_id = ra.role_id
      where ra.application_id = v_app and ra.status = true
        and r.role_code::text in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR')) <> 4 then
    raise exception 'C2b: after the insert, not all 4 roles are active on MFIN (added %). Rolled back; nothing was changed.', v_added;
  end if;
  raise notice 'C2b: added % role_application row(s); all 4 roles are now authorized for MFIN.', v_added;
end $$;

commit;

-- Result row.
select string_agg(r.role_code::text, ', ' order by r.role_code::text) as roles_authorized_for_mfin,
       case when count(*) = 4 then 'C2b LIVE' else 'C2b NOT LIVE' end as outcome
from admin.role_application ra
join admin.role r on r.role_id = ra.role_id
join admin.application a on a.application_id = ra.application_id and a.application_code = 'MFIN'
where ra.status = true and r.role_code::text in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR');
