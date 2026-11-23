-- Rollback for 09_wfo_onboarding_offboarding_seed_PROPOSED.sql (not yet applied; kept here so
-- the rollback exists before the owner approves the forward file, per repo convention).
--
-- Deletes, in FK-safe order (confirmed via pg_constraint): the twelve seed templates first --
-- wfo_process_template_task, wfo_process_template_task_dependency, wfo_process_template_requirement
-- and wfo_process_template_requirement_type all cascade from there -- then the 65 seed document
-- types (safe only once the requirement_type rows referencing them are already gone, since that
-- FK is RESTRICT). Refuses if any journey has actually been started from one of these templates
-- (wfo_employee_process references wfo_process_template with RESTRICT) or if any employee has a
-- real uploaded document of one of these types (wfo_employee_document, also RESTRICT) -- in
-- either case there is real data sitting on top of this seed and it should not be silently
-- destroyed by a rollback.

begin;

do $preflight$
begin
  if exists (
    select 1 from wfo.wfo_employee_process ep
    join wfo.wfo_process_template p on p.process_template_id = ep.process_template_id
    where p.organization_id = 2 and p.template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[])
  ) then
    raise exception 'At least one employee journey has been started from a seed template -- refusing to delete it out from under real data. Nothing was changed.';
  end if;

  if exists (
    select 1 from wfo.wfo_employee_document ed
    join wfo.wfo_document_type dt on dt.document_type_id = ed.document_type_id
    where dt.organization_id = 2 and dt.type_code = any (ARRAY['PASSPORT','DRIVERS_LICENSE','STATE_ID','AADHAAR','VOTER_ID','PASSPORT_PHOTO','ADDRESS_PROOF','W4','STATE_W4','W9','W8BEN','PAN_CARD','FORM_12BB','FORM_16','GST_CERT','FORM_16A','TAX_RESIDENCY','I9','I9_SUPPORTING','WORK_VISA','AGENCY_CONFIRM','DEGREE','TRANSCRIPT','PROFESSIONAL_CERT','PRIOR_EXPERIENCE_LETTER','PRIOR_RELIEVING_LETTER','PAYSLIPS','RESUME','REFERENCES','BG_CHECK_AUTH','BGV_CONSENT','DRUG_TEST_RESULT','POLICE_VERIFICATION','SIGNED_OFFER','APPOINTMENT_LETTER','NDA','IP_ASSIGNMENT','CONTRACTOR_AGREEMENT','MSA','SOW','EQUIPMENT_RECEIPT','BANK_FORM','CANCELLED_CHEQUE','DIRECT_DEPOSIT','VOID_CHECK','UAN_FORM11','GRATUITY_NOM','BENEFICIARY_FORM','INSURANCE_ENROLL','COI','WORKERS_COMP_CERT','EEO_SELF_ID','TRAINING_CERT','RESIGNATION_LETTER','TERMINATION_LETTER','CONTRACT_END_NOTICE','EXIT_FORM','NO_DUES_CERT','ASSET_RETURN_FORM','FNF_STATEMENT','RELIEVING_LETTER','EXPERIENCE_CERT','SEPARATION_LETTER','FINAL_INVOICE','KT_DOCUMENT']::text[])
  ) then
    raise exception 'At least one employee has a real uploaded document of a seed document type -- refusing to delete it. Nothing was changed.';
  end if;
end $preflight$;

-- wfo.fn_wfo_process_template_guard_immutable makes a PUBLISHED template (and its tasks,
-- dependencies and requirements) immutable, including DELETE, outside the
-- wfo.publish_context escape hatch -- see 09_...PROPOSED.sql's own comment on this. The preflight
-- above has already confirmed nothing real sits on top of these seed rows, so bypassing the
-- guard here just lets this rollback undo exactly what the forward file did.
select set_config('wfo.publish_context', 'on', true);

DELETE FROM wfo.wfo_process_template
WHERE organization_id = 2 AND template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);

