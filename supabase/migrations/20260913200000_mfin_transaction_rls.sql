-- Druthion One -- Stage 2A: row-level security for the MFIN transaction tables.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- SELECT / INSERT / UPDATE policies on eight transaction tables, in the shape
-- Stage 1 established:
--
--     using (fn_has_interface_privilege_in_org(<org>, array['<CODE>'], '<ACTION>'))
--
-- Plus the DELETE lockdown: no DELETE policy, and the DELETE grant revoked from
-- `authenticated`, so a delete RAISES rather than silently affecting zero rows.
--
-- It creates NO table except the ACL restore point, NO column, and NO grant
-- beyond `authenticated`. It never touches the ledger.
--
-- ============================================================================
-- ⚠️ THE INTERFACE MAP IS ONE CODE PER TABLE. NEVER TWO.
-- ============================================================================
--
--   ar_invoice, ar_invoice_line           -> MFIN_MI_INVOICE
--   ap_invoice, ap_invoice_line           -> MFIN_MO_INVOICE
--   payment, payment_allocation           -> MFIN_MO_PAYMENT
--   receipt, receipt_allocation           -> MFIN_MI_RECEIPT
--
-- ⚠️ `MFIN_MI_PAYMENT` AND `MFIN_MO_RECEIPT` ARE DELIBERATELY UNMAPPED.
--
--    Both are registered pages — "payments received from customers" and
--    "remittances received from vendors" — and the live schema has no table for
--    either. `payment` reaches only `vendor`, `receipt` reaches only `customer`.
--    Those two product concepts have no transaction model yet.
--
--    So their pages stay honestly not-connected. Attaching them to the nearest
--    table would be the one mistake this whole file is arranged to prevent:
--
-- ⚠️ `fn_has_interface_privilege_in_org` TAKES AN ARRAY AND **ORs** IT.
--
--        -- ⚠️⚠️ CATASTROPHIC. NEVER WRITE THIS.
--        using (fn_has_interface_privilege_in_org(organization_id,
--                 array['MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'], 'READ'))
--
--    That is not a convenience. It means a user granted ONLY Money In can read
--    every Money Out payment their organization holds — every vendor they pay
--    and every amount. The array parameter makes it the shortest thing to type,
--    which is exactly why PART 7 asserts that no policy in this schema names
--    both a Money In and a Money Out code.
--
-- ============================================================================
-- ⚠️ THE ALLOCATIONS HAVE TWO OWNERS AND THEY MUST AGREE
-- ============================================================================
-- `payment_allocation` points at a payment AND at an AP invoice. Each reaches an
-- organization. Nothing in the schema forces them to be the same one.
--
-- Scoping by the payment alone lets tenant A allocate their payment against
-- tenant B's invoice — which leaks the existence and the amount of B's invoice,
-- and applies A's money to B's debt. Scoping by the invoice alone is the mirror
-- image. Neither is chosen: an allocation resolves to an organization only when
-- BOTH paths resolve and resolve to the SAME one, and a row whose halves
-- disagree is visible to NEITHER tenant and writable by neither.
--
-- This is the `tax_rate` shape from Stage 1 with money attached, and the
-- consequence of the difference is PART 3: a mismatched row being invisible is
-- the correct RLS answer, but it is NOT an acceptable thing to do quietly to
-- financial data that already exists. So the migration counts them first and
-- REFUSES if there are any.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   · No DELETE policy on any of the eight, and the grant is revoked.
--   · No policy naming both a Money In and a Money Out code.
--   · No `using (true)` anywhere.
--   · No dynamic foreign-key inference; every path is written out.
--   · No service_role grant, and no service_role privilege removed.
--   · No posting, journal generation, invoice numbering, status transition,
--     void/cancel/reversal, allocation limit, paid/outstanding recalculation,
--     reconciliation or GL effect. RLS establishes WHO MAY SEE WHICH TENANT'S
--     ROWS and nothing else. The ledger tables get no policy and stay unreadable.
--
-- Schema: mfin. Idempotent. Reversible:
--   supabase/rollbacks/20260913200000_mfin_transaction_rls_rollback.sql
-- Verified by:
--   supabase/tests/mfin_transaction_rls_test.sql
--   supabase/tests/mfin_transaction_rls_verify.sh   (ACL round-trip)
--
-- NOT APPLIED to any project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Preflight: the things every policy below depends on.
-- ============================================================================
do $$
declare
  v_count int;
  v_missing text;
