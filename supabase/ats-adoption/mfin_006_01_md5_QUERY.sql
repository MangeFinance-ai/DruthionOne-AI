-- MFIN-006 Part 3 fix — READ-ONLY. The md5 of the three functions P12 / mfin_006_01 change,
-- and which state each one is in. Run before applying mfin_006_01 (after confirming P12 is
-- already applied — see supabase/ats-adoption/mfin_p12_md5_QUERY.sql), and again after.
-- It changes nothing.
--
--   expected before mfin_006_01 : fn_mfin_list_collections / fn_mfin_collections_summary
--                                  = P12's AFTER body (CRLF or LF); fn_mfin_list_expenses =
--                                  its own original body (CRLF or LF)
--   anything "UNKNOWN"          : the live body is not the one mfin_006_01 was built from —
--                                  do not apply; report it.
select p.oid::regprocedure as function, md5(p.prosrc) as md5,
       case when position(chr(13) in p.prosrc) > 0 then 'CRLF' else 'LF' end as line_endings,
       case md5(p.prosrc)
         when '6a5b6fb6ac692e604082e839f0279a48' then 'P12 applied, mfin_006_01 pending (apply mfin_006_01)'
         when '7f47244e92224c95083aae42e36a54ed' then 'P12 applied, mfin_006_01 pending (apply mfin_006_01)'
         when 'bb26adb68b7a9559d590f31aa433654f' then 'mfin_006_01 applied'
         when '5912372dba5e5f1a594f202a9af52516' then 'mfin_006_01 applied'
         when 'cc5c198e4dcf2b18a2e1ffa59512a567' then 'P12 applied, mfin_006_01 pending (apply mfin_006_01)'
         when '88c93f6d333befbf9b4c80869dc91fa6' then 'P12 applied, mfin_006_01 pending (apply mfin_006_01)'
         when 'e407b630b72341b8026a9439b7ed7f81' then 'mfin_006_01 applied'
         when '26a5b8d77ddb097028499005836a8df9' then 'mfin_006_01 applied'
         when '4a9faf767b70d01649f31b802f27db8c' then 'pre-mfin_006_01 (apply mfin_006_01)'
         when 'ed8e2f0c6df97fc4d4fae842d0af49fe' then 'pre-mfin_006_01 (apply mfin_006_01)'
         when 'bc2dc7461e37f23b165680b94ad54280' then 'mfin_006_01 applied'
         when 'f2adbc81cb5b9b5a61cd2491c3c38812' then 'mfin_006_01 applied'
         when 'bfff20b198908754baaeb8e44dc9ea73' then 'P12 NOT applied -- run P12 first, not this file'
         when 'b20e69c0a5a44c9199fbc09ff2d05313' then 'P12 NOT applied -- run P12 first, not this file'
         when 'ca935fd37776d34cf203bed0041e723b' then 'P12 NOT applied -- run P12 first, not this file'
         when '608c97a1ce7585a2e973df3ea01bfc7c' then 'P12 NOT applied -- run P12 first, not this file'
         else 'UNKNOWN — do not apply' end as state
from pg_proc p
where p.oid in ('mfin.fn_mfin_list_collections(jsonb)'::regprocedure, 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure,
                'mfin.fn_mfin_list_expenses(jsonb)'::regprocedure)
order by 1;
