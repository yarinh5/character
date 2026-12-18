BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SET LOCAL search_path = extensions, public, pg_catalog;
SELECT no_plan();

CREATE FUNCTION pg_temp.wid(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('17090000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;

-- Two workers, an admin with a staff record, and an ordinary client.
INSERT INTO auth.users (id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
SELECT pg_temp.wid(n), 'authenticated', 'authenticated', 'window-' || n || '@example.invalid',
       now(), '{}', '{}'
FROM generate_series(1, 4) n;
INSERT INTO public.user_roles (user_id, role) VALUES
  (pg_temp.wid(1), 'operator'), (pg_temp.wid(2), 'operator'), (pg_temp.wid(3), 'admin');
INSERT INTO public.operators (id, user_id, full_name, is_active)
SELECT pg_temp.wid(10 + n), pg_temp.wid(n), 'Window staff ' || n, true
FROM generate_series(1, 3) n;
INSERT INTO public.characters (id, name) VALUES (pg_temp.wid(20), 'Window character');
INSERT INTO public.character_operator_assignments (character_id, operator_id)
VALUES (pg_temp.wid(20), pg_temp.wid(11)), (pg_temp.wid(20), pg_temp.wid(12));
INSERT INTO public.conversations
  (id, client_id, character_id, assigned_operator_id, status, inactivity_expires_at)
VALUES (pg_temp.wid(30), pg_temp.wid(4), pg_temp.wid(20), pg_temp.wid(11), 'open',
        clock_timestamp() + interval '5 minutes');
INSERT INTO public.conversation_work_items
  (id, conversation_id, client_id, character_id, status, responsible_operator_id, assigned_at)
VALUES (pg_temp.wid(40), pg_temp.wid(30), pg_temp.wid(4), pg_temp.wid(20),
        'assigned', pg_temp.wid(11), now());
INSERT INTO public.conversation_handling_cycles (id, conversation_id, work_item_id, operator_id)
VALUES (pg_temp.wid(50), pg_temp.wid(30), pg_temp.wid(40), pg_temp.wid(11));

-- Store only the responses returned to the simulated windows. Never read the
-- private lease table to obtain a token or bypass authenticated acquisition.
CREATE TEMP TABLE window_responses (label text PRIMARY KEY, response jsonb NOT NULL) ON COMMIT DROP;
GRANT SELECT, INSERT ON pg_temp.window_responses TO authenticated;
CREATE FUNCTION pg_temp.use_window(actor integer, window_label text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  _headers jsonb := '{}';
BEGIN
  IF window_label IS NOT NULL THEN
    SELECT jsonb_build_object('x-operator-window', response->>'window_token') INTO STRICT _headers
    FROM pg_temp.window_responses WHERE label = window_label;
  END IF;
  PERFORM set_config('request.jwt.claim.sub', pg_temp.wid(actor)::text, true);
  PERFORM set_config('request.headers', _headers::text, true);
END;
$$;

-- Run with the caller's RLS and check the real UPDATE count, not just whether
-- the statement completed. A rejected self-edit must leave the row untouched.
CREATE FUNCTION pg_temp.edit_self(new_name text) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
  _rows integer;
BEGIN
  UPDATE public.operators SET full_name = new_name WHERE user_id = auth.uid();
  GET DIAGNOSTICS _rows = ROW_COUNT;
  RETURN _rows;
END;
$$;

SELECT ok(NOT has_table_privilege('authenticated', 'private.operator_work_windows', 'SELECT')
  AND NOT has_table_privilege('authenticated', 'private.operator_work_windows', 'INSERT, UPDATE, DELETE'),
  'Authenticated users have no direct lease table privileges');
SELECT ok(NOT has_function_privilege('anon', 'public.acquire_operator_work_window()', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.operator_work_window_current()', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.release_operator_work_window()', 'EXECUTE'),
  'Anonymous users cannot acquire, check or release windows');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.role" = 'authenticated';
SELECT pg_temp.use_window(1);
SELECT throws_ok($$SELECT * FROM private.operator_work_windows$$, '42501', NULL,
  'The worker cannot fetch tokens directly');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'A login without a window cannot establish presence');
INSERT INTO pg_temp.window_responses VALUES ('first', public.acquire_operator_work_window());
SELECT ok((SELECT response->'acquired' = 'true'::jsonb
    AND (response->>'user_id')::uuid = pg_temp.wid(1)
    AND (response->>'window_token')::uuid IS NOT NULL
  FROM pg_temp.window_responses WHERE label = 'first'), 'First window receives its own grant');
SELECT is(public.operator_work_window_current(), false, 'A login is not a window capability');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'A tokenless request cannot renew presence even while this user owns a lease');
SELECT is(pg_temp.edit_self('Duplicate'), 0, 'A missing window header filters out the self-update');
SET LOCAL request.headers = '{"x-operator-window":"not-a-token"}';
SELECT is(pg_temp.edit_self('Invalid'), 0, 'An invalid window token cannot authorize a direct edit');
SELECT pg_temp.use_window(1);
SELECT throws_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Duplicate')$$,
  '42501', 'operator_work_window_required', 'Handling ownership alone does not permit CRM writes');
SELECT is(public.release_operator_work_window(), false, 'Tokenless release cannot evict the first window');

SELECT pg_temp.use_window(1, 'first');
SELECT is(public.operator_work_window_current(), true, 'The first window initially holds the lease');
SELECT is((public.operator_heartbeat()->>'operator_id')::uuid, pg_temp.wid(11),
  'The first window still controls heartbeat');
SELECT lives_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'First')$$,
  'The handler can use the same CRM writer with a valid grant');
