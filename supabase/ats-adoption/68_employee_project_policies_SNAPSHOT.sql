-- READ-ONLY SNAPSHOT for file 68. Run BEFORE applying. Expected: four policies, each text naming WFO_HR_EMPLOYEE only.
select policyname, cmd, qual, with_check from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' order by policyname;
