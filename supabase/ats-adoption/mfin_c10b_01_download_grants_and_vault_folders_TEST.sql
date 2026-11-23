-- C10b — rolled-back test of the MFIN_ADMIN / FINAD DOWNLOAD grants and the Document Vault folder functions.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED: the folders, the
-- fixture document, the moves and every audit_event row it writes are rolled back with everything else.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres:
--   - checks the grants themselves: MFIN_ADMIN and FINAD each hold an active ALLOW DOWNLOAD on every
--     report interface (the six MFIN_RPT_* and MFIN_ACC_BANK_RECON), MFIN_MI_STATEMENT, MFIN_MO_STATEMENT
--     and MFIN_DOC_VAULT. This part needs no user;
--   - for each of the seven reports, looks for an MFIN_ADMIN EXPORTER: a user of the organization holding
--     the MFIN_ADMIN role on the report's interface who, with its JWT claims set, holds READ and DOWNLOAD
--     through the real oracle (admin.fn_has_interface_privilege_in_org), has no password change pending,
--     is an active app user and whose active organization is this one;
--   - looks for a vault MANAGER (READ, CREATE, UPDATE and DELETE on MFIN_DOC_VAULT, same eligibility) and
--     an UNPRIVILEGED user (eligible, assigned on MFIN_DOC_VAULT, but without CREATE there), if there is one;
--   - inserts one fixture mfin.document (unfiled, ACTIVE, no storage object) for the manager to move.
-- STEP 2, as role authenticated with each user's claims:
--   - each MFIN_ADMIN exporter exports its report through fn_mfin_report_export (C13), checked as C13's TEST does;
--   - the manager: creates folder A and child folder B under it; renames A; a folder named like A in a
--     different case is refused; moves the document into A; deleting A is refused without a reason, then
--     while it holds an active document, then (document moved back out) while it has a child folder;
--     deletes B, then A, with a reason; A then lists as deleted;
--   - the unprivileged user (if any) is refused folder create; a session with no app user is refused too.
-- STEP 3, as postgres: the audit trail holds exactly FOLDER_CREATED x2, FOLDER_RENAMED x1,
-- DOCUMENT_MOVED x2 and FOLDER_DELETED x2 for these rows, each with the manager as actor.
-- The result arrives as an exception, because the SQL Editor only shows the last statement (ROLLBACK):
--   ERROR: C10b TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C10b TEST STOPPED (rolled back): <who is missing>. REPORT: {...}
--   ERROR: C10b TEST FAILED: <what, and what was found>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c10bt.target', 'ZAPPOS', true);

create function pg_temp.c10bt_reason(p_uid uuid, p_org bigint, p_code text, p_privs text[])
returns text
language plpgsql
as $$
declare v_missing text[]; v_priv text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  foreach v_priv in array p_privs loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[p_code], v_priv) then v_missing := v_missing || v_priv; end if;
  end loop;
  if v_missing is not null then
    return format('lacks %s on %s%s', array_to_string(v_missing, ', '), p_code,
                  case when 'DOWNLOAD' = any (v_missing) then ' (FULL_ACCESS never includes DOWNLOAD)' else '' end);
  end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  return null;
end $$;

