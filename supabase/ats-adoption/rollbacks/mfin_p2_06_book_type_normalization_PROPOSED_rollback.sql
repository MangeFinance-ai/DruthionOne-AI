-- Rollback for mfin_p2_06_book_type_normalization_PROPOSED.sql
-- Restores the original (inconsistent) book_type text for the two org-178
-- rows, and drops the new constraint/index. Does not attempt to re-break
-- anything else, since nothing else was changed.
begin;

drop index if exists mfin.uq_mfin_accounting_book_one_primary_per_entity;
alter table mfin.accounting_book drop constraint if exists chk_mfin_accounting_book_type;

update mfin.accounting_book set book_type = 'DTS LLC', updated_at = now()
where id = 'a49f55ff-a33c-4f5b-93a7-0eb748e10f1f'::uuid and book_type = 'PRIMARY';

update mfin.accounting_book set book_type = 'LEDGER', updated_at = now()
where id = '00ba918a-6133-4162-9715-f33b2a5f9ddf'::uuid and book_type = 'SECONDARY';

notify pgrst, 'reload schema';

commit;