begin
  select count(*) into v_count
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_has_interface_privilege_in_org';
  if v_count = 0 then
    raise exception 'admin.fn_has_interface_privilege_in_org() does not exist. Every policy here calls it; creating them without it would lock every table rather than secure it. Nothing was changed.';
  end if;

  -- ⚠️ Only the FOUR codes this migration maps. `MFIN_MI_PAYMENT` and
  --    `MFIN_MO_RECEIPT` are deliberately absent — see the header — and checking
  --    for them would imply this file intends to use them.
  select string_agg(wanted.code, ', ' order by wanted.code) into v_missing
  from (values ('MFIN_MI_INVOICE'), ('MFIN_MO_INVOICE'),
               ('MFIN_MO_PAYMENT'), ('MFIN_MI_RECEIPT')) as wanted(code)
  where not exists (
    select 1 from admin.application_interface ai
    join admin.application app on app.application_id = ai.application_id
    where app.application_code = 'MFIN' and ai.interface_code = wanted.code);
  if v_missing is not null then
    raise exception 'These interface codes are not registered under MFIN: %. Nothing was changed.', v_missing;
  end if;

  raise notice 'Preflight passed: privilege function present, 4 mapped interface codes registered.';
end $$;

-- ============================================================================
-- PART 2 -- Verify the declared shape. CHECKING, not deriving.
--
-- ⚠️ Every column named below is written in this file. The catalog is asked only
--    "is that true?". If the answer is no, the migration aborts naming the
--    column. It never substitutes a different path — that is the whole
--    difference between Stage 1's final design and the draft it replaced.
-- ============================================================================
do $$
declare
  r record;
  v_type text;
  v_problems text[] := array[]::text[];
begin
  for r in select t from unnest(array[
    'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
    'payment','payment_allocation','receipt','receipt_allocation']) as t
  loop
    if to_regclass(format('mfin.%I', r.t)) is null then
      v_problems := v_problems || format('table mfin.%s does not exist', r.t);
    end if;
  end loop;
  if array_length(v_problems, 1) > 0 then
    raise exception 'Declared tables missing: %. Nothing was changed.', array_to_string(v_problems, '; ');
  end if;

  -- The four DIRECT tables must carry organization_id as the bigint the
  -- privilege function takes.
  for r in select t from unnest(array['ar_invoice','ap_invoice','payment','receipt']) as t loop
    select data_type into v_type from information_schema.columns
    where table_schema = 'mfin' and table_name = r.t and column_name = 'organization_id';
    if v_type is null then
      v_problems := v_problems || format('%s.organization_id missing (declared DIRECT)', r.t);
    elsif v_type <> 'bigint' then
      v_problems := v_problems || format('%s.organization_id is %s, expected bigint', r.t, v_type);
    end if;
  end loop;

  -- ⚠️ THE KEY COLUMNS AND THEIR TYPES. The resolver functions in PART 4 are
  --    declared to take `uuid`. If the live keys are not uuid the functions
  --    would not match and the policies would fail obscurely at query time, so
  --    the type is checked here and named in the error.
  for r in select * from (values
      ('ar_invoice',         'id'),
      ('ar_invoice_line',    'ar_invoice_id'),
      ('ap_invoice',         'id'),
      ('ap_invoice_line',    'ap_invoice_id'),
      ('payment',            'id'),
      ('payment_allocation', 'payment_id'),
      ('payment_allocation', 'ap_invoice_id'),
      ('receipt',            'id'),
      ('receipt_allocation', 'receipt_id'),
      ('receipt_allocation', 'ar_invoice_id')
    ) as v(tbl, col)
  loop
    select data_type into v_type from information_schema.columns
    where table_schema = 'mfin' and table_name = r.tbl and column_name = r.col;
    if v_type is null then
      v_problems := v_problems || format('%s.%s missing (a declared ownership path reads it)', r.tbl, r.col);
    elsif v_type <> 'uuid' then
      v_problems := v_problems || format(
        '%s.%s is %s, but the resolver functions are declared for uuid — correct the declaration, do not let this file guess',
        r.tbl, r.col, v_type);
    end if;
  end loop;

  if array_length(v_problems, 1) > 0 then
    raise exception 'The declared ownership map does not match this database: %. Nothing was changed.',
      array_to_string(v_problems, '; ');
  end if;

  raise notice 'Shape check passed: 4 direct tables carry bigint organization_id, 10 uuid key columns resolve.';
end $$;

