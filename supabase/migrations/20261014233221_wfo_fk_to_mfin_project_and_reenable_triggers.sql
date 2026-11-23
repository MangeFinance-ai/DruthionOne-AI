
-- FK: wfo_employee_project.project_id → mfin.project(id)
-- NOT VALID skips scan of the 7 stale rows; new inserts/updates will be enforced
ALTER TABLE wfo.wfo_employee_project
    ADD CONSTRAINT wfo_employee_project_project_fkey
    FOREIGN KEY (project_id)
    REFERENCES mfin.project (id)
    ON DELETE RESTRICT
    NOT VALID;

-- FK: wfo_timesheet_entry.project_id → mfin.project(id)
-- Column is nullable (NULL = Internal/Administrative); NOT VALID skips stale rows
ALTER TABLE wfo.wfo_timesheet_entry
    ADD CONSTRAINT wfo_timesheet_entry_project_fkey
    FOREIGN KEY (project_id)
    REFERENCES mfin.project (id)
    ON DELETE RESTRICT
    NOT VALID;

-- Re-enable the two guard/total triggers that were disabled during the migration
ALTER TABLE wfo.wfo_timesheet_entry ENABLE TRIGGER trg_wfo_timesheet_entry_guard;
ALTER TABLE wfo.wfo_timesheet_entry ENABLE TRIGGER trg_wfo_timesheet_entry_total;
