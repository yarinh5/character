import { randomBytes } from "node:crypto";
import { execFileSync } from "node:child_process";
import { createClient, type SupabaseClient, type User } from "@supabase/supabase-js";
import { WRITE_HEADERS } from "../../functions/_shared/write-contract";

export type HttpClient = SupabaseClient;

export const localHttpReady = Boolean(
  process.env.SUPABASE_LOCAL_URL &&
  process.env.SUPABASE_LOCAL_ANON_KEY &&
  process.env.SUPABASE_LOCAL_SERVICE_ROLE_KEY,
);

export const localStickersEnabled = process.env.SUPABASE_LOCAL_STICKERS_ENABLED === "true";

const localUrl = process.env.SUPABASE_LOCAL_URL ?? "";
const anonKey = process.env.SUPABASE_LOCAL_ANON_KEY ?? "";
const serviceRoleKey = process.env.SUPABASE_LOCAL_SERVICE_ROLE_KEY ?? "";

export function verifiedLocalFixtureDbContainer(
  runDocker: (args: string[]) => string = (args) =>
    execFileSync("docker", args, { encoding: "utf8", windowsHide: true }),
): string {
  const id = process.env.SUPABASE_LOCAL_DB_CONTAINER ?? "";
  const isolatedProject = process.env.PRODUCT_TEST_PROJECT_ID;
  const isolatedEngine = process.env.PRODUCT_TEST_ENGINE_ID;
  const project =
    isolatedProject ??
    process.env.PRODUCT_PROJECT_ID ??
    process.env.SUPABASE_LOCAL_PROJECT_ID ??
    "";
  const engine = isolatedEngine ?? process.env.PRODUCT_EXPECTED_ENGINE_ID;
  if (!/^[a-f0-9]{64}$/i.test(id) || !/^[a-z0-9][a-z0-9-]{2,62}$/.test(project)) {
    throw new Error("local fixture DB identity is missing or invalid");
  }
  if (
    (isolatedProject === undefined) !== (isolatedEngine === undefined) ||
    (isolatedProject !== undefined && isolatedProject === "qmgkmsarzfjnqltljkjl")
  ) {
    throw new Error("local fixture requires paired non-QA project and Engine pins");
  }
  if (engine) {
    const actual = runDocker(["info", "--format", "{{.ID}}"]).trim();
    if (actual !== engine) throw new Error("local fixture Engine identity changed");
  }
  const [info] = JSON.parse(runDocker(["inspect", id]));
  if (
    info?.Id !== id ||
    info.Name !== `/supabase_db_${project}` ||
    info.Config?.Labels?.["com.supabase.cli.project"] !== project ||
    info.State?.Running !== true
  ) {
    throw new Error("local fixture DB container does not match the admitted project");
  }
  return id;
}

export function createAnonymousClient(): HttpClient {
  return createClient(localUrl, anonKey, {
    global: { headers: WRITE_HEADERS },
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });
}

export function createServiceClient(): HttpClient {
  return createClient(localUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });
}

export async function createSyntheticUser(
  admin: HttpClient,
  email: string,
  onCreated?: (user: User) => void,
): Promise<{ user: User; password: string }> {
  const password = randomBytes(24).toString("base64url");
  const { data, error } = await admin.auth.admin.createUser({
    email,
    password,
    email_confirm: true,
  });
  if (error || !data.user)
    throw new Error(`local fixture user creation failed: ${error?.code ?? "unknown"}`);
  onCreated?.(data.user);
  return { user: data.user, password };
}

export async function signInSyntheticUser(email: string, password: string): Promise<HttpClient> {
  const client = createAnonymousClient();
  const { error } = await client.auth.signInWithPassword({ email, password });
  if (error) throw new Error(`local fixture sign-in failed: ${error.code ?? "unknown"}`);
  return client;
}

export type OperatorWindowRpc = Awaited<ReturnType<typeof acquireOperatorWindow>>;