-- ============================================================================
-- PART 3 -- ⚠️ THE DATA GATE. Refuse rather than hide.
--
-- An allocation whose two parents sit in different organizations resolves to no
-- organization and becomes invisible to everybody the moment the policies land.
-- That is the correct ACCESS answer and an unacceptable thing to do silently to
-- money that has already been applied: the row would still be there, still
-- affecting whatever reads it with elevated rights, and nobody using the product
-- could see it to investigate.
--
-- So it is counted first, and the offending ids are named. A non-zero count is a
-- DATA INCIDENT, not a migration input.
--
-- ⚠️ A NULL half is included. It resolves to no organization for the same reason
--    and disappears the same way. An allocation that points at no invoice is not
--    a benign row to make invisible either.
-- ============================================================================
do $$
declare
  v_mismatch int;
  v_ids text;
  v_orphan int;
begin
  -- payment_allocation: payment.organization_id vs ap_invoice.organization_id
  select count(*), string_agg(pa.id::text, ', ' order by pa.id)
    into v_mismatch, v_ids
  from mfin.payment_allocation pa
  join mfin.payment p    on p.id = pa.payment_id
  join mfin.ap_invoice i on i.id = pa.ap_invoice_id
  where p.organization_id is distinct from i.organization_id;

  if v_mismatch > 0 then
    raise exception
      'ABORTED: % payment_allocation row(s) join a payment and an AP invoice in DIFFERENT organizations. '
      'Applying these policies would make them invisible to both tenants — money already applied that '
      'nobody could see to investigate. This is a data incident, not a migration input. Offending ids: %',
      v_mismatch, v_ids;
  end if;

  select count(*), string_agg(ra.id::text, ', ' order by ra.id)
    into v_mismatch, v_ids
  from mfin.receipt_allocation ra
  join mfin.receipt r    on r.id = ra.receipt_id
  join mfin.ar_invoice i on i.id = ra.ar_invoice_id
  where r.organization_id is distinct from i.organization_id;

  if v_mismatch > 0 then
    raise exception
      'ABORTED: % receipt_allocation row(s) join a receipt and an AR invoice in DIFFERENT organizations. '
      'Same reasoning as payment_allocation above. Offending ids: %', v_mismatch, v_ids;
  end if;

  -- ⚠️ AN EXTENSION OF THE STATED RULE, FLAGGED AS SUCH. A null or orphaned half
  --    is not an organization mismatch, but it vanishes for the same reason and
  --    the principle — do not silently hide existing financial data — covers it.
  --    If these are known-benign in your data, say so and this gate can be
  --    narrowed to mismatches only.
  select count(*) into v_orphan
  from mfin.payment_allocation pa
  where pa.payment_id is null or pa.ap_invoice_id is null
     or not exists (select 1 from mfin.payment p where p.id = pa.payment_id)
     or not exists (select 1 from mfin.ap_invoice i where i.id = pa.ap_invoice_id);
  if v_orphan > 0 then
    raise exception
      'ABORTED: % payment_allocation row(s) have a null or dangling parent, so they resolve to no '
      'organization and would become invisible to everybody. Investigate before applying.', v_orphan;
  end if;

  select count(*) into v_orphan
  from mfin.receipt_allocation ra
  where ra.receipt_id is null or ra.ar_invoice_id is null
     or not exists (select 1 from mfin.receipt r where r.id = ra.receipt_id)
     or not exists (select 1 from mfin.ar_invoice i where i.id = ra.ar_invoice_id);
  if v_orphan > 0 then
    raise exception
      'ABORTED: % receipt_allocation row(s) have a null or dangling parent. Same reasoning.', v_orphan;
  end if;

  raise notice 'Data gate passed: every allocation resolves, and both of its parents agree on the organization.';
end $$;

-- ============================================================================
-- PART 4 -- The ownership paths, written out once each.
--
-- ⚠️ `security definer`, for the reason Stage 1 recorded: a subquery inside a
--    policy runs as the CALLING user, so a plain join would be filtered by the
--    PARENT table's own RLS. An invoice-line reader would then need the invoice
--    grant AND the line grant, and a user holding the right one would see an
--    empty screen. These functions take a key and return ONE bigint — the owning
--    organization, which the policy is about to test the caller against anyway.
--
-- ⚠️ `set search_path` is not optional on a definer function: without it a
--    caller could point these at tables of their own.
-- ============================================================================

-- ar_invoice_line.ar_invoice_id -> ar_invoice.organization_id
create or replace function mfin.fn_mfin_org_of_ar_invoice(p_ar_invoice_id uuid)
returns bigint language sql stable security definer
set search_path = mfin, pg_temp as $$
  select i.organization_id from mfin.ar_invoice i where i.id = p_ar_invoice_id;
