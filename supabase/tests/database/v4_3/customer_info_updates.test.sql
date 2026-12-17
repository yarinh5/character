BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

CREATE FUNCTION pg_temp.cid(n INTEGER) RETURNS UUID LANGUAGE sql IMMUTABLE AS $$
  SELECT ('17102000-0000-4000-8000-' || lpad(n::TEXT, 12, '0'))::UUID;
$$;

-- 1 customer, 2 author, 3 next handler, 4 unassigned worker, 5 admin.
INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
SELECT pg_temp.cid(n), 'authenticated', 'authenticated', 'crm-test-' || n || '@example.invalid', now(), '{}', '{}'
FROM generate_series(1, 5) n;
INSERT INTO public.user_roles (user_id, role) VALUES
  (pg_temp.cid(2), 'operator'), (pg_temp.cid(3), 'operator'),
  (pg_temp.cid(4), 'operator'), (pg_temp.cid(5), 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active)
SELECT pg_temp.cid(10 + n), pg_temp.cid(n), 'Test staff ' || n, true FROM generate_series(2, 5) n;
INSERT INTO public.characters (id, name) VALUES (pg_temp.cid(21), 'Test one'), (pg_temp.cid(22), 'Test two');
INSERT INTO public.character_operator_assignments (character_id, operator_id) VALUES
  (pg_temp.cid(21), pg_temp.cid(12)), (pg_temp.cid(21), pg_temp.cid(13)),
  (pg_temp.cid(22), pg_temp.cid(12));
INSERT INTO public.conversations (id, client_id, character_id, assigned_operator_id, status, inactivity_expires_at)
VALUES (pg_temp.cid(31), pg_temp.cid(1), pg_temp.cid(21), pg_temp.cid(12), 'open', now() + interval '5 minutes'),
       (pg_temp.cid(32), pg_temp.cid(1), pg_temp.cid(22), NULL, 'open', NULL);
INSERT INTO public.conversation_work_items
  (id, conversation_id, client_id, character_id, status, responsible_operator_id, assigned_at)
VALUES (pg_temp.cid(41), pg_temp.cid(31), pg_temp.cid(1), pg_temp.cid(21), 'assigned', pg_temp.cid(12), now());
INSERT INTO public.conversation_handling_cycles (conversation_id, work_item_id, operator_id)
VALUES (pg_temp.cid(31), pg_temp.cid(41), pg_temp.cid(12));
INSERT INTO public.internal_notes (conversation_id, operator_id, note)
VALUES (pg_temp.cid(31), pg_temp.cid(12), 'Untouched note');

-- Old columns only. Equal creation times must resolve identically in SQL and the card.
INSERT INTO public.customer_info_entries
  (id, client_id, conversation_id, operator_id, created_by_user_id, content, created_at, updated_at)
SELECT pg_temp.cid(n), pg_temp.cid(1), pg_temp.cid(conv), pg_temp.cid(12), pg_temp.cid(2),
  'Synthetic ' || n, now() - age, now() - age
FROM (VALUES (51, 31, interval '2 days'), (52, 31, interval '2 days'),
             (53, 32, interval '1 day'), (54, NULL::integer, interval '1 hour')) AS fixture(n, conv, age);

SELECT ok(NOT has_function_privilege('anon', 'public.update_customer_info_entry(uuid,uuid,integer,text)', 'EXECUTE'),
  'Anonymous clients cannot execute the editor');
SELECT ok(NOT has_function_privilege('anon', 'public.get_shared_customer_info(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.save_shared_customer_info(uuid,text,integer,uuid)', 'EXECUTE'),
  'Anonymous clients cannot access either shared operation');
SELECT ok(NOT EXISTS (SELECT FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1) AND is_shared),
  'No previous detail, including a legacy null conversation, becomes shared');
SELECT ok(NOT has_table_privilege('authenticated', 'public.customer_info_entries', 'UPDATE'),
  'Browser cannot bypass the editor to forge version, author or contents');
SELECT ok(EXISTS (SELECT FROM pg_publication_tables WHERE pubname = 'supabase_realtime'
  AND schemaname = 'public' AND tablename = 'customer_info_entries'), 'Original RLS-protected realtime source remains');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(1)::text, true);
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  0::bigint, 'Customer cannot read staff text');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, 'no')$$,
  'conversation_write_forbidden', 'Customer cannot update staff text');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(4)::text, true);
