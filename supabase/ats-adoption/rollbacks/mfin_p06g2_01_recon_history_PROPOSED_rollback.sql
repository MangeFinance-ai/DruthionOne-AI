-- Rollback for mfin_p06g2_01_recon_history_PROPOSED.sql
--
-- Drops the one function the PROPOSED file added: mfin.fn_mfin_bank_recon_history(uuid).
-- Nothing else was changed by the PROPOSED file, so nothing else is restored here: no
-- table was created or altered, no existing function body was rewritten, no grant on any
-- other object was touched. This is a pure read function with no side effects and no
-- dependent data (it reads mfin.bank_reconciliation_event and mfin.bank_reconciliation;
-- it writes nothing), so the rollback never refuses for a DATA reason the way C12's
-- rollback does — there is no record this function itself created.
--
-- ⚠️ FINGERPRINT-GUARDED. Unlike a brand-new function with nothing to protect, this
--    rollback refuses to drop whatever is currently live under this name unless it is
--    BYTE-IDENTICAL to what the PROPOSED file created: body md5 4471b6061fbe80b9f7f8baca17e00404
--    (pinned the same way C12's rollback pins the bodies it restores), SECURITY DEFINER,
--    search_path exactly 'mfin, admin, pg_temp', STABLE, and EXECUTE granted to
--    authenticated only (never public/anon). If any later migration edited this function
--    in place (CREATE OR REPLACE under the same name/signature, a changed grant, or a
--    security/volatility change), that drift means "the live function is no longer the
--    one this rollback was written against" — dropping it anyway could remove something
--    else now depends on, or silently discard a fix. The rollback stops and changes
--    nothing rather than guess.
--
-- ⚠️ NOT APPLIED TO PRODUCTION. Run only after the PROPOSED file above, and only if you
--    want fn_mfin_bank_recon_history removed again.

begin;

do $$
declare
  v_oid oid;
  v_md5 text;
  v_is_security_definer boolean;
  v_is_stable boolean;
  v_search_path text;
  v_has_authenticated_execute boolean;
  v_public_or_anon_has_execute boolean;
begin
  v_oid := to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)');
  if v_oid is null then
    raise exception 'P06G2 rollback refused: mfin.fn_mfin_bank_recon_history(uuid) does not exist (already rolled back, or never applied). Nothing was changed.';
  end if;

  select md5(p.prosrc), p.prosecdef, p.provolatile = 's',
         (select s.setting from unnest(p.proconfig) as s(setting) where s.setting like 'search_path=%')
    into v_md5, v_is_security_definer, v_is_stable, v_search_path
  from pg_proc p where p.oid = v_oid;

  if v_md5 is distinct from '4471b6061fbe80b9f7f8baca17e00404' then
    raise exception 'P06G2 rollback refused (drift): fn_mfin_bank_recon_history body md5 is %, not the PROPOSED file''s 4471b6061fbe80b9f7f8baca17e00404. It was changed after being applied; this rollback will not drop an unrecognised body. Nothing was changed.', coalesce(v_md5, 'null');
  end if;
  if v_is_security_definer is distinct from true then
    raise exception 'P06G2 rollback refused (drift): fn_mfin_bank_recon_history is no longer SECURITY DEFINER. Nothing was changed.';
  end if;
  if v_is_stable is distinct from true then
    raise exception 'P06G2 rollback refused (drift): fn_mfin_bank_recon_history is no longer STABLE. Nothing was changed.';
  end if;
  if v_search_path is distinct from 'search_path=mfin, admin, pg_temp' then
    raise exception 'P06G2 rollback refused (drift): fn_mfin_bank_recon_history search_path is %, not the fixed mfin, admin, pg_temp. Nothing was changed.', coalesce(v_search_path, 'unset');
  end if;

  select has_function_privilege('authenticated', v_oid, 'execute') into v_has_authenticated_execute;
  if not v_has_authenticated_execute then
    raise exception 'P06G2 rollback refused (drift): authenticated no longer has EXECUTE on fn_mfin_bank_recon_history. Nothing was changed.';
  end if;
  select has_function_privilege('public', v_oid, 'execute') or has_function_privilege('anon', v_oid, 'execute')
    into v_public_or_anon_has_execute;
  if v_public_or_anon_has_execute then
    raise exception 'P06G2 rollback refused (drift): public or anon now has EXECUTE on fn_mfin_bank_recon_history (the PROPOSED file never granted it). Nothing was changed.';
  end if;

  raise notice 'P06G2 rollback preflight passed: fn_mfin_bank_recon_history matches the PROPOSED fingerprint exactly.';
end $$;

drop function mfin.fn_mfin_bank_recon_history(uuid);

do $$
begin
  if to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null then
    raise exception 'P06G2 rollback FAILED: fn_mfin_bank_recon_history(uuid) still exists after drop.';
  end if;
  raise notice 'P06G2 rollback PASSED: fn_mfin_bank_recon_history(uuid) dropped.';
end $$;

notify pgrst, 'reload schema';

commit;
