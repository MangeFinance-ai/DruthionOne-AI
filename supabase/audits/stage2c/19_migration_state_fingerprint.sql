-- Stage 2C audit 19 -- WHICH MIGRATIONS ARE ACTUALLY APPLIED TO THIS DATABASE?
--
-- ⚠️ This does NOT trust a migration-tracking table, and that is deliberate.
--
--    This repository has no `supabase/config.toml`, so the project is not linked
--    to the Supabase CLI and migrations have been applied by pasting them into
--    the SQL Editor. A hand-applied migration writes NOTHING to
--    `supabase_migrations.schema_migrations`, so that table is either absent,
--    empty, or -- worst of all -- partially populated and therefore misleading.
--
--    So this file FINGERPRINTS instead: for each migration it looks for an
--    object that migration creates and nothing else does. An object present
--    means the migration ran. That is evidence; a tracking row is only a claim.
--
--    The tracking table is reported too, at the bottom, so the two can be
--    compared -- a disagreement between them is itself worth knowing about.
--
-- ⚠️ POSITIVE vs NEGATIVE FINGERPRINTS -- and why the distinction is load-bearing.
--
--    A POSITIVE fingerprint asks "does this object EXIST". Only the migration
--    creates it, so present => it ran. Conclusive.
--
--    A NEGATIVE fingerprint asks "is this privilege GONE". A revoke and a grant
--    that was never issued look identical afterwards, so absent proves nothing
--    about the migration. NOT conclusive.
--
--    This is not a hypothetical. Both negative rows below were caught reading
--    PRESENT on databases where their migration had NEVER run -- once because a
--    fixture never granted DELETE to begin with, once because a privilege had
--    been revoked by hand during an unrelated test. Left unlabelled, either
--    would have reported a migration as applied when it was not.
--
--    So negative rows are marked `corroborating` and are EXCLUDED from the
--    per-migration verdict at the bottom, which is computed from positive
--    evidence only. Read the verdict rows first.
--
-- READ-ONLY. ONE result set.
with fp(seq, migration, fingerprint_kind, fingerprint, present, conclusive) as (
  values
    (1, '20260913100000_mfin_master_data_rls', 'function',
     'fn_mfin_org_of_chart_of_accounts',
     to_regprocedure('druthion_test.fn_mfin_org_of_chart_of_accounts(uuid)') is not null, true),

    (2, '20260913185000_fix_role_scope_authorization', 'function',
     'fn_role_grants_scope_ok',
     to_regprocedure('druthion_test.fn_role_grants_scope_ok(bigint)') is not null, true),

    (3, '20260913190000_harden_druthion_client_acl', 'acl_restore_point row',
     'a row keyed to the ACL hotfix',
     coalesce((select count(*) > 0 from druthion_test.acl_restore_point
                where migration like '%harden_druthion_client_acl%'), false), true),

    (4, '20260913200000_mfin_transaction_rls (Stage 2A)', 'function',
     'fn_mfin_org_of_payment_allocation',
     to_regprocedure('druthion_test.fn_mfin_org_of_payment_allocation(uuid, uuid)') is not null, true),

    (5, '20260913200000_mfin_transaction_rls (Stage 2A)', 'policy count',
     '24 policies over the eight transaction tables',
     (select count(*) from pg_policies where schemaname = 'druthion_test'
       and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                         'payment','payment_allocation','receipt','receipt_allocation')) = 24, true),

    -- ⚠️ NEGATIVE. Indistinguishable from "DELETE was never granted here".
    (6, '20260913200000_mfin_transaction_rls (Stage 2A)', 'DELETE lockdown (negative)',
     'authenticated holds DELETE on none of the eight',
     not exists (
       select 1 from pg_class cl
       join pg_namespace n on n.oid = cl.relnamespace
       cross join lateral aclexplode(cl.relacl) a
       join pg_roles g on g.oid = a.grantee
       where n.nspname = 'druthion_test' and g.rolname = 'authenticated'
         and a.privilege_type = 'DELETE'
         and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                            'payment','payment_allocation','receipt','receipt_allocation')), false),

    (7, '20260914100000_mfin_invoice_write_contract (Stage 2B)', 'function',
     'fn_mfin_create_ar_invoice',
     to_regprocedure('druthion_test.fn_mfin_create_ar_invoice(jsonb, jsonb)') is not null, true),

    (8, '20260914100000_mfin_invoice_write_contract (Stage 2B)', 'unique indexes',
     'all five Stage 2B unique indexes',
     (select count(*) from pg_indexes where schemaname = 'druthion_test'
       and indexname in ('ar_invoice_entity_number_uq','ap_invoice_entity_vendor_number_uq',
                         'ap_invoice_entity_internal_uq','ar_invoice_line_number_uq',
                         'ap_invoice_line_number_uq')) = 5, true),

    -- ⚠️ NEGATIVE. A hand-revoke looks exactly like this too.
    (9, '20260914100000_mfin_invoice_write_contract (Stage 2B)', 'invoice lockdown (negative)',
     'authenticated holds no INSERT/UPDATE on the four invoice tables',
     not exists (
       select 1 from pg_class cl
       join pg_namespace n on n.oid = cl.relnamespace
       cross join lateral aclexplode(cl.relacl) a
       join pg_roles g on g.oid = a.grantee
       where n.nspname = 'druthion_test' and g.rolname = 'authenticated'
         and a.privilege_type in ('INSERT','UPDATE')
         and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')), false),

   (10, '20260914100000_mfin_invoice_write_contract (Stage 2B)', 'column state',
     'ap_invoice_line.line_purpose is nullable',
     coalesce((select is_nullable = 'YES' from information_schema.columns
                where table_schema = 'druthion_test' and table_name = 'ap_invoice_line'
                  and column_name = 'line_purpose'), false), true)
)
-- ── The verdicts, computed from POSITIVE evidence only ──────────────────────
select
  0                                             as seq,
  fp.migration,
  '=== VERDICT ==='                             as fingerprint_kind,
  'from ' || count(*) filter (where fp.conclusive) || ' conclusive fingerprint(s)' as fingerprint,
  case
    when count(*) filter (where fp.conclusive and fp.present) = 0 then 'NOT APPLIED'
    when count(*) filter (where fp.conclusive and not fp.present) = 0 then 'APPLIED'
    else '⚠️ PARTIAL'
  end                                           as observed,
  case
    when count(*) filter (where fp.conclusive and fp.present) = 0
      then 'no object this migration creates exists here'
    when count(*) filter (where fp.conclusive and not fp.present) = 0
      then 'every object this migration creates is present'
    else '⚠️ SOME of its objects exist and some do not -- investigate before doing anything else'
  end                                           as reading
from fp
group by fp.migration

union all

select
  fp.seq,
  fp.migration,
  fp.fingerprint_kind,
  fp.fingerprint,
  case when fp.present then 'PRESENT' else 'ABSENT' end,
  case
    when not fp.conclusive and fp.present
      then 'corroborating only -- a never-granted privilege looks identical'
    when not fp.conclusive
      then 'corroborating only -- the privilege is still held, so this part did not run'
    when fp.present then 'this part of the migration ran'
    else '⚠️ this part did NOT run'
  end
from fp

union all

-- The tracking table, reported rather than trusted.
select
  100 as seq, '-- supabase_migrations.schema_migrations --', 'tracking table',
  case when to_regclass('supabase_migrations.schema_migrations') is null
       then 'table does not exist'
       else 'table exists' end,
  case when to_regclass('supabase_migrations.schema_migrations') is null
       then 'ABSENT' else 'PRESENT' end,
  case when to_regclass('supabase_migrations.schema_migrations') is null
       then 'No CLI-applied migrations recorded -- consistent with hand-applied SQL. Trust the fingerprints above.'
       else 'Exists. Compare its rows with the fingerprints above; a disagreement means something was applied outside the CLI.'
  end

order by 2, 1, 3;
