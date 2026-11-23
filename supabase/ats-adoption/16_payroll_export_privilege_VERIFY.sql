-- Read-only.
select privilege_id, privilege_code, privilege_name, status from admin.privilege order by privilege_id;
-- Expect EXPORT present, status true.
