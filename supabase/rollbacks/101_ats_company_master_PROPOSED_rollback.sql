-- Rollback of 101_ats_company_master_PROPOSED.sql. Scratch / owner-approved use only.
-- REFUSES (ATS101_ROLLBACK_BLOCKED, nothing changed) while any data exists that the old shape cannot hold: a requirement with an end-client company,
-- a requirement without a client_name, or a vendor_id that points at a company with no finance vendor behind it (created in ATS). Archive such
-- companies (status INACTIVE) instead. Otherwise: the three commands get their old text back, the five foreign keys point at mfin.vendor(id) again,
-- client_name is NOT NULL again, and ats.company is dropped (its mirrored rows only: ids and names live on in mfin.vendor).
begin;

create function pg_temp.ats101_unpatch(p_sig text, p_new text, p_old text, p_times integer default 1) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_new, ''))) / length(p_new);
  if v_n <> p_times then
    raise exception 'ATS101_ROLLBACK_BLOCKED: % has % occurrence(s) of the 101 text, expected %. Nothing was changed.', p_sig, v_n, p_times using errcode = '55000';
  end if;
  execute replace(v_def, p_new, p_old);
end $$;

do $guard$
begin
  if to_regclass('ats.company') is null then raise exception 'ATS101_ROLLBACK_BLOCKED: 101 is not applied. Nothing was changed.' using errcode = '55000'; end if;
  if exists (select 1 from ats.job_opening where client_company_id is not null) then
    raise exception 'ATS101_ROLLBACK_BLOCKED: requirements have an end-client company. Nothing was changed.' using errcode = '55000';
  end if;
  if exists (select 1 from ats.job_opening where btrim(coalesce(client_name, '')) = '') then
    raise exception 'ATS101_ROLLBACK_BLOCKED: requirements without a client name exist (drafts). Nothing was changed.' using errcode = '55000';
  end if;
  if exists (select 1 from (select organization_id, vendor_id from ats.job_opening where vendor_id is not null union select organization_id, vendor_id from ats.vendor_contact
                            union select organization_id, vendor_id from ats.submission where vendor_id is not null union select organization_id, vendor_id from ats.vendor_requisition_quota
                            union select organization_id, vendor_id from ats.vendor_metric_point) u
              join ats.company c on c.organization_id = u.organization_id and c.id = u.vendor_id where c.mfin_vendor_id is distinct from c.id) then
    raise exception 'ATS101_ROLLBACK_BLOCKED: rows reference a company that has no finance vendor behind it. Nothing was changed.' using errcode = '55000';
  end if;
end $guard$;

select pg_temp.ats101_unpatch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  'select 1 from ats.company c where c.id = p_vendor_id and c.organization_id = v_org and c.status = ''ACTIVE''',
  'select 1 from mfin.vendor v where v.id = p_vendor_id and v.organization_id = v_org');
select pg_temp.ats101_unpatch('ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)',
  'select 1 from ats.company c where c.organization_id = v_org and c.id = p_vendor_id and c.status = ''ACTIVE''',
  'select 1 from mfin.vendor v where v.organization_id = v_org and v.id = p_vendor_id');
select pg_temp.ats101_unpatch('ats.fn_check_submission_duplicates(uuid,uuid)',
  '(select c.name from ats.company c where c.organization_id = v_org and c.id::text = x.vendor_id::text)',
  '(select v.vendor_name from mfin.vendor v where v.organization_id = v_org and v.id::text = x.vendor_id::text)', 3);

drop function ats.fn_set_primary_contact(uuid,integer);
drop trigger job_opening_company_sync on ats.job_opening;
drop trigger company_role_guard on ats.company;
drop function ats.tg_job_opening_company();
drop function ats.tg_company_role_guard();
alter table ats.job_opening drop constraint job_opening_client_required_check;
alter table ats.job_opening alter column client_name set not null;
alter table ats.job_opening drop constraint job_opening_client_company_fk;
drop index ats.job_opening_client_company_idx;
alter table ats.job_opening drop column client_company_id;

do $fk$
declare t text;
begin
  foreach t in array array['job_opening','vendor_contact','submission','vendor_requisition_quota','vendor_metric_point'] loop
    execute format('alter table ats.%I drop constraint %I', t, t || '_company_fk');
    execute format('alter table ats.%I add constraint %I foreign key (vendor_id) references mfin.vendor(id)', t, t || '_vendor_id_fkey');
  end loop;
end $fk$;
drop table ats.company;
commit;
notify pgrst, 'reload schema';