$$;

-- ap_invoice_line.ap_invoice_id -> ap_invoice.organization_id
create or replace function mfin.fn_mfin_org_of_ap_invoice(p_ap_invoice_id uuid)
returns bigint language sql stable security definer
set search_path = mfin, pg_temp as $$
  select i.organization_id from mfin.ap_invoice i where i.id = p_ap_invoice_id;
$$;

/**
 * ⚠️ payment_allocation: BOTH paths, and they must agree.
 *
 *   payment path:  payment_id     -> payment.organization_id
 *   invoice path:  ap_invoice_id  -> ap_invoice.organization_id
 *
 * The `where` requires both joins to produce a row AND the two organizations to
 * be equal. Any other outcome — a null key, a dangling parent, or two different
 * tenants — yields no row, the function returns NULL, and
 * `fn_has_interface_privilege_in_org(NULL, …)` is FALSE. So an inconsistent
 * allocation is invisible to BOTH tenants rather than visible to either, and
 * cannot be created by either.
 */
create or replace function mfin.fn_mfin_org_of_payment_allocation(
  p_payment_id uuid, p_ap_invoice_id uuid)
returns bigint language sql stable security definer
set search_path = mfin, pg_temp as $$
  select p.organization_id
  from mfin.payment p
  join mfin.ap_invoice i on i.id = p_ap_invoice_id
  where p.id = p_payment_id
    and p.organization_id = i.organization_id;
$$;

/** ⚠️ receipt_allocation: the mirror image. Same rule, same reason. */
create or replace function mfin.fn_mfin_org_of_receipt_allocation(
  p_receipt_id uuid, p_ar_invoice_id uuid)
returns bigint language sql stable security definer
set search_path = mfin, pg_temp as $$
  select r.organization_id
  from mfin.receipt r
  join mfin.ar_invoice i on i.id = p_ar_invoice_id
  where r.id = p_receipt_id
    and r.organization_id = i.organization_id;
$$;

