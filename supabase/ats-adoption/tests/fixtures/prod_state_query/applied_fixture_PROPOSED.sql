-- Synthetic fixture for scripts/mfin-prod-state-query.mjs's own test.
-- This one gets applied to the PGlite database; its sibling (unapplied_fixture_PROPOSED.sql)
-- does not, so the test can assert present vs. missing for both.

create table public.psq_widget (
  id bigint primary key generated always as identity,
  name text not null
);

create index idx_psq_widget_name on public.psq_widget (name);

create or replace function public.fn_psq_double(p_value integer)
returns integer
language sql
immutable
as $function$
  select p_value * 2;
$function$;

create view public.v_psq_widget_names as
  select name from public.psq_widget;

create or replace function public.fn_psq_widget_no_delete()
returns trigger
language plpgsql
as $function$
begin
  raise exception 'psq_widget rows cannot be deleted' using errcode = '42501';
end;
$function$;

create trigger trg_psq_widget_no_delete
  before delete on public.psq_widget
  for each row execute function public.fn_psq_widget_no_delete();

alter table public.psq_widget enable row level security;

create policy psq_widget_select on public.psq_widget
  for select using (true);

-- Rewritten in place (not re-CREATEd) by ../migrations/00_psq_rewrite_PROPOSED.sql —
-- its original body here must NOT be what the checker expects once that file applies.
create or replace function public.fn_psq_rewrite_target()
returns text
language sql
immutable
as $function$
  select 'VALUE_A'::text;
$function$;

-- object_type 'grant': granted here, so present = true.
grant select on table public.psq_widget to authenticated;

-- object_type 'column': added here, so present = true.
alter table public.psq_widget add column notes text;

-- object_type 'constraint': added here, so present = true.
alter table public.psq_widget add constraint psq_widget_name_uq unique (name);

-- object_type 'reference-row': a direct-literal reference table + both insert forms the
-- generator recognizes (direct VALUES, and a value fixed up afterwards by a later UPDATE).
create table public.psq_reference_code (
  code text primary key,
  label text not null
);

insert into public.psq_reference_code (code, label) values ('ALPHA', 'Alpha Label');

update public.psq_reference_code set label = 'Alpha Label v2' where code = 'ALPHA';

-- A table that physically exists (for the unapplied grant/column/constraint/rls checks in
-- unapplied_fixture_PROPOSED.sql to target) so those checks fail because the SPECIFIC change
-- was never applied, not because the whole table is missing -- the realistic production case.
create table public.psq_shared (
  id bigint primary key generated always as identity,
  name text not null
);
