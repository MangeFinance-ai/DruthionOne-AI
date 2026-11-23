-- ROLLBACK for file 60 (ledger 20261112271000). PROPOSED, NOT APPLIED.
-- Drops the four functions, the helper functions, the triggers and both tables. REFUSES (changing nothing) while any ORGANIZATION-OWNED rule exists (a draft or an approved row someone entered):
-- those are people's work and are not deleted silently. The platform seed rows (organization_id NULL) are deleted with the table. Run it BEFORE file 59's rollback.
begin;

do $preflight$
declare v_n bigint;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112271000') then
    raise exception 'WTR_ROLLBACK_DRIFT: ledger row 20261112271000 is not there; file 60 is not applied. Nothing was changed.';
  end if;
  select count(*) into v_n from mfin.wage_tax_rule where organization_id is not null;
  if v_n > 0 then
    raise exception 'WTR_ROLLBACK_DATA: % organization-owned tax rules exist. Export them first. Nothing was changed.', v_n;
  end if;
end $preflight$;

drop function mfin.fn_state_tax_estimate(uuid, numeric, date);
drop function mfin.fn_wage_tax_rule_approve(bigint, uuid);
drop function mfin.fn_wage_tax_rule_save(bigint, uuid, jsonb);
drop function mfin.fn_wage_tax_rules_list(bigint, jsonb);
drop function mfin.fn_wage_tax_rule_json(mfin.wage_tax_rule);
drop function mfin.fn_wage_tax_session(bigint, text[], text, text);
drop trigger trg_wage_tax_slab_freeze on mfin.wage_tax_slab;
drop trigger trg_wage_tax_slab_insert_guard on mfin.wage_tax_slab;
drop trigger trg_wage_tax_rule_freeze on mfin.wage_tax_rule;
drop table mfin.wage_tax_slab;
drop table mfin.wage_tax_rule;
drop function mfin.fn_wage_tax_slab_insert_guard();
drop function mfin.fn_wage_tax_rule_freeze();

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112271000';

commit;