select set_config('wfo.publish_context', 'off', true);

DELETE FROM wfo.wfo_document_type
WHERE organization_id = 2 AND type_code = any (ARRAY['PASSPORT','DRIVERS_LICENSE','STATE_ID','AADHAAR','VOTER_ID','PASSPORT_PHOTO','ADDRESS_PROOF','W4','STATE_W4','W9','W8BEN','PAN_CARD','FORM_12BB','FORM_16','GST_CERT','FORM_16A','TAX_RESIDENCY','I9','I9_SUPPORTING','WORK_VISA','AGENCY_CONFIRM','DEGREE','TRANSCRIPT','PROFESSIONAL_CERT','PRIOR_EXPERIENCE_LETTER','PRIOR_RELIEVING_LETTER','PAYSLIPS','RESUME','REFERENCES','BG_CHECK_AUTH','BGV_CONSENT','DRUG_TEST_RESULT','POLICE_VERIFICATION','SIGNED_OFFER','APPOINTMENT_LETTER','NDA','IP_ASSIGNMENT','CONTRACTOR_AGREEMENT','MSA','SOW','EQUIPMENT_RECEIPT','BANK_FORM','CANCELLED_CHEQUE','DIRECT_DEPOSIT','VOID_CHECK','UAN_FORM11','GRATUITY_NOM','BENEFICIARY_FORM','INSURANCE_ENROLL','COI','WORKERS_COMP_CERT','EEO_SELF_ID','TRAINING_CERT','RESIGNATION_LETTER','TERMINATION_LETTER','CONTRACT_END_NOTICE','EXIT_FORM','NO_DUES_CERT','ASSET_RETURN_FORM','FNF_STATEMENT','RELIEVING_LETTER','EXPERIENCE_CERT','SEPARATION_LETTER','FINAL_INVOICE','KT_DOCUMENT']::text[]);

delete from supabase_migrations.schema_migrations where version = '20261018140000';

notify pgrst, 'reload schema';

commit;

-- ── Read-only verify script (run after rollback) ──────────────────────────────
-- select count(*) from wfo.wfo_process_template where organization_id = 2 and template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
-- select count(*) from wfo.wfo_document_type where organization_id = 2 and type_code = any (ARRAY['PASSPORT','DRIVERS_LICENSE','STATE_ID','AADHAAR','VOTER_ID','PASSPORT_PHOTO','ADDRESS_PROOF','W4','STATE_W4','W9','W8BEN','PAN_CARD','FORM_12BB','FORM_16','GST_CERT','FORM_16A','TAX_RESIDENCY','I9','I9_SUPPORTING','WORK_VISA','AGENCY_CONFIRM','DEGREE','TRANSCRIPT','PROFESSIONAL_CERT','PRIOR_EXPERIENCE_LETTER','PRIOR_RELIEVING_LETTER','PAYSLIPS','RESUME','REFERENCES','BG_CHECK_AUTH','BGV_CONSENT','DRUG_TEST_RESULT','POLICE_VERIFICATION','SIGNED_OFFER','APPOINTMENT_LETTER','NDA','IP_ASSIGNMENT','CONTRACTOR_AGREEMENT','MSA','SOW','EQUIPMENT_RECEIPT','BANK_FORM','CANCELLED_CHEQUE','DIRECT_DEPOSIT','VOID_CHECK','UAN_FORM11','GRATUITY_NOM','BENEFICIARY_FORM','INSURANCE_ENROLL','COI','WORKERS_COMP_CERT','EEO_SELF_ID','TRAINING_CERT','RESIGNATION_LETTER','TERMINATION_LETTER','CONTRACT_END_NOTICE','EXIT_FORM','NO_DUES_CERT','ASSET_RETURN_FORM','FNF_STATEMENT','RELIEVING_LETTER','EXPERIENCE_CERT','SEPARATION_LETTER','FINAL_INVOICE','KT_DOCUMENT']::text[]);
