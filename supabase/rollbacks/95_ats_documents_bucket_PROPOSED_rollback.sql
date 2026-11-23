-- 95_ats_documents_bucket_PROPOSED_rollback.sql
-- Inverse of 95. Drops the two storage policies and the two helper functions. The bucket is deleted ONLY when it holds no object
-- (stored files are never removed here); a non-empty bucket stays, private and unreachable because its policies are gone (a NOTICE
-- says so; empty it from the Supabase Storage page, then run this file again). Registered rows in ats.candidate_document /
-- ats.rtr_authorization are untouched. A re-run is a no-op.
begin;

drop policy if exists ats_documents_insert on storage.objects;
drop policy if exists ats_documents_select on storage.objects;
drop function if exists ats.fn_document_object_writable(text);
drop function if exists ats.fn_document_object_readable(text);

do $rb$
declare v_n bigint;
begin
  select count(*) into v_n from storage.objects where bucket_id = 'ats-documents';
  if v_n = 0 then
    delete from storage.buckets where id = 'ats-documents';
  elsif exists (select 1 from storage.buckets where id = 'ats-documents') then
    raise notice '95 rollback: bucket ats-documents still holds % object(s); it stays (private, no policy). Empty it, then re-run this file.', v_n;
  end if;
end $rb$;

commit;
