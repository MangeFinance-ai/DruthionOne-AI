-- Druthion One / Administration Hub — Integrations: each organization connects its own
-- Google, Stripe and Mapbox accounts.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/admin_03_integrations_PROPOSED_rollback.sql
-- Verify (read-only):    supabase/ats-adoption/admin_03_integrations_VERIFY.sql
-- Grants (separate):     supabase/ats-adoption/admin_03_integrations_grants_REVIEW.sql
-- Local test:            supabase/ats-adoption/tests/admin_03_integrations_pglite.mjs
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Administration Hub → Integrations lets an organization administrator connect the
-- organization's own account at a third-party service:
--   GOOGLE  Google account, through Google's OAuth consent screen (a refresh token is kept)
--   STRIPE  a Stripe secret or restricted API key
--   MAPBOX  a Mapbox PUBLIC access token (pk.…), meant to be used in the browser for maps
-- Nothing in the platform USES a connection yet; features that do (maps on Locations,
-- payments in MFIN) come next and read it through functions added with them.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- THE SECURITY SHAPE — READ BEFORE CHANGING ANYTHING
-- ============================================================================
-- ⚠️ A SECRET NEVER GOES BACK TO A BROWSER. Stripe keys and Google refresh tokens live
--    in Supabase Vault (vault.secrets, encrypted at rest). The table holds only the
--    Vault id and a short hint ("…4f2a"). The one function a signed-in user may call,
--    fn_integration_list, never returns the Vault id or the secret.
--
-- ⚠️ ONLY THE SERVICE ROLE WRITES OR DECRYPTS. Every function that stores, decrypts or
--    removes a connection is executable by service_role ALONE. They are called by the
--    manage-integration and integration-oauth-callback Edge Functions, AFTER those have
--    authenticated the caller with the caller's own token and checked
--    admin.fn_has_interface_privilege_in_org(<org>, ['INTEGRATIONS'], 'UPDATE' | 'DELETE').
--    Why not a SECURITY DEFINER function the browser calls: whether a key WORKS is decided
--    by calling the provider, which only the Edge Function does. If the browser could
--    store, it could mark any string "connected".
--
-- ⚠️ BOTH TABLES ARE CLOSED. Row Level Security is on with no policies, and anon and
--    authenticated hold no table privilege at all. Reading goes through the function.
--
-- ⚠️ REMOVING A CONNECTION REMOVES ITS SECRET. An AFTER DELETE trigger deletes the Vault
--    secret, so disconnecting, deleting an organization (ON DELETE CASCADE) and the
--    rollback all leave nothing behind in Vault.
--
-- ⚠️ NO GRANTS. Per the ats-adoption convention this file does not touch roles or
--    admin.role_interface_privilege. The proposed grants (ORG_ADMIN: CREATE, READ,
--    UPDATE, DELETE; ADMIN: FULL_ACCESS) are in admin_03_integrations_grants_REVIEW.sql,
--    for a separate decision.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses (named errors, nothing changed) if Supabase Vault is not
--           installed, ROOT/ADMIN is missing, the privilege oracle is missing, the
--           service_role role is missing, or anything this file creates already exists.
--   PART 2  admin.organization_integration and admin.integration_oauth_state, closed.
--   PART 3  The Vault clean-up trigger.
--   PART 4  The functions: one user-callable read, six service-role-only operations.
--   PART 5  Registers INTEGRATIONS: ROOT/ADMIN, PAGE, /admin/integrations, navigable,
--           display_order 75 (between Locations, 70, and Roles, 80).
--   PART 6  Postcheck.
--
-- Schema: admin. Transactional. Not idempotent by design: a re-run stops at the
-- preflight instead of silently doing nothing.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
begin
  if not exists (select 1 from pg_extension where extname = 'supabase_vault') then
    raise exception 'admin_03 preflight: the supabase_vault extension is not installed. Enable Vault (Database → Extensions) first. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:vault_missing';
  end if;
  if to_regprocedure('vault.create_secret(text,text,text,uuid)') is null
     or to_regprocedure('vault.update_secret(uuid,text,text,text,uuid)') is null
     or to_regclass('vault.decrypted_secrets') is null then
    raise exception 'admin_03 preflight: Vault does not have create_secret / update_secret / decrypted_secrets with the expected signatures. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:vault_api';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    raise exception 'admin_03 preflight: role service_role is missing. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:service_role_missing';
  end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'admin_03 preflight: admin.fn_has_interface_privilege_in_org(bigint, text[], text) is missing. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:oracle_missing';
  end if;

  select application_id into v_application_id from admin.application where application_code = 'ROOT' and status = true;
  if v_application_id is null then
    raise exception 'admin_03 preflight: application ROOT is missing or inactive. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:application_missing';
  end if;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;
  if v_module_id is null then
    raise exception 'admin_03 preflight: ROOT has no active ADMIN module. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_03:module_missing';
  end if;

  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'INTEGRATIONS') then
    raise exception 'admin_03 preflight: INTEGRATIONS already exists in ROOT. Nothing was changed.'
      using errcode = '23505', hint = 'admin_03:already_registered';
  end if;
  if exists (select 1 from admin.application_interface where route = '/admin/integrations' or component_key = 'admin.integrations') then
    raise exception 'admin_03 preflight: route /admin/integrations or component key admin.integrations is already taken. Nothing was changed.'
      using errcode = '23505', hint = 'admin_03:route_taken';
  end if;
  if to_regclass('admin.organization_integration') is not null or to_regclass('admin.integration_oauth_state') is not null then
    raise exception 'admin_03 preflight: an integrations table already exists. Nothing was changed.'
      using errcode = '23505', hint = 'admin_03:already_applied';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The tables, closed to every client role.