export async function acquireOperatorWindow(client: HttpClient, expectedUserId: string) {
  async function assertIdentity(writer: HttpClient) {
    const { data, error } = await writer.auth.getSession();
    if (error || !expectedUserId || data.session?.user.id !== expectedUserId) {
      throw new Error("local operator window identity mismatch");
    }
  }

  await assertIdentity(client);
  const { data, error } = await client.rpc("acquire_operator_work_window");
  const token = data?.window_token;
  if (
    error ||
    data?.acquired !== true ||
    data.user_id !== expectedUserId ||
    typeof token !== "string" ||
    !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(token)
  ) {
    throw new Error("local operator work window unavailable or invalid");
  }

  // Parallel HTTP connections may represent the same window, never a different worker.
  const rpc = async (name: string, args: Record<string, unknown>, writer = client) => {
    await assertIdentity(writer);
    return writer.rpc(name, args).setHeader("x-operator-window", token);
  };
  return Object.assign(rpc, {
    async read<T>(build: (reader: HttpClient) => { setHeader(name: string, value: string): T }) {
      await assertIdentity(client);
      return build(client).setHeader("x-operator-window", token);
    },
  });
}

export async function insertRow(client: HttpClient, table: string, row: Record<string, unknown>) {
  const { error } = await client.from(table).insert(row);
  if (error)
    throw new Error(`local fixture insert failed for ${table}: ${error.code ?? "unknown"}`);
}

export async function upsertRow(
  client: HttpClient,
  table: string,
  row: Record<string, unknown>,
  onConflict: string,
) {
  const { error } = await client.from(table).upsert(row, { onConflict });
  if (error)
    throw new Error(`local fixture upsert failed for ${table}: ${error.code ?? "unknown"}`);
}

export async function setRole(admin: HttpClient, userId: string, role: string) {
  await upsertRow(admin, "user_roles", { user_id: userId, role }, "user_id,role");
}

export async function updateProfile(
  admin: HttpClient,
  userId: string,
  email: string,
  displayName: string,
) {
  const { error } = await admin
    .from("profiles")
    .update({ email, display_name: displayName })
    .eq("user_id", userId);
  if (error) throw new Error(`local fixture profile update failed: ${error.code ?? "unknown"}`);
}

export async function seedOperator(
  admin: HttpClient,
  operatorId: string,
  userId: string,
  fullName: string,
) {
  await insertRow(admin, "operators", {
    id: operatorId,
    user_id: userId,
    full_name: fullName,
    is_active: true,
    availability_status: "available",
    presence_status: "online",
    last_seen_at: new Date().toISOString(),
  });
}

export async function seedCharacter(admin: HttpClient, characterId: string, name: string) {
  await insertRow(admin, "characters", {
    id: characterId,
    name,
    is_active: true,
    is_visible: true,
    availability_status: "available",
  });
}

export async function seedConversation(
  admin: HttpClient,
  conversationId: string,
  clientId: string,
  characterId: string,
  assignedOperatorId?: string,
) {
  await insertRow(admin, "conversations", {
    id: conversationId,
    client_id: clientId,
    character_id: characterId,
    assigned_operator_id: assignedOperatorId ?? null,
    status: "open",
  });
}

export async function seedNewWorkItem(
  admin: HttpClient,
  workItemId: string,
  conversationId: string,
  clientId: string,
  characterId: string,
  messageId: string,
) {
  const { error } = await admin
    .from("conversation_work_items")
    .update({
      id: workItemId,
      client_id: clientId,
      character_id: characterId,
      status: "new",
      last_client_message_id: messageId,
      last_activity_at: new Date().toISOString(),
    })
    .eq("conversation_id", conversationId);
  if (error) throw new Error(`local fixture work-item setup failed: ${error.code ?? "unknown"}`);
}

export async function seedClientMessage(
  admin: HttpClient,
  messageId: string,
  conversationId: string,
  clientId: string,
  content = "V4-3-C synthetic HTTP message",
) {
  await insertRow(admin, "messages", {
    id: messageId,
    conversation_id: conversationId,
    sender_type: "client",
    sender_id: clientId,
    content,
  });
}

export async function seedStickerFixture(
  admin: HttpClient,
  collectionId: string,
  stickers: { gift: string; paid: string; free: string },
  characterId: string,
) {
  await insertRow(admin, "sticker_collections", {
    id: collectionId,
    slug: "v4-3-c-paid",
    name: "V4-3-C paid stickers",
    character_id: characterId,
    is_active: true,
  });
  for (const [kind, stickerId] of Object.entries(stickers)) {
    await insertRow(admin, "stickers", {
      id: stickerId,
      collection_id: collectionId,
      slug: `v4-3-c-${kind}-sticker`,
      name: `V4-3-C ${kind} sticker`,
      object_path: `collections/${collectionId}/stickers/${stickerId}/render.webp`,
      width: 1,
      height: 1,
      byte_size: 1,
      is_active: true,
      ingest_status: "ready",
      processed_at: new Date().toISOString(),
      is_gift: kind === "gift",
      price_credits: kind === "free" ? 0 : 7,
    });
  }
}

