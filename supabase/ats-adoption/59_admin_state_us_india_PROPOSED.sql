-- PROPOSED -- NOT APPLIED. Addendum item 1 (file 59): the places the tax rules and addresses refer to. Adds the 50 US states and DC, and the 28 Indian states and 8 union territories, to admin.state.
-- Records itself in supabase_migrations.schema_migrations as 20261112270000 (name admin_state_us_india). Independent of every payroll file (it only adds rows to a lookup table); apply it before file 60.
-- RULES: rows are inserted only where (country_id, state_code) is absent, so the two live rows (AZ, United States; TG, Telangana) are kept exactly as they are, and running it twice adds nothing.
-- Codes: US postal codes; India ISO 3166-2:IN codes (Dadra and Nagar Haveli and Daman and Diu is DH, as you decided; TN is Tamil Nadu in India and Tennessee in the US, told apart by country).
-- admin.state.state_id is GENERATED ALWAYS AS IDENTITY in the live table (explicit ids are refused, 428C9), so state_id is left out of the insert and the identity generates the ids; the table lock is kept. Countries are found by country_code IN and US (live ids 1 and 2); nothing is guessed.
-- Expected effect on the 11 Nov 2026 data: 2 rows exist (AZ and TG), 85 are added (50 US states and DC less AZ, plus 35 India places less TG), 87 rows afterwards (51 US, 36 India).
-- Errors: P0001 only from the preflight (named DRIFT).

begin;

do $preflight$
declare v_us bigint; v_in bigint;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112270000') then
    raise exception 'STATE_DRIFT: ledger row 20261112270000 already exists; this file is already applied. Nothing was changed.';
  end if;
  select country_id into v_us from admin.country where upper(btrim(country_code)) in ('US', 'USA') limit 1;
  select country_id into v_in from admin.country where upper(btrim(country_code)) in ('IN', 'IND') limit 1;
  if v_us is null or v_in is null then
    raise exception 'STATE_DRIFT: admin.country has no United States or India row (looked for codes US and IN). Nothing was changed.';
  end if;
end $preflight$;

lock table admin.state in share row exclusive mode;