SELECT is(pg_temp.edit_self('First'), 1, 'The active owner can edit exactly one row');
SELECT is((SELECT full_name FROM public.operators WHERE id = pg_temp.wid(11)), 'First',
  'The same direct self-update succeeds with the right token');

SELECT pg_temp.use_window(2);
INSERT INTO pg_temp.window_responses VALUES ('other', public.acquire_operator_work_window());
SELECT pg_temp.use_window(2, 'other');
SELECT is((public.operator_heartbeat()->>'operator_id')::uuid, pg_temp.wid(12),
  'Another worker has an independent active window');
SELECT throws_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Wrong handler')$$,
  'P0001', 'conversation_locked_by_other_operator', 'A grant cannot replace handling ownership');
SELECT pg_temp.use_window(1, 'other');
SELECT is(pg_temp.edit_self('Foreign'), 0, 'Another worker token cannot authorize a self-update');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'Another user token cannot authorize this worker');
SELECT is(public.release_operator_work_window(), false, 'A foreign token cannot release a lease');

-- A second document takes control while the first lease is still live.
SELECT pg_temp.use_window(1);
INSERT INTO pg_temp.window_responses VALUES ('second', public.acquire_operator_work_window());
SELECT ok((SELECT b.response->'acquired' = 'true'::jsonb
  AND b.response->>'window_token' <> a.response->>'window_token'
  FROM pg_temp.window_responses a, pg_temp.window_responses b
  WHERE a.label = 'first' AND b.label = 'second'), 'Takeover returns a distinct fresh capability');
SELECT pg_temp.use_window(1, 'first');
SELECT is(public.operator_work_window_current(), false, 'The previous window detects revocation immediately');
SELECT is((SELECT count(*) FROM public.conversations WHERE id=pg_temp.wid(30)), 0::bigint,
  'A displaced window cannot read a new conversation preview');
SELECT is((SELECT count(*) FROM public.internal_notes WHERE conversation_id=pg_temp.wid(30)), 0::bigint,
  'A displaced window receives no fresh notes');
SELECT throws_ok($$SELECT * FROM public.get_shared_customer_info(pg_temp.wid(30))$$,
  '42501', 'conversation_read_forbidden', 'A displaced window cannot read the client-wide box');
SELECT is((SELECT allowed FROM public.get_conversation_read_access(pg_temp.wid(30))), false,
  'Read RPCs distinguish the previous window');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'An old queued heartbeat cannot renew after takeover');
SELECT throws_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Displaced')$$,
  '42501', 'operator_work_window_required', 'Takeover revokes the previous writer');
SELECT is(pg_temp.edit_self('Displaced'), 0, 'The previous window also loses direct write access');
SELECT is(public.release_operator_work_window(), false, 'A late release cannot clear the new window');
SELECT pg_temp.use_window(2, 'other');
SELECT is(public.operator_work_window_current(), true, 'Takeover is isolated to one worker');
SELECT pg_temp.use_window(1, 'second');
SELECT is(public.operator_work_window_current(), true, 'The second window remains in control');
SELECT is((SELECT count(*) FROM public.conversations WHERE id=pg_temp.wid(30)), 1::bigint,
  'The new window can read the same conversation');
SELECT is((SELECT count(*) FROM public.internal_notes WHERE conversation_id=pg_temp.wid(30)), 1::bigint,
  'The new window can read the prior note');
SELECT lives_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Second')$$,
  'The new window can continue the existing conversation');

-- Move only the synthetic lease clock; do not sleep or expire the handling cycle.
RESET ROLE;
UPDATE private.operator_work_windows SET expires_at = clock_timestamp() + interval '20 seconds'
WHERE user_id = pg_temp.wid(1);
SET LOCAL ROLE authenticated;
SELECT pg_temp.use_window(1, 'second');
SELECT is(public.operator_work_window_current(), true, 'A short live lease can be checked');
RESET ROLE;
SELECT ok((SELECT expires_at <= clock_timestamp() + interval '20 seconds'
  FROM private.operator_work_windows WHERE user_id = pg_temp.wid(1)), 'Checking does not renew a lease');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.operator_heartbeat()$$, 'A live window can renew');
