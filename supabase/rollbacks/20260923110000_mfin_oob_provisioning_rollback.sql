-- Rollback for 20260923110000_mfin_oob_provisioning.sql
--
-- ⚠️ IT REMOVES THE FUNCTIONS. IT DOES NOT REMOVE THE DATA THEY SEEDED, AND
--    THAT IS DELIBERATE.
--
--    Everything provisioning writes — a chart of accounts, its accounts,
--    payment terms, service items, code values, a legal entity's currency,
--    numbering sequences — is master data an organization then uses. Some of it
--    is already referenced by invoices by the time anybody reconsiders: a
--    document sequence has issued numbers, an account has postings. Deleting it
--    here would be this file deciding that a customer's ledger references can
--    be dropped, which is not a rollback, it is data loss wearing one's coat.
--
--    Dropping the functions makes provisioning unavailable, which is what
--    "undo this migration" can honestly mean. To remove seeded rows as well,
--    write a separate, explicit clean-up for the specific organization, and
--    read supabase/RUNBOOK.md first — nothing in the product deletes master
--    data either.

\set ON_ERROR_STOP on

drop function if exists mfin.fn_mfin_provision_simple_consulting(uuid, text);
drop function if exists mfin.fn_mfin_oob_account_spec();
drop function if exists mfin.fn_mfin_oob_service_item_spec();
drop function if exists mfin.fn_mfin_oob_code_value_spec();
drop function if exists mfin.fn_mfin_oob_payment_term_spec();
drop function if exists mfin.fn_mfin_oob_document_type_spec();
