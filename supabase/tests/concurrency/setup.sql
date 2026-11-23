-- TEST ONLY (scratch ats-pg). Run as postgres. Builds a fresh, isolated row set per run tag (:tag, one hex digit)
-- so every scenario run starts from a known state without deleting anything. Columns as in 10_fixtures.sql.
-- Ids: 0000000c-0000-0000-0<tag>00-0000000000NN. Vendor A (0000000a-...-0001) and the fixture users are reused.
create schema if not exists ats_ctest;
grant usage on schema ats_ctest to authenticated;
-- 'OK <result>' or 'ERROR SQLSTATE=<s> MESSAGE=<m> HINT=<h>' from running p_sql as the current role.
-- The exception block rolls back the command's own effects, as a client would after an error.
create or replace function ats_ctest.try(p_sql text) returns text language plpgsql as $$
declare r text; st text; m text; h text;
begin
  execute p_sql into r;
  return 'OK ' || r;
exception when others then
  get stacked diagnostics st = returned_sqlstate, m = message_text, h = pg_exception_hint;
  return format('ERROR SQLSTATE=%s MESSAGE=%s HINT=%s', st, m, coalesce(h, ''));
end $$;
grant execute on function ats_ctest.try(text) to authenticated;

insert into ats.job_opening (id, organization_id, title, client_name, vendor_id, status)
values (('0000000c-0000-0000-0'||:'tag'||'00-000000000010')::uuid, 1, 'Concurrency '||:'tag', 'Client C', '0000000a-0000-0000-0000-000000000001', 'OPEN');
insert into ats.candidate (id, organization_id, full_name, email_normalized) values
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000021')::uuid, 1, 'Conc One '||:'tag', 'conc1-'||:'tag'||'@c.test'),
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000022')::uuid, 1, 'Conc Two '||:'tag', 'conc2-'||:'tag'||'@c.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000031')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000021')::uuid,
   ('0000000c-0000-0000-0'||:'tag'||'00-000000000010')::uuid, 'OFFER'),
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000032')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000022')::uuid,
   ('0000000c-0000-0000-0'||:'tag'||'00-000000000010')::uuid, 'SUBMITTED');
-- one quota unit left: limit 2, consumed 1
insert into ats.vendor_requisition_quota (id, organization_id, opening_id, vendor_id, quota_limit, consumed_count)
values (('0000000c-0000-0000-0'||:'tag'||'00-000000000040')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000010')::uuid,
        '0000000a-0000-0000-0000-000000000001', 2, 1);
-- two READY submissions, different applications, same opening + vendor
insert into ats.submission (id, organization_id, application_id, vendor_id, status) values
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000071')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000031')::uuid, '0000000a-0000-0000-0000-000000000001', 'READY'),
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000072')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000032')::uuid, '0000000a-0000-0000-0000-000000000001', 'READY');
-- offer v1 and v2, both SENT (ACCEPTED is legal from SENT), on application 31 at stage OFFER
insert into ats.offer (id, organization_id, application_id, version_no, status) values
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000051')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000031')::uuid, 1, 'SENT'),
  (('0000000c-0000-0000-0'||:'tag'||'00-000000000052')::uuid, 1, ('0000000c-0000-0000-0'||:'tag'||'00-000000000031')::uuid, 2, 'SENT');
select 'setup tag '||:'tag'||' ok' as setup;
