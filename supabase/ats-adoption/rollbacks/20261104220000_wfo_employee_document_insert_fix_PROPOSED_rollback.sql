-- Rollback of 20261104220000: removes INSERT again and returns the evidence scope to the live (permissive) form.
begin;
revoke insert on table wfo.wfo_employee_document from authenticated;
drop policy if exists wfo_employee_document_evidence_scope on wfo.wfo_employee_document;
create policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document for insert
  with check (document_type_id is null
    or (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TASK'], 'CREATE')
        and exists (select 1 from wfo.wfo_employee e
                     where e.organization_id = wfo_employee_document.organization_id
                       and e.employee_id = wfo_employee_document.employee_id
                       and e.auth_user_id = auth.uid())));
notify pgrst, 'reload schema';
commit;