SELECT set_config('request.headers', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true) IS NOT NULL;
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  0::bigint, 'Unassigned staff have no visibility');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, 'no')$$,
  'conversation_write_forbidden', 'Unassigned staff cannot edit');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', set_config('fixture.worker_2', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT is((SELECT array_agg(id ORDER BY id) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  ARRAY[pg_temp.cid(51), pg_temp.cid(52)], 'Reader sees only authorized history with a surviving conversation');
SELECT is((SELECT count(*) FROM public.get_shared_customer_info(pg_temp.cid(31))), 0::bigint,
  'The new shared box starts empty despite legacy history');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, 'no')$$,
  'conversation_locked_by_other_operator', 'Assigned reader is not the handler');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(5)::text, true);
SET LOCAL request.headers = '{}';
SELECT lives_ok($$SELECT public.admin_reassign_conversation(pg_temp.cid(31), pg_temp.cid(13), 'Test transfer')$$,
  'Admin transfers responsibility to B');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(2)::text, true);
SELECT set_config('request.headers', set_config('fixture.worker_3', jsonb_build_object('x-operator-window', public.acquire_operator_work_window()->>'window_token')::text, true), true) IS NOT NULL;
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, 'late save')$$,
  'conversation_locked_by_other_operator', 'Original author loses write rights immediately on transfer');
RESET ROLE;

CREATE FUNCTION pg_temp.unrelated_state() RETURNS JSONB LANGUAGE sql AS $$
  SELECT jsonb_build_array(
    (SELECT to_jsonb(c) FROM public.conversations c WHERE id = pg_temp.cid(31)),
    (SELECT to_jsonb(w) FROM public.conversation_work_items w WHERE id = pg_temp.cid(41)),
    (SELECT jsonb_agg(h ORDER BY id) FROM public.conversation_handling_cycles h WHERE conversation_id = pg_temp.cid(31)),
    (SELECT jsonb_agg(m ORDER BY id) FROM public.messages m WHERE conversation_id = pg_temp.cid(31)),
    (SELECT jsonb_agg(n ORDER BY id) FROM public.internal_notes n WHERE conversation_id = pg_temp.cid(31)),
    (SELECT to_jsonb(w) FROM public.credit_wallets w WHERE user_id = pg_temp.cid(1))
  );
$$;
CREATE TEMP TABLE crm_before AS SELECT pg_temp.unrelated_state() AS snapshot;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(51), 1, 'no')$$,
  'customer_info_conflict', 'Older row cannot be edited');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(53), 1, 'no')$$,
  'customer_info_conflict', 'Cannot substitute an entry from another character');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(54), 1, 'no')$$,
  'customer_info_conflict', 'Unscoped legacy detail remains read-only');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, E' \t\n')$$,
  'invalid_customer_info', 'Whitespace is not a replacement');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, repeat('a', 2001))$$,
  'invalid_customer_info', 'Oversize input is never silently truncated');
SELECT is(public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, '  B revision  '),
  pg_temp.cid(52), 'Current handler edits the colleague entry in place');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 1, 'stale')$$,
  'customer_info_conflict', 'A second save of the same version cannot overwrite the winner');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(2)::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_3'), true) IS NOT NULL;
SELECT ok((SELECT content = 'B revision' AND version = 2 AND updated_by = pg_temp.cid(3)
  AND created_by_user_id = pg_temp.cid(2) AND operator_id = pg_temp.cid(12)
  AND created_at = now() - interval '2 days' AND updated_at > created_at AND metadata = '{}'::jsonb
  FROM public.customer_info_entries WHERE id = pg_temp.cid(52)), 'Reader sees the winning edit and original attribution');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(5)::text, true);
SET LOCAL request.headers = '{}';
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(53), 1, 'no')$$,
  'customer_info_conflict', 'Even an admin with both reads must use the source conversation');
SELECT is(public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 2, 'Admin revision'),
  pg_temp.cid(52), 'Active admin can edit without taking over handling');