revoke all on function mfin.fn_mfin_org_of_ar_invoice(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_ap_invoice(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_payment_allocation(uuid, uuid) from public;
revoke all on function mfin.fn_mfin_org_of_receipt_allocation(uuid, uuid) from public;

grant execute on function mfin.fn_mfin_org_of_ar_invoice(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_ap_invoice(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_payment_allocation(uuid, uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_receipt_allocation(uuid, uuid) to authenticated;

-- ============================================================================
-- PART 5 -- The ACL restore point, the grants, and RLS.
--
-- ============================================================================
-- ⚠️ EVERY ACL CHANGE IS RECORDED, IN BOTH DIRECTIONS. THIS IS NOT SYMMETRY FOR
--    ITS OWN SAKE — A TEST CAUGHT THE ASYMMETRIC VERSION CORRUPTING THE ACL.
-- ============================================================================
--
-- The obvious migration does `grant select, insert, update` and the obvious
-- rollback does `revoke select, insert, update`. That pair is WRONG whenever the
-- grant already existed: the migration adds nothing, and the rollback then
-- removes access that pre-dated it. The database ends up MORE RESTRICTED than
-- before the migration ran, which is as much a failure to roll back as widening
-- would be.
--
-- The first version of this file did exactly that, and the ACL round-trip test
-- failed: `authenticated` came back holding DELETE but having LOST SELECT,
-- INSERT and UPDATE — grants that pre-dated this migration and it never owned.
--
-- So the restore point records what this migration ACTUALLY CHANGED:
--
--     change = 'GRANTED'  a privilege that was absent and this file added
--                         -> the rollback REVOKES it
--     change = 'REVOKED'  a privilege that was present and this file removed
--                         -> the rollback GRANTS it
--
-- A privilege already in the desired state is not recorded and is never touched
-- by either direction.
-- ============================================================================
create table if not exists app_audit.acl_restore_point (
  migration      text        not null,
  table_name     text        not null,
  grantee        text        not null,
  privilege      text        not null,
  change         text        not null check (change in ('GRANTED', 'REVOKED')),
  recorded_at    timestamptz not null default now(),
  primary key (migration, table_name, grantee, privilege)
);

comment on table app_audit.acl_restore_point is
  'Table privileges a named migration actually changed, and in which direction, so its rollback restores the exact prior ACL. Written by the migration, emptied by its rollback.';

create temporary table tmp_txn (table_name text primary key) on commit drop;
insert into tmp_txn values
  ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line'),
  ('payment'), ('payment_allocation'), ('receipt'), ('receipt_allocation');

do $$
declare r record; v_priv text; v_added int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise exception 'Role `authenticated` does not exist. These policies grant to it; creating them without it would be inert. Nothing was changed.';
  end if;

  for r in select table_name from tmp_txn order by table_name loop
    foreach v_priv in array array['SELECT', 'INSERT', 'UPDATE'] loop
      -- ⚠️ `has_table_privilege` rather than reading relacl directly: it accounts
      --    for role inheritance and for PUBLIC, so a privilege `authenticated`
      --    already holds indirectly reads as "already there" and is correctly
      --    NOT recorded as something this migration added.
      if has_table_privilege('authenticated', format('mfin.%I', r.table_name), v_priv) then
        continue;
      end if;
      insert into app_audit.acl_restore_point
        (migration, table_name, grantee, privilege, change)
      values ('20260913200000_mfin_transaction_rls', r.table_name, 'authenticated', v_priv, 'GRANTED')
      on conflict (migration, table_name, grantee, privilege) do nothing;
      execute format('grant %s on mfin.%I to authenticated', v_priv, r.table_name);
      v_added := v_added + 1;
    end loop;
  end loop;
  raise notice 'Granted % absent privilege(s); already-held ones were left alone and not recorded.', v_added;
end $$;


alter table mfin.ar_invoice          enable row level security;
alter table mfin.ar_invoice_line     enable row level security;
alter table mfin.ap_invoice          enable row level security;
alter table mfin.ap_invoice_line     enable row level security;
alter table mfin.payment             enable row level security;
alter table mfin.payment_allocation  enable row level security;
alter table mfin.receipt             enable row level security;
alter table mfin.receipt_allocation  enable row level security;

-- ============================================================================
-- PART 6 -- The policies. SELECT / INSERT / UPDATE, one statement each.
--
-- ⚠️ UPDATE carries BOTH clauses. The column reference means the OLD row in
--    USING and the NEW row in WITH CHECK, so the pair says "you may edit rows
--    you own, into a state you would still own". On an inherited or dual table
--    the write side is what refuses REPARENTING — moving a line onto another
--    tenant's invoice, or an allocation onto another tenant's payment, without
--    touching an organization_id at all.
--
--    (Postgres would apply USING to the new row anyway when WITH CHECK is
--    omitted — measured in Stage 1, where the folklore turned out to be wrong.
--    Both clauses are written out because what actually opens the escape is a
--    DIFFERENT write side, and an implicit rule cannot be reviewed.)
-- ============================================================================

-- ── ar_invoice → MFIN_MI_INVOICE (direct) ──────────────────────────────────
drop policy if exists mfin_ar_invoice_select on mfin.ar_invoice;
create policy mfin_ar_invoice_select on mfin.ar_invoice
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'READ'));

drop policy if exists mfin_ar_invoice_insert on mfin.ar_invoice;
create policy mfin_ar_invoice_insert on mfin.ar_invoice
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'CREATE'));

drop policy if exists mfin_ar_invoice_update on mfin.ar_invoice;
create policy mfin_ar_invoice_update on mfin.ar_invoice
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'UPDATE'));

-- ── ar_invoice_line → the SAME code as its invoice (parent-owned) ──────────
-- ⚠️ Not a code of its own. A line is reached only through its invoice; a
--    separate privilege would be one nobody grants and an invoice page that can
--    never load its own lines.
drop policy if exists mfin_ar_invoice_line_select on mfin.ar_invoice_line;
create policy mfin_ar_invoice_line_select on mfin.ar_invoice_line
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'READ'));

drop policy if exists mfin_ar_invoice_line_insert on mfin.ar_invoice_line;
create policy mfin_ar_invoice_line_insert on mfin.ar_invoice_line
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'CREATE'));

drop policy if exists mfin_ar_invoice_line_update on mfin.ar_invoice_line;
create policy mfin_ar_invoice_line_update on mfin.ar_invoice_line
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'UPDATE'));

-- ── ap_invoice → MFIN_MO_INVOICE (direct) ──────────────────────────────────
drop policy if exists mfin_ap_invoice_select on mfin.ap_invoice;
create policy mfin_ap_invoice_select on mfin.ap_invoice
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'READ'));

drop policy if exists mfin_ap_invoice_insert on mfin.ap_invoice;
create policy mfin_ap_invoice_insert on mfin.ap_invoice
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'CREATE'));

drop policy if exists mfin_ap_invoice_update on mfin.ap_invoice;
create policy mfin_ap_invoice_update on mfin.ap_invoice
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'UPDATE'));

