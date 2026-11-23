-- TEST ONLY — runs right after rollbacks/95_..._rollback.sql on the 95 scratch DBs (run_all.sh):
--   ${DB}_g3   (the bucket holds objects): helpers and policies gone, the bucket STAYS with every object untouched.
--   ${DB}_g3ro (empty bucket): everything gone; ats functions / privileges / storage state equal the pre-95 snapshot.

-- @test rollback95_helpers_and_policies_gone
do $$
begin
  if to_regprocedure('ats.fn_document_object_writable(text)') is not null or to_regprocedure('ats.fn_document_object_readable(text)') is not null then
    raise exception 'helper functions left';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'ats\_documents\_%') then raise exception 'policy left'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap95) then raise exception 'ats functions differ from pre-95'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv95 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-95'; end if;
end $$;
select 'PASS: rollback95_helpers_and_policies_gone';

-- @test rollback95_bucket_only_when_empty
do $$
declare v_objs bigint := (select count(*) from storage.objects where bucket_id = 'ats-documents');
begin
  if v_objs > 0 then
    if not exists (select 1 from storage.buckets where id = 'ats-documents' and public = false) then raise exception 'a non-empty bucket was deleted'; end if;
  elsif exists (select 1 from storage.buckets where id = 'ats-documents') then
    raise exception 'the empty bucket was not deleted';
  elsif g1_pre.storage_state() is distinct from (select s from g1_pre.storage95) then
    raise exception 'storage state differs from pre-95';
  end if;
end $$;
select 'PASS: rollback95_bucket_only_when_empty';
