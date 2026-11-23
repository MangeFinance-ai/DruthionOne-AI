-- Workforce Ops people and recruiting slice. All permanent objects are in wfo.
begin;

alter table wfo.wfo_person add column if not exists auth_user_id uuid references auth.users(id) on delete restrict;
create unique index if not exists wfo_person_auth_user_key on wfo.wfo_person (auth_user_id) where auth_user_id is not null;

create table if not exists wfo.wfo_requirement (
  requirement_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  requirement_code text not null, title text not null, client_name text, positions integer not null default 1 check (positions > 0), status text not null default 'open', target_date date, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_requirement_status check (status in ('draft','open','on_hold','filled','cancelled'))
);
create unique index if not exists wfo_requirement_org_code_key on wfo.wfo_requirement (organization_id, upper(requirement_code));

create table if not exists wfo.wfo_onboarding_item (
  onboarding_item_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  person_id uuid references wfo.wfo_person(person_id) on delete restrict, title text not null, owner text, status text not null default 'not_started', due_date date, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_onboarding_status check (status in ('not_started','in_progress','blocked','completed','cancelled'))
);

create table if not exists wfo.wfo_knowledge_article (
  knowledge_article_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  title text not null, category text, body text not null default '', status text not null default 'draft', created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_knowledge_status check (status in ('draft','published','archived'))
);

alter table wfo.wfo_requirement enable row level security;
alter table wfo.wfo_onboarding_item enable row level security;
alter table wfo.wfo_knowledge_article enable row level security;
drop policy if exists wfo_requirement_read on wfo.wfo_requirement;
drop policy if exists wfo_onboarding_read on wfo.wfo_onboarding_item;
drop policy if exists wfo_knowledge_read on wfo.wfo_knowledge_article;
create policy wfo_requirement_read on wfo.wfo_requirement for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_REQUIREMENTS'], 'READ'));
create policy wfo_onboarding_read on wfo.wfo_onboarding_item for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_ONBOARDING'], 'READ'));
create policy wfo_knowledge_read on wfo.wfo_knowledge_article for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_KNOWLEDGE'], 'READ'));
grant select, insert, update, delete on wfo.wfo_requirement, wfo.wfo_onboarding_item, wfo.wfo_knowledge_article to authenticated;
commit;
