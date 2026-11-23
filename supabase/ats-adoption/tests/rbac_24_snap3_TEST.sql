select public.t('running file 24 a second time changed nothing', public.n_rows() = (select v from public._snap_after1));
