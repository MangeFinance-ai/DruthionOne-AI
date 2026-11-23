-- Synthetic fixture for scripts/mfin-prod-state-query.mjs's own test.
-- Deliberately NEVER applied to the PGlite database in the test, so every
-- object it declares must report present = false.

create table public.psq_gadget (
  id bigint primary key generated always as identity,
  label text not null
);

create index idx_psq_gadget_label on public.psq_gadget (label);

create or replace function public.fn_psq_triple(p_value integer)
returns integer
language sql
immutable
as $function$
  select p_value * 3;
$function$;

create policy psq_gadget_select on public.psq_gadget
  for select using (true);

-- object_type 'grant': public.psq_shared really exists (created by applied_fixture_PROPOSED.sql),
-- but this specific grant was never run, so present = false.
grant select on table public.psq_shared to authenticated;

-- object_type 'column': never added, so present = false.
alter table public.psq_shared add column notes text;

-- object_type 'constraint': never added, so present = false.
alter table public.psq_shared add constraint psq_shared_name_uq unique (name);

-- object_type 'rls': never enabled, so present = false.
alter table public.psq_shared enable row level security;

-- object_type 'reference-row': neither the insert nor the update below ever ran, so
-- present = false for both (the row is never created, so BETA is not found at all).
insert into public.psq_reference_code (code, label) values ('BETA', 'Beta Label');

update public.psq_reference_code set label = 'Beta Label v2' where code = 'BETA';
