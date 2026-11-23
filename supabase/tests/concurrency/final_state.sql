-- As postgres, after both sessions finished. Var: tag.
\set p '0000000c-0000-0000-0':tag'00-0000000000'
select id, quota_limit, consumed_count, revision from ats.vendor_requisition_quota where id = (:'p'||'40')::uuid;
select id, status, sent_at is not null as sent, idempotency_key, revision from ats.submission
 where id in ((:'p'||'71')::uuid, (:'p'||'72')::uuid) order by id;
select submission_id, from_status, to_status, actor_auth_user_id, correlation_id from ats.submission_event
 where submission_id in ((:'p'||'71')::uuid, (:'p'||'72')::uuid) order by id;
select action, entity_id, actor_auth_user_id, detail->>'submission_id' as submission_id, detail->>'offer_id' as offer_id from ats.audit_event
 where entity_id in ((:'p'||'40')::uuid, (:'p'||'51')::uuid, (:'p'||'52')::uuid) order by id;
select id, version_no, status, accepted_at, revision from ats.offer where application_id = (:'p'||'31')::uuid order by version_no;
select id, current_stage, offer_accepted_at, revision from ats.candidate_application where id = (:'p'||'31')::uuid;
