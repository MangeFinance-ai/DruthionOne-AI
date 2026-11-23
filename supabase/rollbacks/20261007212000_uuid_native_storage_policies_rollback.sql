-- Rollback for 20261007212000_uuid_native_storage_policies.sql: restores the legacy-id match (requires admin.fn_caller_user_id and wfo_employee.app_user_id to still exist).
begin;
do $do$
declare v_p record;
begin
  for v_p in select p.polname from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
             where n.nspname = 'storage' and c.relname = 'objects' and p.polname in ('employee manages own documents', 'employee manages own profile photo') loop
    execute format($f$alter policy %I on storage.objects
        using ((bucket_id = %L) and ((storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1)))
        with check ((bucket_id = %L) and ((storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1)))$f$,
      v_p.polname,
      case v_p.polname when 'employee manages own documents' then 'employee-documents' else 'employee-profile-images' end,
      case v_p.polname when 'employee manages own documents' then 'employee-documents' else 'employee-profile-images' end);
  end loop;
end $do$;
commit;
