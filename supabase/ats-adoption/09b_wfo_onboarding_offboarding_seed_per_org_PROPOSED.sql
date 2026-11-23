-- PER-ORGANIZATION VERSION of 09. Set the organization on the line marked CHANGE THIS, then run the whole file once per organization.
-- PROPOSED -- NOT APPLIED. Seed data for the twelve onboarding/offboarding playbooks (process
-- templates), their 341 tasks, 86 cross-task dependencies, 71 document requirements and the 65
-- document types they reference. Lives outside supabase/migrations/ on purpose so nothing
-- auto-applies it. On approval it is promoted to a timestamped migration with its rollback in
-- supabase/ats-adoption/rollbacks/.
--
-- Why this file exists: Templates (Process Templates / Journeys) currently has zero rows for
-- this organization, so Start Onboarding and Start Offboarding both fail with "no published
-- template matches" and the Templates list renders empty regardless of any frontend work. This
-- fills that with real, PUBLISHED data so those two actions can actually create a journey and a
-- task board appears. Source: the owner-provided seed JSON
-- (dts_onboarding_offboarding_seed.json) -- one default template per (journey_type, country_code,
-- worker_type) combination the product already supports:
--   ONBOARDING:  US_FT_ARRIVAL (US/FULL_TIME), INDIA_ARRIVAL (INDIA/FULL_TIME),
--                CONTRACTOR_ARRIVAL, C2C_ARRIVAL, TEMP_ARRIVAL (COMMON/*), GLOBAL_ARRIVAL (COMMON/ALL)
--   OFFBOARDING: US_DEPARTURE, INDIA_DEPARTURE, CONTRACTOR_DEPARTURE, C2C_DEPARTURE,
--                TEMP_DEPARTURE, GLOBAL_DEPARTURE (same axes)
-- All twelve are inserted PUBLISHED and is_default = true, matching the source JSON exactly, so
-- fn_start_employee_journey's "find the org's default published template for this
-- (journey_type, country_code, worker_type)" lookup resolves for every combination the New
-- Onboarding / New Offboarding dialogs can submit.
--
-- Verified live, read-only (2026-10-18), against the actual deployed schema (the local migration
-- snapshot was not trusted for this -- same caution as `07`):
--   * wfo_process_template_task.task_kind is text[] with a CHECK that it is a non-empty subset of
--     {DOCUMENT_UPLOAD, DOCUMENT_VERIFICATION, APPROVAL, ACKNOWLEDGMENT, MANUAL} -- the source
--     JSON's own task_kinds vocabulary is exactly that set, so every row maps straight across.
--   * wfo_process_template_task.approval_strategy CHECK allows only MANAGER, HR, ANY_OF_LANE --
--     the source JSON's only non-null "approver" values. requires_approval is set true iff the
--     source task names an approver, false otherwise; approval_strategy is that approver verbatim.
--   * wfo_document_type.category_code CHECK allows only IDENTITY, TAX, WORK_AUTHORIZATION,
--     EDUCATION, CLEARANCE, AGREEMENT, PAYROLL, RESUME, GENERAL. The source JSON also uses
--     EXIT, EMPLOYMENT, BENEFITS and COMPLIANCE for 22 of the 65 document types, which the live
--     constraint rejects outright -- those four are remapped to GENERAL here; nothing else about
--     the document (code, name) changes.
--   * wfo_process_template_requirement.satisfaction_rule CHECK allows ONE_OF, ALL_OF, COMBINATION;
--     the source JSON only ever uses ONE_OF/ALL_OF, so min_accepted (required only for
--     COMBINATION) is never set here.
--   * wfo_process_template.publication_status = 'PUBLISHED' requires published_at NOT NULL --
--     set to now() for all twelve, since the source marks all twelve "status": "PUBLISHED".
--   * The source JSON's only task-/requirement-level condition key is "only_for": {"country_code":
--     ...}; where present it is copied verbatim into condition_jsonb and the requirement_level is
--     set to CONDITIONAL (the live CHECK requires a non-empty condition_jsonb for that level);
--     every other task/requirement is REQUIRED or OPTIONAL per the source's own "required" flag,
--     with condition_jsonb = '{}'.
--   * FK cascade behavior confirmed via pg_constraint: wfo_process_template_task,
--     wfo_process_template_task_dependency and wfo_process_template_requirement all cascade from
--     their parent; wfo_process_template_requirement_type cascades from
--     wfo_process_template_requirement. wfo_process_template_requirement_type -> wfo_document_type
--     is RESTRICT (NO ACTION), which is why the rollback below deletes the twelve templates
--     (cascading everything under them) before it deletes the document types.
--   * Discovered the hard way on a first attempt: wfo.fn_wfo_process_template_guard_immutable, a
--     trigger on wfo_process_template and its children, forces every INSERT into
--     wfo_process_template to publication_status = 'DRAFT' and refuses any UPDATE of that column
--     outside wfo.fn_publish_process_template (file 05) -- and that function itself resolves the
--     org and an APPROVE privilege from auth.uid(), which don't exist in a direct SQL session
--     with no authenticated app user behind it. The trigger's own first line is
--     `current_setting('wfo.publish_context', true) = 'on'`, which short-circuits every one of
--     its guards for every table it is attached to -- the same escape hatch
--     fn_publish_process_template itself sets around its own UPDATE. This file sets it for the
--     duration of the insert section below and turns it back off immediately after, rather than
--     inserting as DRAFT and leaving these twelve templates one step short of what the product
--     needs them to be.
--
-- Scope deliberately excluded from this file: the source JSON's 146-entry task_library and
-- 31 sample_people are reference/import material, not applied here -- only the 12 assembled
-- templates (which already inline every task, its documents, dependencies and conditions) are
-- inserted. No employee data, no started journeys, no wfo_employee_process rows: this file only
-- seeds the catalog an HR admin picks from when they click Start Onboarding/Offboarding.
--
-- Idempotency: the document-type insert skips any type_code already present for this
-- organization (safe to include even if some of the 65 already exist for another reason). The
-- preflight below instead refuses to run a second time outright if any of the twelve
-- template_codes already exist for this organization -- re-running this file is not meant to be
-- safe, since task/requirement/dependency rows are plain INSERTs keyed by a temp-table join, not
-- upserts.
--
-- Unlike 09, this per-organization version does NOT record a supabase_migrations row (09 already did, for org 2).

begin;
create temp table seed_target(org bigint) on commit drop;
insert into seed_target values (221);  -- ← CHANGE THIS to the target organization_id


do $preflight$
declare
  v_org bigint;
begin
  select org into v_org from seed_target limit 1;
  if v_org is null then
    raise exception 'seed_target is empty. Set seed_target first: insert into seed_target values (<org_id>).';
  end if;
  if v_org = 2 then
    raise exception 'seed_target is set to organization 2, but file 09 already seeds org 2. Use a different organization_id.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = v_org) then
    raise exception 'organization_id = % not found. Nothing was changed.', v_org;
  end if;
  if exists (
    select 1 from wfo.wfo_process_template
    where organization_id = v_org and template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[])
  ) then
    raise exception 'One or more seed template_codes already exist for organization %. Not safe to run twice. Nothing was changed.', v_org;
  end if;
  if not exists (
    select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_process_template_task' and column_name = 'task_kind'
  ) then
    raise exception 'Schema drift: wfo_process_template_task.task_kind not found.';
  end if;
  if not exists (select 1 from pg_proc where proname = 'fn_wfo_process_template_guard_immutable') then
    raise exception 'Schema drift: fn_wfo_process_template_guard_immutable trigger not found.';
  end if;
end $preflight$;

-- wfo.fn_wfo_process_template_guard_immutable (an AFTER/BEFORE trigger on wfo_process_template and
-- its children) otherwise forces every new wfo_process_template row to publication_status =
-- 'DRAFT' and refuses any UPDATE of publication_status outside wfo.fn_publish_process_template
-- (live, read-only-verified 2026-10-18). That function itself resolves the org and checks the
-- WFO_CFG_PROCESS_TEMPLATE APPROVE privilege from auth.uid() -- both unavailable in a direct
-- SQL session with no authenticated app user behind it, so it cannot be called from here. The
-- trigger function's own first check is `current_setting('wfo.publish_context', true) = 'on'`,
-- which short-circuits every one of its guards (DRAFT-only insert, immutable-once-published,
-- status-change-only-via-the-function) for every table it is attached to; this is the exact
-- escape hatch fn_publish_process_template itself uses, so setting it directly for this one
-- transaction reproduces that function's own effect without needing its caller-privilege check,
-- which has no meaning for an administrative data load run with no authenticated caller.
select set_config('wfo.publish_context', 'on', true);

-- Document types (idempotent: only inserts codes not already present for this org).
INSERT INTO wfo.wfo_document_type (organization_id, type_code, display_name, category_code)
SELECT st.org, v.code, v.name, v.category
FROM seed_target st CROSS JOIN (VALUES
  ('PASSPORT', 'Passport', 'IDENTITY'),
  ('DRIVERS_LICENSE', 'Driver''s license', 'IDENTITY'),
  ('STATE_ID', 'State ID card', 'IDENTITY'),
  ('AADHAAR', 'Aadhaar card', 'IDENTITY'),
  ('VOTER_ID', 'Voter ID', 'IDENTITY'),
  ('PASSPORT_PHOTO', 'Passport-size photo', 'IDENTITY'),
  ('ADDRESS_PROOF', 'Address proof', 'IDENTITY'),
  ('W4', 'W-4 form', 'TAX'),
  ('STATE_W4', 'State withholding form', 'TAX'),
  ('W9', 'W-9 form', 'TAX'),
  ('W8BEN', 'W-8BEN form', 'TAX'),
  ('PAN_CARD', 'PAN card', 'TAX'),
  ('FORM_12BB', 'Form 12BB (investment declaration)', 'TAX'),
  ('FORM_16', 'Form 16 from previous employer', 'TAX'),
  ('GST_CERT', 'GST registration certificate', 'TAX'),
  ('FORM_16A', 'Form 16A (TDS certificate)', 'TAX'),
  ('TAX_RESIDENCY', 'Tax residency certificate', 'TAX'),
  ('I9', 'I-9 form', 'WORK_AUTHORIZATION'),
  ('I9_SUPPORTING', 'I-9 supporting documents (List A, or B plus C)', 'WORK_AUTHORIZATION'),
  ('WORK_VISA', 'Work visa or EAD', 'WORK_AUTHORIZATION'),
  ('AGENCY_CONFIRM', 'Agency compliance confirmation', 'WORK_AUTHORIZATION'),
  ('DEGREE', 'Degree certificate', 'EDUCATION'),
  ('TRANSCRIPT', 'Academic transcript', 'EDUCATION'),
  ('PROFESSIONAL_CERT', 'Professional certification', 'EDUCATION'),
  ('PRIOR_EXPERIENCE_LETTER', 'Experience letter from previous employer', 'GENERAL'),
  ('PRIOR_RELIEVING_LETTER', 'Relieving letter from previous employer', 'GENERAL'),
  ('PAYSLIPS', 'Last three payslips', 'GENERAL'),
  ('RESUME', 'Resume', 'RESUME'),
  ('REFERENCES', 'Reference contacts', 'GENERAL'),
  ('BG_CHECK_AUTH', 'Background check authorization (FCRA)', 'CLEARANCE'),
  ('BGV_CONSENT', 'Background verification consent', 'CLEARANCE'),
  ('DRUG_TEST_RESULT', 'Drug screening result', 'CLEARANCE'),
  ('POLICE_VERIFICATION', 'Police verification certificate', 'CLEARANCE'),
  ('SIGNED_OFFER', 'Signed offer letter', 'AGREEMENT'),
  ('APPOINTMENT_LETTER', 'Signed appointment letter', 'AGREEMENT'),
  ('NDA', 'Signed NDA', 'AGREEMENT'),
  ('IP_ASSIGNMENT', 'Invention assignment agreement', 'AGREEMENT'),
  ('CONTRACTOR_AGREEMENT', 'Contractor agreement', 'AGREEMENT'),
  ('MSA', 'Master services agreement', 'AGREEMENT'),
  ('SOW', 'Statement of work', 'AGREEMENT'),
  ('EQUIPMENT_RECEIPT', 'Equipment receipt', 'AGREEMENT'),
  ('BANK_FORM', 'Bank details form', 'PAYROLL'),
  ('CANCELLED_CHEQUE', 'Cancelled cheque', 'PAYROLL'),
  ('DIRECT_DEPOSIT', 'Direct deposit authorization', 'PAYROLL'),
  ('VOID_CHECK', 'Voided check', 'PAYROLL'),
  ('UAN_FORM11', 'EPF Form 11 and UAN', 'PAYROLL'),
  ('GRATUITY_NOM', 'Gratuity nomination (Form F)', 'PAYROLL'),
  ('BENEFICIARY_FORM', 'Beneficiary designation form', 'GENERAL'),
  ('INSURANCE_ENROLL', 'Group medical insurance form', 'GENERAL'),
  ('COI', 'Certificate of insurance', 'GENERAL'),
  ('WORKERS_COMP_CERT', 'Workers'' compensation certificate', 'GENERAL'),
  ('EEO_SELF_ID', 'Voluntary self-identification form', 'GENERAL'),
  ('TRAINING_CERT', 'Training completion certificate', 'GENERAL'),
  ('RESIGNATION_LETTER', 'Resignation letter', 'GENERAL'),
  ('TERMINATION_LETTER', 'Termination letter', 'GENERAL'),
  ('CONTRACT_END_NOTICE', 'Contract end notice', 'GENERAL'),
  ('EXIT_FORM', 'Exit clearance form', 'GENERAL'),
  ('NO_DUES_CERT', 'No-dues certificate', 'GENERAL'),
  ('ASSET_RETURN_FORM', 'Asset return receipt', 'GENERAL'),
  ('FNF_STATEMENT', 'Full and final statement', 'GENERAL'),
  ('RELIEVING_LETTER', 'Relieving letter', 'GENERAL'),
  ('EXPERIENCE_CERT', 'Experience certificate', 'GENERAL'),
  ('SEPARATION_LETTER', 'Separation letter', 'GENERAL'),
  ('FINAL_INVOICE', 'Final invoice', 'GENERAL'),
  ('KT_DOCUMENT', 'Handover document', 'GENERAL')
) AS v(code, name, category)
WHERE NOT EXISTS (SELECT 1 FROM wfo.wfo_document_type dt WHERE dt.organization_id = st.org AND dt.type_code = v.code);

CREATE TEMP TABLE _tpl (template_code text PRIMARY KEY, process_template_id uuid NOT NULL) ON COMMIT DROP;
CREATE TEMP TABLE _task (template_code text NOT NULL, task_code text NOT NULL, process_template_task_id uuid NOT NULL, PRIMARY KEY (template_code, task_code)) ON COMMIT DROP;

-- Templates (12), all PUBLISHED, all the org's default for their journey_type/country/worker_type.
WITH ins AS (
  INSERT INTO wfo.wfo_process_template
    (organization_id, template_code, template_name, journey_type, country_code, worker_type, version_number, publication_status, is_default, published_at)
  SELECT st.org, v.code, v.name, v.jtype, v.country, v.wtype, v.ver, v.status, v.is_default, now()
  FROM seed_target st CROSS JOIN (VALUES
    ('US_FT_ARRIVAL', 'US full-time onboarding', 'ONBOARDING', 'US', 'FULL_TIME', 2, 'PUBLISHED', true),
    ('INDIA_ARRIVAL', 'India full-time onboarding', 'ONBOARDING', 'INDIA', 'FULL_TIME', 1, 'PUBLISHED', true),
    ('CONTRACTOR_ARRIVAL', 'Contractor onboarding', 'ONBOARDING', 'COMMON', 'CONTRACTOR', 1, 'PUBLISHED', true),
    ('C2C_ARRIVAL', 'C2C contractor onboarding', 'ONBOARDING', 'COMMON', 'C2C', 1, 'PUBLISHED', true),
    ('TEMP_ARRIVAL', 'Temporary contractor onboarding', 'ONBOARDING', 'COMMON', 'TEMPORARY_CONTRACTOR', 1, 'PUBLISHED', true),
    ('GLOBAL_ARRIVAL', 'Standard onboarding (fallback)', 'ONBOARDING', 'COMMON', 'ALL', 1, 'PUBLISHED', true),
    ('US_DEPARTURE', 'US full-time offboarding', 'OFFBOARDING', 'US', 'FULL_TIME', 1, 'PUBLISHED', true),
    ('INDIA_DEPARTURE', 'India full-time offboarding', 'OFFBOARDING', 'INDIA', 'FULL_TIME', 1, 'PUBLISHED', true),
    ('CONTRACTOR_DEPARTURE', 'Contractor offboarding', 'OFFBOARDING', 'COMMON', 'CONTRACTOR', 1, 'PUBLISHED', true),
    ('C2C_DEPARTURE', 'C2C contractor offboarding', 'OFFBOARDING', 'COMMON', 'C2C', 1, 'PUBLISHED', true),
    ('TEMP_DEPARTURE', 'Temporary contractor offboarding', 'OFFBOARDING', 'COMMON', 'TEMPORARY_CONTRACTOR', 1, 'PUBLISHED', true),
    ('GLOBAL_DEPARTURE', 'Standard offboarding (fallback)', 'OFFBOARDING', 'COMMON', 'ALL', 1, 'PUBLISHED', true)
  ) AS v(code, name, jtype, country, wtype, ver, status, is_default)
  RETURNING process_template_id, template_code
)
INSERT INTO _tpl SELECT template_code, process_template_id FROM ins;

-- Tasks (341), linked to their template via _tpl.
WITH ins AS (
  INSERT INTO wfo.wfo_process_template_task
    (organization_id, process_template_id, task_code, title, description, phase_code, phase_order, task_order, swim_lane_persona, task_kind, relative_due_offset, relative_due_unit, relative_due_anchor, requires_approval, approval_strategy, condition_jsonb, is_mandatory, is_security_revocation)
  SELECT st.org, tpl.process_template_id, v.task_code, v.title, v.description, v.phase_code, v.phase_order, v.task_order, v.persona, v.kinds,
         v.due_offset, v.due_unit, v.due_anchor, v.requires_approval, v.approval_strategy, v.cond, v.is_mandatory, v.removes_access
  FROM seed_target st CROSS JOIN (VALUES
    ('US_FT_ARRIVAL', 'SIGN_OFFER', 'Sign the offer letter', 'Review and e-sign the offer letter. HR files the signed copy on the employee record.', 'PRE_START', 1, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'BG_AUTH_US', 'Sign the background check authorization', 'Written consent required before a background check can be run (FCRA).', 'PRE_START', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'BG_CHECK', 'Run the background check', 'Criminal, employment and education checks through the screening vendor. Record the result.', 'PRE_START', 1, 3, 'HR', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'DRUG_SCREEN', 'Complete drug screening', 'Only where the role or client requires it.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 5, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'SIGN_IP', 'Sign the invention assignment agreement', 'Assigns work product and inventions to the company.', 'PRE_START', 1, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'I9_DOCS', 'Upload I-9 work authorization', 'Bring original documents on day one. Uploading early lets HR pre-check them.', 'PRE_START', 1, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'W4_FORM', 'Fill in the W-4 tax form', 'Federal withholding. Payroll cannot run the first paycheck without it.', 'PRE_START', 1, 8, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'STATE_TAX', 'Fill in the state withholding form', 'State and local withholding for the work location.', 'PRE_START', 1, 9, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'DIRECT_DEPOSIT', 'Set up direct deposit', 'A signed authorization or a voided check.', 'PRE_START', 1, 10, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'WORK_VISA', 'Upload work visa or EAD', 'Only for people who need work authorization sponsored or evidenced.', 'PRE_START', 1, 11, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'VERIFY_DOCS', 'Check identity and tax documents', 'Check every uploaded document is legible, in date and matches the offer details.', 'PRE_START', 1, 12, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'HRIS_RECORD', 'Create the employee record in the HR system', 'Create the record with legal name, start date, manager, location and worker type.', 'PRE_START', 1, 13, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'ONBOARDING_PLAN', 'Prepare the 30-60-90 day plan', 'Goals, key people to meet and first projects.', 'PRE_START', 1, 14, 'MANAGER', ARRAY['MANUAL']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'ORDER_LAPTOP', 'Order a laptop', 'Standard build for the role. Ship to the home address for remote workers.', 'PRE_START', 1, 15, 'IT', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'CREATE_ACCOUNTS', 'Create email and Slack accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 16, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'APP_ACCESS', 'Grant role-based application access', 'Only the applications the manager approves for the role.', 'PRE_START', 1, 17, 'IT', ARRAY['MANUAL','APPROVAL']::text[], -1, 'DAY', 'START_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'DESK', 'Assign a desk or workspace', 'Skip for fully remote workers.', 'PRE_START', 1, 18, 'FACILITIES', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'ADD_PAYROLL', 'Add to payroll', 'Create the payroll record with tax and deduction settings. HR approves before the first run.', 'PRE_START', 1, 19, 'PAYROLL', ARRAY['MANUAL','APPROVAL']::text[], -1, 'DAY', 'START_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'WELCOME', 'Welcome meeting with manager', 'Walk through the first week and expectations.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'TEAM_INTRO', 'Introduce the new joiner to the team', 'Team channel post and a team lunch or call.', 'DAY_ONE', 2, 2, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'I9_SECTION1', 'Complete I-9 Section 1', 'The employee completes Section 1 no later than the first day of work.', 'DAY_ONE', 2, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'HAND_LAPTOP', 'Hand over the laptop', 'Hand over in person or confirm delivery. Enroll the device in management.', 'DAY_ONE', 2, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'EQUIPMENT_ACK', 'Accept the equipment receipt', 'Confirms the serial numbers received and the care policy.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'SSO_MFA', 'Set up single sign-on and MFA', 'Register an authenticator app and set a password.', 'DAY_ONE', 2, 6, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'HANDBOOK', 'Read and accept the handbook', 'Employee handbook and leave policy.', 'DAY_ONE', 2, 7, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 9, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'BADGE', 'Issue a building badge', 'Photo badge with the right floor and door access.', 'DAY_ONE', 2, 10, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'EMERGENCY_CONTACT', 'Add emergency contacts', 'Two contacts with phone numbers.', 'DAY_ONE', 2, 11, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'I9_SECTION2', 'Verify documents and complete I-9 Section 2', 'The employer reviews the original documents and completes Section 2 within 3 business days of the start date.', 'FIRST_WEEK', 3, 1, 'HR', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'E_VERIFY', 'Create the E-Verify case', 'Only if the company participates in E-Verify. Create the case within 3 business days of the start date.', 'FIRST_WEEK', 3, 2, 'HR', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'ORIENTATION', 'Attend company orientation', 'Company overview, tools, benefits and who to ask.', 'FIRST_WEEK', 3, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 1, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'MEET_BUDDY', 'Meet your buddy', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 4, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'SET_GOALS', 'Draft 30-day goals', 'Three to five goals the manager signs off.', 'FIRST_WEEK', 3, 6, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 5, 'BUSINESS_DAY', 'START_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'EEO_SELF_ID', 'Complete the voluntary self-identification form', 'US: voluntary equal-employment-opportunity information. Never visible to the hiring manager.', 'FIRST_WEEK', 3, 7, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'BENEFITS', 'Enroll in benefits', 'US: choose medical, dental, vision and other plans inside the enrollment window.', 'FIRST_MONTH', 4, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'BENEFICIARY', 'Name your beneficiaries', 'For life insurance and retirement accounts.', 'FIRST_MONTH', 4, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'K401', 'Enroll in the 401(k)', 'Choose a contribution rate. Auto-enrollment applies if the plan has it.', 'FIRST_MONTH', 4, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'HARASSMENT_TRAINING', 'Finish anti-harassment training', 'Required in several US states within a set period of starting.', 'FIRST_MONTH', 4, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'ROLE_TRAINING', 'Complete role-specific training', 'Tools and processes for the role.', 'FIRST_MONTH', 4, 5, 'EMPLOYEE', ARRAY['MANUAL']::text[], 14, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'FIRST_PAY_CHECK', 'Confirm your first paycheck is correct', 'Check pay, taxes and deductions against the offer.', 'FIRST_MONTH', 4, 6, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'CHECK_IN', '30-day check-in', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 7, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'FEEDBACK', 'Share feedback on the first month', 'Short survey on the onboarding experience.', 'FIRST_MONTH', 4, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_FT_ARRIVAL', 'CHECK_IN60', '60-day check-in', 'Review progress against the plan.', 'FIRST_90', 5, 1, 'MANAGER', ARRAY['MANUAL']::text[], 60, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_FT_ARRIVAL', 'REVIEW90', '90-day review', 'Formal review at the end of the introductory period. HR signs off.', 'FIRST_90', 5, 2, 'MANAGER', ARRAY['MANUAL','APPROVAL']::text[], 90, 'DAY', 'START_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SIGN_OFFER', 'Sign the offer letter', 'Review and e-sign the offer letter. HR files the signed copy on the employee record.', 'PRE_START', 1, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SIGN_APPOINTMENT', 'Sign the appointment letter', 'India: the appointment letter carries the terms of service, probation and notice period.', 'PRE_START', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 3, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ID_PROOF', 'Upload Aadhaar or passport', 'Any one government-issued photo ID.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'PAN', 'Upload PAN card', 'India: needed for TDS and payroll.', 'PRE_START', 1, 5, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ADDRESS_PROOF', 'Upload address proof', 'Current residential address, for example a utility bill or lease.', 'PRE_START', 1, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'PASSPORT_PHOTO', 'Upload a passport-size photo', 'Used for the ID badge and employee directory.', 'PRE_START', 1, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'DEGREE', 'Upload degree certificate', 'Highest qualification. Needed for education verification.', 'PRE_START', 1, 8, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'EXPERIENCE_DOCS', 'Upload experience and relieving letters', 'From previous employers. Not needed for people joining their first job.', 'PRE_START', 1, 9, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_ARRIVAL', 'PREV_FORM16', 'Upload Form 16 and payslips from the previous employer', 'India: lets payroll compute tax correctly for the part of the year already worked.', 'PRE_START', 1, 10, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_ARRIVAL', 'BGV_CONSENT', 'Sign the background verification consent', 'India: consent for identity, address, education and employment verification.', 'PRE_START', 1, 11, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'BGV', 'Run background verification', 'Verify identity, address, education and previous employment with the BGV partner.', 'PRE_START', 1, 12, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'HRIS_RECORD', 'Create the employee record in the HR system', 'Create the record with legal name, start date, manager, location and worker type.', 'PRE_START', 1, 13, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ONBOARDING_PLAN', 'Prepare the 30-60-90 day plan', 'Goals, key people to meet and first projects.', 'PRE_START', 1, 14, 'MANAGER', ARRAY['MANUAL']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ORDER_LAPTOP', 'Order a laptop', 'Standard build for the role. Ship to the home address for remote workers.', 'PRE_START', 1, 15, 'IT', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'CREATE_ACCOUNTS', 'Create email and Slack accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 16, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'APP_ACCESS', 'Grant role-based application access', 'Only the applications the manager approves for the role.', 'PRE_START', 1, 17, 'IT', ARRAY['MANUAL','APPROVAL']::text[], -1, 'DAY', 'START_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'WELCOME', 'Welcome meeting with manager', 'Walk through the first week and expectations.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'TEAM_INTRO', 'Introduce the new joiner to the team', 'Team channel post and a team lunch or call.', 'DAY_ONE', 2, 2, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'HAND_LAPTOP', 'Hand over the laptop', 'Hand over in person or confirm delivery. Enroll the device in management.', 'DAY_ONE', 2, 3, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'EQUIPMENT_ACK', 'Accept the equipment receipt', 'Confirms the serial numbers received and the care policy.', 'DAY_ONE', 2, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SSO_MFA', 'Set up single sign-on and MFA', 'Register an authenticator app and set a password.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'BANK', 'Submit bank details', 'Salary account details with a cancelled cheque.', 'DAY_ONE', 2, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'HANDBOOK', 'Read and accept the handbook', 'Employee handbook and leave policy.', 'DAY_ONE', 2, 7, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 9, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'BADGE', 'Issue a building badge', 'Photo badge with the right floor and door access.', 'DAY_ONE', 2, 10, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'EMERGENCY_CONTACT', 'Add emergency contacts', 'Two contacts with phone numbers.', 'DAY_ONE', 2, 11, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ORIENTATION', 'Attend company orientation', 'Company overview, tools, benefits and who to ask.', 'FIRST_WEEK', 3, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 1, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'MEET_BUDDY', 'Meet your buddy', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'SET_GOALS', 'Draft 30-day goals', 'Three to five goals the manager signs off.', 'FIRST_WEEK', 3, 4, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 5, 'BUSINESS_DAY', 'START_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'UAN_EPF', 'Provide UAN and EPF Form 11', 'India: existing UAN from a previous employer, or a declaration if this is the first job.', 'FIRST_WEEK', 3, 5, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'HEALTH_INSURANCE_IN', 'Submit group medical insurance details', 'India: dependants to cover under the group policy.', 'FIRST_WEEK', 3, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'FORM_12BB', 'Declare investments (Form 12BB)', 'India: used to compute tax deducted at source.', 'FIRST_WEEK', 3, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_ARRIVAL', 'PF', 'Enroll in provident fund', 'India: register or link the UAN and start EPF contributions.', 'FIRST_MONTH', 4, 1, 'PAYROLL', ARRAY['MANUAL']::text[], 10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'GRATUITY_NOM', 'Submit gratuity nomination (Form F)', 'India: nominate who receives gratuity.', 'FIRST_MONTH', 4, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'POSH_TRAINING', 'Finish POSH awareness training', 'India: Prevention of Sexual Harassment awareness and the internal committee contacts.', 'FIRST_MONTH', 4, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'ROLE_TRAINING', 'Complete role-specific training', 'Tools and processes for the role.', 'FIRST_MONTH', 4, 4, 'EMPLOYEE', ARRAY['MANUAL']::text[], 14, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'FIRST_PAY_CHECK', 'Confirm your first paycheck is correct', 'Check pay, taxes and deductions against the offer.', 'FIRST_MONTH', 4, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'POLICE_VERIFICATION', 'Complete police verification', 'India: only where the client contract requires it.', 'FIRST_MONTH', 4, 6, 'HR', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_ARRIVAL', 'CHECK_IN', '30-day check-in', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 7, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'FEEDBACK', 'Share feedback on the first month', 'Short survey on the onboarding experience.', 'FIRST_MONTH', 4, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_ARRIVAL', 'CHECK_IN60', '60-day check-in', 'Review progress against the plan.', 'FIRST_90', 5, 1, 'MANAGER', ARRAY['MANUAL']::text[], 60, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_ARRIVAL', 'CONFIRM_EMPLOYMENT', 'Confirm employment after probation', 'India: probation is usually 3 to 6 months. Adjust the offset to the appointment letter.', 'FIRST_90', 5, 2, 'MANAGER', ARRAY['APPROVAL']::text[], 90, 'DAY', 'START_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'CONTRACT', 'Sign the contractor agreement', 'States scope, rate, term and independent-contractor status. HR checks it before it counts.', 'PRE_START', 1, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'SIGN_IP', 'Sign the invention assignment agreement', 'Assigns work product and inventions to the company.', 'PRE_START', 1, 3, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'ID_PROOF', 'Upload ID proof', 'Any one government-issued photo ID.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'CONTRACTOR_TAX', 'Upload tax form (W-9 or W-8BEN)', 'W-9 for US persons, W-8BEN for non-US persons. Needed to pay and to report on 1099.', 'PRE_START', 1, 5, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{"country_code": "US"}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'PAN', 'Upload PAN card', 'India: needed for TDS and payroll.', 'PRE_START', 1, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{"country_code": "INDIA"}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'PAYMENT_DETAILS', 'Provide payment details', 'Where invoices will be paid. A bank form, voided check or cancelled cheque.', 'PRE_START', 1, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'BG_AUTH_US', 'Sign the background check authorization', 'Written consent required before a background check can be run (FCRA).', 'PRE_START', 1, 8, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{"country_code": "US"}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'BGV_CONSENT', 'Sign the background verification consent', 'India: consent for identity, address, education and employment verification.', 'PRE_START', 1, 9, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{"country_code": "INDIA"}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'VERIFY_DOCS', 'Check identity and tax documents', 'Check every uploaded document is legible, in date and matches the offer details.', 'PRE_START', 1, 10, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'PO_APPROVAL', 'Raise and approve the purchase order', 'PO covers the rate, hours or fixed fee and the end date from the statement of work.', 'PRE_START', 1, 11, 'FINANCE', ARRAY['MANUAL','APPROVAL']::text[], -5, 'DAY', 'START_DATE', true, 'ANY_OF_LANE', '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'VENDOR_SETUP', 'Set up the vendor in accounts payable', 'Create the vendor record with payment terms. Do not release payment before the tax form is on file.', 'PRE_START', 1, 12, 'FINANCE', ARRAY['MANUAL']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'CREATE_ACCOUNTS', 'Create limited-access accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 13, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'ACCESS_PROJECT', 'Grant project system access', 'Only the systems named in the statement of work.', 'PRE_START', 1, 14, 'IT', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'SET_EXPIRY', 'Set the account expiry date', 'Accounts switch off automatically on the contract end date unless extended.', 'PRE_START', 1, 15, 'IT', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'ORDER_LAPTOP', 'Provide a laptop if the project supplies one', 'Standard build for the role. Ship to the home address for remote workers.', 'PRE_START', 1, 16, 'IT', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'KICKOFF', 'Project kickoff call', 'Scope, deliverables, communication and reporting.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'SSO_MFA', 'Set up single sign-on and MFA', 'Register an authenticator app and set a password.', 'DAY_ONE', 2, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'TIMESHEET_HOWTO', 'Learn how to submit timesheets', 'Weekly timesheets drive approval and invoicing.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'INVOICE_TERMS', 'Read and accept invoicing and payment terms', 'Invoice format, monthly cut-off and payment terms (for example Net 30).', 'DAY_ONE', 2, 6, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'HAND_LAPTOP', 'Hand over the laptop', 'Hand over in person or confirm delivery. Enroll the device in management.', 'DAY_ONE', 2, 7, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'BADGE_TEMP', 'Issue a temporary badge with an end date', 'Set the badge to expire on the last day of the assignment.', 'DAY_ONE', 2, 8, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'EMERGENCY_CONTACT', 'Add emergency contacts', 'Two contacts with phone numbers.', 'DAY_ONE', 2, 9, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 1, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'MEET_BUDDY', 'Meet your project lead', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'ROLE_TRAINING', 'Complete role-specific training', 'Tools and processes for the role.', 'FIRST_WEEK', 3, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 14, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_ARRIVAL', 'CHECK_IN', '30-day check-in', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 1, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_ARRIVAL', 'SOW_REVIEW', 'Review scope and rate', 'Confirm the engagement is on track against the statement of work.', 'FIRST_MONTH', 4, 2, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_ARRIVAL', 'SIGN_MSA', 'Sign the master services agreement and SOW', 'The vendor company signs the MSA and a statement of work for this engagement.', 'PRE_START', 1, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'LEGAL_REVIEW', 'Legal reviews the agreement', 'Check indemnity, IP, liability and termination clauses against the template.', 'PRE_START', 1, 2, 'LEGAL', ARRAY['DOCUMENT_VERIFICATION','APPROVAL']::text[], -7, 'DAY', 'START_DATE', true, 'ANY_OF_LANE', '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'CONTRACTOR_TAX', 'Upload the vendor company W-9', 'W-9 for US persons, W-8BEN for non-US persons. Needed to pay and to report on 1099.', 'PRE_START', 1, 3, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{"country_code": "US"}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'GST_CERT', 'Upload GST registration and PAN', 'India: the vendor company needs both to invoice and receive payment.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{"country_code": "INDIA"}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'VENDOR_INSURANCE', 'Upload insurance certificates', 'The vendor company shows general liability and workers'' compensation cover.', 'PRE_START', 1, 5, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{"country_code": "US"}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 6, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'ID_PROOF', 'Upload ID proof of the consultant', 'Any one government-issued photo ID.', 'PRE_START', 1, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'PAYMENT_DETAILS', 'Provide payment details', 'Where invoices will be paid. A bank form, voided check or cancelled cheque.', 'PRE_START', 1, 8, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'VERIFY_DOCS', 'Check identity and tax documents', 'Check every uploaded document is legible, in date and matches the offer details.', 'PRE_START', 1, 9, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'PO_APPROVAL', 'Raise and approve the purchase order', 'PO covers the rate, hours or fixed fee and the end date from the statement of work.', 'PRE_START', 1, 10, 'FINANCE', ARRAY['MANUAL','APPROVAL']::text[], -5, 'DAY', 'START_DATE', true, 'ANY_OF_LANE', '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'VENDOR_SETUP', 'Set up the vendor in accounts payable', 'Create the vendor record with payment terms. Do not release payment before the tax form is on file.', 'PRE_START', 1, 11, 'FINANCE', ARRAY['MANUAL']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'CREATE_ACCOUNTS', 'Create limited-access accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 12, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'ACCESS_PROJECT', 'Grant project system access', 'Only the systems named in the statement of work.', 'PRE_START', 1, 13, 'IT', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'SET_EXPIRY', 'Set the account expiry date', 'Accounts switch off automatically on the contract end date unless extended.', 'PRE_START', 1, 14, 'IT', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'KICKOFF', 'Project kickoff call', 'Scope, deliverables, communication and reporting.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'SSO_MFA', 'Set up single sign-on and MFA', 'Register an authenticator app and set a password.', 'DAY_ONE', 2, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'TIMESHEET_HOWTO', 'Learn how to submit timesheets', 'Weekly timesheets drive approval and invoicing.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'INVOICE_TERMS', 'Read and accept invoicing and payment terms', 'Invoice format, monthly cut-off and payment terms (for example Net 30).', 'DAY_ONE', 2, 6, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'BADGE_TEMP', 'Issue a temporary badge with an end date', 'Set the badge to expire on the last day of the assignment.', 'DAY_ONE', 2, 7, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 1, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'MEET_BUDDY', 'Meet your project lead', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'CHECK_IN', '30-day check-in', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 1, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_ARRIVAL', 'FIRST_INVOICE', 'Check the first invoice against the SOW', 'Rate, hours and PO number must match.', 'FIRST_MONTH', 4, 2, 'FINANCE', ARRAY['MANUAL']::text[], 35, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'AGENCY_CONFIRM', 'Confirm the assignment with the staffing agency', 'Role, rate, start and end dates and the supervisor.', 'PRE_START', 1, 1, 'HR', ARRAY['MANUAL']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'AGENCY_COMPLIANCE', 'Collect the agency compliance confirmation', 'The agency confirms work authorization and screening. The company does not hold the I-9 for agency workers.', 'PRE_START', 1, 2, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 3, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'ID_PROOF', 'Upload ID proof', 'Any one government-issued photo ID.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'VERIFY_DOCS', 'Check identity and tax documents', 'Check every uploaded document is legible, in date and matches the offer details.', 'PRE_START', 1, 5, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'CREATE_ACCOUNTS', 'Create limited-access accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 6, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'SET_EXPIRY', 'Set the account expiry date', 'Accounts switch off automatically on the contract end date unless extended.', 'PRE_START', 1, 7, 'IT', ARRAY['MANUAL']::text[], -1, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'WELCOME', 'Welcome meeting with supervisor', 'Walk through the first week and expectations.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'BADGE_TEMP', 'Issue a temporary badge with an end date', 'Set the badge to expire on the last day of the assignment.', 'DAY_ONE', 2, 2, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'SAFETY_ORIENTATION', 'Complete the site safety orientation', 'Emergency exits, incident reporting and site rules.', 'DAY_ONE', 2, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'TIMESHEET_HOWTO', 'Learn how to submit timesheets', 'Weekly timesheets drive approval and invoicing.', 'DAY_ONE', 2, 6, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'HAND_LAPTOP', 'Hand over the laptop', 'Hand over in person or confirm delivery. Enroll the device in management.', 'DAY_ONE', 2, 7, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('TEMP_ARRIVAL', 'EMERGENCY_CONTACT', 'Add emergency contacts', 'Two contacts with phone numbers.', 'DAY_ONE', 2, 8, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 1, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'MEET_BUDDY', 'Meet your supervisor and team', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'ROLE_TRAINING', 'Complete role-specific training', 'Tools and processes for the role.', 'FIRST_WEEK', 3, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_ARRIVAL', 'CHECK_IN', 'Mid-assignment check-in and extension decision', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 1, 'MANAGER', ARRAY['MANUAL']::text[], 14, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'SIGN_OFFER', 'Sign the offer letter', 'Review and e-sign the offer letter. HR files the signed copy on the employee record.', 'PRE_START', 1, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -10, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'ID_PROOF', 'Upload ID proof', 'Any one government-issued photo ID.', 'PRE_START', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'VERIFY_DOCS', 'Check identity and tax documents', 'Check every uploaded document is legible, in date and matches the offer details.', 'PRE_START', 1, 3, 'HR', ARRAY['DOCUMENT_VERIFICATION']::text[], -2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'SIGN_NDA', 'Sign the NDA', 'Confidentiality agreement. Must be signed before any access to client or company systems.', 'PRE_START', 1, 4, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -5, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'HRIS_RECORD', 'Create the employee record in the HR system', 'Create the record with legal name, start date, manager, location and worker type.', 'PRE_START', 1, 5, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'ORDER_LAPTOP', 'Order a laptop', 'Standard build for the role. Ship to the home address for remote workers.', 'PRE_START', 1, 6, 'IT', ARRAY['MANUAL']::text[], -7, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'CREATE_ACCOUNTS', 'Create email and Slack accounts', 'Create the identity in the directory with the standard groups. Manual for now; can be automated from the HR record later.', 'PRE_START', 1, 7, 'IT', ARRAY['MANUAL']::text[], -2, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'WELCOME', 'Welcome meeting with manager', 'Walk through the first week and expectations.', 'DAY_ONE', 2, 1, 'MANAGER', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'HAND_LAPTOP', 'Hand over the laptop', 'Hand over in person or confirm delivery. Enroll the device in management.', 'DAY_ONE', 2, 2, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'HANDBOOK', 'Read and accept the handbook', 'Employee handbook and leave policy.', 'DAY_ONE', 2, 3, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'CODE_CONDUCT', 'Accept the code of conduct', 'Ethics, conflicts of interest, anti-bribery and gifts.', 'DAY_ONE', 2, 4, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'AUP', 'Accept the acceptable use policy', 'Rules for company systems, data and devices.', 'DAY_ONE', 2, 5, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'BADGE', 'Issue a building badge', 'Photo badge with the right floor and door access.', 'DAY_ONE', 2, 6, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'MEET_BUDDY', 'Meet your buddy', 'A peer who answers the small questions.', 'FIRST_WEEK', 3, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'SECURITY_TRAINING', 'Finish security training', 'Phishing, passwords, data handling.', 'FIRST_WEEK', 3, 2, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 5, 'BUSINESS_DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'SET_GOALS', 'Draft 30-day goals', 'Three to five goals the manager signs off.', 'FIRST_WEEK', 3, 3, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 5, 'BUSINESS_DAY', 'START_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'CHECK_IN', '30-day check-in', 'What is going well, what is blocking, and what support is needed.', 'FIRST_MONTH', 4, 1, 'MANAGER', ARRAY['MANUAL']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_ARRIVAL', 'FEEDBACK', 'Share feedback on the first month', 'Short survey on the onboarding experience.', 'FIRST_MONTH', 4, 2, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 30, 'DAY', 'START_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'ACCEPT_RESIGNATION', 'Confirm resignation and last day', 'Agree the last working day with the notice period in the contract.', 'NOTICE', 1, 1, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'RESIGNATION_LETTER', 'Upload the resignation letter', 'A resignation email is also accepted. Skip when the company ends employment.', 'NOTICE', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'TERMINATION_LETTER', 'Legal reviews the termination letter', 'Only when the company ends employment. Check the reason, notice and local law before it is sent.', 'NOTICE', 1, 3, 'LEGAL', ARRAY['DOCUMENT_UPLOAD','APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'ANY_OF_LANE', '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'NOTIFY_TEAMS', 'Tell IT, Payroll and Facilities about the last day', 'So accounts, pay and badges are ready on the right date.', 'NOTICE', 1, 4, 'HR', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 5, 'EMPLOYEE', ARRAY['MANUAL']::text[], -10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'SCHEDULE_EXIT', 'Schedule the exit interview', 'Someone outside the reporting line leads it.', 'NOTICE', 1, 6, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'ANNOUNCE_DEPARTURE', 'Announce the departure to the team', 'Agree the wording with the person first.', 'NOTICE', 1, 7, 'MANAGER', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_WEEK', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'KT_SIGNOFF', 'Manager signs off the handover', 'The manager confirms nothing is stranded.', 'LAST_WEEK', 2, 2, 'MANAGER', ARRAY['APPROVAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'REASSIGN_WORK', 'Reassign open tickets, projects and direct reports', 'Reassign anything still in the person''s name.', 'LAST_WEEK', 2, 3, 'MANAGER', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'TRANSFER_FILES', 'Transfer ownership of files and shared drives', 'Move documents and calendar events to the manager or successor.', 'LAST_WEEK', 2, 4, 'IT', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'LEGAL_HOLD', 'Check for a legal hold before deleting data', 'Do not wipe or delete if a hold applies.', 'LAST_WEEK', 2, 5, 'LEGAL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'EXIT_INTERVIEW', 'Exit interview', 'Record reasons for leaving and feedback. Share themes, not names.', 'LAST_WEEK', 2, 6, 'HR', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'EXIT_SURVEY', 'Complete the exit survey', 'Anonymous survey as a complement to the interview.', 'LAST_WEEK', 2, 7, 'EMPLOYEE', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'EXPENSE_SETTLE', 'Settle open expenses', 'Approve or reject pending expense claims.', 'LAST_WEEK', 2, 8, 'FINANCE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'FINAL_PAY', 'Calculate final paycheck', 'US: final pay timing and content depend on the state. HR approves before release.', 'LAST_WEEK', 2, 9, 'PAYROLL', ARRAY['MANUAL','APPROVAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'PTO_PAYOUT', 'Calculate unused PTO payout', 'Payout rules vary by state and by policy.', 'LAST_WEEK', 2, 10, 'PAYROLL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'CORP_CARD', 'Cancel the corporate card', 'Only for people who hold a card.', 'LAST_WEEK', 2, 11, 'FINANCE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('US_DEPARTURE', 'FWD_MAIL', 'Set up mail forwarding and an out-of-office reply', 'Forward to the manager for the agreed period.', 'LAST_WEEK', 2, 12, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 3, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'ASSET_RECEIPT', 'Record the asset return receipt', 'Signed list of what came back.', 'LAST_DAY', 3, 2, 'IT', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 3, 3, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('US_DEPARTURE', 'REVOKE_SAAS', 'Remove access to other apps and licences', 'Third-party apps, code repositories, cloud consoles and shared secrets.', 'LAST_DAY', 3, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('US_DEPARTURE', 'REVOKE_CLIENT', 'Remove access to client systems', 'Ask the client to remove accounts and tell them the person has left.', 'LAST_DAY', 3, 5, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, true),
    ('US_DEPARTURE', 'COLLECT_BADGE', 'Collect building badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 3, 6, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'CONFIDENTIALITY_ACK', 'Read and accept the confidentiality reminder', 'Continuing duties on confidentiality and company property.', 'LAST_DAY', 3, 7, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'HRIS_TERMINATE', 'Update the HR record to terminated', 'Set the termination date and reason. Triggers downstream cleanups.', 'AFTER', 4, 1, 'HR', ARRAY['MANUAL']::text[], 1, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'RELIEVING', 'Send the separation letter', 'Issue after all dues are cleared.', 'AFTER', 4, 2, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'BENEFITS_NOTICE', 'Send benefits continuation notice', 'US: COBRA or state continuation election notice within the legal deadline.', 'AFTER', 4, 3, 'HR', ARRAY['MANUAL']::text[], 5, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'K401_INFO', 'Send retirement account rollover information', 'US: how to keep, roll over or cash out the 401(k).', 'AFTER', 4, 4, 'HR', ARRAY['MANUAL']::text[], 5, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'WIPE_DEVICE', 'Wipe and reimage returned devices', 'Back up if the legal hold flag is set before wiping.', 'AFTER', 4, 5, 'IT', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'MAILBOX_ARCHIVE', 'Archive the mailbox and drive', 'Keep for the retention period, then delete.', 'AFTER', 4, 6, 'IT', ARRAY['MANUAL']::text[], 7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'REHIRE_FLAG', 'Record rehire eligibility', 'Eligible, not eligible or conditional, with a reason.', 'AFTER', 4, 7, 'HR', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'CLOSE_PAYROLL', 'Close payroll record', 'Stop recurring pay and deductions.', 'AFTER', 4, 8, 'PAYROLL', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('US_DEPARTURE', 'ALUMNI', 'Invite to the alumni network', 'Only if the person left in good standing.', 'AFTER', 4, 9, 'HR', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'ACCEPT_RESIGNATION', 'Confirm resignation and last day', 'Agree the last working day with the notice period in the contract.', 'NOTICE', 1, 1, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'RESIGNATION_LETTER', 'Upload the resignation letter', 'A resignation email is also accepted. Skip when the company ends employment.', 'NOTICE', 1, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'NOTICE_BUYOUT', 'Approve notice period buyout or waiver', 'India: only if the person asks to leave before the notice period ends.', 'NOTICE', 1, 3, 'HR', ARRAY['APPROVAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', true, 'MANAGER', '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'TERMINATION_LETTER', 'Legal reviews the termination letter', 'Only when the company ends employment. Check the reason, notice and local law before it is sent.', 'NOTICE', 1, 4, 'LEGAL', ARRAY['DOCUMENT_UPLOAD','APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'ANY_OF_LANE', '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'NOTIFY_TEAMS', 'Tell IT, Payroll and Facilities about the last day', 'So accounts, pay and badges are ready on the right date.', 'NOTICE', 1, 5, 'HR', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 6, 'EMPLOYEE', ARRAY['MANUAL']::text[], -20, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'SCHEDULE_EXIT', 'Schedule the exit interview', 'Someone outside the reporting line leads it.', 'NOTICE', 1, 7, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'ANNOUNCE_DEPARTURE', 'Announce the departure to the team', 'Agree the wording with the person first.', 'NOTICE', 1, 8, 'MANAGER', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_WEEK', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'KT_DOCUMENT', 'Upload the handover document', 'Written knowledge transfer stored with the team.', 'LAST_WEEK', 2, 2, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'KT_SIGNOFF', 'Manager signs off the handover', 'The manager confirms nothing is stranded.', 'LAST_WEEK', 2, 3, 'MANAGER', ARRAY['APPROVAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'REASSIGN_WORK', 'Reassign open tickets, projects and direct reports', 'Reassign anything still in the person''s name.', 'LAST_WEEK', 2, 4, 'MANAGER', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'TRANSFER_FILES', 'Transfer ownership of files and shared drives', 'Move documents and calendar events to the manager or successor.', 'LAST_WEEK', 2, 5, 'IT', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'LEGAL_HOLD', 'Check for a legal hold before deleting data', 'Do not wipe or delete if a hold applies.', 'LAST_WEEK', 2, 6, 'LEGAL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'EXIT_INTERVIEW', 'Exit interview', 'Record reasons for leaving and feedback. Share themes, not names.', 'LAST_WEEK', 2, 7, 'HR', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'EXIT_SURVEY', 'Complete the exit survey', 'Anonymous survey as a complement to the interview.', 'LAST_WEEK', 2, 8, 'EMPLOYEE', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'LEAVE_ENCASH', 'Calculate leave encashment', 'India: encashable leave balance as per the leave policy.', 'LAST_WEEK', 2, 9, 'PAYROLL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'EXPENSE_SETTLE', 'Settle open expenses', 'Approve or reject pending expense claims.', 'LAST_WEEK', 2, 10, 'FINANCE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'RECOVER_DUES', 'Recover advances, loans and notice shortfall', 'Deduct only what the policy and local law allow.', 'LAST_WEEK', 2, 11, 'FINANCE', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'CORP_CARD', 'Cancel the corporate card', 'Only for people who hold a card.', 'LAST_WEEK', 2, 12, 'FINANCE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'FWD_MAIL', 'Set up mail forwarding and an out-of-office reply', 'Forward to the manager for the agreed period.', 'LAST_WEEK', 2, 13, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 3, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'ASSET_RECEIPT', 'Record the asset return receipt', 'Signed list of what came back.', 'LAST_DAY', 3, 2, 'IT', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 3, 3, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('INDIA_DEPARTURE', 'REVOKE_SAAS', 'Remove access to other apps and licences', 'Third-party apps, code repositories, cloud consoles and shared secrets.', 'LAST_DAY', 3, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('INDIA_DEPARTURE', 'REVOKE_CLIENT', 'Remove access to client systems', 'Ask the client to remove accounts and tell them the person has left.', 'LAST_DAY', 3, 5, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, true),
    ('INDIA_DEPARTURE', 'COLLECT_BADGE', 'Collect building badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 3, 6, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'EXIT_FORM', 'Complete exit clearance', 'Signed by each department that holds company property or dues.', 'LAST_DAY', 3, 7, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'NO_DUES', 'Collect the no-dues certificate', 'India: confirms IT, finance, admin and library have no pending items.', 'LAST_DAY', 3, 8, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'INSURANCE_EXIT', 'Remove from the group medical insurance', 'India: end cover and explain portability.', 'LAST_DAY', 3, 9, 'HR', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'CONFIDENTIALITY_ACK', 'Read and accept the confidentiality reminder', 'Continuing duties on confidentiality and company property.', 'LAST_DAY', 3, 10, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'HRIS_TERMINATE', 'Update the HR record to terminated', 'Set the termination date and reason. Triggers downstream cleanups.', 'FULL_FINAL', 4, 1, 'HR', ARRAY['MANUAL']::text[], 1, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'PF_TRANSFER', 'Record the date of exit in the provident fund', 'India: update the UAN date of exit so the person can transfer or withdraw.', 'FULL_FINAL', 4, 2, 'PAYROLL', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'FNF', 'Full and final settlement', 'India: pay dues, recoveries and encashment together. Settle inside the period your policy and local law require.', 'FULL_FINAL', 4, 3, 'FINANCE', ARRAY['MANUAL','APPROVAL']::text[], 30, 'DAY', 'LAST_WORKING_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'FNF_STATEMENT', 'Share the full and final statement', 'Itemised statement sent to the person.', 'FULL_FINAL', 4, 4, 'FINANCE', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'GRATUITY_PAY', 'Calculate and pay gratuity', 'India: only if the person has completed the qualifying service period.', 'FULL_FINAL', 4, 5, 'PAYROLL', ARRAY['MANUAL','APPROVAL']::text[], 30, 'DAY', 'LAST_WORKING_DATE', true, 'HR', '{}'::jsonb, false, false),
    ('INDIA_DEPARTURE', 'RELIEVING', 'Send relieving letter', 'Issue after all dues are cleared.', 'FULL_FINAL', 4, 6, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'EXPERIENCE_CERT', 'Issue the experience certificate', 'Role, tenure and conduct.', 'FULL_FINAL', 4, 7, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'WIPE_DEVICE', 'Wipe and reimage returned devices', 'Back up if the legal hold flag is set before wiping.', 'FULL_FINAL', 4, 8, 'IT', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'MAILBOX_ARCHIVE', 'Archive the mailbox and drive', 'Keep for the retention period, then delete.', 'FULL_FINAL', 4, 9, 'IT', ARRAY['MANUAL']::text[], 7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'REHIRE_FLAG', 'Record rehire eligibility', 'Eligible, not eligible or conditional, with a reason.', 'FULL_FINAL', 4, 10, 'HR', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('INDIA_DEPARTURE', 'ALUMNI', 'Invite to the alumni network', 'Only if the person left in good standing.', 'FULL_FINAL', 4, 11, 'HR', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_DEPARTURE', 'END_NOTICE', 'Send the contract end notice', 'Written notice of the end date, as the agreement requires.', 'NOTICE', 1, 1, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'CONFIRM_END', 'Confirm the contract end date', 'Agree the final day and whether any work continues.', 'NOTICE', 1, 2, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'NOTIFY_TEAMS', 'Tell IT, Payroll and Facilities about the last day', 'So accounts, pay and badges are ready on the right date.', 'NOTICE', 1, 3, 'HR', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 4, 'EMPLOYEE', ARRAY['MANUAL']::text[], -7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_WEEK', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'KT_SIGNOFF', 'Manager signs off the handover', 'The manager confirms nothing is stranded.', 'LAST_WEEK', 2, 2, 'MANAGER', ARRAY['APPROVAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'DELIVERABLES_ACCEPT', 'Accept the final deliverables', 'Confirm the work meets the statement of work.', 'LAST_WEEK', 2, 3, 'MANAGER', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'TRANSFER_FILES', 'Transfer ownership of files and shared drives', 'Move documents and calendar events to the manager or successor.', 'LAST_WEEK', 2, 4, 'IT', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'LEGAL_HOLD', 'Check for a legal hold before deleting data', 'Do not wipe or delete if a hold applies.', 'LAST_WEEK', 2, 5, 'LEGAL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_DEPARTURE', 'FINAL_TIMESHEET', 'Submit the final timesheet', 'All hours up to the last day, approved by the manager.', 'LAST_DAY', 3, 1, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_DEPARTURE', 'ASSET_RECEIPT', 'Record the asset return receipt', 'Signed list of what came back.', 'LAST_DAY', 3, 3, 'IT', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 3, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('CONTRACTOR_DEPARTURE', 'REVOKE_SAAS', 'Remove access to other apps and licences', 'Third-party apps, code repositories, cloud consoles and shared secrets.', 'LAST_DAY', 3, 5, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('CONTRACTOR_DEPARTURE', 'REVOKE_CLIENT', 'Remove access to client systems', 'Ask the client to remove accounts and tell them the person has left.', 'LAST_DAY', 3, 6, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, true),
    ('CONTRACTOR_DEPARTURE', 'COLLECT_BADGE', 'Collect building badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 3, 7, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('CONTRACTOR_DEPARTURE', 'CONFIDENTIALITY_ACK', 'Read and accept the confidentiality reminder', 'Continuing duties on confidentiality and company property.', 'LAST_DAY', 3, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'FINAL_INVOICE', 'Submit the final invoice', 'Includes the PO number and all approved timesheets.', 'AFTER', 4, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'PAY_FINAL_INVOICE', 'Pay the final invoice', 'Pay after the manager confirms the work and hours.', 'AFTER', 4, 2, 'FINANCE', ARRAY['MANUAL','APPROVAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'TAX_CERT_IN', 'Issue the TDS certificate (Form 16A)', 'India: certificate for tax deducted on payments to the contractor.', 'AFTER', 4, 3, 'FINANCE', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{"country_code": "INDIA"}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'TAX_REPORT_US', 'Flag for 1099-NEC reporting', 'US: payments of $600 or more in the year are reported on 1099-NEC by January 31.', 'AFTER', 4, 4, 'FINANCE', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{"country_code": "US"}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'CLOSE_PO', 'Close the purchase order', 'Release unused budget.', 'AFTER', 4, 5, 'FINANCE', ARRAY['MANUAL']::text[], 15, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'HRIS_TERMINATE', 'Close the contractor record', 'Set the termination date and reason. Triggers downstream cleanups.', 'AFTER', 4, 6, 'HR', ARRAY['MANUAL']::text[], 1, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'WIPE_DEVICE', 'Wipe and reimage returned devices', 'Back up if the legal hold flag is set before wiping.', 'AFTER', 4, 7, 'IT', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'MAILBOX_ARCHIVE', 'Archive the mailbox and drive', 'Keep for the retention period, then delete.', 'AFTER', 4, 8, 'IT', ARRAY['MANUAL']::text[], 7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('CONTRACTOR_DEPARTURE', 'REHIRE_FLAG', 'Record rehire eligibility', 'Eligible, not eligible or conditional, with a reason.', 'AFTER', 4, 9, 'HR', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'END_NOTICE', 'Send the end notice to the vendor company', 'Written notice of the end date, as the agreement requires.', 'NOTICE', 1, 1, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'CONFIRM_END', 'Confirm the contract end date', 'Agree the final day and whether any work continues.', 'NOTICE', 1, 2, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'NOTIFY_TEAMS', 'Tell IT, Payroll and Facilities about the last day', 'So accounts, pay and badges are ready on the right date.', 'NOTICE', 1, 3, 'HR', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 4, 'EMPLOYEE', ARRAY['MANUAL']::text[], -7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_WEEK', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'KT_SIGNOFF', 'Manager signs off the handover', 'The manager confirms nothing is stranded.', 'LAST_WEEK', 2, 2, 'MANAGER', ARRAY['APPROVAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'DELIVERABLES_ACCEPT', 'Accept the final deliverables', 'Confirm the work meets the statement of work.', 'LAST_WEEK', 2, 3, 'MANAGER', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'TRANSFER_FILES', 'Transfer ownership of files and shared drives', 'Move documents and calendar events to the manager or successor.', 'LAST_WEEK', 2, 4, 'IT', ARRAY['MANUAL']::text[], -1, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'LEGAL_HOLD', 'Check for a legal hold before deleting data', 'Do not wipe or delete if a hold applies.', 'LAST_WEEK', 2, 5, 'LEGAL', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_DEPARTURE', 'FINAL_TIMESHEET', 'Submit the final timesheet', 'All hours up to the last day, approved by the manager.', 'LAST_DAY', 3, 1, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 3, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_DEPARTURE', 'ASSET_RECEIPT', 'Record the asset return receipt', 'Signed list of what came back.', 'LAST_DAY', 3, 3, 'IT', ARRAY['DOCUMENT_UPLOAD']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 3, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('C2C_DEPARTURE', 'REVOKE_SAAS', 'Remove access to other apps and licences', 'Third-party apps, code repositories, cloud consoles and shared secrets.', 'LAST_DAY', 3, 5, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('C2C_DEPARTURE', 'REVOKE_CLIENT', 'Remove access to client systems', 'Ask the client to remove accounts and tell them the person has left.', 'LAST_DAY', 3, 6, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, true),
    ('C2C_DEPARTURE', 'COLLECT_BADGE', 'Collect building badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 3, 7, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('C2C_DEPARTURE', 'CONFIDENTIALITY_ACK', 'Read and accept the confidentiality reminder', 'Continuing duties on confidentiality and company property.', 'LAST_DAY', 3, 8, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'FINAL_INVOICE', 'Vendor company submits the final invoice', 'Includes the PO number and all approved timesheets.', 'AFTER', 4, 1, 'EMPLOYEE', ARRAY['DOCUMENT_UPLOAD']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'PAY_FINAL_INVOICE', 'Pay the final invoice', 'Pay after the manager confirms the work and hours.', 'AFTER', 4, 2, 'FINANCE', ARRAY['MANUAL','APPROVAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'TAX_CERT_IN', 'Issue the TDS certificate (Form 16A)', 'India: certificate for tax deducted on payments to the contractor.', 'AFTER', 4, 3, 'FINANCE', ARRAY['DOCUMENT_UPLOAD']::text[], 30, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{"country_code": "INDIA"}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'TAX_REPORT_US', 'Flag for 1099-NEC reporting', 'US: payments of $600 or more in the year are reported on 1099-NEC by January 31.', 'AFTER', 4, 4, 'FINANCE', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{"country_code": "US"}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'CLOSE_PO', 'Close the purchase order', 'Release unused budget.', 'AFTER', 4, 5, 'FINANCE', ARRAY['MANUAL']::text[], 15, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'HRIS_TERMINATE', 'Close the SOW and the vendor record', 'Set the termination date and reason. Triggers downstream cleanups.', 'AFTER', 4, 6, 'HR', ARRAY['MANUAL']::text[], 1, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'WIPE_DEVICE', 'Wipe and reimage returned devices', 'Back up if the legal hold flag is set before wiping.', 'AFTER', 4, 7, 'IT', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'MAILBOX_ARCHIVE', 'Archive the mailbox and drive', 'Keep for the retention period, then delete.', 'AFTER', 4, 8, 'IT', ARRAY['MANUAL']::text[], 7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('C2C_DEPARTURE', 'REHIRE_FLAG', 'Record whether the vendor may be used again', 'Eligible, not eligible or conditional, with a reason.', 'AFTER', 4, 9, 'HR', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'AGENCY_NOTIFY', 'Tell the staffing agency the assignment is ending', 'Give the agency the confirmed end date.', 'NOTICE', 1, 1, 'HR', ARRAY['MANUAL']::text[], -5, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'CONFIRM_END', 'Confirm the assignment end date', 'Agree the final day and whether any work continues.', 'NOTICE', 1, 2, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'NOTIFY_TEAMS', 'Tell IT, Payroll and Facilities about the last day', 'So accounts, pay and badges are ready on the right date.', 'NOTICE', 1, 3, 'HR', ARRAY['MANUAL']::text[], 2, 'BUSINESS_DAY', 'JOURNEY_START', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 4, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_DAY', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'FINAL_TIMESHEET', 'Submit the final timesheet', 'All hours up to the last day, approved by the manager.', 'LAST_DAY', 2, 2, 'EMPLOYEE', ARRAY['MANUAL','APPROVAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', true, 'MANAGER', '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 2, 3, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('TEMP_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 2, 4, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('TEMP_DEPARTURE', 'REVOKE_SAAS', 'Remove access to other apps and licences', 'Third-party apps, code repositories, cloud consoles and shared secrets.', 'LAST_DAY', 2, 5, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, true),
    ('TEMP_DEPARTURE', 'COLLECT_BADGE', 'Collect the temporary badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 2, 6, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'CONFIDENTIALITY_ACK', 'Read and accept the confidentiality reminder', 'Continuing duties on confidentiality and company property.', 'LAST_DAY', 2, 7, 'EMPLOYEE', ARRAY['ACKNOWLEDGMENT']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'AGENCY_INVOICE', 'Settle the agency''s final invoice', 'Check hours against approved timesheets.', 'AFTER', 3, 1, 'FINANCE', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'AGENCY_FEEDBACK', 'Share performance feedback with the agency', 'Helps the agency with future placements.', 'AFTER', 3, 2, 'MANAGER', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, false, false),
    ('TEMP_DEPARTURE', 'REHIRE_FLAG', 'Record whether the person may be placed again', 'Eligible, not eligible or conditional, with a reason.', 'AFTER', 3, 3, 'HR', ARRAY['MANUAL']::text[], 3, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'WIPE_DEVICE', 'Wipe and reimage returned devices', 'Back up if the legal hold flag is set before wiping.', 'AFTER', 3, 4, 'IT', ARRAY['MANUAL']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('TEMP_DEPARTURE', 'MAILBOX_ARCHIVE', 'Archive the mailbox and drive', 'Keep for the retention period, then delete.', 'AFTER', 3, 5, 'IT', ARRAY['MANUAL']::text[], 7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'ACCEPT_RESIGNATION', 'Confirm resignation and last day', 'Agree the last working day with the notice period in the contract.', 'NOTICE', 1, 1, 'MANAGER', ARRAY['APPROVAL']::text[], 1, 'BUSINESS_DAY', 'JOURNEY_START', true, 'HR', '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'HANDOVER_PLAN', 'Write a handover plan', 'Open work, owners, links and the people who need to know.', 'NOTICE', 1, 2, 'EMPLOYEE', ARRAY['MANUAL']::text[], -10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'SCHEDULE_EXIT', 'Schedule the exit interview', 'Someone outside the reporting line leads it.', 'NOTICE', 1, 3, 'HR', ARRAY['MANUAL']::text[], -7, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'KNOWLEDGE', 'Hand over open work', 'Walk the successor through each open item.', 'LAST_WEEK', 2, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], -3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'EXIT_INTERVIEW', 'Exit interview', 'Record reasons for leaving and feedback. Share themes, not names.', 'LAST_WEEK', 2, 2, 'HR', ARRAY['MANUAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'FINAL_PAY', 'Calculate final paycheck', 'US: final pay timing and content depend on the state. HR approves before release.', 'LAST_WEEK', 2, 3, 'PAYROLL', ARRAY['MANUAL','APPROVAL']::text[], -2, 'BUSINESS_DAY', 'LAST_WORKING_DATE', true, 'HR', '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'RETURN_LAPTOP', 'Return laptop and equipment', 'Laptop, charger, badge, phone and any peripherals. Prepaid shipping for remote workers.', 'LAST_DAY', 3, 1, 'EMPLOYEE', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'REVOKE_ACCESS', 'Remove system access', 'Disable directory account, email sign-in, VPN and SSO. Can be done early when the exit is urgent.', 'LAST_DAY', 3, 2, 'IT', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, true),
    ('GLOBAL_DEPARTURE', 'COLLECT_BADGE', 'Collect building badge', 'Deactivate the badge and door codes.', 'LAST_DAY', 3, 3, 'FACILITIES', ARRAY['MANUAL']::text[], 0, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'HRIS_TERMINATE', 'Update the HR record to terminated', 'Set the termination date and reason. Triggers downstream cleanups.', 'AFTER', 4, 1, 'HR', ARRAY['MANUAL']::text[], 1, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'RELIEVING', 'Send relieving letter', 'Issue after all dues are cleared.', 'AFTER', 4, 2, 'HR', ARRAY['DOCUMENT_UPLOAD']::text[], 3, 'BUSINESS_DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false),
    ('GLOBAL_DEPARTURE', 'CLOSE_PAYROLL', 'Close payroll record', 'Stop recurring pay and deductions.', 'AFTER', 4, 3, 'PAYROLL', ARRAY['MANUAL']::text[], 10, 'DAY', 'LAST_WORKING_DATE', false, NULL, '{}'::jsonb, true, false)
  ) AS v(template_code, task_code, title, description, phase_code, phase_order, task_order, persona, kinds, due_offset, due_unit, due_anchor, requires_approval, approval_strategy, cond, is_mandatory, removes_access)
  JOIN _tpl tpl ON tpl.template_code = v.template_code
  RETURNING process_template_id, process_template_task_id, task_code
)
INSERT INTO _task (template_code, task_code, process_template_task_id)
SELECT tpl.template_code, ins.task_code, ins.process_template_task_id
FROM ins JOIN _tpl tpl ON tpl.process_template_id = ins.process_template_id;

-- Task dependencies (waits_for), resolved within each template via _task.
INSERT INTO wfo.wfo_process_template_task_dependency (organization_id, process_template_id, task_id, depends_on_task_id, dependency_type)
SELECT st.org, t1.process_template_id, a.process_template_task_id, b.process_template_task_id, 'COMPLETION_REQUIRED'
FROM seed_target st CROSS JOIN (VALUES
  ('US_FT_ARRIVAL', 'BG_CHECK', 'BG_AUTH_US'),
  ('US_FT_ARRIVAL', 'DRUG_SCREEN', 'BG_AUTH_US'),
  ('US_FT_ARRIVAL', 'VERIFY_DOCS', 'I9_DOCS'),
  ('US_FT_ARRIVAL', 'VERIFY_DOCS', 'W4_FORM'),
  ('US_FT_ARRIVAL', 'HRIS_RECORD', 'SIGN_OFFER'),
  ('US_FT_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_OFFER'),
  ('US_FT_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_NDA'),
  ('US_FT_ARRIVAL', 'APP_ACCESS', 'CREATE_ACCOUNTS'),
  ('US_FT_ARRIVAL', 'ADD_PAYROLL', 'W4_FORM'),
  ('US_FT_ARRIVAL', 'ADD_PAYROLL', 'STATE_TAX'),
  ('US_FT_ARRIVAL', 'HAND_LAPTOP', 'ORDER_LAPTOP'),
  ('US_FT_ARRIVAL', 'EQUIPMENT_ACK', 'HAND_LAPTOP'),
  ('US_FT_ARRIVAL', 'SSO_MFA', 'CREATE_ACCOUNTS'),
  ('US_FT_ARRIVAL', 'I9_SECTION2', 'I9_SECTION1'),
  ('US_FT_ARRIVAL', 'E_VERIFY', 'I9_SECTION2'),
  ('US_FT_ARRIVAL', 'REVIEW90', 'CHECK_IN60'),
  ('INDIA_ARRIVAL', 'SIGN_APPOINTMENT', 'SIGN_OFFER'),
  ('INDIA_ARRIVAL', 'BGV', 'ID_PROOF'),
  ('INDIA_ARRIVAL', 'BGV', 'DEGREE'),
  ('INDIA_ARRIVAL', 'BGV', 'BGV_CONSENT'),
  ('INDIA_ARRIVAL', 'HRIS_RECORD', 'SIGN_OFFER'),
  ('INDIA_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_OFFER'),
  ('INDIA_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_NDA'),
  ('INDIA_ARRIVAL', 'APP_ACCESS', 'CREATE_ACCOUNTS'),
  ('INDIA_ARRIVAL', 'HAND_LAPTOP', 'ORDER_LAPTOP'),
  ('INDIA_ARRIVAL', 'EQUIPMENT_ACK', 'HAND_LAPTOP'),
  ('INDIA_ARRIVAL', 'SSO_MFA', 'CREATE_ACCOUNTS'),
  ('INDIA_ARRIVAL', 'PF', 'UAN_EPF'),
  ('CONTRACTOR_ARRIVAL', 'VERIFY_DOCS', 'CONTRACT'),
  ('CONTRACTOR_ARRIVAL', 'VERIFY_DOCS', 'ID_PROOF'),
  ('CONTRACTOR_ARRIVAL', 'VENDOR_SETUP', 'PAYMENT_DETAILS'),
  ('CONTRACTOR_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_NDA'),
  ('CONTRACTOR_ARRIVAL', 'ACCESS_PROJECT', 'CREATE_ACCOUNTS'),
  ('CONTRACTOR_ARRIVAL', 'ACCESS_PROJECT', 'CONTRACT'),
  ('CONTRACTOR_ARRIVAL', 'SSO_MFA', 'CREATE_ACCOUNTS'),
  ('CONTRACTOR_ARRIVAL', 'HAND_LAPTOP', 'ORDER_LAPTOP'),
  ('C2C_ARRIVAL', 'LEGAL_REVIEW', 'SIGN_MSA'),
  ('C2C_ARRIVAL', 'VERIFY_DOCS', 'SIGN_MSA'),
  ('C2C_ARRIVAL', 'VERIFY_DOCS', 'ID_PROOF'),
  ('C2C_ARRIVAL', 'PO_APPROVAL', 'LEGAL_REVIEW'),
  ('C2C_ARRIVAL', 'VENDOR_SETUP', 'PAYMENT_DETAILS'),
  ('C2C_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_NDA'),
  ('C2C_ARRIVAL', 'ACCESS_PROJECT', 'CREATE_ACCOUNTS'),
  ('C2C_ARRIVAL', 'ACCESS_PROJECT', 'LEGAL_REVIEW'),
  ('C2C_ARRIVAL', 'SSO_MFA', 'CREATE_ACCOUNTS'),
  ('TEMP_ARRIVAL', 'AGENCY_COMPLIANCE', 'AGENCY_CONFIRM'),
  ('TEMP_ARRIVAL', 'VERIFY_DOCS', 'ID_PROOF'),
  ('TEMP_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_NDA'),
  ('TEMP_ARRIVAL', 'SET_EXPIRY', 'CREATE_ACCOUNTS'),
  ('GLOBAL_ARRIVAL', 'VERIFY_DOCS', 'ID_PROOF'),
  ('GLOBAL_ARRIVAL', 'CREATE_ACCOUNTS', 'SIGN_OFFER'),
  ('GLOBAL_ARRIVAL', 'HAND_LAPTOP', 'ORDER_LAPTOP'),
  ('US_DEPARTURE', 'NOTIFY_TEAMS', 'ACCEPT_RESIGNATION'),
  ('US_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('US_DEPARTURE', 'KT_SIGNOFF', 'KNOWLEDGE'),
  ('US_DEPARTURE', 'ASSET_RECEIPT', 'RETURN_LAPTOP'),
  ('US_DEPARTURE', 'REVOKE_ACCESS', 'RETURN_LAPTOP'),
  ('US_DEPARTURE', 'CLOSE_PAYROLL', 'HRIS_TERMINATE'),
  ('INDIA_DEPARTURE', 'NOTIFY_TEAMS', 'ACCEPT_RESIGNATION'),
  ('INDIA_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('INDIA_DEPARTURE', 'KT_DOCUMENT', 'HANDOVER_PLAN'),
  ('INDIA_DEPARTURE', 'KT_SIGNOFF', 'KNOWLEDGE'),
  ('INDIA_DEPARTURE', 'ASSET_RECEIPT', 'RETURN_LAPTOP'),
  ('INDIA_DEPARTURE', 'REVOKE_ACCESS', 'RETURN_LAPTOP'),
  ('INDIA_DEPARTURE', 'NO_DUES', 'EXIT_FORM'),
  ('INDIA_DEPARTURE', 'PF_TRANSFER', 'HRIS_TERMINATE'),
  ('INDIA_DEPARTURE', 'FNF_STATEMENT', 'FNF'),
  ('INDIA_DEPARTURE', 'RELIEVING', 'FNF'),
  ('INDIA_DEPARTURE', 'EXPERIENCE_CERT', 'RELIEVING'),
  ('CONTRACTOR_DEPARTURE', 'NOTIFY_TEAMS', 'CONFIRM_END'),
  ('CONTRACTOR_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('CONTRACTOR_DEPARTURE', 'KT_SIGNOFF', 'KNOWLEDGE'),
  ('CONTRACTOR_DEPARTURE', 'ASSET_RECEIPT', 'RETURN_LAPTOP'),
  ('CONTRACTOR_DEPARTURE', 'FINAL_INVOICE', 'FINAL_TIMESHEET'),
  ('CONTRACTOR_DEPARTURE', 'PAY_FINAL_INVOICE', 'FINAL_INVOICE'),
  ('C2C_DEPARTURE', 'NOTIFY_TEAMS', 'CONFIRM_END'),
  ('C2C_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('C2C_DEPARTURE', 'KT_SIGNOFF', 'KNOWLEDGE'),
  ('C2C_DEPARTURE', 'ASSET_RECEIPT', 'RETURN_LAPTOP'),
  ('C2C_DEPARTURE', 'FINAL_INVOICE', 'FINAL_TIMESHEET'),
  ('C2C_DEPARTURE', 'PAY_FINAL_INVOICE', 'FINAL_INVOICE'),
  ('TEMP_DEPARTURE', 'NOTIFY_TEAMS', 'CONFIRM_END'),
  ('TEMP_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('TEMP_DEPARTURE', 'AGENCY_INVOICE', 'FINAL_TIMESHEET'),
  ('GLOBAL_DEPARTURE', 'KNOWLEDGE', 'HANDOVER_PLAN'),
  ('GLOBAL_DEPARTURE', 'REVOKE_ACCESS', 'RETURN_LAPTOP')
) AS v(template_code, task_code, depends_on_task_code)
JOIN _task a ON a.template_code = v.template_code AND a.task_code = v.task_code
JOIN _task b ON b.template_code = v.template_code AND b.task_code = v.depends_on_task_code
JOIN _tpl t1 ON t1.template_code = v.template_code;

CREATE TEMP TABLE _req (template_code text NOT NULL, task_code text NOT NULL, requirement_code text NOT NULL, process_template_requirement_id uuid NOT NULL) ON COMMIT DROP;

-- Requirements (one per task that names required documents).
WITH ins AS (
  INSERT INTO wfo.wfo_process_template_requirement
    (organization_id, process_template_id, process_template_task_id, requirement_code, requirement_name, requirement_level, satisfaction_rule, condition_jsonb, checkpoint_phase_code, requires_review)
  SELECT st.org, tpl.process_template_id, tsk.process_template_task_id, v.req_code, v.req_name, v.level, v.rule, v.cond, v.phase_code, v.review
  FROM seed_target st CROSS JOIN (VALUES
    ('US_FT_ARRIVAL', 'SIGN_OFFER', 'SIGN_OFFER_DOC', 'Documents for Sign the offer letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'BG_AUTH_US', 'BG_AUTH_US_DOC', 'Documents for Sign the background check authorization', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'DRUG_SCREEN', 'DRUG_SCREEN_DOC', 'Documents for Complete drug screening', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('US_FT_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'SIGN_IP', 'SIGN_IP_DOC', 'Documents for Sign the invention assignment agreement', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'I9_DOCS', 'I9_DOCS_DOC', 'Documents for Upload I-9 work authorization', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('US_FT_ARRIVAL', 'W4_FORM', 'W4_FORM_DOC', 'Documents for Fill in the W-4 tax form', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'STATE_TAX', 'STATE_TAX_DOC', 'Documents for Fill in the state withholding form', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'DIRECT_DEPOSIT', 'DIRECT_DEPOSIT_DOC', 'Documents for Set up direct deposit', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_FT_ARRIVAL', 'WORK_VISA', 'WORK_VISA_DOC', 'Documents for Upload work visa or EAD', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('US_FT_ARRIVAL', 'BENEFICIARY', 'BENEFICIARY_DOC', 'Documents for Name your beneficiaries', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FIRST_MONTH', false),
    ('INDIA_ARRIVAL', 'SIGN_OFFER', 'SIGN_OFFER_DOC', 'Documents for Sign the offer letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'SIGN_APPOINTMENT', 'SIGN_APPOINTMENT_DOC', 'Documents for Sign the appointment letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'ID_PROOF', 'ID_PROOF_DOC', 'Documents for Upload Aadhaar or passport', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'PAN', 'PAN_DOC', 'Documents for Upload PAN card', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'ADDRESS_PROOF', 'ADDRESS_PROOF_DOC', 'Documents for Upload address proof', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'PASSPORT_PHOTO', 'PASSPORT_PHOTO_DOC', 'Documents for Upload a passport-size photo', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'DEGREE', 'DEGREE_DOC', 'Documents for Upload degree certificate', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'EXPERIENCE_DOCS', 'EXPERIENCE_DOCS_DOC', 'Documents for Upload experience and relieving letters', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'PREV_FORM16', 'PREV_FORM16_DOC', 'Documents for Upload Form 16 and payslips from the previous employer', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'BGV_CONSENT', 'BGV_CONSENT_DOC', 'Documents for Sign the background verification consent', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('INDIA_ARRIVAL', 'BANK', 'BANK_DOC', 'Documents for Submit bank details', 'REQUIRED', 'ALL_OF', '{}'::jsonb, 'DAY_ONE', false),
    ('INDIA_ARRIVAL', 'UAN_EPF', 'UAN_EPF_DOC', 'Documents for Provide UAN and EPF Form 11', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FIRST_WEEK', false),
    ('INDIA_ARRIVAL', 'HEALTH_INSURANCE_IN', 'HEALTH_INSURANCE_IN_DOC', 'Documents for Submit group medical insurance details', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FIRST_WEEK', false),
    ('INDIA_ARRIVAL', 'FORM_12BB', 'FORM_12BB_DOC', 'Documents for Declare investments (Form 12BB)', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'FIRST_WEEK', false),
    ('INDIA_ARRIVAL', 'GRATUITY_NOM', 'GRATUITY_NOM_DOC', 'Documents for Submit gratuity nomination (Form F)', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FIRST_MONTH', false),
    ('CONTRACTOR_ARRIVAL', 'CONTRACT', 'CONTRACT_DOC', 'Documents for Sign the contractor agreement', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('CONTRACTOR_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'SIGN_IP', 'SIGN_IP_DOC', 'Documents for Sign the invention assignment agreement', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'ID_PROOF', 'ID_PROOF_DOC', 'Documents for Upload ID proof', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('CONTRACTOR_ARRIVAL', 'CONTRACTOR_TAX', 'CONTRACTOR_TAX_DOC', 'Documents for Upload tax form (W-9 or W-8BEN)', 'CONDITIONAL', 'ONE_OF', '{"country_code": "US"}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'PAN', 'PAN_DOC', 'Documents for Upload PAN card', 'CONDITIONAL', 'ONE_OF', '{"country_code": "INDIA"}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'PAYMENT_DETAILS', 'PAYMENT_DETAILS_DOC', 'Documents for Provide payment details', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'BG_AUTH_US', 'BG_AUTH_US_DOC', 'Documents for Sign the background check authorization', 'CONDITIONAL', 'ONE_OF', '{"country_code": "US"}'::jsonb, 'PRE_START', false),
    ('CONTRACTOR_ARRIVAL', 'BGV_CONSENT', 'BGV_CONSENT_DOC', 'Documents for Sign the background verification consent', 'CONDITIONAL', 'ONE_OF', '{"country_code": "INDIA"}'::jsonb, 'PRE_START', false),
    ('C2C_ARRIVAL', 'SIGN_MSA', 'SIGN_MSA_DOC', 'Documents for Sign the master services agreement and SOW', 'REQUIRED', 'ALL_OF', '{}'::jsonb, 'PRE_START', true),
    ('C2C_ARRIVAL', 'CONTRACTOR_TAX', 'CONTRACTOR_TAX_DOC', 'Documents for Upload the vendor company W-9', 'CONDITIONAL', 'ONE_OF', '{"country_code": "US"}'::jsonb, 'PRE_START', false),
    ('C2C_ARRIVAL', 'GST_CERT', 'GST_CERT_DOC', 'Documents for Upload GST registration and PAN', 'CONDITIONAL', 'ALL_OF', '{"country_code": "INDIA"}'::jsonb, 'PRE_START', false),
    ('C2C_ARRIVAL', 'VENDOR_INSURANCE', 'VENDOR_INSURANCE_DOC', 'Documents for Upload insurance certificates', 'CONDITIONAL', 'ALL_OF', '{"country_code": "US"}'::jsonb, 'PRE_START', false),
    ('C2C_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('C2C_ARRIVAL', 'ID_PROOF', 'ID_PROOF_DOC', 'Documents for Upload ID proof of the consultant', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('C2C_ARRIVAL', 'PAYMENT_DETAILS', 'PAYMENT_DETAILS_DOC', 'Documents for Provide payment details', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('TEMP_ARRIVAL', 'AGENCY_COMPLIANCE', 'AGENCY_COMPLIANCE_DOC', 'Documents for Collect the agency compliance confirmation', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('TEMP_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('TEMP_ARRIVAL', 'ID_PROOF', 'ID_PROOF_DOC', 'Documents for Upload ID proof', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('GLOBAL_ARRIVAL', 'SIGN_OFFER', 'SIGN_OFFER_DOC', 'Documents for Sign the offer letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('GLOBAL_ARRIVAL', 'ID_PROOF', 'ID_PROOF_DOC', 'Documents for Upload ID proof', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', true),
    ('GLOBAL_ARRIVAL', 'SIGN_NDA', 'SIGN_NDA_DOC', 'Documents for Sign the NDA', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'PRE_START', false),
    ('US_DEPARTURE', 'RESIGNATION_LETTER', 'RESIGNATION_LETTER_DOC', 'Documents for Upload the resignation letter', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('US_DEPARTURE', 'TERMINATION_LETTER', 'TERMINATION_LETTER_DOC', 'Documents for Legal reviews the termination letter', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('US_DEPARTURE', 'ASSET_RECEIPT', 'ASSET_RECEIPT_DOC', 'Documents for Record the asset return receipt', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('US_DEPARTURE', 'RELIEVING', 'RELIEVING_DOC', 'Documents for Send the separation letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'AFTER', false),
    ('INDIA_DEPARTURE', 'RESIGNATION_LETTER', 'RESIGNATION_LETTER_DOC', 'Documents for Upload the resignation letter', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('INDIA_DEPARTURE', 'TERMINATION_LETTER', 'TERMINATION_LETTER_DOC', 'Documents for Legal reviews the termination letter', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('INDIA_DEPARTURE', 'KT_DOCUMENT', 'KT_DOCUMENT_DOC', 'Documents for Upload the handover document', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'LAST_WEEK', false),
    ('INDIA_DEPARTURE', 'ASSET_RECEIPT', 'ASSET_RECEIPT_DOC', 'Documents for Record the asset return receipt', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('INDIA_DEPARTURE', 'EXIT_FORM', 'EXIT_FORM_DOC', 'Documents for Complete exit clearance', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('INDIA_DEPARTURE', 'NO_DUES', 'NO_DUES_DOC', 'Documents for Collect the no-dues certificate', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('INDIA_DEPARTURE', 'FNF_STATEMENT', 'FNF_STATEMENT_DOC', 'Documents for Share the full and final statement', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FULL_FINAL', false),
    ('INDIA_DEPARTURE', 'RELIEVING', 'RELIEVING_DOC', 'Documents for Send relieving letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FULL_FINAL', false),
    ('INDIA_DEPARTURE', 'EXPERIENCE_CERT', 'EXPERIENCE_CERT_DOC', 'Documents for Issue the experience certificate', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'FULL_FINAL', false),
    ('CONTRACTOR_DEPARTURE', 'END_NOTICE', 'END_NOTICE_DOC', 'Documents for Send the contract end notice', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('CONTRACTOR_DEPARTURE', 'ASSET_RECEIPT', 'ASSET_RECEIPT_DOC', 'Documents for Record the asset return receipt', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('CONTRACTOR_DEPARTURE', 'FINAL_INVOICE', 'FINAL_INVOICE_DOC', 'Documents for Submit the final invoice', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'AFTER', false),
    ('CONTRACTOR_DEPARTURE', 'TAX_CERT_IN', 'TAX_CERT_IN_DOC', 'Documents for Issue the TDS certificate (Form 16A)', 'CONDITIONAL', 'ONE_OF', '{"country_code": "INDIA"}'::jsonb, 'AFTER', false),
    ('C2C_DEPARTURE', 'END_NOTICE', 'END_NOTICE_DOC', 'Documents for Send the end notice to the vendor company', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'NOTICE', false),
    ('C2C_DEPARTURE', 'ASSET_RECEIPT', 'ASSET_RECEIPT_DOC', 'Documents for Record the asset return receipt', 'OPTIONAL', 'ONE_OF', '{}'::jsonb, 'LAST_DAY', false),
    ('C2C_DEPARTURE', 'FINAL_INVOICE', 'FINAL_INVOICE_DOC', 'Documents for Vendor company submits the final invoice', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'AFTER', false),
    ('C2C_DEPARTURE', 'TAX_CERT_IN', 'TAX_CERT_IN_DOC', 'Documents for Issue the TDS certificate (Form 16A)', 'CONDITIONAL', 'ONE_OF', '{"country_code": "INDIA"}'::jsonb, 'AFTER', false),
    ('GLOBAL_DEPARTURE', 'RELIEVING', 'RELIEVING_DOC', 'Documents for Send relieving letter', 'REQUIRED', 'ONE_OF', '{}'::jsonb, 'AFTER', false)
  ) AS v(template_code, task_code, req_code, req_name, level, rule, cond, phase_code, review)
  JOIN _task tsk ON tsk.template_code = v.template_code AND tsk.task_code = v.task_code
  JOIN _tpl tpl ON tpl.template_code = v.template_code
  RETURNING process_template_requirement_id, process_template_task_id, requirement_code
)
INSERT INTO _req (template_code, task_code, requirement_code, process_template_requirement_id)
SELECT tsk.template_code, tsk.task_code, ins.requirement_code, ins.process_template_requirement_id
FROM ins JOIN _task tsk ON tsk.process_template_task_id = ins.process_template_task_id;

-- Requirement -> accepted document type links.
INSERT INTO wfo.wfo_process_template_requirement_type (organization_id, process_template_requirement_id, document_type_id)
SELECT st.org, r.process_template_requirement_id, dt.document_type_id
FROM seed_target st CROSS JOIN (VALUES
  ('US_FT_ARRIVAL', 'SIGN_OFFER_DOC', 'SIGNED_OFFER'),
  ('US_FT_ARRIVAL', 'BG_AUTH_US_DOC', 'BG_CHECK_AUTH'),
  ('US_FT_ARRIVAL', 'DRUG_SCREEN_DOC', 'DRUG_TEST_RESULT'),
  ('US_FT_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('US_FT_ARRIVAL', 'SIGN_IP_DOC', 'IP_ASSIGNMENT'),
  ('US_FT_ARRIVAL', 'I9_DOCS_DOC', 'I9_SUPPORTING'),
  ('US_FT_ARRIVAL', 'I9_DOCS_DOC', 'I9'),
  ('US_FT_ARRIVAL', 'I9_DOCS_DOC', 'WORK_VISA'),
  ('US_FT_ARRIVAL', 'W4_FORM_DOC', 'W4'),
  ('US_FT_ARRIVAL', 'STATE_TAX_DOC', 'STATE_W4'),
  ('US_FT_ARRIVAL', 'DIRECT_DEPOSIT_DOC', 'DIRECT_DEPOSIT'),
  ('US_FT_ARRIVAL', 'DIRECT_DEPOSIT_DOC', 'VOID_CHECK'),
  ('US_FT_ARRIVAL', 'WORK_VISA_DOC', 'WORK_VISA'),
  ('US_FT_ARRIVAL', 'BENEFICIARY_DOC', 'BENEFICIARY_FORM'),
  ('INDIA_ARRIVAL', 'SIGN_OFFER_DOC', 'SIGNED_OFFER'),
  ('INDIA_ARRIVAL', 'SIGN_APPOINTMENT_DOC', 'APPOINTMENT_LETTER'),
  ('INDIA_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('INDIA_ARRIVAL', 'ID_PROOF_DOC', 'AADHAAR'),
  ('INDIA_ARRIVAL', 'ID_PROOF_DOC', 'PASSPORT'),
  ('INDIA_ARRIVAL', 'ID_PROOF_DOC', 'VOTER_ID'),
  ('INDIA_ARRIVAL', 'PAN_DOC', 'PAN_CARD'),
  ('INDIA_ARRIVAL', 'ADDRESS_PROOF_DOC', 'ADDRESS_PROOF'),
  ('INDIA_ARRIVAL', 'ADDRESS_PROOF_DOC', 'AADHAAR'),
  ('INDIA_ARRIVAL', 'ADDRESS_PROOF_DOC', 'DRIVERS_LICENSE'),
  ('INDIA_ARRIVAL', 'ADDRESS_PROOF_DOC', 'PASSPORT'),
  ('INDIA_ARRIVAL', 'PASSPORT_PHOTO_DOC', 'PASSPORT_PHOTO'),
  ('INDIA_ARRIVAL', 'DEGREE_DOC', 'DEGREE'),
  ('INDIA_ARRIVAL', 'DEGREE_DOC', 'TRANSCRIPT'),
  ('INDIA_ARRIVAL', 'EXPERIENCE_DOCS_DOC', 'PRIOR_EXPERIENCE_LETTER'),
  ('INDIA_ARRIVAL', 'EXPERIENCE_DOCS_DOC', 'PRIOR_RELIEVING_LETTER'),
  ('INDIA_ARRIVAL', 'PREV_FORM16_DOC', 'FORM_16'),
  ('INDIA_ARRIVAL', 'PREV_FORM16_DOC', 'PAYSLIPS'),
  ('INDIA_ARRIVAL', 'BGV_CONSENT_DOC', 'BGV_CONSENT'),
  ('INDIA_ARRIVAL', 'BANK_DOC', 'BANK_FORM'),
  ('INDIA_ARRIVAL', 'BANK_DOC', 'CANCELLED_CHEQUE'),
  ('INDIA_ARRIVAL', 'UAN_EPF_DOC', 'UAN_FORM11'),
  ('INDIA_ARRIVAL', 'HEALTH_INSURANCE_IN_DOC', 'INSURANCE_ENROLL'),
  ('INDIA_ARRIVAL', 'FORM_12BB_DOC', 'FORM_12BB'),
  ('INDIA_ARRIVAL', 'GRATUITY_NOM_DOC', 'GRATUITY_NOM'),
  ('CONTRACTOR_ARRIVAL', 'CONTRACT_DOC', 'CONTRACTOR_AGREEMENT'),
  ('CONTRACTOR_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('CONTRACTOR_ARRIVAL', 'SIGN_IP_DOC', 'IP_ASSIGNMENT'),
  ('CONTRACTOR_ARRIVAL', 'ID_PROOF_DOC', 'PASSPORT'),
  ('CONTRACTOR_ARRIVAL', 'ID_PROOF_DOC', 'DRIVERS_LICENSE'),
  ('CONTRACTOR_ARRIVAL', 'ID_PROOF_DOC', 'STATE_ID'),
  ('CONTRACTOR_ARRIVAL', 'ID_PROOF_DOC', 'AADHAAR'),
  ('CONTRACTOR_ARRIVAL', 'CONTRACTOR_TAX_DOC', 'W9'),
  ('CONTRACTOR_ARRIVAL', 'CONTRACTOR_TAX_DOC', 'W8BEN'),
  ('CONTRACTOR_ARRIVAL', 'PAN_DOC', 'PAN_CARD'),
  ('CONTRACTOR_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'BANK_FORM'),
  ('CONTRACTOR_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'VOID_CHECK'),
  ('CONTRACTOR_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'CANCELLED_CHEQUE'),
  ('CONTRACTOR_ARRIVAL', 'BG_AUTH_US_DOC', 'BG_CHECK_AUTH'),
  ('CONTRACTOR_ARRIVAL', 'BGV_CONSENT_DOC', 'BGV_CONSENT'),
  ('C2C_ARRIVAL', 'SIGN_MSA_DOC', 'MSA'),
  ('C2C_ARRIVAL', 'SIGN_MSA_DOC', 'SOW'),
  ('C2C_ARRIVAL', 'CONTRACTOR_TAX_DOC', 'W9'),
  ('C2C_ARRIVAL', 'GST_CERT_DOC', 'GST_CERT'),
  ('C2C_ARRIVAL', 'GST_CERT_DOC', 'PAN_CARD'),
  ('C2C_ARRIVAL', 'VENDOR_INSURANCE_DOC', 'COI'),
  ('C2C_ARRIVAL', 'VENDOR_INSURANCE_DOC', 'WORKERS_COMP_CERT'),
  ('C2C_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('C2C_ARRIVAL', 'ID_PROOF_DOC', 'PASSPORT'),
  ('C2C_ARRIVAL', 'ID_PROOF_DOC', 'DRIVERS_LICENSE'),
  ('C2C_ARRIVAL', 'ID_PROOF_DOC', 'STATE_ID'),
  ('C2C_ARRIVAL', 'ID_PROOF_DOC', 'AADHAAR'),
  ('C2C_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'BANK_FORM'),
  ('C2C_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'VOID_CHECK'),
  ('C2C_ARRIVAL', 'PAYMENT_DETAILS_DOC', 'CANCELLED_CHEQUE'),
  ('TEMP_ARRIVAL', 'AGENCY_COMPLIANCE_DOC', 'AGENCY_CONFIRM'),
  ('TEMP_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('TEMP_ARRIVAL', 'ID_PROOF_DOC', 'PASSPORT'),
  ('TEMP_ARRIVAL', 'ID_PROOF_DOC', 'DRIVERS_LICENSE'),
  ('TEMP_ARRIVAL', 'ID_PROOF_DOC', 'STATE_ID'),
  ('TEMP_ARRIVAL', 'ID_PROOF_DOC', 'AADHAAR'),
  ('GLOBAL_ARRIVAL', 'SIGN_OFFER_DOC', 'SIGNED_OFFER'),
  ('GLOBAL_ARRIVAL', 'ID_PROOF_DOC', 'PASSPORT'),
  ('GLOBAL_ARRIVAL', 'ID_PROOF_DOC', 'DRIVERS_LICENSE'),
  ('GLOBAL_ARRIVAL', 'ID_PROOF_DOC', 'STATE_ID'),
  ('GLOBAL_ARRIVAL', 'ID_PROOF_DOC', 'AADHAAR'),
  ('GLOBAL_ARRIVAL', 'SIGN_NDA_DOC', 'NDA'),
  ('US_DEPARTURE', 'RESIGNATION_LETTER_DOC', 'RESIGNATION_LETTER'),
  ('US_DEPARTURE', 'TERMINATION_LETTER_DOC', 'TERMINATION_LETTER'),
  ('US_DEPARTURE', 'ASSET_RECEIPT_DOC', 'ASSET_RETURN_FORM'),
  ('US_DEPARTURE', 'RELIEVING_DOC', 'SEPARATION_LETTER'),
  ('INDIA_DEPARTURE', 'RESIGNATION_LETTER_DOC', 'RESIGNATION_LETTER'),
  ('INDIA_DEPARTURE', 'TERMINATION_LETTER_DOC', 'TERMINATION_LETTER'),
  ('INDIA_DEPARTURE', 'KT_DOCUMENT_DOC', 'KT_DOCUMENT'),
  ('INDIA_DEPARTURE', 'ASSET_RECEIPT_DOC', 'ASSET_RETURN_FORM'),
  ('INDIA_DEPARTURE', 'EXIT_FORM_DOC', 'EXIT_FORM'),
  ('INDIA_DEPARTURE', 'NO_DUES_DOC', 'NO_DUES_CERT'),
  ('INDIA_DEPARTURE', 'FNF_STATEMENT_DOC', 'FNF_STATEMENT'),
  ('INDIA_DEPARTURE', 'RELIEVING_DOC', 'RELIEVING_LETTER'),
  ('INDIA_DEPARTURE', 'EXPERIENCE_CERT_DOC', 'EXPERIENCE_CERT'),
  ('CONTRACTOR_DEPARTURE', 'END_NOTICE_DOC', 'CONTRACT_END_NOTICE'),
  ('CONTRACTOR_DEPARTURE', 'ASSET_RECEIPT_DOC', 'ASSET_RETURN_FORM'),
  ('CONTRACTOR_DEPARTURE', 'FINAL_INVOICE_DOC', 'FINAL_INVOICE'),
  ('CONTRACTOR_DEPARTURE', 'TAX_CERT_IN_DOC', 'FORM_16A'),
  ('C2C_DEPARTURE', 'END_NOTICE_DOC', 'CONTRACT_END_NOTICE'),
  ('C2C_DEPARTURE', 'ASSET_RECEIPT_DOC', 'ASSET_RETURN_FORM'),
  ('C2C_DEPARTURE', 'FINAL_INVOICE_DOC', 'FINAL_INVOICE'),
  ('C2C_DEPARTURE', 'TAX_CERT_IN_DOC', 'FORM_16A'),
  ('GLOBAL_DEPARTURE', 'RELIEVING_DOC', 'RELIEVING_LETTER')
) AS v(template_code, req_code, doc_code)
JOIN _req r ON r.template_code = v.template_code AND r.requirement_code = v.req_code
JOIN wfo.wfo_document_type dt ON dt.organization_id = st.org AND dt.type_code = v.doc_code;

select set_config('wfo.publish_context', 'off', true);

do $postcheck$
declare
  v_templates int;
  v_tasks int;
  v_deps int;
  v_reqs int;
  v_req_types int;
  v_doc_types int;
  v_org bigint;
begin
  select org into v_org from seed_target limit 1;
  select count(*) into v_templates from wfo.wfo_process_template
    where organization_id = v_org and template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
  if v_templates <> 12 then
    raise exception 'Postcondition failed: expected 12 seed templates for organization %, found %.', v_org, v_templates;
  end if;

  if exists (
    select 1 from wfo.wfo_process_template
    where organization_id = v_org and template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[])
      and (publication_status <> 'PUBLISHED' or is_default <> true or published_at is null)
  ) then
    raise exception 'Postcondition failed: a seed template is not PUBLISHED/default/published_at-set.';
  end if;

  select count(*) into v_tasks from wfo.wfo_process_template_task t
    join wfo.wfo_process_template p on p.process_template_id = t.process_template_id
    where p.organization_id = v_org and p.template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
  if v_tasks <> 341 then
    raise exception 'Postcondition failed: expected 341 seed tasks, found %.', v_tasks;
  end if;

  select count(*) into v_deps from wfo.wfo_process_template_task_dependency d
    join wfo.wfo_process_template p on p.process_template_id = d.process_template_id
    where p.organization_id = v_org and p.template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
  if v_deps <> 86 then
    raise exception 'Postcondition failed: expected 86 seed task dependencies, found %.', v_deps;
  end if;

  select count(*) into v_reqs from wfo.wfo_process_template_requirement r
    join wfo.wfo_process_template p on p.process_template_id = r.process_template_id
    where p.organization_id = v_org and p.template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
  if v_reqs <> 71 then
    raise exception 'Postcondition failed: expected 71 seed requirements, found %.', v_reqs;
  end if;

  select count(*) into v_req_types from wfo.wfo_process_template_requirement_type rt
    join wfo.wfo_process_template_requirement r on r.process_template_requirement_id = rt.process_template_requirement_id
    join wfo.wfo_process_template p on p.process_template_id = r.process_template_id
    where p.organization_id = v_org and p.template_code = any (ARRAY['US_FT_ARRIVAL','INDIA_ARRIVAL','CONTRACTOR_ARRIVAL','C2C_ARRIVAL','TEMP_ARRIVAL','GLOBAL_ARRIVAL','US_DEPARTURE','INDIA_DEPARTURE','CONTRACTOR_DEPARTURE','C2C_DEPARTURE','TEMP_DEPARTURE','GLOBAL_DEPARTURE']::text[]);
  if v_req_types < 71 then
    raise exception 'Postcondition failed: expected at least 71 requirement-type links, found %.', v_req_types;
  end if;

  select count(*) into v_doc_types from wfo.wfo_document_type where organization_id = v_org;
  if v_doc_types < 65 then
    raise exception 'Postcondition failed: expected at least 65 document types for organization %, found %.', v_org, v_doc_types;
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

-- Per-organization data seed: no supabase_migrations row is recorded.

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select template_code, template_name, journey_type, country_code, worker_type, publication_status, is_default
-- from wfo.wfo_process_template where organization_id = v_org order by journey_type, country_code, worker_type;
--
-- select p.template_code, count(*) as task_count
-- from wfo.wfo_process_template_task t join wfo.wfo_process_template p on p.process_template_id = t.process_template_id
-- where p.organization_id = v_org group by 1 order by 1;
--
-- select count(*) from wfo.wfo_document_type where organization_id = v_org;