-- ── ap_invoice_line → the SAME code as its invoice (parent-owned) ──────────
drop policy if exists mfin_ap_invoice_line_select on mfin.ap_invoice_line;
create policy mfin_ap_invoice_line_select on mfin.ap_invoice_line
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'READ'));

drop policy if exists mfin_ap_invoice_line_insert on mfin.ap_invoice_line;
create policy mfin_ap_invoice_line_insert on mfin.ap_invoice_line
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'CREATE'));

drop policy if exists mfin_ap_invoice_line_update on mfin.ap_invoice_line;
create policy mfin_ap_invoice_line_update on mfin.ap_invoice_line
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'UPDATE'));

-- ── payment → MFIN_MO_PAYMENT (direct) ─────────────────────────────────────
-- ⚠️ MO only. `payment.vendor_id` reaches a vendor and nothing else; there is no
--    customer payment in this schema. A Money-In grant must not open this table.
drop policy if exists mfin_payment_select on mfin.payment;
create policy mfin_payment_select on mfin.payment
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_PAYMENT'], 'READ'));

drop policy if exists mfin_payment_insert on mfin.payment;
create policy mfin_payment_insert on mfin.payment
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_PAYMENT'], 'CREATE'));

drop policy if exists mfin_payment_update on mfin.payment;
create policy mfin_payment_update on mfin.payment
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_PAYMENT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_PAYMENT'], 'UPDATE'));

-- ── payment_allocation → MFIN_MO_PAYMENT, BOTH parents must agree ──────────
drop policy if exists mfin_payment_allocation_select on mfin.payment_allocation;
create policy mfin_payment_allocation_select on mfin.payment_allocation
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id),
           array['MFIN_MO_PAYMENT'], 'READ'));

drop policy if exists mfin_payment_allocation_insert on mfin.payment_allocation;
create policy mfin_payment_allocation_insert on mfin.payment_allocation
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id),
                array['MFIN_MO_PAYMENT'], 'CREATE'));

drop policy if exists mfin_payment_allocation_update on mfin.payment_allocation;
create policy mfin_payment_allocation_update on mfin.payment_allocation
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id),
                array['MFIN_MO_PAYMENT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id),
                array['MFIN_MO_PAYMENT'], 'UPDATE'));

-- ── receipt → MFIN_MI_RECEIPT (direct) ─────────────────────────────────────
-- ⚠️ MI only, mirroring `payment`. `receipt.customer_id` reaches a customer and
--    nothing else.
drop policy if exists mfin_receipt_select on mfin.receipt;
create policy mfin_receipt_select on mfin.receipt
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'READ'));

drop policy if exists mfin_receipt_insert on mfin.receipt;
create policy mfin_receipt_insert on mfin.receipt
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'CREATE'));

drop policy if exists mfin_receipt_update on mfin.receipt;
create policy mfin_receipt_update on mfin.receipt
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'UPDATE'));

-- ── receipt_allocation → MFIN_MI_RECEIPT, BOTH parents must agree ──────────
drop policy if exists mfin_receipt_allocation_select on mfin.receipt_allocation;
create policy mfin_receipt_allocation_select on mfin.receipt_allocation
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
           array['MFIN_MI_RECEIPT'], 'READ'));

drop policy if exists mfin_receipt_allocation_insert on mfin.receipt_allocation;
create policy mfin_receipt_allocation_insert on mfin.receipt_allocation
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'CREATE'));

drop policy if exists mfin_receipt_allocation_update on mfin.receipt_allocation;
create policy mfin_receipt_allocation_update on mfin.receipt_allocation
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'UPDATE'));

-- ============================================================================
-- PART 7 -- ⚠️ ASSERT NO POLICY MIXES A MONEY IN AND A MONEY OUT CODE.
--
-- The one assertion that could not be inferred from any single policy. Each
-- statement above names exactly one code, and reads correctly on its own — the
-- failure this guards against is somebody later "simplifying" two policies into
-- one with a two-element array, which is smaller, looks tidier, and silently
-- lets a Money In grant read Money Out rows.
-- ============================================================================
do $$
declare v_bad text;
begin
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin'
    and (coalesce(qual, '') || ' ' || coalesce(with_check, '')) like '%MFIN_MI_%'
    and (coalesce(qual, '') || ' ' || coalesce(with_check, '')) like '%MFIN_MO_%';
  if v_bad is not null then
    raise exception
      'FAIL: policy/policies name BOTH a Money In and a Money Out interface code: %. '
      'fn_has_interface_privilege_in_org ORs its array, so this lets a Money-In-only user read Money '
      'Out rows. Nothing has been committed.', v_bad;
  end if;
  raise notice 'Direction check passed: no policy mixes a Money In and a Money Out code.';