with c as (
  select (select country_id from admin.country where upper(btrim(country_code)) in ('US', 'USA') limit 1) as us,
         (select country_id from admin.country where upper(btrim(country_code)) in ('IN', 'IND') limit 1) as ind
), src(country_key, state_code, state_name) as (
  values
    ('US', 'AL', 'Alabama'),
    ('US', 'AK', 'Alaska'),
    ('US', 'AZ', 'Arizona'),
    ('US', 'AR', 'Arkansas'),
    ('US', 'CA', 'California'),
    ('US', 'CO', 'Colorado'),
    ('US', 'CT', 'Connecticut'),
    ('US', 'DE', 'Delaware'),
    ('US', 'DC', 'District of Columbia'),
    ('US', 'FL', 'Florida'),
    ('US', 'GA', 'Georgia'),
    ('US', 'HI', 'Hawaii'),
    ('US', 'ID', 'Idaho'),
    ('US', 'IL', 'Illinois'),
    ('US', 'IN', 'Indiana'),
    ('US', 'IA', 'Iowa'),
    ('US', 'KS', 'Kansas'),
    ('US', 'KY', 'Kentucky'),
    ('US', 'LA', 'Louisiana'),
    ('US', 'ME', 'Maine'),
    ('US', 'MD', 'Maryland'),
    ('US', 'MA', 'Massachusetts'),
    ('US', 'MI', 'Michigan'),
    ('US', 'MN', 'Minnesota'),
    ('US', 'MS', 'Mississippi'),
    ('US', 'MO', 'Missouri'),
    ('US', 'MT', 'Montana'),
    ('US', 'NE', 'Nebraska'),
    ('US', 'NV', 'Nevada'),
    ('US', 'NH', 'New Hampshire'),
    ('US', 'NJ', 'New Jersey'),
    ('US', 'NM', 'New Mexico'),
    ('US', 'NY', 'New York'),
    ('US', 'NC', 'North Carolina'),
    ('US', 'ND', 'North Dakota'),
    ('US', 'OH', 'Ohio'),
    ('US', 'OK', 'Oklahoma'),
    ('US', 'OR', 'Oregon'),
    ('US', 'PA', 'Pennsylvania'),
    ('US', 'RI', 'Rhode Island'),
    ('US', 'SC', 'South Carolina'),
    ('US', 'SD', 'South Dakota'),
    ('US', 'TN', 'Tennessee'),
    ('US', 'TX', 'Texas'),
    ('US', 'UT', 'Utah'),
    ('US', 'VT', 'Vermont'),
    ('US', 'VA', 'Virginia'),
    ('US', 'WA', 'Washington'),
    ('US', 'WV', 'West Virginia'),
    ('US', 'WI', 'Wisconsin'),
    ('US', 'WY', 'Wyoming'),
    ('IN', 'AP', 'Andhra Pradesh'),
    ('IN', 'AR', 'Arunachal Pradesh'),
    ('IN', 'AS', 'Assam'),
    ('IN', 'BR', 'Bihar'),
    ('IN', 'CG', 'Chhattisgarh'),
    ('IN', 'GA', 'Goa'),
    ('IN', 'GJ', 'Gujarat'),
    ('IN', 'HR', 'Haryana'),
    ('IN', 'HP', 'Himachal Pradesh'),
    ('IN', 'JH', 'Jharkhand'),
    ('IN', 'KA', 'Karnataka'),
    ('IN', 'KL', 'Kerala'),
    ('IN', 'MP', 'Madhya Pradesh'),
    ('IN', 'MH', 'Maharashtra'),
    ('IN', 'MN', 'Manipur'),
    ('IN', 'ML', 'Meghalaya'),
    ('IN', 'MZ', 'Mizoram'),
    ('IN', 'NL', 'Nagaland'),
    ('IN', 'OD', 'Odisha'),
    ('IN', 'PB', 'Punjab'),
    ('IN', 'RJ', 'Rajasthan'),
    ('IN', 'SK', 'Sikkim'),
    ('IN', 'TN', 'Tamil Nadu'),
    ('IN', 'TG', 'Telangana'),
    ('IN', 'TR', 'Tripura'),
    ('IN', 'UP', 'Uttar Pradesh'),
    ('IN', 'UT', 'Uttarakhand'),
    ('IN', 'WB', 'West Bengal'),
    ('IN', 'AN', 'Andaman and Nicobar Islands'),
    ('IN', 'CH', 'Chandigarh'),
    ('IN', 'DH', 'Dadra and Nagar Haveli and Daman and Diu'),
    ('IN', 'DL', 'Delhi'),
    ('IN', 'JK', 'Jammu and Kashmir'),
    ('IN', 'LA', 'Ladakh'),
    ('IN', 'LD', 'Lakshadweep'),
    ('IN', 'PY', 'Puducherry'),
    ('IN', 'TG', 'Telangana')
), wanted as (
  select case s.country_key when 'US' then c.us else c.ind end as country_id, s.state_code, s.state_name
  from src s cross join c
), fresh as (
  select w.* from (select distinct on (country_id, state_code) * from wanted) w
  where not exists (select 1 from admin.state st where st.country_id = w.country_id and upper(btrim(st.state_code)) = w.state_code)
)
insert into admin.state (country_id, state_code, state_name, status)
select country_id, state_code, state_name, true from fresh order by country_id, state_code;

do $postcheck$
begin
  if (select count(*) from admin.state s join admin.country c on c.country_id = s.country_id where upper(btrim(c.country_code)) in ('US', 'USA')) < 51
     or (select count(*) from admin.state s join admin.country c on c.country_id = s.country_id where upper(btrim(c.country_code)) in ('IN', 'IND')) < 36 then
    raise exception 'STATE_POSTCHECK: fewer than 51 US or 36 India places after the insert. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112270000', 'admin_state_us_india');

commit;
