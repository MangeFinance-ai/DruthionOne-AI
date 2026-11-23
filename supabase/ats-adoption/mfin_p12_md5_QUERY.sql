-- P12 — READ-ONLY. The md5 of the three functions P11c / P12 change, and which body each one is. Run FIRST, before applying
-- either PROPOSED, and again after. It changes nothing.
--   expected before P11c : fn_mfin_run_report = pre-P11c
--   expected before P12  : fn_mfin_list_collections / fn_mfin_collections_summary = pre-P12 (CRLF or LF)
--   anything "UNKNOWN"   : the live body is not the one the PROPOSED was built from — do not apply; report it.
select p.oid::regprocedure as function, md5(p.prosrc) as md5,
       case when position(chr(13) in p.prosrc) > 0 then 'CRLF' else 'LF' end as line_endings,
       case md5(p.prosrc)
         when '8701a512b87cda0a27ff06916c97ddf5' then 'pre-P11c (apply P11c)'
         when '3c8be2e0ee1696e8e5e3fa81d942e4ae' then 'P11c applied'
         when 'b20e69c0a5a44c9199fbc09ff2d05313' then 'pre-P12 (apply P12)'
         when 'bfff20b198908754baaeb8e44dc9ea73' then 'pre-P12 (apply P12)'
         when '7f47244e92224c95083aae42e36a54ed' then 'P12 applied'
         when '6a5b6fb6ac692e604082e839f0279a48' then 'P12 applied'
         when '608c97a1ce7585a2e973df3ea01bfc7c' then 'pre-P12 (apply P12)'
         when 'ca935fd37776d34cf203bed0041e723b' then 'pre-P12 (apply P12)'
         when '88c93f6d333befbf9b4c80869dc91fa6' then 'P12 applied'
         when 'cc5c198e4dcf2b18a2e1ffa59512a567' then 'P12 applied'
         else 'UNKNOWN — do not apply' end as state
from pg_proc p
where p.oid in ('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, 'mfin.fn_mfin_list_collections(jsonb)'::regprocedure,
                'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure)
order by 1;
