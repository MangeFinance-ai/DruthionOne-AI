-- Druthion One -- STAGE 4i of the admin.app_user decommissioning: the two storage policies that resolved "my employee record" through the legacy numeric id. (docs/APP-USER-DECOMMISSION-PLAN.md)
-- "employee manages own documents" and "employee manages own profile photo" (storage.objects) matched the caller's folder against
-- (select employee_id from wfo.wfo_employee where app_user_id = admin.fn_caller_user_id() limit 1). They now match the employee record of the caller's AUTH UUID
-- (wfo_employee.auth_user_id = auth.uid()). Conditional: the storage schema is Supabase-managed, and a database without these policies is left untouched.
begin;
do $do$
declare v_p record;
begin
  for v_p in select p.polname, c.relname, n.nspname from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
             where n.nspname = 'storage' and c.relname = 'objects' and p.polname in ('employee manages own documents', 'employee manages own profile photo') loop
    execute format($f$alter policy %I on storage.objects
        using ((bucket_id = %L) and ((storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.auth_user_id = auth.uid() limit 1)))
        with check ((bucket_id = %L) and ((storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.auth_user_id = auth.uid() limit 1)))$f$,
      v_p.polname,
      case v_p.polname when 'employee manages own documents' then 'employee-documents' else 'employee-profile-images' end,
      case v_p.polname when 'employee manages own documents' then 'employee-documents' else 'employee-profile-images' end);
  end loop;
end $do$;
commit;