RESET ROLE;
SELECT ok((SELECT expires_at > clock_timestamp() + interval '60 seconds'
  FROM private.operator_work_windows WHERE user_id = pg_temp.wid(1)),
  'A successful heartbeat extends the lease beyond its previous deadline');
UPDATE private.operator_work_windows SET expires_at = clock_timestamp() - interval '1 second'
WHERE user_id = pg_temp.wid(1);
SET LOCAL ROLE authenticated;
SELECT pg_temp.use_window(1, 'second');
SELECT is(public.operator_work_window_current(), false, 'Checking does not revive an expired lease');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'A late heartbeat cannot revive an expired window');
SELECT is(pg_temp.edit_self('Expired'), 0, 'An expired grant filters out direct writes');
SELECT pg_temp.use_window(1);
INSERT INTO pg_temp.window_responses VALUES ('replacement', public.acquire_operator_work_window());
SELECT ok((SELECT a.response->>'window_token' <> b.response->>'window_token'
  FROM pg_temp.window_responses a, pg_temp.window_responses b
  WHERE a.label = 'second' AND b.label = 'replacement'), 'Expiry permits a fresh, distinct grant');

SELECT pg_temp.use_window(1, 'second');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'The old window cannot renew after replacement');
SELECT throws_ok($$SELECT public.release_operator_conversation(pg_temp.wid(30), 'released')$$,
  '42501', 'operator_work_window_required', 'A stale window cannot surrender the live conversation');
SELECT is(pg_temp.edit_self('Stale'), 0, 'A stale token cannot authorize a direct write');
SELECT is((SELECT full_name FROM public.operators WHERE id = pg_temp.wid(11)), 'First',
  'Rejected updates left the last authorized name intact');
SELECT is(public.release_operator_work_window(), false, 'Late cleanup cannot release the replacement');
SELECT pg_temp.use_window(1, 'replacement');
SELECT lives_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Replacement')$$,
  'The replacement can continue the same handling cycle');
SELECT is(public.release_operator_work_window(), true, 'The current window releases its own lease');
SELECT is((SELECT presence_status::text FROM public.operators WHERE id=pg_temp.wid(11)),
  'offline', 'On release the worker leaves the gift pool immediately');
SELECT is(pg_temp.edit_self('Released'), 0, 'A released token cannot authorize a direct write');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, '42501', 'operator_work_window_required',
  'Release immediately invalidates the token');
SELECT pg_temp.use_window(1);
SELECT is(public.acquire_operator_work_window()->'acquired', 'true'::jsonb,
  'Release permits immediate acquisition without waiting for expiry');

SELECT pg_temp.use_window(3);
SELECT is(public.operator_work_window_current(), false, 'An exempt admin is not a window holder');
SELECT lives_ok($$SELECT public.add_operator_internal_note(pg_temp.wid(30), 'Admin')$$,
  'An admin with a staff record still uses the original admin path without a lease');
SELECT throws_ok($$SELECT public.acquire_operator_work_window()$$, 'P0001', 'operator_record_required',
  'An admin does not enter the worker pool');
SELECT pg_temp.use_window(4);
SELECT is(public.operator_work_window_current(), false, 'A client is not a window holder');
SELECT throws_ok($$SELECT public.acquire_operator_work_window()$$, 'P0001', 'operator_record_required',
  'A client cannot obtain a worker grant');
SELECT throws_ok($$SELECT public.submit_operator_chat_report(pg_temp.wid(4), pg_temp.wid(30),
  'Synthetic report', NULL, pg_temp.wid(60))$$, 'P0001', 'operator_record_required',
  'An unprivileged client still receives the original authorization error');

RESET ROLE;
SELECT ok(EXISTS (SELECT 1 FROM public.conversation_handling_cycles
  WHERE id = pg_temp.wid(50) AND operator_id = pg_temp.wid(11) AND ended_at IS NULL),
  'Changing windows never ended the original handling cycle');
UPDATE public.operators SET is_active = false WHERE id = pg_temp.wid(12);
SET LOCAL ROLE authenticated;
SELECT pg_temp.use_window(2, 'other');
SELECT is(pg_temp.edit_self('Inactive'), 0, 'An inactive worker with a live token updates zero rows');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, 'P0001', 'operator_record_required',
  'A live token cannot override revoked worker authority');
RESET ROLE;
UPDATE public.operators SET deleted_at = clock_timestamp() WHERE id = pg_temp.wid(12);
SET LOCAL ROLE authenticated;
SELECT pg_temp.use_window(2, 'other');
SELECT is(pg_temp.edit_self('Archived'), 0, 'An archived worker self-update returns zero rows without raising');
SELECT throws_ok($$SELECT public.operator_heartbeat()$$, 'P0001', 'operator_record_required',
  'Archived workers still receive an explicit RPC denial');
RESET ROLE;
SELECT is((SELECT full_name FROM public.operators WHERE id = pg_temp.wid(12)), 'Window staff 2',
  'Neither inactive nor archived workers changed the stored name');
SELECT * FROM finish();
ROLLBACK;
