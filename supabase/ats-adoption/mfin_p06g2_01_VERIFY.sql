-- P06 G2 — READ-ONLY. Confirms mfin.fn_mfin_bank_recon_history(uuid) is present, correctly
-- shaped, and correctly granted. Run after applying mfin_p06g2_01_recon_history_PROPOSED.sql.
-- It changes nothing.
--
-- Before the PROPOSED file is applied, `to_regprocedure` returns null and this query returns
-- zero rows with `exists = false` — that is the expected "not applied yet" result, not an
-- error.
select
  to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null as exists,
  (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)')) as md5,
  (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)'))
    = '4471b6061fbe80b9f7f8baca17e00404' as md5_matches_fingerprint,
  (select prosecdef from pg_proc where oid = to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)')) as is_security_definer,
  (select setting from pg_proc p, unnest(p.proconfig) as setting
     where p.oid = to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') and setting like 'search_path=%') as search_path,
  (to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null
    and has_function_privilege('authenticated', to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)'), 'execute')) as authenticated_can_execute,
  (to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null
    and has_function_privilege('anon', to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)'), 'execute')) as anon_can_execute,
  (to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null
    and has_function_privilege('public', to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)'), 'execute')) as public_can_execute;
