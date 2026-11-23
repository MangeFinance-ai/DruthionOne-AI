-- Regression for the 2026-10-01 live failure of 03: coalesce(new, old).field is a syntax error.
-- DISPOSABLE LOCAL ONLY. Runs after 00_fixture, 01, 03. Superuser, so RLS is not in play: this tests the trigger.
create function pg_temp.expect_fail(p_sql text, p_msg text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'FAIL: expected "%" but statement succeeded: %', p_msg, p_sql;
exception when sqlstate '23514' or sqlstate '42501' then
  if sqlerrm not like p_msg || '%' then raise exception 'FAIL: wrong error "%" for %', sqlerrm, p_sql; end if;
end $$;

insert into wfo.wfo_document_type (organization_id, type_code, display_name, category_code) values (1, 'PASSPORT', 'Passport', 'IDENTITY');
insert into wfo.wfo_process_template (process_template_id, organization_id, template_code, template_name, journey_type)
  values ('aaaaaaaa-0000-0000-0000-000000000001', 1, 'TPL_DRAFT', 'Draft', 'ONBOARDING'),
         ('aaaaaaaa-0000-0000-0000-000000000002', 1, 'TPL_PUB', 'Pub', 'ONBOARDING');
-- Children for both templates (INSERT through every guarded child table).
insert into wfo.wfo_process_template_task (process_template_task_id, organization_id, process_template_id, task_code, title, phase_code, phase_order, task_order, swim_lane_persona)
  select ('bbbbbbbb-0000-0000-0000-00000000000' || n)::uuid, 1, ('aaaaaaaa-0000-0000-0000-00000000000' || n)::uuid, 'T' || n || 'A', 't', 'P', 0, 0, 'HR' from generate_series(1,2) n;
insert into wfo.wfo_process_template_task (process_template_task_id, organization_id, process_template_id, task_code, title, phase_code, phase_order, task_order, swim_lane_persona)
  select ('bbbbbbbb-0000-0000-0000-0000000001' || lpad(n::text,2,'0'))::uuid, 1, ('aaaaaaaa-0000-0000-0000-00000000000' || n)::uuid, 'T' || n || 'B', 't', 'P', 0, 1, 'HR' from generate_series(1,2) n;
insert into wfo.wfo_process_template_task_dependency (organization_id, process_template_id, task_id, depends_on_task_id)
  select 1, ('aaaaaaaa-0000-0000-0000-00000000000' || n)::uuid, ('bbbbbbbb-0000-0000-0000-0000000001' || lpad(n::text,2,'0'))::uuid, ('bbbbbbbb-0000-0000-0000-00000000000' || n)::uuid from generate_series(1,2) n;
insert into wfo.wfo_process_template_requirement (process_template_requirement_id, organization_id, process_template_id, process_template_task_id, requirement_code, requirement_name, checkpoint_phase_code)
  select ('cccccccc-0000-0000-0000-00000000000' || n)::uuid, 1, ('aaaaaaaa-0000-0000-0000-00000000000' || n)::uuid, ('bbbbbbbb-0000-0000-0000-00000000000' || n)::uuid, 'R' || n, 'r', 'P' from generate_series(1,2) n;
insert into wfo.wfo_process_template_requirement_type (organization_id, process_template_requirement_id, document_type_id)
  select 1, ('cccccccc-0000-0000-0000-00000000000' || n)::uuid, document_type_id from wfo.wfo_document_type, generate_series(1,2) n;
\echo PASS INSERT into template and every child table (draft and published-to-be)

-- Draft stays editable: UPDATE and DELETE on template and children (requirement_type resolves its template via requirement).
update wfo.wfo_process_template set template_name = 'Draft2' where process_template_id = 'aaaaaaaa-0000-0000-0000-000000000001';
update wfo.wfo_process_template_task set title = 'x' where process_template_id = 'aaaaaaaa-0000-0000-0000-000000000001';
update wfo.wfo_process_template_requirement_type set organization_id = 1 where process_template_requirement_id = 'cccccccc-0000-0000-0000-000000000001';
delete from wfo.wfo_process_template_requirement_type where process_template_requirement_id = 'cccccccc-0000-0000-0000-000000000001';
delete from wfo.wfo_process_template_task_dependency where process_template_id = 'aaaaaaaa-0000-0000-0000-000000000001';
delete from wfo.wfo_process_template where process_template_id = 'aaaaaaaa-0000-0000-0000-000000000001';  -- cascades children; guards fire as DELETE
\echo PASS draft UPDATE and DELETE allowed on template and children

-- Direct status change is refused; the publish path (publish_context on) is the only way in.
select pg_temp.expect_fail($$update wfo.wfo_process_template set publication_status='PUBLISHED' where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Use wfo.fn_publish_process_template');
\echo PASS direct publish refused
begin;
select set_config('wfo.publish_context','on',true);
update wfo.wfo_process_template set publication_status='PUBLISHED', published_at=now() where process_template_id='aaaaaaaa-0000-0000-0000-000000000002';
commit;
\echo PASS publish-context bypass still works

-- Published template and ALL children are immutable for INSERT / UPDATE / DELETE.
select pg_temp.expect_fail($$update wfo.wfo_process_template set template_name='x' where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$delete from wfo.wfo_process_template where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$insert into wfo.wfo_process_template (organization_id, template_code, template_name, journey_type, publication_status, published_at) values (1,'TPL_X','x','ONBOARDING','PUBLISHED',now())$$, 'Templates are created as DRAFT');
select pg_temp.expect_fail($$insert into wfo.wfo_process_template_task (organization_id, process_template_id, task_code, title, phase_code, phase_order, task_order, swim_lane_persona) values (1,'aaaaaaaa-0000-0000-0000-000000000002','NEWT','t','P',0,2,'HR')$$, 'Published or retired');
select pg_temp.expect_fail($$update wfo.wfo_process_template_task set title='y' where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$delete from wfo.wfo_process_template_task_dependency where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$update wfo.wfo_process_template_requirement set requirement_name='y' where process_template_id='aaaaaaaa-0000-0000-0000-000000000002'$$, 'Published or retired');
-- requirement_type has no process_template_id: the guard must resolve it through the requirement (OLD on DELETE/UPDATE, NEW on INSERT).
select pg_temp.expect_fail($$delete from wfo.wfo_process_template_requirement_type where process_template_requirement_id='cccccccc-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$update wfo.wfo_process_template_requirement_type set organization_id=1 where process_template_requirement_id='cccccccc-0000-0000-0000-000000000002'$$, 'Published or retired');
select pg_temp.expect_fail($$insert into wfo.wfo_process_template_requirement_type (organization_id, process_template_requirement_id, document_type_id) select 1,'cccccccc-0000-0000-0000-000000000002', document_type_id from wfo.wfo_document_type$$, 'Published or retired');
\echo PASS published template and children immutable for INSERT, UPDATE and DELETE
\echo ALL TEMPLATE GUARD ASSERTIONS PASSED
