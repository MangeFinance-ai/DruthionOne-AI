-- 77_access_snapshot_application_logo_PROPOSED_rollback.sql
-- Exact inverse of 77: removes the one inserted key. Refuses unless the live function is the post-77 definition
-- (md5 efdda97a...), and refuses unless the result is the pre-77 definition (md5 f6066a1d...). Run it before any later change to the function.
begin;

do $m$
declare
  c_fn     constant regprocedure := 'admin.fn_current_identity_and_access(bigint)'::regprocedure;
  c_before constant text := 'f6066a1dae961e7c7279001ccad436dd';
  c_after  constant text := 'efdda97aa8f8132f0dfe19e9cf16549f';
  c_anchor constant text := '''route'', a.route, ''display_order'', a.display_order, ''is_navigable'', coalesce(a.is_navigable, true),';
  c_key    constant text := ' ''logo_path'', a.logo_path,';
  v_def    text;
  v_old    text;
begin
  v_def := pg_get_functiondef(c_fn);
  if md5(v_def) <> c_after then
    raise exception '77 rollback: the live function is not the post-77 definition (md5 %). Something changed it after 77; review by hand.', md5(v_def) using errcode = '55000';
  end if;
  if (length(v_def) - length(replace(v_def, c_anchor || c_key, ''))) / length(c_anchor || c_key) <> 1 then
    raise exception '77 rollback: the inserted key does not occur exactly once.' using errcode = '55000';
  end if;
  v_old := replace(v_def, c_anchor || c_key, c_anchor);
  if md5(v_old) <> c_before then
    raise exception '77 rollback: the restored definition does not match the pre-77 one (md5 %).', md5(v_old) using errcode = '55000';
  end if;
  execute v_old;
  if md5(pg_get_functiondef(c_fn)) <> c_before then
    raise exception '77 rollback: postcheck failed.' using errcode = '55000';
  end if;
end
$m$;

commit;
