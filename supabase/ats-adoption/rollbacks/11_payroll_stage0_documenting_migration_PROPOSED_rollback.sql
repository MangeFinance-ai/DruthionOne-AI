-- Rollback for 11_payroll_stage0_documenting_migration_PROPOSED.sql
-- Nothing to undo: the forward file performs no DDL and no data write, only assertions.
-- Kept for the directory's own convention (every PROPOSED file pairs with a rollback file).
begin;
commit;