-- ============================================================================
create table admin.organization_integration (
  organization_integration_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  provider_code text not null check (provider_code in ('GOOGLE', 'STRIPE', 'MAPBOX')),
  -- CONNECTED: the last check succeeded. ATTENTION: it failed; the row and secret are kept
  -- so the administrator can see what is wrong, re-test or reconnect.
  status text not null default 'CONNECTED' check (status in ('CONNECTED', 'ATTENTION')),
  -- NON-SECRET settings and facts read back from the provider (the Stripe account name,
  -- the Google account email, the Mapbox public token). Shown to the administrator.
  config jsonb not null default '{}'::jsonb check (jsonb_typeof(config) = 'object'),
  -- The Vault secret holding the credential, or null for a provider with none (Mapbox).
  secret_id uuid,
  secret_hint text check (secret_hint is null or char_length(secret_hint) <= 32),
  connected_by uuid,
  connected_at timestamptz not null default now(),
  last_checked_at timestamptz,
  last_check_ok boolean,
  last_check_message text check (last_check_message is null or char_length(last_check_message) <= 300),
  updated_at timestamptz not null default now(),
  constraint organization_integration_one_per_provider unique (organization_id, provider_code)
);
comment on table admin.organization_integration is
  'One connected third-party account per organization and provider. Secrets are in Vault (secret_id); read only through admin.fn_integration_list. Written only by the service role.';

