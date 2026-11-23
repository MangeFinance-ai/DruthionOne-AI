-- Stage 2C audit 20 -- ⚠️ THE ONE MONETARY SCALE STILL INFERRED, NOT CONFIRMED.
--
-- Audits 12/13 returned the header and settlement scales, and the fixtures now
-- declare them exactly:
--
--   invoice totals, paid, outstanding      numeric(19,4)   CONFIRMED
--   transaction / functional amounts       numeric(19,4)   CONFIRMED
--   allocation txn / func amounts          numeric(19,4)   CONFIRMED
--   exchange_rate                          numeric(19,9)   CONFIRMED
--
-- They did NOT return the LINE-level columns. `ar_invoice_line.line_amount`,
-- `tax_amount`, `unit_price` and `quantity` are currently declared numeric(19,4)
-- / numeric(18,4) in the fixtures on an INFERENCE: a (19,4) header fed by
-- (18,2) lines could never hold a four-decimal value, because totals are summed
-- from the STORED lines -- so the header's precision would be unreachable by
-- construction.
--
-- ⚠️ That is a coherence argument, not evidence, and one regression check rests
--    on it. If this returns scale 2 for `line_amount`, then:
--
--      · check `12c 3 x 100.3333 stores 300.9999` is asserting something
--        production cannot do, and must be corrected to match production --
--        NOT the other way round;
--      · and the real finding is that invoice headers carry four decimals their
--        own lines can never produce, which is a contract question worth
--        raising rather than a test to adjust.
--
-- READ-ONLY. ONE result set.
select
  c.table_name,
  c.column_name,
  c.data_type
    || coalesce('(' || c.numeric_precision || ',' || c.numeric_scale || ')', '')  as type_full,
  c.numeric_scale,
  c.is_nullable,
  case
    when c.numeric_scale = 4 then 'matches the fixture inference'
    when c.numeric_scale = 2 then '⚠️ SCALE 2 -- the inference is wrong; see the note at the top of this file'
    else '⚠️ unexpected scale -- report it as-is'
  end as finding
from information_schema.columns c
where c.table_schema = 'druthion_test'
  and c.table_name in ('ar_invoice_line','ap_invoice_line')
  and c.data_type = 'numeric'
order by c.table_name, c.ordinal_position;
