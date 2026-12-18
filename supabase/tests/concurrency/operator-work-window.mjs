import assert from "node:assert/strict";

const windowMigration = "20261217090000";
const uuid = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

export async function acquireWorkerWindow(session, userId) {
  assert.match(userId, uuid);
  // Staged WP01 rehearsals can precede T01. Never interpret an RPC error as an old schema.
  const { available, latest } = await session.json(`SELECT json_build_object(
    'available', to_regprocedure('public.acquire_operator_work_window()') IS NOT NULL,
    'latest', (SELECT max(version) FROM supabase_migrations.schema_migrations));`);
  assert.ok(
    available === true ||
      (available === false && /^\d{14}$/.test(latest) && latest < windowMigration),
    "unexpected schema without the worker-window RPC",
  );

  async function authenticate(connection) {
    await connection.ok(`BEGIN; SET LOCAL ROLE authenticated;
      SET LOCAL request.jwt.claims='{"sub":"${userId}","role":"authenticated"}';`);
    assert.deepEqual(
      await connection.json("SELECT json_build_object('role',current_user,'uid',auth.uid());"),
      { role: "authenticated", uid: userId },
    );
  }

  // Commit the grant before the business race. Its row lock must not become the
  // blocker measured by the scenario, and a business rollback must not undo it.
  async function acquire(connection, previousToken) {
    await authenticate(connection);
    const grant = await connection.json("SELECT public.acquire_operator_work_window();");
    await connection.ok("COMMIT;");
    assert.ok(
      grant?.acquired === true &&
        grant.user_id === userId &&
        typeof grant.window_token === "string" &&
        uuid.test(grant.window_token) &&
        grant.window_token !== previousToken,
      "expected a fresh worker-window grant for the authenticated fixture user",
    );
    return grant.window_token;
  }

  function workerWindow(token) {
    return {
      async begin(connection) {
        await authenticate(connection);
        if (available) {
          await connection.ok(`SET LOCAL request.headers='{"x-operator-window":"${token}"}';`);
        }
      },
      async replace(connection) {
        return available ? workerWindow(await acquire(connection, token)) : null;
      },
    };
  }
  return workerWindow(available ? await acquire(session) : null);
}

export async function exerciseWorkerHeartbeats(first, second, userId, operatorId) {
  const worker = await acquireWorkerWindow(first, userId);
  const replacement = await worker.replace(second);
  if (replacement) {
    await worker.begin(first);
    assert.equal(await first.json("SELECT to_json(public.release_operator_work_window());"), false);
    const denied = await first.query("SELECT public.operator_heartbeat();");
    assert.equal(denied.failed, "true");
    assert.equal(denied.sqlstate, "42501");
    assert.match(denied.message, /operator_work_window_required/);
    await first.ok("ROLLBACK;");
  }
  // These are two requests from the winning window, not two authorized tabs.
  const winner = replacement ?? worker;
  await Promise.all([winner.begin(first), winner.begin(second)]);
  const heartbeat = async (connection) => {
    const presence = await connection.json("SELECT public.operator_heartbeat();");
    assert.equal(presence.operator_id, operatorId);
    assert.equal(presence.presence_status, "online");
    await connection.ok("COMMIT;");
  };
  await Promise.all([heartbeat(first), heartbeat(second)]);
}
