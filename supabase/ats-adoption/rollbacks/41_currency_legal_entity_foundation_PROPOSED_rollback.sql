-- ROLLBACK for file 41 (currency_legal_entity_foundation, ledger 20261112100000). PROPOSED, NOT APPLIED.
-- Returns the schema to its state before file 41: removes the triggers, the three guard functions, mfin.fx_rate and its function, the shape check on mfin.legal_entity, the currency_code columns on
-- wfo_payroll_statutory_payment and wfo_payroll_component_config, and legal_entity_uuid on the 11 tables. The old bigint legal_entity_id columns were never touched.
-- It REFUSES to run (and changes nothing) when it would destroy something a person or a later file entered:
--   * mfin.fx_rate has any rows;
--   * any row of the 11 tables carries a legal_entity_uuid in an organization that has MORE THAN ONE legal entity (those assignments are the owner's, they cannot be rebuilt);
--   * a later file's object depends on the columns (a foreign key, view or function that names legal_entity_uuid).
-- Rows whose entity the file derived itself (single-entity organizations) are dropped with the column: file 41 recomputes them.

begin;

do $preflight$
declare v_t text; v_n bigint; v_dep text;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112100000') then
    raise exception 'C4_ROLLBACK_DRIFT: ledger row 20261112100000 is not there; file 41 is not applied. Nothing was changed.';
  end if;
  if to_regclass('mfin.fx_rate') is not null then
    execute 'select count(*) from mfin.fx_rate' into v_n;
    if v_n > 0 then
      raise exception 'C4_ROLLBACK_DATA: mfin.fx_rate holds % rate(s); export them first. Nothing was changed.', v_n;
    end if;
  end if;
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    execute format('select count(*) from wfo.%I t where t.legal_entity_uuid is not null and (select count(*) from mfin.legal_entity le where le.organization_id = t.organization_id) > 1', v_t) into v_n;
    if v_n > 0 then
      raise exception 'C4_ROLLBACK_DATA: wfo.% has % row(s) assigned to a legal entity in an organization with several entities (owner-entered). Export them first. Nothing was changed.', v_t, v_n;
    end if;
  end loop;
  select string_agg(distinct d.refobjid::regclass::text || ' <- ' || coalesce(c.relname, p.proname, d.classid::regclass::text), ', ') into v_dep
  from pg_depend d
  join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid and a.attname = 'legal_entity_uuid'
  left join pg_class c on c.oid = d.objid and d.classid = 'pg_class'::regclass
  left join pg_proc p on p.oid = d.objid and d.classid = 'pg_proc'::regclass
  where d.refobjid::regclass::text like 'wfo.%' and d.deptype = 'n' and d.classid in ('pg_class'::regclass, 'pg_proc'::regclass, 'pg_rewrite'::regclass);
  if v_dep is not null then
    raise exception 'C4_ROLLBACK_DEPENDENCY: something depends on a legal_entity_uuid column: %. Roll that back first. Nothing was changed.', v_dep;
  end if;
end $preflight$;

do $drop$
declare v_t text;
begin
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    execute format('drop trigger if exists trg_wfo_00_entity_in_org on wfo.%I', v_t);
  end loop;
  drop trigger if exists trg_wfo_10_entity_currency on wfo.wfo_payroll_run;
  drop trigger if exists trg_wfo_10_entity_currency on wfo.wfo_payslip;
  drop trigger if exists trg_wfo_10_line_currency on wfo.wfo_payslip_earning;
  drop trigger if exists trg_wfo_10_line_currency on wfo.wfo_payslip_deduction;
  foreach v_t in array array['wfo_employee', 'wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip', 'wfo_payslip_earning', 'wfo_payslip_deduction',
                              'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'] loop
    execute format('alter table wfo.%I drop column legal_entity_uuid', v_t); -- the partial index goes with the column
  end loop;
end $drop$;

drop function if exists wfo.fn_wfo_guard_line_currency();
drop function if exists wfo.fn_wfo_guard_entity_currency();
drop function if exists wfo.fn_wfo_assert_entity_in_org();
drop function if exists mfin.fn_mfin_save_fx_rate(bigint, jsonb);
drop table if exists mfin.fx_rate;
alter table wfo.wfo_payroll_statutory_payment drop column currency_code;
alter table wfo.wfo_payroll_component_config drop column currency_code;
alter table mfin.legal_entity drop constraint if exists legal_entity_functional_currency_shape_chk;

do $postcheck$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and column_name = 'legal_entity_uuid')
     or to_regclass('mfin.fx_rate') is not null or to_regprocedure('mfin.fn_mfin_save_fx_rate(bigint,jsonb)') is not null
     or to_regprocedure('wfo.fn_wfo_assert_entity_in_org()') is not null then
    raise exception 'C4_ROLLBACK_POSTCHECK: something file 41 created is still there. Rolling back this rollback.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112100000';

commit;
