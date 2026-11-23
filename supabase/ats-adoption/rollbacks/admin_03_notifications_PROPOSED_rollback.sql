-- Rollback for admin_03_notifications_PROPOSED.sql
--
-- Drops, in dependency order: the bank-reconciliation trigger, then its function, then the three
-- client RPCs and the internal fn_notify, then the table. Guarded with IF EXISTS throughout so a
-- partial or already-rolled-back state does not error.

begin;

drop trigger if exists trg_bank_recon_notify on mfin.bank_reconciliation;
drop function if exists mfin.fn_mfin_notify_bank_reconciliation_event();

drop function if exists admin.fn_mark_notifications_read(bigint[]);
drop function if exists admin.fn_my_notification_unread_count();
drop function if exists admin.fn_my_notifications(int, timestamptz);
drop function if exists admin.fn_notify(uuid, bigint, text, text, text, text, text, text, text);

drop table if exists admin.notification;

commit;