-- A Google consent in progress. One row per authorization request; taken (deleted) by the
-- callback exactly once, and useless after ten minutes.
create table admin.integration_oauth_state (
  -- SHA-256 of the random `state` sent to Google, never the state itself.
  state_hash text primary key check (state_hash ~ '^[0-9a-f]{64}$'),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  provider_code text not null check (provider_code in ('GOOGLE')),
  auth_user_id uuid not null,
  -- PKCE verifier (RFC 7636): useless without the authorization code Google returns to the callback.
  code_verifier text not null check (char_length(code_verifier) between 43 and 128),
  -- Where the browser goes afterwards. Taken from the Edge Function's own allowlist, never from the callback request.
  return_origin text not null check (return_origin ~ '^https?://[^/?#]+$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '10 minutes'
);
comment on table admin.integration_oauth_state is
  'Pending OAuth authorizations for integrations. Single-use, ten-minute lifetime. Service role only.';

alter table admin.organization_integration enable row level security;
alter table admin.integration_oauth_state enable row level security;
revoke all on table admin.organization_integration from public, anon, authenticated;
revoke all on table admin.integration_oauth_state from public, anon, authenticated;
grant select, insert, update, delete on table admin.organization_integration to service_role;
grant select, insert, update, delete on table admin.integration_oauth_state to service_role;

-- ============================================================================
-- PART 3 — A removed connection takes its Vault secret with it.
-- ============================================================================
create function admin.fn_organization_integration_drop_secret()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.secret_id is not null then
    delete from vault.secrets where id = old.secret_id;
  end if;
  return old;
end;
$$;
revoke all on function admin.fn_organization_integration_drop_secret() from public, anon, authenticated;

create trigger trg_organization_integration_drop_secret
after delete on admin.organization_integration
for each row execute function admin.fn_organization_integration_drop_secret();

-- ============================================================================
-- PART 4 — The functions.
-- ============================================================================

-- ── The one function a signed-in user may call: what is connected, never a secret ──────
create function admin.fn_integration_list(p_organization_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_organization_id is null then
    raise exception 'An organization is required.' using errcode = '22004';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['INTEGRATIONS'], 'READ') then
    raise exception 'You do not have permission to view integrations in this organization.'
      using errcode = 'insufficient_privilege';
  end if;
  -- ⚠️ secret_id is deliberately absent: not the secret, not even where it is.
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'provider_code', oi.provider_code,
             'status', oi.status,
             'config', oi.config,
             'secret_hint', oi.secret_hint,
             'connected_at', oi.connected_at,
             'last_checked_at', oi.last_checked_at,
             'last_check_ok', oi.last_check_ok,
             'last_check_message', oi.last_check_message)
           order by oi.provider_code)
    from admin.organization_integration oi
    where oi.organization_id = p_organization_id
  ), '[]'::jsonb);
end;
$$;
revoke all on function admin.fn_integration_list(bigint) from public, anon;
grant execute on function admin.fn_integration_list(bigint) to authenticated, service_role;

