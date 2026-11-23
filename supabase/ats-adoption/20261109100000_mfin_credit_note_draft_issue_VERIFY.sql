-- READ-ONLY verify for 20261109100000.
select to_regprocedure('mfin.fn_mfin_issue_credit_note(jsonb)') is not null as issue_function,
       not exists (select 1 from pg_trigger where tgname in ('trg_mfin_post_ar_credit_note','trg_mfin_post_ap_credit_note')) as auto_post_triggers_gone,
       (select count(*) from mfin.ar_credit_note where status = 'ACTIVE' and status_code = 'DRAFT') as ar_drafts,
       (select count(*) from mfin.ap_credit_note where status = 'ACTIVE' and status_code = 'DRAFT') as ap_drafts,
       (select count(*) from mfin.ar_credit_note where status_code = 'POSTED' and posted_journal_entry_id is null) as posted_without_journal_should_be_0;
