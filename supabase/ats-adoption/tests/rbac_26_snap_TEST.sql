select public.t('running file 26 twice leaves exactly six guards', (select count(*) from pg_trigger where tgname like 'trg\_org\_admin\_lock\_%' and not tgisinternal) = 6);