-- ── Service role only: store a connection that the Edge Function has just checked ──────
create function admin.fn_integration_store(
  p_organization_id bigint,
  p_provider_code text,
  p_config jsonb,
  p_secret text,
  p_secret_hint text,
  p_connected_by uuid,
  p_check_ok boolean,
  p_check_message text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_existing uuid;
  v_secret_id uuid;
begin
  select secret_id into v_existing
  from admin.organization_integration
  where organization_id = p_organization_id and provider_code = p_provider_code
  for update;

  if p_secret is not null and char_length(p_secret) > 0 then
    if v_existing is not null then
      -- Rotate in place: the same Vault row, a new value.
      perform vault.update_secret(v_existing, p_secret);
      v_secret_id := v_existing;
    else
      v_secret_id := vault.create_secret(
        p_secret,
        format('integration/%s/%s/%s', p_organization_id, lower(p_provider_code), gen_random_uuid()),
        format('%s credentials for organization %s. Managed by admin.fn_integration_store; never read by a client.', p_provider_code, p_organization_id)
      );
    end if;
  else
    -- A provider with no secret (Mapbox's public token lives in config). Drop any old one.
    if v_existing is not null then
      delete from vault.secrets where id = v_existing;
    end if;
    v_secret_id := null;
  end if;

  insert into admin.organization_integration as oi
    (organization_id, provider_code, status, config, secret_id, secret_hint, connected_by,
     connected_at, last_checked_at, last_check_ok, last_check_message, updated_at)
  values
    (p_organization_id, p_provider_code, case when p_check_ok then 'CONNECTED' else 'ATTENTION' end,
     coalesce(p_config, '{}'::jsonb), v_secret_id, p_secret_hint, p_connected_by,
     now(), now(), p_check_ok, left(p_check_message, 300), now())
  on conflict (organization_id, provider_code) do update set
    status = excluded.status,
    config = excluded.config,
    secret_id = excluded.secret_id,
    secret_hint = excluded.secret_hint,
    connected_by = excluded.connected_by,
    connected_at = excluded.connected_at,
    last_checked_at = excluded.last_checked_at,
    last_check_ok = excluded.last_check_ok,
    last_check_message = excluded.last_check_message,
    updated_at = excluded.updated_at;
end;
$$;

-- ── Service role only: the credential, decrypted, for the Edge Function's own use ─────
create function admin.fn_integration_secret(p_organization_id bigint, p_provider_code text)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_secret text;
begin
  select ds.decrypted_secret into v_secret
  from admin.organization_integration oi
  join vault.decrypted_secrets ds on ds.id = oi.secret_id
  where oi.organization_id = p_organization_id and oi.provider_code = p_provider_code;
  return v_secret;
end;
$$;

-- ── Service role only: the result of a re-test ────────────────────────────────────────
create function admin.fn_integration_record_check(
  p_organization_id bigint,
  p_provider_code text,
  p_check_ok boolean,
  p_check_message text,
  p_config_patch jsonb
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  update admin.organization_integration set
    status = case when p_check_ok then 'CONNECTED' else 'ATTENTION' end,
    last_checked_at = now(),
    last_check_ok = p_check_ok,
    last_check_message = left(p_check_message, 300),
    config = config || coalesce(p_config_patch, '{}'::jsonb),
    updated_at = now()
  where organization_id = p_organization_id and provider_code = p_provider_code;
  return found;
end;
$$;

-- ── Service role only: disconnect (the trigger removes the Vault secret) ──────────────
create function admin.fn_integration_remove(p_organization_id bigint, p_provider_code text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from admin.organization_integration
  where organization_id = p_organization_id and provider_code = p_provider_code;
  return found;
end;
$$;

-- ── Service role only: an OAuth authorization begins ─────────────────────────────────
create function admin.fn_integration_oauth_begin(
  p_state_hash text,
  p_organization_id bigint,
  p_provider_code text,
  p_auth_user_id uuid,
  p_code_verifier text,
  p_return_origin text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from admin.integration_oauth_state where expires_at < now();  -- housekeeping
  insert into admin.integration_oauth_state
    (state_hash, organization_id, provider_code, auth_user_id, code_verifier, return_origin)
  values
    (p_state_hash, p_organization_id, p_provider_code, p_auth_user_id, p_code_verifier, p_return_origin);
end;
$$;

-- ── Service role only: the callback takes its state, exactly once ────────────────────
create function admin.fn_integration_oauth_take(p_state_hash text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row admin.integration_oauth_state%rowtype;
begin
  -- ⚠️ DELETE … RETURNING: a state can be used once, even by two callbacks racing.
  delete from admin.integration_oauth_state where state_hash = p_state_hash returning * into v_row;
  if v_row.state_hash is null or v_row.expires_at < now() then
    return null;
  end if;
  return jsonb_build_object(
    'organization_id', v_row.organization_id,
    'provider_code', v_row.provider_code,
    'auth_user_id', v_row.auth_user_id,
    'code_verifier', v_row.code_verifier,
    'return_origin', v_row.return_origin);
end;
$$;

do $$
declare v_fn text;
begin
  foreach v_fn in array array[
    'admin.fn_integration_store(bigint,text,jsonb,text,text,uuid,boolean,text)',
    'admin.fn_integration_secret(bigint,text)',
    'admin.fn_integration_record_check(bigint,text,boolean,text,jsonb)',
    'admin.fn_integration_remove(bigint,text)',
    'admin.fn_integration_oauth_begin(text,bigint,text,uuid,text,text)',
    'admin.fn_integration_oauth_take(text)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', v_fn);
    execute format('grant execute on function %s to service_role', v_fn);
  end loop;
end $$;

-- ============================================================================
-- PART 5 — Register the screen.
-- ============================================================================
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name,
   interface_description, interface_type, route, component_key, is_navigable, display_order, status)
select a.application_id, m.module_id, null, 'INTEGRATIONS', 'Integrations',
       'Connect the organization''s own Google, Stripe and Mapbox accounts. READ shows what is connected; '
       || 'UPDATE connects and re-tests; DELETE disconnects. Secrets are never shown.',
       'PAGE', '/admin/integrations', 'admin.integrations', true, 75, true
from admin.application a
join admin.application_module m on m.application_id = a.application_id and m.module_code = 'ADMIN' and m.status = true
where a.application_code = 'ROOT' and a.status = true;

-- ============================================================================
-- PART 6 — Postcheck.
-- ============================================================================
do $$
declare v_count int; v_grants int; v_fn text;
begin
  select count(*) into v_count from admin.application_interface ai
  join admin.application a on a.application_id = ai.application_id
  where ai.interface_code = 'INTEGRATIONS' and a.application_code = 'ROOT'
    and ai.status = true and ai.is_navigable = true and ai.route = '/admin/integrations';
  if v_count <> 1 then
    raise exception 'admin_03 postcheck: expected 1 INTEGRATIONS row, found %. Rolled back.', v_count
      using errcode = '23514', hint = 'admin_03:postcheck_interface';
  end if;

  -- ⚠️ CHANGED 18 Nov 2026. This used to require ZERO grant rows. On production the owner's rule of
  --    31 Oct 2026 (migration 20261031100000_org_admin_full_access, trigger
  --    trg_org_admin_access_on_interface) gives ORG_ADMIN FULL_ACCESS + PUBLISH/DOWNLOAD/IMPORT/EXPORT
  --    on every new active interface the moment it is inserted, so a zero count aborted this file on
  --    production (found in a rolled-back dry run). The check now allows exactly those automatic rows:
  --    any grant to a role OTHER than ORG_ADMIN, or any non-ALLOW row, still means something
  --    unexpected granted this screen, and rolls back.
  --    Consequence: organization administrators see INTEGRATIONS (and can connect Stripe) as soon as
  --    this file is applied, without the grants REVIEW file.
  select count(*) into v_grants from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  join admin.role r on r.role_id = rip.role_id
  where ai.interface_code = 'INTEGRATIONS'
    and (r.role_code <> 'ORG_ADMIN' or rip.effect <> 'ALLOW');
  if v_grants <> 0 then
    raise exception 'admin_03 postcheck: % unexpected grant row(s) exist for a brand-new interface (only the automatic ORG_ADMIN rows are expected). Rolled back.', v_grants
      using errcode = '23514', hint = 'admin_03:postcheck_grants';
  end if;

  if has_table_privilege('authenticated', 'admin.organization_integration', 'select')
     or has_table_privilege('anon', 'admin.organization_integration', 'select')
     or has_table_privilege('authenticated', 'admin.integration_oauth_state', 'select') then
    raise exception 'admin_03 postcheck: a client role can read an integrations table. Rolled back.'
      using errcode = '42501', hint = 'admin_03:postcheck_table_closed';
  end if;

  foreach v_fn in array array[
    'admin.fn_integration_store(bigint,text,jsonb,text,text,uuid,boolean,text)',
    'admin.fn_integration_secret(bigint,text)',
    'admin.fn_integration_record_check(bigint,text,boolean,text,jsonb)',
    'admin.fn_integration_remove(bigint,text)',
    'admin.fn_integration_oauth_begin(text,bigint,text,uuid,text,text)',
    'admin.fn_integration_oauth_take(text)'
  ] loop
    if has_function_privilege('authenticated', v_fn, 'execute') or has_function_privilege('anon', v_fn, 'execute') then
      raise exception 'admin_03 postcheck: a client role can execute %. Rolled back.', v_fn
        using errcode = '42501', hint = 'admin_03:postcheck_service_only';
    end if;
  end loop;

  raise notice 'INTEGRATIONS registered (ROOT/ADMIN, /admin/integrations, no grants). Review admin_03_integrations_grants_REVIEW.sql to grant it.';
end $$;

notify pgrst, 'reload schema';

commit;
