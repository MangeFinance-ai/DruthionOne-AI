-- Druthion One / Administration Hub — Integrations, part 2: Outlook (Microsoft 365) and Twilio.
-- Forward-only. Applies on top of admin_03_integrations_PROPOSED.sql (applied to production 18 Nov 2026).
-- Rollback: supabase/ats-adoption/rollbacks/admin_04_integrations_outlook_twilio_PROPOSED_rollback.sql
-- Local test: supabase/ats-adoption/tests/admin_03_integrations_pglite.mjs (runs admin_03, then this file)
--
-- ============================================================================
-- WHAT CHANGES
-- ============================================================================
--   OUTLOOK  An organization's Microsoft 365 / Outlook account, through Microsoft's OAuth consent
--            screen (Microsoft identity platform v2, PKCE). A refresh token is kept in Vault.
--   TWILIO   An organization's Twilio account: Account SID (+ optional API Key SID) in config,
--            the Auth Token or API Key secret in Vault.
--
--   1. provider_code CHECK on admin.organization_integration: + OUTLOOK, TWILIO.
--   2. provider_code CHECK on admin.integration_oauth_state: + OUTLOOK (the OAuth providers).
--   3. admin.fn_integration_rotate_secret: replace a stored secret in place, service role only.
--
-- ⚠️ WHY A ROTATE FUNCTION. Microsoft ROTATES refresh tokens: every refresh answers with a new
--    one, and a token that is never refreshed dies 90 days after it was issued. The Edge Function
--    keeps the newest token after each check. fn_integration_store would also work but rewrites
--    connected_at / connected_by; rotation is not a reconnect, so it gets its own narrow function
--    that touches only the Vault value and updated_at.
--
-- ⚠️ SAME SECURITY SHAPE AS admin_03. No table grant changes, no client-callable writer. The new
--    function is executable by service_role alone, like every other writer.
--
-- ⚠️ NO GRANT CHANGES. INTEGRATIONS is already registered and granted; the providers are rows,
--    not screens.
--
-- Transactional. Not idempotent by design: a re-run stops at the preflight.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization_integration') is null or to_regclass('admin.integration_oauth_state') is null then
    raise exception 'admin_04 preflight: admin_03 (the integrations tables) is not applied. Nothing was changed.'
      using errcode = 'P0002', hint = 'admin_04:admin_03_missing';
  end if;
  if pg_get_constraintdef((select oid from pg_constraint
        where conrelid = 'admin.organization_integration'::regclass
          and conname = 'organization_integration_provider_code_check')) is distinct from
     $c$CHECK ((provider_code = ANY (ARRAY['GOOGLE'::text, 'STRIPE'::text, 'MAPBOX'::text])))$c$ then
    raise exception 'admin_04 preflight: organization_integration_provider_code_check is not the admin_03 definition (already applied, or drifted). Nothing was changed.'
      using errcode = '23505', hint = 'admin_04:provider_check_drift';
  end if;
  if pg_get_constraintdef((select oid from pg_constraint
        where conrelid = 'admin.integration_oauth_state'::regclass
          and conname = 'integration_oauth_state_provider_code_check')) is distinct from
     $c$CHECK ((provider_code = 'GOOGLE'::text))$c$ then
    raise exception 'admin_04 preflight: integration_oauth_state_provider_code_check is not the admin_03 definition (already applied, or drifted). Nothing was changed.'
      using errcode = '23505', hint = 'admin_04:oauth_check_drift';
  end if;
  if to_regprocedure('admin.fn_integration_rotate_secret(bigint,text,text)') is not null then
    raise exception 'admin_04 preflight: admin.fn_integration_rotate_secret already exists. Nothing was changed.'
      using errcode = '23505', hint = 'admin_04:already_applied';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The providers.
-- ============================================================================
-- The tables hold at most one row per organization and provider; validating the new CHECK is a
-- scan of a handful of rows, so a plain drop/add in this transaction is fine (no NOT VALID dance).
alter table admin.organization_integration
  drop constraint organization_integration_provider_code_check,
  add constraint organization_integration_provider_code_check
    check (provider_code in ('GOOGLE', 'STRIPE', 'MAPBOX', 'OUTLOOK', 'TWILIO'));

alter table admin.integration_oauth_state
  drop constraint integration_oauth_state_provider_code_check,
  add constraint integration_oauth_state_provider_code_check
    check (provider_code in ('GOOGLE', 'OUTLOOK'));

-- ============================================================================
-- PART 3 — Rotate a stored secret in place (service role only).
-- ============================================================================
create function admin.fn_integration_rotate_secret(
  p_organization_id bigint,
  p_provider_code text,
  p_secret text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_secret_id uuid;
begin
  if p_secret is null or char_length(p_secret) = 0 then
    raise exception 'A secret is required.' using errcode = '22004';
  end if;
  select secret_id into v_secret_id
  from admin.organization_integration
  where organization_id = p_organization_id and provider_code = p_provider_code
  for update;
  -- No connection, or a connection with no secret (Mapbox): nothing to rotate.
  if v_secret_id is null then
    return false;
  end if;
  perform vault.update_secret(v_secret_id, p_secret);
  update admin.organization_integration set updated_at = now()
  where organization_id = p_organization_id and provider_code = p_provider_code;
  return true;
end;
$$;
revoke all on function admin.fn_integration_rotate_secret(bigint, text, text) from public, anon, authenticated;
grant execute on function admin.fn_integration_rotate_secret(bigint, text, text) to service_role;

-- ============================================================================
-- PART 4 — Postcheck.
-- ============================================================================
do $$
begin
  if has_function_privilege('authenticated', 'admin.fn_integration_rotate_secret(bigint,text,text)', 'execute')
     or has_function_privilege('anon', 'admin.fn_integration_rotate_secret(bigint,text,text)', 'execute') then
    raise exception 'admin_04 postcheck: a client role can execute fn_integration_rotate_secret. Rolled back.'
      using errcode = '42501', hint = 'admin_04:postcheck_service_only';
  end if;
  if not has_function_privilege('service_role', 'admin.fn_integration_rotate_secret(bigint,text,text)', 'execute') then
    raise exception 'admin_04 postcheck: service_role cannot execute fn_integration_rotate_secret. Rolled back.'
      using errcode = '42501', hint = 'admin_04:postcheck_service_role';
  end if;
  if has_table_privilege('authenticated', 'admin.organization_integration', 'select')
     or has_table_privilege('anon', 'admin.organization_integration', 'select') then
    raise exception 'admin_04 postcheck: a client role can read organization_integration. Rolled back.'
      using errcode = '42501', hint = 'admin_04:postcheck_table_closed';
  end if;
  raise notice 'Integrations: OUTLOOK and TWILIO allowed; fn_integration_rotate_secret created (service role only).';
end $$;

notify pgrst, 'reload schema';

commit;
