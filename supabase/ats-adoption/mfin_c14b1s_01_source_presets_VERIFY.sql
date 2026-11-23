-- Read-only verify for mfin_c14b1s_01_source_presets_PROPOSED.sql. Selects only; run after applying.

-- 1. Presets per source system and record type (expect TALLY, QBO, QBD, NETSUITE, XERO 6 each; BILLCOM 4; all COMMUNITY).
select source_system, count(*) as presets, string_agg(import_type, ', ' order by import_type) as types,
       bool_and(confidence = 'COMMUNITY') as all_community, bool_and(status = 'ACTIVE') as all_active
from mfin.import_preset group by 1 order by 1;

-- 2. Every preset passes the shape check (expect no rows).
select preset_code, mfin.fn_mfin_import_mapping_problems(import_type, mapping, transforms) as problems
from mfin.import_preset where coalesce(cardinality(mfin.fn_mfin_import_mapping_problems(import_type, mapping, transforms)), 0) > 0;

-- 3. The transforms of each source preset, and the account-type value maps.
select preset_code, transforms - 'valueMaps' as transforms, (select count(*) from jsonb_object_keys(mapping)) as fields_mapped,
       (select count(*) from jsonb_object_keys(coalesce(transforms -> 'valueMaps' -> 'type', '{}'::jsonb))) as type_values_mapped
from mfin.import_preset where source_system <> 'GENERIC_CSV' and import_type in ('account', 'open-ar', 'opening-tb') order by 1;

-- 4. Saved mappings based on a source preset (the rollback refuses while any exist).
select p.preset_code, m.organization_id, m.mapping_name, m.status from mfin.import_mapping m join mfin.import_preset p on p.id = m.based_on_preset_id
where p.source_system <> 'GENERIC_CSV' order by 1, 2;