export async function seedWallet(admin: HttpClient, userId: string, balance: number) {
  await upsertRow(
    admin,
    "credit_wallets",
    { user_id: userId, balance, lifetime_earned: balance, lifetime_spent: 0 },
    "user_id",
  );
}

export async function readCount(client: HttpClient, table: string, column = "id") {
  const { count, error } = await client.from(table).select(column, { count: "exact", head: true });
  if (error) throw new Error(`local baseline read failed for ${table}: ${error.code ?? "unknown"}`);
  return count ?? 0;
}

export async function deleteByEq(client: HttpClient, table: string, column: string, value: string) {
  const { error } = await client.from(table).delete().eq(column, value);
  if (error)
    throw new Error(`local fixture cleanup failed for ${table}: ${error.code ?? "unknown"}`);
}

type FixtureEventTable = "notifications" | "analytics_events" | "audit_logs";

type FixtureEventIds = Record<FixtureEventTable, string[]>;

function valueContainsOwnedToken(value: unknown, ownedTokens: string[]): boolean {
  if (typeof value === "string") {
    return ownedTokens.some(
      (token) => value === token || (token.length >= 16 && value.includes(token)),
    );
  }
  if (Array.isArray(value)) {
    return value.some((item) => valueContainsOwnedToken(item, ownedTokens));
  }
  if (value && typeof value === "object") {
    return Object.values(value).some((item) => valueContainsOwnedToken(item, ownedTokens));
  }
  return false;
}

export function fixtureEventRowBelongsToOwnership(
  row: Record<string, unknown>,
  ownedTokens: string[],
) {
  const usableTokens = [...new Set(ownedTokens.filter((token) => token.length > 0))];
  return usableTokens.length > 0 && valueContainsOwnedToken(row, usableTokens);
}

export async function readFixtureEventIds(
  client: HttpClient,
  ownedTokens: string[],
): Promise<FixtureEventIds> {
  const [notifications, analytics, audits] = await Promise.all([
    client.from("notifications").select("id,user_id,conversation_id,link,metadata"),
    client
      .from("analytics_events")
      .select("id,actor_user_id,conversation_id,character_id,operator_id,metadata"),
    client.from("audit_logs").select("id,actor_user_id,entity_id,metadata"),
  ]);
  for (const result of [notifications, analytics, audits]) {
    if (result.error) {
      throw new Error(`local fixture event inspection failed: ${result.error.code ?? "unknown"}`);
    }
  }
  const ownedIds = (rows: Array<Record<string, unknown>> | null) =>
    (rows ?? [])
      .filter((row) => fixtureEventRowBelongsToOwnership(row, ownedTokens))
      .map((row) => String(row.id));
  return {
    notifications: ownedIds(notifications.data),
    analytics_events: ownedIds(analytics.data),
    audit_logs: ownedIds(audits.data),
  };
}

export async function deleteFixtureEventsForOwnership(client: HttpClient, ownedTokens: string[]) {
  const ids = await readFixtureEventIds(client, ownedTokens);
  for (const table of ["notifications", "analytics_events", "audit_logs"] as const) {
    if (ids[table].length === 0) continue;
    const { error } = await client.from(table).delete().in("id", ids[table]);
    if (error) {
      throw new Error(
        `local fixture event cleanup failed for ${table}: ${error.code ?? "unknown"}`,
      );
    }
  }
  return ids;
}

export async function assertNoFixtureEvents(client: HttpClient, ownedTokens: string[]) {
  const ids = await readFixtureEventIds(client, ownedTokens);
  const residue = Object.entries(ids).filter(([, values]) => values.length > 0);
  if (residue.length > 0) {
    throw new Error(
      `local fixture event residue remains: ${residue
        .map(([table, values]) => `${table}=${values.length}`)
        .join(", ")}`,
    );
  }
}

