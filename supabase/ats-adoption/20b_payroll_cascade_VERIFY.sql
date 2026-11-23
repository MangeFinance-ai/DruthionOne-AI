-- Read-only. patched = true once 20b has run; the md5 before it ran was e7c832dd8d10eb10b42b5145f20f96cb.
select position('wfo.wfo_payroll_download_log' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 as patched,
       md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) as current_md5;
