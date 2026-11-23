-- ROLLBACK for file 65 (leave_requires_approval, ledger 20261112277000). PROPOSED, NOT APPLIED. Run the rollbacks of files 67 and 66 first (they read the column).
-- Restores the six replaced functions from wfo.c65_backup (production text of 11 Nov, and file 61's fn_decide_leave_request), drops the three new functions and the column, removes the ledger row.
-- Leave types switched to "needs no approval" go back to needing approval (the column is dropped); requests already auto-approved stay approved, with their USAGE rows and timesheet rows.
begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112277000') then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: ledger row 20261112277000 is not there; file 65 is not applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version in ('20261112278000', '20261112279000')) then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: files 66 or 67 are still applied and read wfo_leave_type.requires_approval; roll them back first. Nothing was changed.';
  end if;
  if to_regclass('wfo.c65_backup') is null or (select count(*) from wfo.c65_backup) <> 6 then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: the saved definitions are missing. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_save_leave_type(uuid,jsonb)')) is distinct from '8d909c8c3799836683c1285f7de65cc7' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_save_leave_type(uuid,jsonb) is not the body file 65 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from 'c58dd3628dc1d56e9a488653cc5939e7' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_decide_leave_request(uuid,text,integer,text) is not the body file 65 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)')) is distinct from 'dba173fadc93ef484c253ed218fb5f85' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid) is not the body file 65 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)')) is distinct from 'd3ea255b83071061c178bf98faa8e668' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text) is not the body file 65 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_leave_types()')) is distinct from 'a74de28213e60ca1b0734c888a9e5ba3' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_my_leave_types() is not the body file 65 installed. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_leave_dashboard()')) is distinct from '0108c7210d7c40b91fb7871a36beb507' then
    raise exception 'NEEDAPP_ROLLBACK_DRIFT: wfo.fn_my_leave_dashboard() is not the body file 65 installed. Nothing was changed.';
  end if;
end $preflight$;

drop function wfo.fn_my_leave_types();
drop function wfo.fn_submit_my_leave_request(uuid, date, date, text, uuid, text);
do $restore$
declare r record;
begin
  for r in select name, def from wfo.c65_backup order by name loop
    execute r.def;
  end loop;
end $restore$;
drop function wfo.fn_save_leave_type_with_policies(uuid, jsonb, jsonb);
drop function wfo.fn_leave_submit_core(uuid, date, date, text, uuid, text);
drop function wfo.fn_leave_apply_approval(uuid, text);
alter table wfo.wfo_leave_type drop column requires_approval;
drop table wfo.c65_backup;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112277000';

commit;