end $$;

-- ============================================================================
-- PART 8 -- The DELETE lockdown. Proven separately before it was folded in.
--
-- ⚠️ "No DELETE policy" is HALF the job, and the missing half is the one that
--    matters:
--
--      refused by a missing POLICY -> the statement SUCCEEDS, affects ZERO rows,
--                                     no error. A client reads that as success.
--      refused by a missing GRANT  -> 42501. Loud, and distinguishable.
--
--    In the one place where being wrong means believing a financial record is
--    gone when it is not, the refusal has to be loud. So both.
--
-- ⚠️ service_role, postgres, supabase_admin and the owner keep whatever they
--    have. The revoke names `authenticated` and only `authenticated`.
-- ============================================================================

/**
 * The restore point is the SAME table PART 5 created — see the long comment
 * there. This half writes the other direction.
 *
 * ⚠️ "Roll back only what this migration actually removed" is impossible without
 *    persisting what that was. Recomputing later cannot distinguish a grant this
 *    file revoked from one that never existed — and re-granting DELETE on a
 *    table that never had it would leave the database MORE open than it started.
 *    A rollback that widens access is not a rollback.
 *
 * ⚠️ `tmp_txn` is NOT re-created here. PART 5 already created it in this same
 *    transaction, and `create temporary table` is not `if not exists` — a second
 *    one raises 42P07 and the whole migration fails.
 */

do $$
declare
  r record;
  v_public text[] := array[]::text[];
  v_anon   text[] := array[]::text[];
  v_any    boolean := false;
begin
  -- ⚠️ `aclexplode(relacl)`, not `information_schema.role_table_grants`. The
  --    information_schema view only shows grants where an enabled role is the
  --    grantor or grantee, so it can hide exactly the third-party grant that
  --    makes this lockdown ineffective. The catalog shows everything.
  raise notice '--- DELETE privilege before the lockdown ---';
  for r in
    select c.relname as table_name, coalesce(g.rolname, 'PUBLIC') as grantee
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join tmp_txn t on t.table_name = c.relname
    cross join lateral aclexplode(c.relacl) a
    left join pg_roles g on g.oid = a.grantee
    where n.nspname = 'mfin' and a.privilege_type = 'DELETE'
    order by c.relname, 2
  loop
    v_any := true;
    raise notice '  DELETE  % -> %', rpad(r.table_name, 20), r.grantee;
    if r.grantee = 'PUBLIC' then v_public := v_public || r.table_name; end if;
    if r.grantee = 'anon'   then v_anon   := v_anon   || r.table_name; end if;
  end loop;
  if not v_any then raise notice '  (none)'; end if;

  -- ⚠️ REFUSE. Revoking from `authenticated` while PUBLIC holds DELETE achieves
  --    NOTHING — every role inherits PUBLIC — and this file would report success.
  if array_length(v_public, 1) > 0 then
    raise exception
      'DELETE is granted to PUBLIC on: %. Revoking from `authenticated` would achieve nothing. '
      'Revoking PUBLIC privileges can break callers this migration knows nothing about, so it is not '
      'done automatically. Nothing was changed.', array_to_string(v_public, ', ');
  end if;

  -- ⚠️ REFUSE. An unauthenticated caller able to delete a financial record is a
  --    bigger hole than the one being closed, and tightening `authenticated`
  --    around it would look like a fix.
  if array_length(v_anon, 1) > 0 then
    raise exception
      'DELETE is granted to `anon` on: %. Fix that deliberately first. Nothing was changed.',
      array_to_string(v_anon, ', ');
  end if;
end $$;

do $$
declare r record; v_revoked int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise notice 'Role `authenticated` does not exist here; nothing to revoke.';
    return;
  end if;

  for r in
    select c.relname as table_name
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join tmp_txn t on t.table_name = c.relname
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'mfin' and a.privilege_type = 'DELETE' and g.rolname = 'authenticated'
    order by c.relname
  loop
    -- ⚠️ Recorded BEFORE it is removed, and `on conflict do nothing` so a second
    --    apply cannot lose the first apply's record.
    insert into app_audit.acl_restore_point
      (migration, table_name, grantee, privilege, change)
    values ('20260913200000_mfin_transaction_rls', r.table_name, 'authenticated', 'DELETE', 'REVOKED')
    on conflict (migration, table_name, grantee, privilege) do nothing;

    execute format('revoke delete on mfin.%I from authenticated', r.table_name);
    v_revoked := v_revoked + 1;
    raise notice 'REVOKED delete on % from authenticated (recorded for rollback)', r.table_name;
  end loop;

  if v_revoked = 0 then
    raise notice 'No `authenticated` DELETE grant existed on any of the eight; nothing revoked, nothing recorded.';
  end if;