export type PaidStickerScope = {
  conversation: string;
  operator: string;
  owner: string;
  other: string;
  operatorUser: string;
  idempotency: string;
};

function paidStickerSql(scope: PaidStickerScope, action: "inspect" | "cleanup") {
  const { conversation, operator, owner, other, operatorUser, idempotency } = scope;
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  const ids = [conversation, operator, owner, other, operatorUser, idempotency];
  if (!ids.every((id) => typeof id === "string" && uuid.test(id))) {
    throw new Error("paid sticker fixture requires a complete UUID scope");
  }
  const attempts = `conversation_id = '${conversation}' AND actor_user_id IN ('${owner}', '${other}')
    AND idempotency_key = '${idempotency}'`;
  const inspect = `
    WITH attempts AS (SELECT * FROM private.sticker_send_attempts WHERE ${attempts})
    SELECT json_build_object(
      'attempts', (SELECT count(*) FROM attempts),
      'limits', (SELECT count(*) FROM private.conversation_sticker_rate_limits
        WHERE conversation_id = '${conversation}'),
      'levels', (SELECT count(*) FROM private.client_level_message_events
        WHERE client_id IN ('${owner}', '${other}')),
      'rewards', COALESCE((SELECT json_agg(json_build_object(
        'actor', a.actor_user_id, 'message', a.message_id, 'charge', a.charged_transaction_id,
        'gift', a.is_gift_purchase, 'status', a.status, 'price', a.price_credits_snapshot,
        'payout', a.payout_transaction_id, 'payee', a.payout_operator_id,
        'event', e.id, 'pool', e.reward_pool_points, 'distributed', e.distributed_points,
        'unallocated', e.unallocated_points, 'eligible', e.eligible_operator_count,
        'operator', r.operator_id, 'amount', r.amount, 'transaction', r.point_transaction_id
      )) FROM attempts a
      JOIN private.gift_reward_events e ON e.sticker_send_attempt_id = a.id
      LEFT JOIN private.gift_reward_allocations r ON r.gift_reward_event_id = e.id), '[]'::json)
    );`;
  // One atomic deletion in FK order. A foreign allocation/transaction must block
  // the event deletion, never cause cleanup to edit somebody else's wallet.
  const cleanup = `
    DO $fixture$
    DECLARE
      _attempts uuid[] := ARRAY(SELECT id FROM private.sticker_send_attempts WHERE ${attempts});
      _events uuid[] := ARRAY(SELECT id FROM private.gift_reward_events
        WHERE sticker_send_attempt_id = ANY(_attempts));
      _messages uuid[] := ARRAY(SELECT id FROM public.messages WHERE conversation_id = '${conversation}'
        AND sender_id IN ('${owner}', '${other}') AND content = '[sticker]');
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM public.operators WHERE id = '${operator}' AND user_id = '${operatorUser}')
        OR NOT EXISTS (SELECT 1 FROM public.conversations WHERE id = '${conversation}' AND client_id = '${owner}')
      THEN RAISE EXCEPTION 'paid_sticker_fixture_ownership_mismatch'; END IF;
      DELETE FROM private.gift_reward_allocations
        WHERE gift_reward_event_id = ANY(_events) AND operator_id = '${operator}';
      DELETE FROM public.operator_point_transactions WHERE operator_id = '${operator}'
        AND (gift_reward_event_id = ANY(_events) OR source_client_message_id = ANY(_messages));
      DELETE FROM private.gift_reward_events WHERE id = ANY(_events);
      DELETE FROM public.operator_point_wallets WHERE operator_id = '${operator}'
        AND NOT EXISTS (SELECT 1 FROM public.operator_point_transactions WHERE operator_id = '${operator}');
      DELETE FROM private.sticker_send_attempts WHERE id = ANY(_attempts);
      DELETE FROM public.message_stickers WHERE message_id = ANY(_messages);
      DELETE FROM public.credit_transactions WHERE message_id = ANY(_messages)
        AND user_id IN ('${owner}', '${other}', '${operatorUser}');
      DELETE FROM public.client_level_transitions
        WHERE client_id = '${owner}' AND message_id = ANY(_messages);
    END;
    $fixture$;`;
  const db = verifiedLocalFixtureDbContainer();
  return execFileSync(
    "docker",
    [
      "exec",
      db,
      "psql",
      "-XqAt",
      "-U",
      "postgres",
      "-d",
      "postgres",
      "-v",
      "ON_ERROR_STOP=1",
      "-c",
      action === "inspect" ? inspect : cleanup,
    ],
    { encoding: "utf8", windowsHide: true, stdio: "pipe" },
  );
}

