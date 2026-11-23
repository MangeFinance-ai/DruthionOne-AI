-- TEST ONLY — 101/102/103 scratch databases (run_all.sh: ${DB}_g7, ${DB}_g7ro). Runs right before 101: records what 101's rollback must restore, and adds a finance vendor that
-- no ATS row references (101 must NOT copy it). Reuses g1_pre.state() / priv() / idx() / sub() / rels() (earlier snapshots) and adds column and foreign-key shapes of the ats tables
-- the three migrations change (job_opening, vendor_contact, submission, vendor_requisition_quota, vendor_metric_point, interview).
create function g1_pre.rels() returns text language sql stable as $$
  select coalesce(string_agg(relname || ':' || relkind::text, ',' order by relname), '') from pg_class where relnamespace = 'ats'::regnamespace and relkind in ('r','v','m','p','S')
$$;
create function g1_pre.cols() returns text language sql stable as $$
  select coalesce(string_agg(table_name || '.' || column_name || ':' || data_type || ':' || is_nullable, ',' order by table_name, column_name), '')
    from information_schema.columns where table_schema = 'ats' and table_name in ('job_opening','vendor_contact','submission','vendor_requisition_quota','vendor_metric_point','interview')
$$;
create function g1_pre.fks() returns text language sql stable as $$
  select coalesce(string_agg(conrelid::regclass::text || ':' || conname || ':' || pg_get_constraintdef(oid), ',' order by conrelid::regclass::text, conname), '')
    from pg_constraint where connamespace = 'ats'::regnamespace and contype in ('f','c') and conrelid::regclass::text in ('ats.job_opening','ats.vendor_contact','ats.submission','ats.vendor_requisition_quota','ats.vendor_metric_point','ats.interview')
$$;
insert into mfin.vendor (id, organization_id, vendor_name) values ('0000000a-0000-0000-0000-00000000f100', 1, 'Unreferenced Vendor');
create table g1_pre.snap101 as select * from g1_pre.state();
create table g1_pre.priv101 as select * from g1_pre.priv();
create table g1_pre.extra101 as select g1_pre.idx() idx, g1_pre.sub() sub, g1_pre.rels() rels, g1_pre.cols() cols, g1_pre.fks() fks;
select 'g101 pre-snapshot verify OK';