end $$;

-- ============================================================================
-- PART 9 -- Closing assertions. Inside the transaction, so a violation rolls back.
-- ============================================================================
do $$
declare v_detail text; v_count int;
begin
  -- No unconditional policy anywhere this file touched.
  select string_agg(tablename || '.' || policyname, ', ') into v_detail
  from pg_policies p join tmp_txn t on t.table_name = p.tablename
  where p.schemaname = 'mfin' and (p.qual = 'true' or p.with_check = 'true');
  if v_detail is not null then
    raise exception 'FAIL: unconditional policy/policies: %. Nothing has been committed.', v_detail;
  end if;

  -- ⚠️ No DELETE policy, and no FOR ALL policy — a `for all` grants delete too,
  --    and checking only the literal 'DELETE' would miss it entirely.
  select string_agg(tablename || '.' || policyname || ' (' || cmd || ')', ', ') into v_detail
  from pg_policies p join tmp_txn t on t.table_name = p.tablename
  where p.schemaname = 'mfin' and p.cmd in ('DELETE', 'ALL');
  if v_detail is not null then
    raise exception 'FAIL: a DELETE-capable policy exists on a transaction table: %. Nothing has been committed.', v_detail;
  end if;

  -- `authenticated` holds no DELETE on any of the eight.
  select string_agg(c.relname, ', ' order by c.relname) into v_detail
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  join tmp_txn t on t.table_name = c.relname
  cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname = 'mfin' and a.privilege_type = 'DELETE' and g.rolname = 'authenticated';
  if v_detail is not null then
    raise exception 'FAIL: `authenticated` still holds DELETE on %. Nothing has been committed.', v_detail;
  end if;

  -- Stage 1's work is untouched: customer/vendor keep their 8 policies.
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin' and tablename in ('customer', 'vendor');
  if v_count < 8 then
    raise exception 'FAIL: customer/vendor hold only % policies; 20260911133000 created 8. Nothing has been committed.', v_count;
  end if;

  -- ⚠️ The ledger stays shut. Giving ar_invoice a read policy unblocks no report:
  --    a report is computed from the ledger, and the ledger has no policy at all.
  select string_agg(distinct tablename, ', ') into v_detail
  from pg_policies
  where schemaname = 'mfin'
    and tablename in ('journal_entry','journal_entry_line','posting_batch','account_period_balance');
  if v_detail is not null then
    raise exception 'FAIL: a ledger table has acquired a policy (%). Stage 2A does not touch the ledger. Nothing has been committed.', v_detail;
  end if;

  raise notice 'Assertions passed: no unconditional policy, no DELETE policy, no authenticated DELETE grant, Stage 1 intact, ledger untouched.';
end $$;

do $$
declare r record; v_total int;
begin
  raise notice '--- MFIN transaction RLS, as committed ---';
  for r in
    select p.tablename, count(*) as policies, string_agg(p.cmd, '/' order by p.cmd) as actions
    from pg_policies p join tmp_txn t on t.table_name = p.tablename
    where p.schemaname = 'mfin' and p.policyname like 'mfin_%'
    group by p.tablename order by p.tablename
  loop
    raise notice '  % % [%]', rpad(r.tablename, 22), r.policies, r.actions;
  end loop;
  select count(*) into v_total from pg_policies p join tmp_txn t on t.table_name = p.tablename
  where p.schemaname = 'mfin' and p.policyname like 'mfin_%';
  raise notice '--- % policies over 8 tables: 4 direct, 2 parent-owned, 2 dual-path. SELECT/INSERT/UPDATE only. ---', v_total;
  raise notice 'MFIN_MI_PAYMENT and MFIN_MO_RECEIPT are mapped to NOTHING: the schema has no table for either concept, and those two pages stay not-connected.';
  raise notice 'Still blocked and untouched: posting, journals, invoice numbering, status transitions, void/cancel/reversal, allocation limits, paid/outstanding recalculation, reconciliation, GL and reports.';
end $$;

commit;

notify pgrst, 'reload schema';
