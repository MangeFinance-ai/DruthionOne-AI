-- =====================================================================
-- DRUTHION ONE: FULL TENANT CLEANUP  (v2: works on Supabase, no superuser needed)
-- Keeps: ONE organization (root), the listed admin login(s), and all
--        global seed/reference data (rows with no organization).
-- Removes: every other organization's data (all schemas) and every other login.
--
-- Reviewed read-only against the live project (ftvphmlllttgtpmmgzvp) on
-- 2026-10-18, by Claude, before this copy was saved. Findings:
--   * admin@druthion.com exists, belongs to organization 2, and holds an
--     admin role -- the script's own guard (lines ~127-140) will pass.
--   * admin.themes (2 rows, organization_id null) and
--     admin.organization_theme_settings (1 row, organization_id = 2) need
--     nothing added: themes are already correctly scoped and already in
--     place for org 2.
--   * org 2 currently has exactly 2 wfo_employee rows, both tied to a
--     login -- the existing "login not kept" predicate already removes
--     whichever of those isn't admin@druthion.com's own record. (Note for
--     later: an org-2 employee row with NO login attached would survive
--     this script untouched, since neither the "wrong org" nor "wrong
--     login" predicate would fire on it. Not an issue for today's data.)
--   * No table outside the five scanned schemas (admin, mfin, wfo,
--     app_audit, public) has an organization_id column -- schema coverage
--     is complete; nothing would be silently missed.
--
-- The only change from the uploaded copy: v_commit below is reset to
-- false. The uploaded copy had it already set to true (no dry run). This
-- script's own instructions are to run with false first, read the preview
-- error it raises, and only then flip to true -- that first pass never
-- happened, so this copy restores it.
--
-- NOT RUN by any Claude session, in either mode. Read-only review only.
-- The owner runs both passes themselves in the Supabase SQL Editor, per
-- docs/wfo-specs/WFO-RULES.md ("Never change the live database").
--
-- HOW TO RUN
--   1. Run as-is. v_commit is false: it does the whole job, checks itself,
--      then STOPS WITH AN ERROR listing what it would remove. Nothing is changed.
--      That error text is your preview.
--   2. If the list is right, change v_commit to true and run again.
--
-- One atomic block: any failure undoes everything (including trigger changes).
-- IRREVERSIBLE once committed. Take a Supabase backup first.
--
-- How it works (no replica mode):
--   * builds, per table, a "doomed rows" test: row belongs to another org, or to a
--     login being removed, or to a parent row that is doomed (through required FKs)
--   * temporarily disables user triggers (ledger/audit guards), re-enables at the end
--   * nulls optional references that point at doomed rows
--   * deletes doomed rows repeatedly, skipping tables the database refuses until
--     their children are gone, until nothing is left
--   * removes the other logins from auth.users (auth cascades to its own tables)
-- =====================================================================

create temp table if not exists _cleanup_log (seq serial, step text, detail text, n bigint);
truncate _cleanup_log;

create temp table if not exists _cl_pred (rel oid primary key, sch text, tbl text, pred text);
truncate _cl_pred;

-- Builds the "this row is doomed" SQL test for a table (recursive through required FKs).
create or replace function pg_temp.cl_pred(p_rel oid, p_alias text, p_depth int, p_path oid[],
                                           p_org bigint, p_users text)
returns text language plpgsql as $f$
declare
  parts  text[] := '{}';
  r      record;
  sub    text;
  v_join text;
  v_has_org boolean;
begin
  select exists (select 1 from pg_attribute a
                 where a.attrelid = p_rel and a.attname = 'organization_id'
                   and a.attnum > 0 and not a.attisdropped)
    into v_has_org;

  if v_has_org then
    parts := parts || format('(%s.organization_id is not null and %s.organization_id <> %s)',
                             p_alias, p_alias, p_org);
  end if;

  for r in select a.attname from pg_attribute a
           where a.attrelid = p_rel and a.attname in ('auth_user_id','target_auth_user_id')
             and a.attnum > 0 and not a.attisdropped
  loop
    parts := parts || format('(%s.%I is not null and %s.%I <> all(%L::uuid[]))',
                             p_alias, r.attname, p_alias, r.attname, p_users);
  end loop;

  if p_depth < 6 then
    for r in
      select con.confrelid, con.conkey, con.confkey, con.conrelid
      from pg_constraint con
      where con.contype = 'f' and con.conrelid = p_rel
        and con.confrelid <> p_rel
        and con.confrelid <> 'auth.users'::regclass
        and not (con.confrelid = any (p_path))
        -- only REQUIRED parents (every FK column NOT NULL) make this row doomed
        and not exists (select 1 from unnest(con.conkey) k
                        join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k
                        where not a.attnotnull)
        -- a table that carries its own organization_id does not need the org parent test
        and not (v_has_org and con.confrelid = 'admin.organization'::regclass)
    loop
      sub := pg_temp.cl_pred(r.confrelid, 'p'||p_depth, p_depth + 1, p_path || p_rel, p_org, p_users);
      if sub is not null then
        select string_agg(format('p%s.%I = %s.%I', p_depth, pa.attname, p_alias, ca.attname), ' and ')
          into v_join
        from generate_subscripts(r.conkey, 1) i
        join pg_attribute ca on ca.attrelid = r.conrelid and ca.attnum = r.conkey[i]
        join pg_attribute pa on pa.attrelid = r.confrelid and pa.attnum = r.confkey[i];
        parts := parts || format('exists (select 1 from %s p%s where %s and (%s))',
                                 r.confrelid::regclass, p_depth, v_join, sub);
      end if;
    end loop;
  end if;

  if cardinality(parts) = 0 then return null; end if;
  return array_to_string(parts, ' or ');
end
$f$;

do $cleanup$
declare
  -- ===================== EDIT THESE THREE LINES =====================
  v_keep_org    constant bigint  := 2;                            -- DRUTHI-ROOT
  v_keep_emails constant text[]  := array['admin@druthion.com'];  -- logins to KEEP
  v_commit      constant boolean := false;                        -- false = dry run
  -- ==================================================================

  v_schemas    constant text[] := array['admin','mfin','wfo','app_audit','public'];
  v_keep_users uuid[];
  v_users_lit  text;
  r            record;
  k            uuid;
  n            bigint;
  cnt          bigint;
  v_pass       int;
  v_progress   boolean;
  v_stuck      text;
  v_sql        text;
  v_msg        text;
  v_left       bigint;
  v_trigs      text[] := '{}';
  t_item       text;
begin
  -- ---------- guards ----------
  if not exists (select 1 from admin.organization where organization_id = v_keep_org) then
    raise exception 'Keep-organization % does not exist.', v_keep_org;
  end if;

  select array_agg(u.id) into v_keep_users
  from auth.users u
  where lower(u.email) = any (select lower(x) from unnest(v_keep_emails) x);

  if v_keep_users is null or cardinality(v_keep_users) <> cardinality(v_keep_emails) then
    raise exception 'Not every keep_email was found in auth.users. Found % of %.',
      coalesce(cardinality(v_keep_users), 0), cardinality(v_keep_emails);
  end if;

  foreach k in array v_keep_users loop
    if not exists (select 1 from admin.user_organization uo
                   where uo.auth_user_id = k and uo.organization_id = v_keep_org) then
      raise exception 'Kept login % is not a member of the kept organization.', k;
    end if;
    if not admin.fn_user_holds_admin_role(k) then
      raise exception 'Kept login % does not hold an administrator role. Refusing to continue.', k;
    end if;
  end loop;

  v_users_lit := array_to_string(v_keep_users, ',');
  v_users_lit := '{' || v_users_lit || '}';

  -- ---------- 0. doomed-row test per table ----------
  insert into _cl_pred (rel, sch, tbl, pred)
  select c.oid, ns.nspname, c.relname,
         pg_temp.cl_pred(c.oid, 'd', 0, '{}', v_keep_org, v_users_lit)
  from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
  where c.relkind in ('r','p') and ns.nspname = any (v_schemas)
    and not (ns.nspname = 'admin' and c.relname = 'organization_deletion_manifest'); -- keep deletion history
  delete from _cl_pred where pred is null;

  -- ---------- 1. switch off user triggers (ledger / audit / guard triggers) ----------
  for r in
    select c.oid::regclass::text rel, t.tgname
    from pg_trigger t join pg_class c on c.oid = t.tgrelid
    join pg_namespace ns on ns.oid = c.relnamespace
    where not t.tgisinternal and t.tgenabled = 'O' and ns.nspname = any (v_schemas)
      and c.relkind in ('r','p')
  loop
    execute format('alter table %s disable trigger %I', r.rel, r.tgname);
    v_trigs := v_trigs || (r.rel || '|' || r.tgname);
  end loop;

  -- ---------- 2. null optional references that point at doomed rows ----------
  for r in
    select con.oid, con.conrelid, con.confrelid, con.conkey, con.confkey,
           con.conrelid::regclass::text child_rel,
           (select array_agg(a.attname order by q.ord)
              from unnest(con.conkey) with ordinality q(attnum, ord)
              join pg_attribute a on a.attrelid = con.conrelid and a.attnum = q.attnum
             where not a.attnotnull) nullable_cols
    from pg_constraint con
    join pg_class cc on cc.oid = con.conrelid
    join pg_namespace cn on cn.oid = cc.relnamespace
    where con.contype = 'f' and cn.nspname = any (v_schemas) and cc.relkind in ('r','p')
      and con.confrelid <> 'auth.users'::regclass
      and exists (select 1 from _cl_pred pp where pp.rel = con.confrelid)
      and exists (select 1 from unnest(con.conkey) k2
                  join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k2
                  where not a.attnotnull)
  loop
    declare
      v_ppred text;
      v_join  text;
      v_nn    text;
      v_set   text;
      v_cpred text;
      v_cyc   boolean;
      v_surv  text := '';
    begin
      select pred into v_ppred from _cl_pred where rel = r.confrelid;
      -- rebuild the parent's test against alias 'q' for this FK
      v_ppred := pg_temp.cl_pred(r.confrelid, 'q', 0, '{}', v_keep_org, v_users_lit);
      select string_agg(format('q.%I = c.%I', pa.attname, ca.attname), ' and ') into v_join
      from generate_subscripts(r.conkey, 1) i
      join pg_attribute ca on ca.attrelid = r.conrelid and ca.attnum = r.conkey[i]
      join pg_attribute pa on pa.attrelid = r.confrelid and pa.attnum = r.confkey[i];
      select string_agg(format('c.%I is not null', ca.attname), ' and ') into v_nn
      from unnest(r.conkey) k3 join pg_attribute ca on ca.attrelid = r.conrelid and ca.attnum = k3;
      select string_agg(format('%I = null', x), ', ') into v_set from unnest(r.nullable_cols) x;
      -- Surviving rows: null every optional link to a doomed row.
      -- Doomed rows (they get deleted later): null only links that do NOT define them as doomed
      -- (never organization_id / login columns), which breaks delete cycles like department <-> manager.
      v_cpred := null;
      if exists (select 1 from _cl_pred where rel = r.conrelid) then
        v_cpred := pg_temp.cl_pred(r.conrelid, 'c', 0, '{}', v_keep_org, v_users_lit);
      end if;
      select string_agg(format('%I = null', x), ', ') into v_set
        from unnest(r.nullable_cols) x
       where (v_cpred is null or x not in ('organization_id','auth_user_id','target_auth_user_id'))
         -- org hierarchy: NO ACTION FK, so one DELETE removes the whole tree; nulling would make
         -- doomed orgs roots and trip uq_organization_root_display_order
         and not (r.child_rel = 'admin.organization' and x = 'parent_organization_id');
      -- doomed child: only worth nulling if the FK sits on a delete cycle (parent can reach child again)
      if v_cpred is not null then
        with recursive walk(rel) as (
          select r.confrelid
          union
          select f.confrelid from pg_constraint f join walk w on f.conrelid = w.rel where f.contype = 'f'
        )
        select exists (select 1 from walk where rel = r.conrelid) into v_cyc;
        if not v_cyc then v_surv := format(' and not coalesce((%s), false)', v_cpred); end if;
      end if;
      if v_set is null then continue; end if;
      v_sql := format('update %s c set %s where %s and exists (select 1 from %s q where %s and (%s))',
                      r.child_rel, v_set, v_nn, r.confrelid::regclass, v_join, v_ppred) || v_surv;
      begin
        execute v_sql;
      exception when check_violation or not_null_violation then
        continue;  -- those rows are deleted later anyway
      end;
      get diagnostics n = row_count;
      if n > 0 then
        insert into _cleanup_log(step, detail, n)
        values ('1 nulled refs', r.child_rel||' ('||array_to_string(r.nullable_cols, ',')||') -> '||r.confrelid::regclass, n);
      end if;
    end;
  end loop;

  -- ---------- 3. delete doomed rows (retry until nothing is left) ----------
  for v_pass in 1..60 loop
    v_progress := false;
    v_stuck := '';
    cnt := 0;
    for r in select rel, sch, tbl, pred from _cl_pred order by sch, tbl loop
      execute format('select count(*) from %I.%I d where %s', r.sch, r.tbl, r.pred) into n;
      if n = 0 then continue; end if;
      cnt := cnt + n;
      begin
        execute format('delete from %I.%I d where %s', r.sch, r.tbl, r.pred);
        get diagnostics n = row_count;
        if n > 0 then
          v_progress := true;
          insert into _cleanup_log(step, detail, n) values ('2 deleted', r.sch||'.'||r.tbl, n);
        end if;
      exception when foreign_key_violation or restrict_violation then
        v_stuck := v_stuck || E'\n  ' || r.sch || '.' || r.tbl || ': ' || sqlerrm;
      end;
    end loop;
    exit when cnt = 0;
    if not v_progress then
      raise exception E'Stuck: doomed rows remain that the database will not delete. A kept row still references them:%', v_stuck;
    end if;
    if v_pass = 60 then raise exception 'Delete did not settle after 60 passes.'; end if;
  end loop;

  -- ---------- 4. references to logins being removed ----------
  for r in
    select con.conrelid::regclass::text child_rel, a.attname col, a.attnotnull nn
    from pg_constraint con
    join pg_class cc on cc.oid = con.conrelid
    join pg_namespace cn on cn.oid = cc.relnamespace
    join pg_attribute a on a.attrelid = con.conrelid and a.attnum = con.conkey[1]
    where con.contype = 'f' and con.confrelid = 'auth.users'::regclass
      and cardinality(con.conkey) = 1 and cn.nspname = any (v_schemas) and cc.relkind in ('r','p')
  loop
    if r.nn then
      execute format('select count(*) from %s where %I <> all($1)', r.child_rel, r.col) into n using v_keep_users;
      if n > 0 then
        raise exception 'Required reference to a removed login: % rows in %.% (NOT NULL). Add that table to the cleanup first.', n, r.child_rel, r.col;
      end if;
    else
      execute format('update %s set %I = null where %I is not null and %I <> all($1)',
                     r.child_rel, r.col, r.col, r.col) using v_keep_users;
      get diagnostics n = row_count;
      if n > 0 then
        insert into _cleanup_log(step, detail, n) values ('3 nulled login refs', r.child_rel||'.'||r.col, n);
      end if;
    end if;
  end loop;

  delete from auth.users where id <> all (v_keep_users);
  get diagnostics n = row_count;
  insert into _cleanup_log(step, detail, n) values ('4 auth', 'auth.users (auth tables cascade)', n);

  -- ---------- 5. kept login lands on the kept organization ----------
  update admin.user_context
     set active_organization_id = v_keep_org, active_application_id = null
   where active_organization_id is distinct from v_keep_org;
  get diagnostics n = row_count;
  if n > 0 then
    insert into _cleanup_log(step, detail, n) values ('5 context', 'admin.user_context reset to root', n);
  end if;

  -- ---------- 6. switch the triggers back on ----------
  foreach t_item in array v_trigs loop
    execute format('alter table %s enable trigger %I', split_part(t_item, '|', 1), split_part(t_item, '|', 2));
  end loop;

  -- ---------- 7. self-check (any failure rolls everything back) ----------
  if (select count(*) from admin.organization) <> 1 then
    raise exception 'Verify failed: % organizations remain, expected 1.', (select count(*) from admin.organization);
  end if;
  if (select count(*) from auth.users) <> cardinality(v_keep_users) then
    raise exception 'Verify failed: % logins remain, expected %.', (select count(*) from auth.users), cardinality(v_keep_users);
  end if;
  for r in select sch, tbl, pred from _cl_pred loop
    execute format('select count(*) from %I.%I d where %s', r.sch, r.tbl, r.pred) into v_left;
    if v_left > 0 then
      raise exception 'Verify failed: %.% still has % doomed rows.', r.sch, r.tbl, v_left;
    end if;
  end loop;
  if exists (select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid
             join pg_namespace ns on ns.oid = c.relnamespace
             where not t.tgisinternal and t.tgenabled = 'D' and ns.nspname = any (v_schemas)) then
    raise exception 'Verify failed: a trigger is still disabled.';
  end if;

  select string_agg(format('%-14s %-78s %s', l.step, l.detail, l.n), E'\n' order by l.seq)
    into v_msg from _cleanup_log l;

  if not v_commit then
    raise exception E'DRY RUN OK. NOTHING WAS CHANGED.\nKeeping org % and logins %.\nWould change:\n%\n\nTo run for real, set v_commit to true.',
      v_keep_org, v_keep_emails, coalesce(v_msg, '(nothing)');
  end if;

  raise notice 'CLEANUP COMMITTED. Kept org %, logins %.', v_keep_org, v_keep_emails;
end
$cleanup$;

-- Shows the log after a real (committed) run. A dry run stops with an error above instead.
select seq, step, detail, n from _cleanup_log order by seq;
