-- Synthetic in-place rewrite fixture for scripts/mfin-prod-state-query.mjs's own test.
-- Patches public.fn_psq_rewrite_target() (created by ../applied_fixture_PROPOSED.sql) in
-- place, using the same pg_temp.*_rewrite(...) + pinned "if v <> '<md5>'" idiom the real
-- in-place rewrite migrations use (e.g. mfin_c16_2_01_org_today_PROPOSED.sql). The before
-- and after md5 values here are md5(prosrc) of the function's body text, verbatim, computed
-- the same way scripts/mfin-prod-state-query.mjs computes them for a plain CREATE.

create or replace function pg_temp.psq_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

do $$
declare v text;
begin
  v := pg_temp.psq_rewrite('public.fn_psq_rewrite_target()'::regprocedure, '7f9cd813dc84461c10bfa8e49452a18e', jsonb_build_array(
    jsonb_build_object('old', 'VALUE_A', 'new', 'VALUE_B', 'count', 1)), 'PSQ');
  if v <> '574de4c9a95d7372377c1895fa3f37ed' then
    raise exception 'PSQ: fn_psq_rewrite_target came out as %, not the expected body.', v;
  end if;
end $$;

drop function pg_temp.psq_rewrite(regprocedure, text, jsonb, text);
