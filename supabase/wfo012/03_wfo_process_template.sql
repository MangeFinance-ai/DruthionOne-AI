-- WFO-012 / 03 -- Versioned process templates, template tasks, dependencies and contextual
-- document requirements. NOT APPLIED. Prerequisite: 01. Rollback: rollbacks/03_wfo_process_template_rollback.sql
--
-- Route B (execution document section 3): the live catalog has no dts schema and no checklist tables,
-- so wfo.wfo_task is the one executable task engine. Templates only DEFINE work.
-- Requirement applicability lives HERE (on template tasks) and nowhere else -- not on document types,
-- not on a country table (addendum section 5B).
begin;

create table wfo.wfo_process_template (
  process_template_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  template_code text not null check (template_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
  template_name text not null check (btrim(template_name) <> ''),
  journey_type text not null check (journey_type in ('ONBOARDING','OFFBOARDING')),
  country_code text not null default 'COMMON' check (country_code in ('COMMON','US','INDIA')),
  worker_type text not null default 'ALL' check (worker_type in ('ALL','FULL_TIME','CONTRACTOR','C2C','TEMPORARY_CONTRACTOR')),
  version_number integer not null default 1 check (version_number >= 1),
  publication_status text not null default 'DRAFT' check (publication_status in ('DRAFT','PUBLISHED','RETIRED')),
  is_default boolean not null default false,
  effective_from date,
  effective_to date,
  parent_template_id uuid references wfo.wfo_process_template(process_template_id) on delete restrict,
  published_by bigint references admin.app_user(user_id) on delete restrict,
  published_at timestamptz,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  unique (organization_id, template_code, version_number),
  unique (organization_id, process_template_id),
  check (effective_to is null or effective_from is null or effective_to >= effective_from),
  check (publication_status = 'DRAFT' or published_at is not null)
);
-- One default published template per context. Effective-date overlap is checked in fn_publish (file 05).
create unique index wfo_process_template_one_default on wfo.wfo_process_template
  (organization_id, journey_type, country_code, worker_type) where is_default and publication_status = 'PUBLISHED';

create table wfo.wfo_process_template_task (
  process_template_task_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  process_template_id uuid not null,
  task_code text not null check (task_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
  title text not null check (btrim(title) <> ''),
  description text,
  phase_code text not null,
  phase_order integer not null check (phase_order >= 0),
  task_order integer not null check (task_order >= 0),
  swim_lane_persona text not null check (swim_lane_persona in ('EMPLOYEE','MANAGER','HR','IT','PAYROLL','FACILITIES','FINANCE','LEGAL')),
  task_kind text[] not null default array['MANUAL']::text[]
    check (task_kind <@ array['DOCUMENT_UPLOAD','DOCUMENT_VERIFICATION','APPROVAL','ACKNOWLEDGMENT','MANUAL']::text[] and cardinality(task_kind) > 0),
  relative_due_offset integer,
  relative_due_unit text check (relative_due_unit in ('DAY','BUSINESS_DAY','WEEK')),
  relative_due_anchor text check (relative_due_anchor in ('START_DATE','LAST_WORKING_DATE','JOURNEY_START')),
  requires_approval boolean not null default false,
  approval_strategy text check (approval_strategy in ('MANAGER','HR','ANY_OF_LANE')),
  condition_jsonb jsonb not null default '{}'::jsonb check (jsonb_typeof(condition_jsonb) = 'object'),
  is_mandatory boolean not null default true,
  is_active boolean not null default true,
  -- Lifecycle task with immediate_revocation may skip ordinary predecessors when the journey is urgent.
  is_security_revocation boolean not null default false,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  foreign key (organization_id, process_template_id) references wfo.wfo_process_template(organization_id, process_template_id) on delete cascade,
  unique (process_template_id, task_code),
  unique (organization_id, process_template_id, process_template_task_id)
);

create table wfo.wfo_process_template_task_dependency (
  process_template_task_dependency_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  process_template_id uuid not null,
  task_id uuid not null,
  depends_on_task_id uuid not null,
  dependency_type text not null default 'COMPLETION_REQUIRED' check (dependency_type in ('COMPLETION_REQUIRED','APPROVAL_REQUIRED')),
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  -- Composite FKs pin both ends to the same organization AND the same template version.
  foreign key (organization_id, process_template_id, task_id)
    references wfo.wfo_process_template_task(organization_id, process_template_id, process_template_task_id) on delete cascade,
  foreign key (organization_id, process_template_id, depends_on_task_id)
    references wfo.wfo_process_template_task(organization_id, process_template_id, process_template_task_id) on delete cascade,
  check (task_id <> depends_on_task_id),
  unique (task_id, depends_on_task_id)
);

-- Contextual document requirement: WHEN evidence is needed and WHICH types satisfy it.
create table wfo.wfo_process_template_requirement (
  process_template_requirement_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  process_template_id uuid not null,
  process_template_task_id uuid not null,
  requirement_code text not null check (requirement_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
  requirement_name text not null check (btrim(requirement_name) <> ''),
  requirement_level text not null default 'REQUIRED' check (requirement_level in ('REQUIRED','OPTIONAL','CONDITIONAL')),
  -- ONE_OF: any one accepted type; ALL_OF: every listed type; COMBINATION: min_accepted distinct types.
  satisfaction_rule text not null default 'ONE_OF' check (satisfaction_rule in ('ONE_OF','ALL_OF','COMBINATION')),
  min_accepted integer check (min_accepted is null or min_accepted >= 1),
  -- Evaluated against trusted employment context (employment country, worker type, engagement flags),
  -- never residential address. Keys are documented in docs/wfo012/WFO012_SCREEN_PLAN.md.
  condition_jsonb jsonb not null default '{}'::jsonb check (jsonb_typeof(condition_jsonb) = 'object'),
  checkpoint_phase_code text not null,
  requires_review boolean not null default true,
  allow_reuse_of_accepted boolean not null default false,
  display_order integer not null default 0,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  foreign key (organization_id, process_template_id, process_template_task_id)
    references wfo.wfo_process_template_task(organization_id, process_template_id, process_template_task_id) on delete cascade,
  unique (process_template_id, requirement_code),
  unique (organization_id, process_template_requirement_id),
  check (requirement_level <> 'CONDITIONAL' or condition_jsonb <> '{}'::jsonb),
  check ((satisfaction_rule = 'COMBINATION') = (min_accepted is not null))
);

create table wfo.wfo_process_template_requirement_type (
  organization_id bigint not null,
  process_template_requirement_id uuid not null,
  document_type_id uuid not null,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  primary key (process_template_requirement_id, document_type_id),
  foreign key (organization_id, process_template_requirement_id)
    references wfo.wfo_process_template_requirement(organization_id, process_template_requirement_id) on delete cascade,
  foreign key (organization_id, document_type_id)
    references wfo.wfo_document_type(organization_id, document_type_id) on delete restrict
);

-- Published/retired templates are immutable, including their children.
create or replace function wfo.fn_wfo_process_template_guard_immutable()
returns trigger language plpgsql security invoker set search_path = wfo, pg_temp as $$
declare v_template uuid; v_status text; v_requirement uuid;
begin
  if current_setting('wfo.publish_context', true) = 'on' then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;
  if tg_table_name = 'wfo_process_template' then
    if tg_op = 'INSERT' then
      if new.publication_status <> 'DRAFT' then raise exception 'Templates are created as DRAFT.' using errcode = '23514'; end if;
      return new;
    end if;
    v_status := old.publication_status;
    -- Status transitions (publish/retire) happen only inside wfo.fn_publish_process_template (file 05).
    if tg_op = 'UPDATE' and new.publication_status is distinct from old.publication_status then
      raise exception 'Use wfo.fn_publish_process_template to change publication status.' using errcode = '42501';
    end if;
  else
    -- NEW is unassigned on DELETE and OLD on INSERT, and a field cannot be selected from an
    -- expression result (coalesce(new, old).col is a syntax error), so read the right row by TG_OP.
    if tg_table_name = 'wfo_process_template_requirement_type' then
      if tg_op = 'DELETE' then v_requirement := old.process_template_requirement_id;
      else v_requirement := new.process_template_requirement_id; end if;
      select r.process_template_id into v_template from wfo.wfo_process_template_requirement r
        where r.process_template_requirement_id = v_requirement;
    elsif tg_op = 'DELETE' then v_template := old.process_template_id;
    else v_template := new.process_template_id; end if;
    select publication_status into v_status from wfo.wfo_process_template where process_template_id = v_template;
  end if;
  if v_status <> 'DRAFT' then
    raise exception 'Published or retired templates are immutable; create a new version.' using errcode = '23514';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

-- Cycle prevention for template dependencies.
create or replace function wfo.fn_wfo_template_dependency_no_cycle()
returns trigger language plpgsql security invoker set search_path = wfo, pg_temp as $$
begin
  if exists (with recursive up(t) as (
      select new.depends_on_task_id
      union select d.depends_on_task_id from wfo.wfo_process_template_task_dependency d join up on d.task_id = up.t)
    select 1 from up where t = new.task_id) then
    raise exception 'Dependency would create a cycle.' using errcode = '23514';
  end if;
  return new;
end $$;
create trigger trg_wfo_template_dependency_no_cycle before insert or update on wfo.wfo_process_template_task_dependency
  for each row execute function wfo.fn_wfo_template_dependency_no_cycle();

do $$
declare t text;
begin
  foreach t in array array['wfo_process_template','wfo_process_template_task','wfo_process_template_task_dependency',
                           'wfo_process_template_requirement','wfo_process_template_requirement_type'] loop
    execute format('grant select, insert, update, delete on wfo.%I to authenticated', t);
    execute format('grant all on wfo.%I to service_role', t);
    execute format('alter table wfo.%I enable row level security', t);
    execute format($p$create policy active_organization_only on wfo.%I as restrictive for all to authenticated
      using (organization_id = (select admin.fn_caller_organization_id()))
      with check (organization_id = (select admin.fn_caller_organization_id()))$p$, t);
    execute format($p$create policy must_change_password_guard on wfo.%I as restrictive for all to authenticated
      using ((select admin.fn_session_must_change_password()) is not true)
      with check ((select admin.fn_session_must_change_password()) is not true)$p$, t);
    execute format($p$create policy %I on wfo.%I for select to authenticated
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE','WFO_HR_LIFECYCLE'], 'READ'))$p$, t||'_select', t);
    execute format($p$create policy %I on wfo.%I for insert to authenticated
      with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'CREATE'))$p$, t||'_insert', t);
    execute format($p$create policy %I on wfo.%I for update to authenticated
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'UPDATE'))
      with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'UPDATE'))$p$, t||'_update', t);
    execute format($p$create policy %I on wfo.%I for delete to authenticated
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'DELETE'))$p$, t||'_delete', t);
    execute format('create trigger %I before insert or update or delete on wfo.%I for each row execute function wfo.fn_wfo_process_template_guard_immutable()', 'trg_'||t||'_guard_immutable', t);
    execute format('create trigger %I before insert or update on wfo.%I for each row execute function wfo.fn_wfo_operations_stamp_audit()', 'trg_'||t||'_stamp_audit', t);
  end loop;
end $$;

commit;
notify pgrst, 'reload schema';