-- STEP 1 — as postgres: the grants, the plan, the fixture.
do $$
declare
  v_org bigint := case upper(btrim(current_setting('c10bt.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  rep record; c record; v_reason text; v_exporter uuid; v_why text; v_plan jsonb := '[]'::jsonb; v_bad text;
  v_manager uuid; v_noprv uuid; v_mwhy text := ''; v_doc uuid := gen_random_uuid();
begin
  if v_org is null then raise exception 'C10b TEST FAILED: c10bt.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_document_folder_create(jsonb)') is null then raise exception 'C10b TEST FAILED: C10b is not applied.'; end if;
  if to_regprocedure('mfin.fn_mfin_report_export(text, jsonb)') is null then raise exception 'C10b TEST FAILED: C13 is not applied.'; end if;

  -- The grants, role by role, with no user involved.
  select string_agg(r.role_code::text || '/' || ai.interface_code, ', ' order by ai.interface_code, r.role_code::text) into v_bad
  from admin.application_interface ai
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN'
  cross join admin.role r
  where ai.status = true
    and (ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_DOC_VAULT', 'MFIN_ACC_BANK_RECON')
         or ai.interface_code like 'MFIN\_RPT\_%')
    and r.role_code::text in ('MFIN_ADMIN', 'FINAD')
    and not exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
                    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and p.privilege_code::text = 'DOWNLOAD'
                      and rip.effect = 'ALLOW' and rip.status = true);
  if v_bad is not null then raise exception 'C10b TEST FAILED: no active DOWNLOAD for %.', v_bad; end if;

  -- An MFIN_ADMIN exporter per report.
  for rep in select * from (values ('trial-balance', 'MFIN_RPT_TB'), ('balance-sheet', 'MFIN_RPT_BS'), ('income-statement', 'MFIN_RPT_IS'),
                                   ('ar-aging', 'MFIN_RPT_AR'), ('ap-aging', 'MFIN_RPT_AP'), ('project-margin', 'MFIN_RPT_MARGIN'),
                                   ('bank-reconciliations', 'MFIN_ACC_BANK_RECON')) as t(key, code) loop
    v_exporter := null; v_why := '';
    for c in
      select distinct ur.auth_user_id as uid
      from admin.user_role ur join admin.role r on r.role_id = ur.role_id
      join admin.application_interface ai on ai.interface_id = ur.interface_id
      where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null
        and ai.interface_code = rep.code and r.role_code::text = 'MFIN_ADMIN'
      order by 1
    loop
      v_reason := pg_temp.c10bt_reason(c.uid, v_org, rep.code, array['READ', 'DOWNLOAD']);
      if v_reason is null and v_exporter is null then v_exporter := c.uid; end if;
      if v_reason is not null then v_why := v_why || format('%s: %s; ', c.uid, v_reason); end if;
    end loop;
    v_plan := v_plan || jsonb_build_array(jsonb_build_object('key', rep.key, 'code', rep.code, 'exporter', v_exporter,
      'why', coalesce(nullif(v_why, ''), format('no MFIN_ADMIN user in org %s has the role assigned on %s', v_org, rep.code))));
  end loop;

  -- The vault manager, and an unprivileged user.
  for c in
    select distinct ur.auth_user_id as uid
    from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null and ai.interface_code = 'MFIN_DOC_VAULT'
    order by 1
  loop
    v_reason := pg_temp.c10bt_reason(c.uid, v_org, 'MFIN_DOC_VAULT', array['READ', 'CREATE', 'UPDATE', 'DELETE']);
    if v_reason is null and v_manager is null then v_manager := c.uid;
    elsif v_reason like 'lacks %CREATE%' and v_noprv is null
          and pg_temp.c10bt_reason(c.uid, v_org, 'MFIN_DOC_VAULT', array['READ']) is null then v_noprv := c.uid;
    end if;
    if v_reason is not null then v_mwhy := v_mwhy || format('%s: %s; ', c.uid, v_reason); end if;
  end loop;

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  if v_manager is not null then
    insert into mfin.document (id, organization_id, object_path, file_name, mime_type, file_size, checksum,
                               document_type_code, uploaded_by, created_by, updated_by)
    values (v_doc, v_org, format('%s/none/none/%s-c10b-test.pdf', v_org, v_doc), 'c10b-test.pdf', 'application/pdf', 1,
            repeat('0', 64), 'C10B_TEST', v_manager, v_manager, v_manager);
  end if;

  perform set_config('c10bt.org', v_org::text, true);
  perform set_config('c10bt.plan', v_plan::text, true);
  perform set_config('c10bt.manager', coalesce(v_manager::text, ''), true);
  perform set_config('c10bt.manager_why', coalesce(nullif(v_mwhy, ''), format('nobody in org %s has a role assigned on MFIN_DOC_VAULT', v_org)), true);
  perform set_config('c10bt.noprv', coalesce(v_noprv::text, ''), true);
  perform set_config('c10bt.doc', v_doc::text, true);
  perform set_config('c10bt.result', '{}', true);
end $$;

-- STEP 2 — as each user, under role authenticated.
set local role authenticated;
do $$
declare
  p jsonb; v_res jsonb; v_exports jsonb := '[]'::jsonb; v_org bigint := current_setting('c10bt.org')::bigint;
  v_manager text := nullif(current_setting('c10bt.manager'), ''); v_noprv text := nullif(current_setting('c10bt.noprv'), '');
  v_doc uuid := current_setting('c10bt.doc')::uuid; v_tag text := left(md5(random()::text), 6);
  v_a uuid; v_b uuid; v_name text; v_refused jsonb := '{}'::jsonb; v_msg text; v_folders jsonb;
begin
  -- Exports, as each MFIN_ADMIN exporter.
  for p in select * from jsonb_array_elements(current_setting('c10bt.plan')::jsonb) loop
    v_res := null;
    if p->>'exporter' is not null then
      perform set_config('request.jwt.claims', json_build_object('sub', p->>'exporter', 'role', 'authenticated')::text, true);
      perform set_config('request.jwt.claim.sub', p->>'exporter', true);
      v_res := mfin.fn_mfin_report_export(p->>'key', '{}'::jsonb);
      if jsonb_typeof(v_res->'columns') <> 'array' or jsonb_typeof(v_res->'rows') <> 'array'
         or (v_res->'exportHeader'->>'organizationId')::bigint <> v_org or v_res->'exportHeader'->>'generatedBy' <> p->>'exporter'
         or coalesce(v_res->'exportHeader'->>'title', '') = '' or (v_res->'exportHeader'->>'rowCount')::int <> jsonb_array_length(v_res->'rows') then
        raise exception 'C10b TEST FAILED: MFIN_ADMIN export of % returned %.', p->>'key', v_res - 'rows';
      end if;
    end if;
    v_exports := v_exports || jsonb_build_array(jsonb_build_object('report', p->>'key', 'exportedBy', p->'exporter',
      'rows', case when v_res is not null then jsonb_array_length(v_res->'rows') end,
      'title', v_res->'exportHeader'->>'title',
      'skipped', case when p->>'exporter' is null then p->>'why' end));
  end loop;

  if v_manager is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_manager, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_manager, true);

    -- Create A, and B under A.
    v_name := 'C10b Test ' || v_tag;
    v_res := mfin.fn_mfin_document_folder_create(jsonb_build_object('folderName', v_name));
    v_a := (v_res->>'folderId')::uuid;
    if v_a is null or v_res->>'status' <> 'ACTIVE' then raise exception 'C10b TEST FAILED: create returned %.', v_res; end if;
    -- Read back only through the RPCs, as the screen does (no direct table reads under role authenticated).
    if (select f->>'folderTypeCode' from jsonb_array_elements(mfin.fn_mfin_document_folder_list('{}'::jsonb)->'rows') f
        where (f->>'id')::uuid = v_a) is distinct from 'GENERAL' then
      raise exception 'C10b TEST FAILED: a folder created without folderTypeCode is not GENERAL.';
    end if;
    v_b := (mfin.fn_mfin_document_folder_create(jsonb_build_object('folderName', 'Child', 'parentFolderId', v_a))->>'folderId')::uuid;

    -- Rename A.
    v_name := 'C10b Test Renamed ' || v_tag;
    v_res := mfin.fn_mfin_document_folder_rename(jsonb_build_object('folderId', v_a, 'folderName', v_name));
    v_msg := (select f->>'name' from jsonb_array_elements(mfin.fn_mfin_document_folder_list('{}'::jsonb)->'rows') f where (f->>'id')::uuid = v_a);
    if (v_res->>'renamed')::boolean is not true or v_msg is distinct from v_name then
      raise exception 'C10b TEST FAILED: rename returned % and the folder list says %.', v_res, v_msg;
    end if;

    -- The same name in a different case, at the same level: refused.
    begin
      perform mfin.fn_mfin_document_folder_create(jsonb_build_object('folderName', upper(v_name)));
      raise exception 'C10b TEST FAILED: a folder named % was created next to %.', upper(v_name), v_name;
    exception when others then
      if sqlerrm like 'C10b TEST FAILED%' or sqlerrm not like '%already exists here%' then
        raise exception 'C10b TEST FAILED: duplicate name refused for the wrong reason: %', sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('duplicateNameOtherCase', sqlerrm);
    end;

    -- Move the document into A.
    v_res := mfin.fn_mfin_document_move(jsonb_build_object('documentId', v_doc, 'folderId', v_a));
    if (v_res->>'moved')::boolean is not true
       or not exists (select 1 from jsonb_array_elements(mfin.fn_mfin_document_list(jsonb_build_object('folderId', v_a))->'rows') d
                      where (d->>'id')::uuid = v_doc)
       or (select (f->>'documentCount')::int from jsonb_array_elements(mfin.fn_mfin_document_folder_list('{}'::jsonb)->'rows') f
           where (f->>'id')::uuid = v_a) is distinct from 1 then
      raise exception 'C10b TEST FAILED: move returned % but the document is not listed in folder A with a count of 1.', v_res;
    end if;

    -- Delete A: no reason; then with a reason while it holds the document; then (document out) while it has B.
    begin
      perform mfin.fn_mfin_document_folder_soft_delete(jsonb_build_object('folderId', v_a, 'reason', '   '));
      raise exception 'C10b TEST FAILED: a folder was deleted without a reason.';
    exception when others then
      if sqlerrm like 'C10b TEST FAILED%' or sqlerrm not like 'A reason is required%' then
        raise exception 'C10b TEST FAILED: delete without a reason refused for the wrong reason: %', sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('deleteWithoutReason', sqlerrm);
    end;
    begin
      perform mfin.fn_mfin_document_folder_soft_delete(jsonb_build_object('folderId', v_a, 'reason', 'C10b test'));
      raise exception 'C10b TEST FAILED: a folder holding an active document was deleted.';
    exception when others then
      if sqlerrm like 'C10b TEST FAILED%' or sqlerrm not like '%still holds 1 document(s)%' then
        raise exception 'C10b TEST FAILED: delete of a folder with a document refused for the wrong reason: %', sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('deleteWithActiveDocument', sqlerrm);
    end;
    perform mfin.fn_mfin_document_move(jsonb_build_object('documentId', v_doc, 'folderId', null));
    begin
      perform mfin.fn_mfin_document_folder_soft_delete(jsonb_build_object('folderId', v_a, 'reason', 'C10b test'));
      raise exception 'C10b TEST FAILED: a folder with a child folder was deleted.';
    exception when others then
      if sqlerrm like 'C10b TEST FAILED%' or sqlerrm not like '%still holds 1 folder(s)%' then
        raise exception 'C10b TEST FAILED: delete of a folder with a child refused for the wrong reason: %', sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('deleteWithChildFolder', sqlerrm);
    end;

    -- Delete B, then A, with a reason.
    perform mfin.fn_mfin_document_folder_soft_delete(jsonb_build_object('folderId', v_b, 'reason', 'C10b test'));
    v_res := mfin.fn_mfin_document_folder_soft_delete(jsonb_build_object('folderId', v_a, 'reason', 'C10b test'));
    if v_res->>'status' <> 'DELETED' then raise exception 'C10b TEST FAILED: delete returned %.', v_res; end if;
    v_folders := mfin.fn_mfin_document_folder_list('{"includeDeleted": true}'::jsonb);
    if not exists (select 1 from jsonb_array_elements(v_folders->'rows') f
                   where (f->>'id')::uuid = v_a and (f->>'active')::boolean is false and f->>'deleteReason' = 'C10b test') then
      raise exception 'C10b TEST FAILED: the deleted folder does not list as deleted with its reason.';
    end if;
    if exists (select 1 from jsonb_array_elements(mfin.fn_mfin_document_folder_list('{}'::jsonb)->'rows') f where (f->>'id')::uuid in (v_a, v_b)) then
      raise exception 'C10b TEST FAILED: a deleted folder is still in the default folder list.';
    end if;
  end if;

  -- No privilege: a real user without CREATE (if there is one), and a session with no app user.
  if v_noprv is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_noprv, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_noprv, true);
    begin
      perform mfin.fn_mfin_document_folder_create(jsonb_build_object('folderName', 'C10b NoPriv ' || v_tag));
      raise exception 'C10b TEST FAILED: a user without CREATE on MFIN_DOC_VAULT created a folder.';
    exception when others then
      if sqlerrm like 'C10b TEST FAILED%' or sqlerrm not like 'You do not have permission%' then
        raise exception 'C10b TEST FAILED: the unprivileged user was refused for the wrong reason: %', sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('userWithoutCreate', sqlerrm);
    end;
  end if;
  v_msg := gen_random_uuid()::text;
  perform set_config('request.jwt.claims', json_build_object('sub', v_msg, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_msg, true);
  begin
    perform mfin.fn_mfin_document_folder_create(jsonb_build_object('folderName', 'C10b Nobody ' || v_tag));
    raise exception 'C10b TEST FAILED: a session with no app user created a folder.';
  exception when others then
    if sqlerrm like 'C10b TEST FAILED%' then raise; end if;
    v_refused := v_refused || jsonb_build_object('sessionWithoutAppUser', sqlerrm);
  end;

  perform set_config('c10bt.result', jsonb_build_object('exports', v_exports, 'folderA', v_a, 'folderB', v_b,
    'document', v_doc, 'refused', v_refused, 'manager', v_manager, 'unprivilegedUser', v_noprv)::text, true);
end $$;

-- STEP 3 — the audit trail, the report, and roll back.
reset role;
do $$
declare
  v_res jsonb := current_setting('c10bt.result')::jsonb; v_audit jsonb; v_want jsonb; v_exported int;
begin
  v_exported := (select count(*) from jsonb_array_elements(v_res->'exports') r where r->>'exportedBy' is not null);
  if v_res->>'manager' is null then
    raise exception 'C10b TEST STOPPED (rolled back, nothing saved): nobody in org % can manage the vault (READ, CREATE, UPDATE and DELETE on MFIN_DOC_VAULT): %. REPORT: %',
      current_setting('c10bt.org'), current_setting('c10bt.manager_why'), jsonb_pretty(v_res);
  end if;

  select coalesce(jsonb_object_agg(k, n), '{}'::jsonb) into v_audit
  from (select e.event_type || ':' || case when e.entity_id = (v_res->>'folderA')::uuid then 'A'
                                          when e.entity_id = (v_res->>'folderB')::uuid then 'B' else 'document' end as k,
               count(*) as n
        from mfin.audit_event e
        where e.entity_id in ((v_res->>'folderA')::uuid, (v_res->>'folderB')::uuid, (v_res->>'document')::uuid)
          and e.actor = (v_res->>'manager')::uuid
        group by 1) x;
  v_want := '{"FOLDER_CREATED:A": 1, "FOLDER_CREATED:B": 1, "FOLDER_RENAMED:A": 1, "DOCUMENT_MOVED:document": 2,
              "FOLDER_DELETED:A": 1, "FOLDER_DELETED:B": 1}'::jsonb;
  if v_audit <> v_want then
    raise exception 'C10b TEST FAILED: audit rows are % ; expected %.', v_audit, v_want;
  end if;
  v_res := v_res || jsonb_build_object('auditRows', v_audit);

  if v_exported = 0 then
    raise exception 'C10b TEST STOPPED (rolled back, nothing saved): the grants and every folder check passed, but no MFIN_ADMIN user in org % can export any report (needs the MFIN_ADMIN role assigned on the report''s interface). REPORT: %',
      current_setting('c10bt.org'), jsonb_pretty(v_res);
  end if;
  raise exception 'C10b TEST PASSED (rolled back, nothing saved): DOWNLOAD granted to MFIN_ADMIN and FINAD; % of 7 reports exported by an MFIN_ADMIN user (the rest are listed with why); every folder check passed%. REPORT: %',
    v_exported, case when v_res->>'unprivilegedUser' is null then ' (no real user without CREATE was found; only the no-app-user refusal ran)' else '' end,
    jsonb_pretty(v_res);
end $$;

rollback;