RESET ROLE;
SELECT is(pg_temp.unrelated_state(), (SELECT snapshot FROM crm_before), 'No message, note, work, handling, timing or wallet change');
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  4::bigint, 'No extra content row was created');
SELECT ok(NOT EXISTS (SELECT FROM public.audit_logs WHERE actor_user_id IN (pg_temp.cid(3), pg_temp.cid(5))
  AND metadata::text ~ 'B revision|Admin revision'), 'No customer text is copied to audit metadata');

SET LOCAL ROLE authenticated;
SELECT set_config('crm.shared_id',
  public.save_shared_customer_info(pg_temp.cid(32), ' Shared by admin ', 0)::text, true);
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  3::bigint, 'Even an admin cannot fetch shared or orphan text using the direct table');
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(99))$$,
  'conversation_read_forbidden', 'An admin still needs an existing conversation');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(1)::text, true);
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(31))$$,
  'conversation_read_forbidden', 'Customer ownership does not grant staff reads');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), 'no', 1, current_setting('crm.shared_id')::uuid)$$,
  'conversation_write_forbidden', 'Customer cannot edit staff text');
SELECT is((SELECT count(*) FROM public.customer_info_shared_updates WHERE client_id = pg_temp.cid(1)),
  0::bigint, 'Customer cannot observe staff updates');

SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(32))$$,
  'conversation_read_forbidden', 'Access through one character does not authorize a sibling conversation');
SELECT is((SELECT content FROM public.get_shared_customer_info(pg_temp.cid(31))),
  'Shared by admin', 'Worker on the other character sees the shared text through an authorized conversation');
SELECT is((SELECT count(*) FROM public.customer_info_shared_updates WHERE client_id = pg_temp.cid(1)),
  1::bigint, 'The authorized reader receives the client-specific update signal');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), 'raced create', 0)$$,
  'customer_info_conflict', 'Another first save cannot overwrite the shared winner');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), 'no', 1, pg_temp.cid(52))$$,
  'customer_info_conflict', 'A scoped ID is never a shared edit target');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), current_setting('crm.shared_id')::uuid, 1, 'no')$$,
  'customer_info_conflict', 'The scoped editor cannot target a shared ID');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), '[deleted]', 1, current_setting('crm.shared_id')::uuid)$$,
  'invalid_customer_info', 'The shared editor rejects the retention marker');
SELECT is(public.save_shared_customer_info(pg_temp.cid(31), 'Revised by worker', 1, current_setting('crm.shared_id')::uuid),
  current_setting('crm.shared_id')::uuid, 'A current handler edits the shared row created on another character');

SELECT set_config('request.jwt.claim.sub', pg_temp.cid(2)::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_3'), true) IS NOT NULL;
SELECT ok((SELECT version = 2 AND created_by_user_id = pg_temp.cid(5) AND updated_by = pg_temp.cid(3)
  AND content = 'Revised by worker' FROM public.get_shared_customer_info(pg_temp.cid(32))),
  'The other character sees the same version, author, and editor');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), 'no', 2, current_setting('crm.shared_id')::uuid)$$,
  'conversation_locked_by_other_operator', 'Read-only staff cannot edit even with the correct version');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(5)::text, true);
SET LOCAL request.headers = '{}';
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(32), 'stale', 1, current_setting('crm.shared_id')::uuid)$$,
  'customer_info_conflict', 'An edit with the original version loses even on the other conversation');
RESET ROLE;
SELECT ok((SELECT count(*) = 1 AND bool_and(conversation_id IS NULL AND metadata = '{}'::jsonb)
  FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1) AND is_shared),
  'Only one shared row exists, with no copy in metadata');
SELECT is((SELECT content FROM public.customer_info_entries WHERE id = pg_temp.cid(54)), 'Synthetic 54',
  'The orphaned legacy content is retained unchanged');
SELECT is(pg_temp.unrelated_state(), (SELECT snapshot FROM crm_before), 'Shared saves have no chat or billing side effects');

