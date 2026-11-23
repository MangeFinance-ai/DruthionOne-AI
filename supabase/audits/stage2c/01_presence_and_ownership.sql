-- Stage 2C audit 01 -- which of the candidate tables actually exist, who owns
-- them, and what their RLS posture is.
--
-- READ-ONLY. Creates nothing, changes nothing.
-- ONE result set. Supabase SQL Editor returns only the last one, so every file
-- in this pack ends with exactly one SELECT.
--
-- Run every file in this folder and paste each result back.
with candidates(candidate) as (
  values ('payment'), ('payment_allocation'), ('receipt'), ('receipt_allocation'),
         ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line'),
         ('legal_entity'), ('customer'), ('vendor'), ('currency'), ('accounting_book'),
         ('document_sequence'), ('journal_entry'), ('posting_batch')
)
select
  c.candidate                                   as table_name,
  case when cl.oid is null then 'ABSENT' else 'present' end as presence,
  pg_get_userbyid(cl.relowner)                  as owner,
  cl.relrowsecurity                             as rls_enabled,
  cl.relforcerowsecurity                        as rls_forced,
  case cl.relkind when 'r' then 'table' when 'v' then 'view'
       when 'm' then 'matview' when 'p' then 'partitioned' else cl.relkind::text end as kind,
  cl.reltuples::bigint                          as planner_row_estimate
from candidates c
left join pg_class cl
  on cl.relname = c.candidate
 and cl.relnamespace = (select oid from pg_namespace where nspname = 'druthion_test')
order by
  case when cl.oid is null then 0 else 1 end,
  c.candidate;
