-- Druthion One -- Druthion Technology Services reference/master data (Departments, Jobs, Skills).
-- Reference data, not demo transactions: no employees, no projects, no fake operational rows.
-- Idempotent (NOT EXISTS on organization_id + upper(code)), safe to rerun, no truncates/deletes.
--
-- Targets organization_id 18 ("DTS LLC", organization_code DTS0002) -- the live organization that
-- matches "Druthion Technology Services" (LLC) most closely; "DTS pvt ltd" (17) was left alone.
-- If this is the wrong entity, this migration's inserts are all NOT-EXISTS-guarded by
-- organization_id, so re-running it against a corrected org id is safe and won't double-seed.
--
-- Schema: wfo (business data only; no admin/RBAC change). Reversible:
-- supabase/rollbacks/20260930140000_wfo_dts_reference_seed_rollback.sql

begin;

do $$
declare
  v_org bigint := 18;
begin
  if not exists (select 1 from admin.organization where organization_id = v_org) then
    raise exception 'Organization % not found -- nothing seeded.', v_org;
  end if;

  -- ══════════════════════════════════════════════════════════════════════
  -- DEPARTMENTS -- top level first, then children by parent department_code lookup.
  -- ══════════════════════════════════════════════════════════════════════
  insert into wfo.wfo_department (organization_id, department_code, department_name, status)
  select v_org, code, name, true
  from (values
    ('EXEC', 'Executive'),
    ('CONS-DEL', 'Consulting & Delivery'),
    ('PROD-ENG', 'Product Engineering'),
    ('AI-ENG', 'AI Engineering'),
    ('CLOUD-OPS', 'Cloud & DevOps'),
    ('TALENT-ACQ', 'Talent Acquisition'),
    ('HR', 'Human Resources'),
    ('FIN-ACC', 'Finance & Accounting'),
    ('SALES-BD', 'Sales & Business Development'),
    ('MKTG', 'Marketing'),
    ('OPS', 'Operations')
  ) as v(code, name)
  where not exists (select 1 from wfo.wfo_department d where d.organization_id = v_org and upper(d.department_code) = upper(v.code));

  insert into wfo.wfo_department (organization_id, department_code, department_name, status, parent_department_id)
  select v_org, code, name, true, (select department_id from wfo.wfo_department where organization_id = v_org and department_code = parent_code)
  from (values
    ('CONS-SNC', 'ServiceNow Consulting', 'CONS-DEL'),
    ('CONS-BA', 'Business Analysis', 'CONS-DEL'),
    ('CONS-QE', 'Quality Engineering', 'CONS-DEL'),
    ('CONS-DM', 'Delivery Management', 'CONS-DEL'),
    ('PROD-SNB', 'ServiceNow Build', 'PROD-ENG'),
    ('PROD-AI', 'AI Product Engineering', 'PROD-ENG')
  ) as v(code, name, parent_code)
  where not exists (select 1 from wfo.wfo_department d where d.organization_id = v_org and upper(d.department_code) = upper(v.code));

  -- ══════════════════════════════════════════════════════════════════════
  -- JOBS -- wfo.wfo_job has no department_id column; grouped by job_family instead.
  -- ══════════════════════════════════════════════════════════════════════
  insert into wfo.wfo_job (organization_id, job_code, job_title, job_family, job_level, status)
  select v_org, code, title, family, level, true
  from (values
    ('CEO', 'Chief Executive Officer', 'Executive', 'Executive'),
    ('DEL-MGR', 'Delivery Manager', 'Delivery & PMO', 'Manager'),
    ('PM', 'Project Manager', 'Delivery & PMO', 'Mid'),
    ('SCRUM-MSTR', 'Scrum Master', 'Delivery & PMO', 'Mid'),

    ('SN-ARCH', 'ServiceNow Architect', 'ServiceNow', 'Lead'),
    ('SN-PRIN-CONS', 'ServiceNow Principal Consultant', 'ServiceNow', 'Lead'),
    ('SN-SR-CONS', 'ServiceNow Senior Consultant', 'ServiceNow', 'Senior'),
    ('SN-CONS', 'ServiceNow Consultant', 'ServiceNow', 'Mid'),
    ('SN-TECH-LEAD', 'ServiceNow Technical Lead', 'ServiceNow', 'Lead'),
    ('SN-SR-DEV', 'ServiceNow Senior Developer', 'ServiceNow', 'Senior'),
    ('SN-DEV', 'ServiceNow Developer', 'ServiceNow', 'Mid'),
    ('SN-BA', 'ServiceNow Business Analyst', 'ServiceNow', 'Mid'),
    ('SN-QA', 'ServiceNow QA Engineer', 'ServiceNow', 'Mid'),
    ('SN-ADMIN', 'ServiceNow Administrator', 'ServiceNow', 'Mid'),

    ('AI-ARCH', 'AI Architect', 'AI/ML', 'Lead'),
    ('AI-ENG', 'AI Engineer', 'AI/ML', 'Mid'),
    ('AI-SR-ENG', 'Senior AI Engineer', 'AI/ML', 'Senior'),
    ('GENAI-ENG', 'GenAI Engineer', 'AI/ML', 'Senior'),
    ('LLM-ENG', 'LLM Engineer', 'AI/ML', 'Senior'),
    ('RAG-ENG', 'RAG Engineer', 'AI/ML', 'Mid'),
    ('AI-AGENT-ENG', 'AI Agent Engineer', 'AI/ML', 'Mid'),

    ('PROD-ARCH', 'Product Architect', 'Product Engineering', 'Lead'),
    ('PROD-MGR', 'Product Manager', 'Product Engineering', 'Manager'),
    ('FULLSTACK-ENG', 'Full Stack Engineer', 'Product Engineering', 'Mid'),
    ('FE-ENG', 'Frontend Engineer', 'Product Engineering', 'Mid'),
    ('BE-ENG', 'Backend Engineer', 'Product Engineering', 'Mid'),
    ('QA-AUTO-ENG', 'QA Automation Engineer', 'Product Engineering', 'Mid'),

    ('DEVOPS-ARCH', 'DevOps Architect', 'Cloud & DevOps', 'Lead'),
    ('DEVOPS-ENG', 'DevOps Engineer', 'Cloud & DevOps', 'Mid'),
    ('CLOUD-ARCH', 'Cloud Architect', 'Cloud & DevOps', 'Lead'),
    ('CLOUD-ENG', 'Cloud Engineer', 'Cloud & DevOps', 'Mid'),
    ('PLATFORM-ENG', 'Platform Engineer', 'Cloud & DevOps', 'Senior'),
    ('SRE', 'Site Reliability Engineer', 'Cloud & DevOps', 'Senior'),

    ('HR-ADMIN', 'HR Administrator', 'Human Resources', 'Mid'),
    ('HRBP', 'HR Business Partner', 'Human Resources', 'Senior'),
    ('RECRUITER', 'Recruiter', 'Human Resources', 'Mid'),
    ('TA-MGR', 'Talent Acquisition Manager', 'Human Resources', 'Manager'),

    ('FIN-MGR', 'Finance Manager', 'Finance', 'Manager'),
    ('ACCOUNTANT', 'Accountant', 'Finance', 'Mid'),

    ('BDM', 'Business Development Manager', 'Sales & BD', 'Manager'),
    ('SALES-EXEC', 'Sales Executive', 'Sales & BD', 'Mid'),
    ('ACCT-MGR', 'Account Manager', 'Sales & BD', 'Mid'),
    ('MKTG-SPEC', 'Marketing Specialist', 'Marketing', 'Mid'),
    ('OPS-MGR', 'Operations Manager', 'Operations', 'Manager')
  ) as v(code, title, family, level)
  where not exists (select 1 from wfo.wfo_job j where j.organization_id = v_org and upper(j.job_code) = upper(v.code));

  -- ══════════════════════════════════════════════════════════════════════
  -- SKILLS -- capability taxonomy, category-grouped.
  -- ══════════════════════════════════════════════════════════════════════
  insert into wfo.wfo_skill (organization_id, skill_code, skill_name, category, status)
  select v_org, upper(regexp_replace(name, '[^a-zA-Z0-9]+', '-', 'g')), name, category, true
  from (values
    ('ServiceNow', 'ServiceNow'), ('ITSM', 'ServiceNow'), ('ITOM', 'ServiceNow'), ('CMDB', 'ServiceNow'),
    ('CSDM', 'ServiceNow'), ('IRE', 'ServiceNow'), ('Discovery', 'ServiceNow'), ('Service Mapping', 'ServiceNow'),
    ('Event Management', 'ServiceNow'), ('HRSD', 'ServiceNow'), ('Employee Center', 'ServiceNow'),
    ('Lifecycle Events', 'ServiceNow'), ('ITAM', 'ServiceNow'), ('HAM', 'ServiceNow'), ('SAM', 'ServiceNow'),
    ('CSM', 'ServiceNow'), ('SPM', 'ServiceNow'), ('FSM', 'ServiceNow'), ('Source-to-Pay', 'ServiceNow'),
    ('Sales & Order Management', 'ServiceNow'), ('IntegrationHub', 'ServiceNow'), ('REST API', 'ServiceNow'),
    ('SOAP', 'ServiceNow'), ('OAuth 2.0', 'ServiceNow'), ('MID Server', 'ServiceNow'), ('UI Builder', 'ServiceNow'),
    ('Workspaces', 'ServiceNow'), ('Flow Designer', 'ServiceNow'), ('ATF', 'ServiceNow'), ('Now Assist', 'ServiceNow'),
    ('Virtual Agent', 'ServiceNow'), ('AI Search', 'ServiceNow'), ('Generative AI Controller', 'ServiceNow'),
    ('AI Agent Studio', 'ServiceNow'), ('MCP', 'ServiceNow'), ('AI Control Tower', 'ServiceNow'),

    ('Generative AI', 'AI/ML'), ('LLM', 'AI/ML'), ('RAG', 'AI/ML'), ('AI Agents', 'AI/ML'),
    ('Prompt Engineering', 'AI/ML'), ('Embeddings', 'AI/ML'), ('Vector Databases', 'AI/ML'),

    ('Python', 'Engineering'), ('Node.js', 'Engineering'), ('TypeScript', 'Engineering'), ('JavaScript', 'Engineering'),
    ('React', 'Engineering'), ('Next.js', 'Engineering'), ('PostgreSQL', 'Engineering'), ('Supabase', 'Engineering'),

    ('AWS', 'Cloud & DevOps'), ('Azure', 'Cloud & DevOps'), ('GCP', 'Cloud & DevOps'), ('Docker', 'Cloud & DevOps'),
    ('Kubernetes', 'Cloud & DevOps'), ('Terraform', 'Cloud & DevOps'), ('GitHub Actions', 'Cloud & DevOps'),
    ('CI/CD', 'Cloud & DevOps'), ('Linux', 'Cloud & DevOps'), ('Monitoring', 'Cloud & DevOps'),
    ('Observability', 'Cloud & DevOps'), ('SRE', 'Cloud & DevOps'), ('DevSecOps', 'Cloud & DevOps'),

    ('Project Management', 'Delivery & Process'), ('Scrum', 'Delivery & Process'), ('SAFe', 'Delivery & Process'),
    ('Business Analysis', 'Delivery & Process'), ('Requirements Gathering', 'Delivery & Process'),
    ('Solution Design', 'Delivery & Process'), ('Technical Architecture', 'Delivery & Process'),
    ('Customer Workshops', 'Delivery & Process'), ('UAT', 'Delivery & Process'), ('Quality Assurance', 'Delivery & Process')
  ) as v(name, category)
  where not exists (select 1 from wfo.wfo_skill s where s.organization_id = v_org and upper(s.skill_name) = upper(v.name));

  raise notice 'DTS reference seed complete for organization %: % departments, % jobs, % skills.',
    v_org,
    (select count(*) from wfo.wfo_department where organization_id = v_org),
    (select count(*) from wfo.wfo_job where organization_id = v_org),
    (select count(*) from wfo.wfo_skill where organization_id = v_org);
end $$;

commit;