DELETE FROM public.character_operator_assignments WHERE character_id = pg_temp.cid(21) AND operator_id = pg_temp.cid(13);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(3)::text, true);
SELECT set_config('request.headers', current_setting('fixture.worker_2'), true) IS NOT NULL;
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  0::bigint, 'Last editor has no read exception after assignment revocation');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 3, 'no')$$,
  'conversation_write_forbidden', 'Revoked handler cannot commit even with current version');
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(31))$$,
  'conversation_read_forbidden', 'Revocation removes the shared read path too');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(31), 'no', 2, current_setting('crm.shared_id')::uuid)$$,
  'conversation_write_forbidden', 'Revocation rejects a pending shared edit');
SELECT set_config('request.jwt.claim.sub', pg_temp.cid(5)::text, true);
SET LOCAL request.headers = '{}';
SELECT lives_ok($$SELECT public.admin_add_customer_info_entry(pg_temp.cid(31), 'New last detail')$$,
  'Admin add path still works');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), pg_temp.cid(52), 3, 'stale')$$,
  'customer_info_conflict', 'Concurrent insert invalidates the old target even with matching version');
SELECT set_config('crm.last_id', (SELECT id::text FROM public.customer_info_entries
  WHERE conversation_id = pg_temp.cid(31) ORDER BY created_at DESC, id DESC LIMIT 1), true);
SELECT set_config('crm.access_version', (SELECT version::text FROM public.user_conversation_access_versions
  WHERE user_id = pg_temp.cid(5)), true);
SELECT lives_ok($$SELECT public.request_conversation_deletion(pg_temp.cid(31), 'Synthetic deletion', pg_temp.cid(60), true)$$,
  'Conversation access is blocked before minimization');
SELECT ok((SELECT version > current_setting('crm.access_version')::bigint
  FROM public.user_conversation_access_versions WHERE user_id = pg_temp.cid(5)),
  'Conversation deletion signals the open card without exposing staff text');
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE conversation_id = pg_temp.cid(31)),
  0::bigint, 'Permissive admin policy cannot expose the blocked conversation');
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(31))$$,
  'conversation_read_forbidden', 'A deleted conversation no longer grants shared access');
SELECT is((SELECT content FROM public.get_shared_customer_info(pg_temp.cid(32))),
  'Revised by worker', 'Deleting one conversation does not delete the shared text for another');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(31), current_setting('crm.last_id')::uuid, 1, 'no')$$,
  'conversation_write_forbidden', 'Admin cannot revive a blocked entry before redaction');
SELECT throws_like($$SELECT public.admin_add_customer_info_entry(pg_temp.cid(31), 'no')$$,
  'conversation_write_forbidden', 'No new content after deletion');
RESET ROLE;
UPDATE public.customer_info_entries SET content = '[deleted]', metadata = '{}' WHERE id = pg_temp.cid(53);
UPDATE public.customer_info_entries SET content = '[deleted]', metadata = '{}' WHERE id = current_setting('crm.shared_id')::uuid;
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(32), 'revive', 2, current_setting('crm.shared_id')::uuid)$$,
  'customer_info_conflict', 'The shared editor cannot restore redacted content');
SELECT throws_like($$SELECT public.update_customer_info_entry(pg_temp.cid(32), pg_temp.cid(53), 1, 'revive')$$,
  'customer_info_conflict', 'Redacted legacy data cannot be revived even without a request');
RESET ROLE;
INSERT INTO public.account_deletion_requests (user_id, idempotency_key, status, confirmed_at, cancellation_deadline)
VALUES (pg_temp.cid(1), pg_temp.cid(61), 'cancellation_window', now(), now() + interval '7 days');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM public.customer_info_entries WHERE client_id = pg_temp.cid(1)),
  0::bigint, 'Account deletion blocks remaining history, including legacy entries');
SELECT throws_like($$SELECT public.get_shared_customer_info(pg_temp.cid(32))$$,
  'conversation_read_forbidden', 'Account deletion blocks all shared views');
SELECT throws_like($$SELECT public.save_shared_customer_info(pg_temp.cid(32), 'revive', 0)$$,
  'conversation_write_forbidden', 'Account deletion blocks recreation');
SELECT throws_like($$SELECT public.admin_add_customer_info_entry(pg_temp.cid(32), 'no')$$,
  'conversation_write_forbidden', 'Account deletion blocks new entries in an otherwise open conversation');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