export function readPaidStickerState(scope: PaidStickerScope) {
  return JSON.parse(paidStickerSql(scope, "inspect"));
}

export async function cleanupPaidStickerReceipts(scope: PaidStickerScope) {
  paidStickerSql(scope, "cleanup");
}

export async function readLocalPrivateStickerAttemptCount(actorUserIds: string[] = []) {
  const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  if (!actorUserIds.every((value) => uuidPattern.test(value))) {
    throw new Error("local sticker-attempt count received a non-UUID actor identifier");
  }
  const db = verifiedLocalFixtureDbContainer();
  const predicate =
    actorUserIds.length === 0
      ? ""
      : ` WHERE actor_user_id IN (${actorUserIds.map((value) => `'${value}'::uuid`).join(", ")})`;
  const output = execFileSync(
    "docker",
    [
      "exec",
      db,
      "psql",
      "-U",
      "postgres",
      "-d",
      "postgres",
      "-qAt",
      "-v",
      "ON_ERROR_STOP=1",
      "-c",
      `SELECT count(*) FROM private.sticker_send_attempts${predicate};`,
    ],
    { encoding: "utf8", windowsHide: true, stdio: "pipe" },
  ).trim();
  const count = Number(output);
  if (!Number.isInteger(count)) throw new Error("local sticker-attempt count was not an integer");
  return count;
}

export async function cleanupPrivateMediaOpenState(attachmentIds: string[], clientIds: string[]) {
  if (attachmentIds.length === 0 && clientIds.length === 0) return;
  const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  if (![...attachmentIds, ...clientIds].every((value) => uuidPattern.test(value))) {
    throw new Error("local media cleanup received a non-UUID identifier");
  }
  const db = verifiedLocalFixtureDbContainer();
  const attachmentLiterals = attachmentIds.map((value) => `'${value}'::uuid`).join(", ");
  const clientLiterals = clientIds.map((value) => `'${value}'::uuid`).join(", ");
  const sessionPredicates = [
    attachmentLiterals ? `attachment_id IN (${attachmentLiterals})` : "",
    clientLiterals ? `client_id IN (${clientLiterals})` : "",
  ].filter(Boolean);
  execFileSync(
    "docker",
    [
      "exec",
      db,
      "psql",
      "-U",
      "postgres",
      "-d",
      "postgres",
      "-v",
      "ON_ERROR_STOP=1",
      "-c",
      `DELETE FROM private.message_attachment_open_sessions WHERE ${sessionPredicates.join(" OR ")}; DELETE FROM private.message_attachment_open_rate_limits WHERE ${sessionPredicates.join(" OR ")};`,
    ],
    { encoding: "utf8", windowsHide: true, stdio: "pipe" },
  );
}

export async function deleteAuthUser(admin: HttpClient, userId: string) {
  const { error } = await admin.auth.admin.deleteUser(userId);
  if (error) throw new Error(`local fixture auth cleanup failed: ${error.code ?? "unknown"}`);
}

export async function runCleanupSteps(steps: Array<{ label: string; run: () => Promise<void> }>) {
  const failures: string[] = [];
  for (const step of steps) {
    try {
      await step.run();
    } catch (error) {
      const code =
        typeof error === "object" && error !== null && "code" in error
          ? String((error as { code?: unknown }).code ?? "unknown")
          : "unknown";
      failures.push(`${step.label} [${code}]`);
    }
  }
  if (failures.length > 0) {
    const summary = failures.join(", ");
    console.error(`Local fixture cleanup failures after all attempts: ${summary}`);
    throw new Error(`Local fixture cleanup incomplete: ${summary}`);
  }
}

export function assertSafeBusinessError(
  error: { code?: string; message?: string } | null,
  expectedCode: string,
) {
  if (!error) throw new Error(`expected business error ${expectedCode}`);
  if (error.code !== expectedCode && !error.message?.includes(expectedCode)) {
    throw new Error(`unexpected sanitized business error code: ${error.code ?? "unknown"}`);
  }
}
