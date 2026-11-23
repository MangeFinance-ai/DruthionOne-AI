-- UUID cutover controlled-login verification.
--
-- READ ONLY. Replace the UUID literal with the exact Auth UUID for one approved
-- production persona. Replace NULL with an accessible organization_id to compare
-- a browser organization switch; leave it NULL to compare the initial sign-in.
-- The transaction assumes the same `authenticated` role and request JWT claims
-- that PostgREST supplies. It never asks for, stores or verifies a password.
--
-- Browser comparison request:
--   POST /rest/v1/rpc/fn_current_identity_and_access
--   Accept-Profile: admin
--   body: {"p_organization_id": null}
--
-- Never copy Authorization, apikey, Cookie, Set-Cookie or refresh-token values
-- into evidence. The JSON result below is the only comparison artifact needed.

begin read only;

select set_config(
  'request.jwt.claims',
  jsonb_build_object(
    'sub', '00000000-0000-0000-0000-000000000000'::uuid,
    'role', 'authenticated'
  )::text,
  true
);

set local role authenticated;

select jsonb_pretty(admin.fn_current_identity_and_access(null));

reset role;
rollback;
