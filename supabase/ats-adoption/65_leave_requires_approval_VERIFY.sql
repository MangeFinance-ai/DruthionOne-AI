-- READ-ONLY VERIFY for file 65. Run AFTER applying. Reports; asserts nothing except where a result says "must be".
-- 1. The column exists, default true, and every existing type still needs approval (not_requiring must be 0 until you switch one off).
select column_name, data_type, column_default, is_nullable from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_leave_type' and column_name = 'requires_approval';
select count(*) filter (where requires_approval) as needing_approval, count(*) filter (where not requires_approval) as not_requiring from wfo.wfo_leave_type;
-- 2. The bodies are the new text and the internal functions are not callable by users (acl must not contain authenticated for the two internal ones).
select p.oid::regprocedure::text as function, md5(p.prosrc) as md5_body, p.proacl::text as acl from pg_proc p where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_leave_apply_approval', 'fn_leave_submit_core', 'fn_save_leave_type_with_policies', 'fn_save_leave_type', 'fn_decide_leave_request', 'fn_submit_my_leave_request', 'fn_my_leave_types', 'fn_my_leave_dashboard') order by 1;
-- 3. Expected body md5s: save 8d909c8c3799836683c1285f7de65cc7, decide c58dd3628dc1d56e9a488653cc5939e7, w5 dba173fadc93ef484c253ed218fb5f85, w6 d3ea255b83071061c178bf98faa8e668, types a74de28213e60ca1b0734c888a9e5ba3, dash 0108c7210d7c40b91fb7871a36beb507, core 40b22b6b73fea0b4b84162e5e934d960, apply 1a573f9a662c506c0699e8544a06a052
-- 4. Requests approved automatically so far, and that each has exactly one USAGE row (extra_usage_rows must be 0).
select count(*) as auto_approved, count(*) filter (where (select count(*) from wfo.wfo_leave_ledger l where l.leave_request_id = r.leave_request_id and l.entry_type = 'USAGE') <> 1) as extra_usage_rows
  from wfo.wfo_leave_request r where r.status = 'approved' and r.decision_note like 'Approved automatically%';
-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112277000';
