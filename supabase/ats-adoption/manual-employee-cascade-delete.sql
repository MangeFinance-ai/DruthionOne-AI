-- ⚠️ MANUAL, BACKEND-ONLY SCRIPT. NOT A MIGRATION. NOT APPLIED. NOT A PRODUCT FEATURE.
-- Run by hand in the Supabase SQL Editor, under your own judgment, after reading PART 1's output.
--
-- ============================================================================================
-- WHY THIS IS SHAPED THE WAY IT IS
-- ============================================================================================
-- I do not have live database access in this session, so I cannot read the actual schema and
-- hand you a table list — a guessed list is worse than no list, because it creates false
-- confidence and silently leaves rows behind (or, if I guess a table that doesn't exist, just
-- errors uselessly). This script instead asks POSTGRES ITSELF what references
-- wfo.wfo_employee, recursively (a table that references a table that references the employee
-- counts too), and only acts on what it actually finds.
--
-- ⚠️ EVERYTHING BELOW TARGETS ONE EMPLOYEE_ID. Fill in :employee_id (a uuid) before running
--    anything. If you don't know it, PART 0 helps you find it by employee number, name or email.
--
-- ⚠️ RUN PART 1 FIRST, ALONE, AND READ ITS OUTPUT. It is read-only. It tells you exactly which
--    tables and how many rows this employee touches before you delete anything. If anything in
--    that list surprises you (timesheet history, payroll, approvals you did not expect to lose),
--    STOP — this is the point to reconsider, not after PART 2 has run.
--
-- ⚠️ PART 2 IS WRAPPED IN A TRANSACTION THAT IS NEITHER COMMITTED NOR ROLLED BACK FOR YOU.
--    It ends with neither `commit;` nor `rollback;` on purpose — run everything up to that line,
--    look at the row counts it prints, and only then type `commit;` or `rollback;` yourself.
--
-- ⚠️ WHAT THIS DELIBERATELY DOES NOT TOUCH:
--    - admin.user_organization / admin.user_role (the employee's platform LOGIN and access
--      grants, keyed by auth_user_id, not employee_id). Deleting those is a separate decision —
--      see PART 3, commented out, run only if you also want to remove their platform access.
--    - auth.users (their Supabase Auth account). This is NOT a table you DELETE FROM directly in
--      most Supabase setups — it needs the Auth Admin API (`supabase.auth.admin.deleteUser`), not
--      raw SQL, and doing it wrong can leave the project's auth schema inconsistent. See the note
--      at the end of PART 3 before you go anywhere near this.
--    - Anything NOT reachable from wfo.wfo_employee by a foreign key the catalog can see. A
--      column that stores an employee_id WITHOUT a declared foreign key (loose coupling,
--      sometimes deliberate) will not show up here. PART 1's output is only as complete as the
--      schema's own constraints.

-- ============================================================================================
-- PART 0 — Find the employee_id, if you don't already have it.
-- ============================================================================================
select employee_id, employee_number, first_name, last_name, organization_id, employment_status
from wfo.wfo_employee
where employee_number = 'EMP-XXXX'  -- or: where lower(first_name || ' ' || last_name) like '%jane%'
;

-- Paste the employee_id you found above here, then run everything below with it substituted —
-- this script uses a literal placeholder, not psql's \set, so it works unmodified in the
-- Supabase SQL Editor too.
--   REPLACE EVERY  '00000000-0000-0000-0000-000000000000'  BELOW WITH THE REAL EMPLOYEE_ID.

-- ============================================================================================
-- PART 1 — READ-ONLY. Discover every table (recursively) with a FK into wfo.wfo_employee, and
-- how many rows for THIS employee each one holds. Run this alone first.
-- ============================================================================================
with recursive fk_graph as (
  -- Base case: tables with a direct FK column into wfo.wfo_employee(employee_id).
  select
    con.conrelid::regclass::text as referencing_table,
    att.attname                  as referencing_column,
    'wfo.wfo_employee'::text     as referenced_table,
    1                            as depth
  from pg_constraint con
  join pg_attribute att
    on att.attrelid = con.conrelid and att.attnum = any(con.conkey)
  where con.contype = 'f'
    and con.confrelid = 'wfo.wfo_employee'::regclass

  union all

  -- Recursive case: a table with a FK into a table we already found, PROVIDED that table's own
  -- row for this employee would itself be deleted (i.e. it is already in the graph). Capped at
  -- depth 6 as a safety valve against an unexpectedly deep or cyclic graph.
  select
    con.conrelid::regclass::text,
    att.attname,
    fk_graph.referencing_table,
    fk_graph.depth + 1
  from pg_constraint con
  join pg_attribute att
    on att.attrelid = con.conrelid and att.attnum = any(con.conkey)
  join fk_graph
    on con.confrelid = fk_graph.referencing_table::regclass
  where con.contype = 'f'
    and fk_graph.depth < 6
)
select distinct referencing_table, referencing_column, referenced_table, depth
from fk_graph
order by depth, referencing_table;

-- ⚠️ Read the result above BEFORE going further. For each row in it, this counts how many of
--    THAT table's rows actually belong to the one employee (depth-1 rows only — the direct FKs.
--    A deeper table's count depends on which depth-1 rows survive, so it is shown as "up to").
--    Run this as a second read-only step, after reviewing the shape above:
--
--      select 'wfo_assignment' as referencing_table, count(*) from wfo.wfo_assignment
--        where employee_id = '00000000-0000-0000-0000-000000000000'
--      -- repeat one such select per depth-1 table PART 1 printed, substituting its own
--      -- referencing_column name (not every table necessarily calls it employee_id).

