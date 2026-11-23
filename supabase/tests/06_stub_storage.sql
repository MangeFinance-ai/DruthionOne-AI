-- TEST ONLY (scratch Postgres, never a real project). A minimal stand-in for Supabase Storage, loaded only into the 95
-- scratch databases: storage.buckets, storage.objects (RLS on, the restrictive must-change-password guard Supabase's
-- 280000 migration adds on live), storage.foldername(text) (same behaviour as the real helper: every path part except
-- the file name). Real Storage adds an HTTP layer, size/mime enforcement and signed URLs: NONE of that is exercised here.
create schema storage;
create table storage.buckets (
  id text primary key, name text not null unique, public boolean not null default false,
  file_size_limit bigint, allowed_mime_types text[]
);
create table storage.objects (
  id uuid primary key default gen_random_uuid(), bucket_id text not null references storage.buckets (id),
  name text not null, owner uuid default auth.uid(), metadata jsonb, created_at timestamptz not null default now(),
  unique (bucket_id, name)
);
alter table storage.objects enable row level security;
create function storage.foldername(name text) returns text[] language sql immutable as $$
  select _parts[1:array_length(_parts, 1) - 1] from (select string_to_array(name, '/') as _parts) t
$$;
grant usage on schema storage to authenticated, anon, service_role;
grant select, insert, update, delete on storage.objects to authenticated;
grant select on storage.buckets to authenticated;
grant all on storage.objects, storage.buckets to service_role;
grant execute on function storage.foldername(text) to authenticated, anon, service_role;
create policy must_change_password_guard on storage.objects as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
select 'storage stub ready';