-- ============================================================================================
-- PART 2 — THE DELETE. Transactional. Deletes depth-first (deepest tables first, the employee
-- row itself last) so no foreign key is ever violated mid-script. Does NOT commit.
-- ============================================================================================
begin;

do $$
declare
  v_employee_id uuid := '00000000-0000-0000-0000-000000000000';  -- ⚠️ REPLACE THIS
  v_row         record;
  v_deleted     integer;
  v_total       integer := 0;
begin
  if v_employee_id = '00000000-0000-0000-0000-000000000000' then
    raise exception 'Replace the placeholder employee_id before running this.';
  end if;
  if not exists (select 1 from wfo.wfo_employee where employee_id = v_employee_id) then
    raise exception 'No employee with id % exists.', v_employee_id;
  end if;

  -- Walk the same recursive FK graph as PART 1, but ordered DEEPEST FIRST (so a table that
  -- depends on another already-visited table is cleared before its parent), and DELETE from
  -- each one for this employee.
  for v_row in
    with recursive fk_graph as (
      select
        con.conrelid::regclass::text as referencing_table,
        att.attname                  as referencing_column,
        'wfo.wfo_employee'::text     as referenced_table,
        1                            as depth
      from pg_constraint con
      join pg_attribute att
        on att.attrelid = con.conrelid and att.attnum = any(con.conkey)
      where con.contype = 'f' and con.confrelid = 'wfo.wfo_employee'::regclass

      union all

      select
        con.conrelid::regclass::text,
        att.attname,
        fk_graph.referencing_table,
        fk_graph.depth + 1
      from pg_constraint con
      join pg_attribute att
        on att.attrelid = con.conrelid and att.attnum = any(con.conkey)
      join fk_graph on con.confrelid = fk_graph.referencing_table::regclass
      where con.contype = 'f' and fk_graph.depth < 6
    )
    select distinct referencing_table, referencing_column, max(depth) as max_depth
    from fk_graph
    group by referencing_table, referencing_column
    order by max_depth desc
  loop
    -- A depth-1 table filters directly by employee_id. A deeper table's rows were only found
    -- because they point at a depth-1 (or shallower) row for this employee — but DELETE here
    -- still has to express that as a real WHERE, which a generic loop cannot safely improvise
    -- per table (the join path differs per table). This loop therefore handles ONLY the direct
    -- (depth-1) case automatically; anything deeper prints a notice instead of guessing a query,
    -- so you write that one deletion by hand with the actual join PART 1 showed you.
    if v_row.referencing_table !~ '^wfo\.' or not exists (
      select 1 from pg_constraint con
      where con.conrelid = v_row.referencing_table::regclass
        and con.contype = 'f'
        and con.confrelid = 'wfo.wfo_employee'::regclass
    ) then
      raise notice 'SKIPPED (not a direct employee reference — handle by hand): % . %', v_row.referencing_table, v_row.referencing_column;
      continue;
    end if;

    execute format('delete from %s where %I = $1', v_row.referencing_table, v_row.referencing_column)
      using v_employee_id;
    get diagnostics v_deleted = row_count;
    v_total := v_total + v_deleted;
    raise notice 'Deleted % row(s) from %', v_deleted, v_row.referencing_table;
  end loop;

  delete from wfo.wfo_employee where employee_id = v_employee_id;
  raise notice 'Deleted the employee row itself. Total dependent rows removed: %.', v_total;
end $$;

-- ⚠️ STOP HERE. Review every NOTICE above. If anything was SKIPPED, that table needs its own
--    hand-written DELETE before you commit — look at PART 1's `depth` column for what it joins
--    through. Only once you are satisfied:
--
--      commit;
--
--    or, to undo everything this transaction did:
--
--      rollback;

-- ============================================================================================
-- PART 3 — OPTIONAL, SEPARATE DECISION. The employee's platform login and access, not their
-- WFO record. Commented out — uncomment and fill in only if you also want this gone.
-- ============================================================================================
-- begin;
-- -- Find the auth_user_id first (the employee row is already deleted by PART 2, so read it from
-- -- the employee BEFORE running PART 2 if you want both in one sitting, or from
-- -- admin.user_organization by whatever identifies this person otherwise).
-- -- delete from admin.user_role where auth_user_id = '...';
-- -- delete from admin.user_organization where auth_user_id = '...';
-- commit; -- or rollback;
--
-- ⚠️ auth.users ITSELF IS NOT DELETED BY RAW SQL HERE, DELIBERATELY. Supabase's Auth schema is
--    managed by GoTrue, not by this project's migrations, and a direct `delete from auth.users`
--    can leave Auth-side state (sessions, identities, refresh tokens) inconsistent depending on
--    your project's configuration. The supported way to remove the login itself is the Auth
--    Admin API: `supabase.auth.admin.deleteUser(authUserId)`, called with the service-role key,
--    from a trusted server context (an Edge Function, or a one-off script) — never from the
--    browser client. If you want this employee's login gone too, say so and I can write that as
--    a small script, separately from this file.
