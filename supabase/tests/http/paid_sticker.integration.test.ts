import { randomUUID } from "node:crypto";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  assertSafeBusinessError,
  cleanupPaidStickerReceipts,
  createServiceClient,
  createSyntheticUser,
  deleteAuthUser,
  deleteByEq,
  fixtureEventRowBelongsToOwnership,
  insertRow,
  localHttpReady,
  localStickersEnabled,
  type PaidStickerScope,
  readPaidStickerState,
  seedCharacter,
  seedConversation,
  seedOperator,
  seedStickerFixture,
  seedWallet,
  setRole,
  signInSyntheticUser,
  runCleanupSteps,
  verifiedLocalFixtureDbContainer,
} from "./v4_3_http_fixtures";

const paidStickerRequired = process.env.SUPABASE_LOCAL_PAID_STICKER_REQUIRED === "1";
const suite = describe.skipIf(!paidStickerRequired && (!localHttpReady || !localStickersEnabled));
const ids = {
  character: randomUUID(),
  conversation: randomUUID(),
  secondCharacter: randomUUID(),
  secondConversation: randomUUID(),
  workItem: randomUUID(),
  operator: randomUUID(),
  collection: randomUUID(),
  idempotency: randomUUID(),
};
const stickers = { gift: randomUUID(), paid: randomUUID(), free: randomUUID() };
const request = {
  _conversation_id: ids.conversation,
  _sticker_id: stickers.gift,
  _idempotency_key: ids.idempotency,
};
const purchase = { ...request, _accepted_price_credits: 7 };
const emails = {
  owner: "v4-3-c-sticker-owner@example.invalid",
  other: "v4-3-c-sticker-other@example.invalid",
  operator: "v4-3-c-sticker-operator@example.invalid",
};

suite("V4-3-C HTTP paid Gift authorization and idempotency", () => {
  let admin: ReturnType<typeof createServiceClient>;
  const users: string[] = [];
  let eventBaseline: Awaited<ReturnType<typeof readEventIds>>;
  let beforeSend: Awaited<ReturnType<typeof readEventIds>>;
  let scope: PaidStickerScope;
  let ownerClient: Awaited<ReturnType<typeof signInSyntheticUser>>;
  let otherClient: Awaited<ReturnType<typeof signInSyntheticUser>>;

  async function readEventIds() {
    const [notifications, analytics, audits] = await Promise.all([
      admin.from("notifications").select("id", { count: "exact" }),
      admin.from("analytics_events").select("id", { count: "exact" }),
      admin.from("audit_logs").select("id", { count: "exact" }),
    ]);
    for (const result of [notifications, analytics, audits]) {
      if (result.error) throw result.error;
      if (result.count !== result.data?.length) throw new Error("incomplete event baseline");
    }
    return {
      notifications: new Set((notifications.data ?? []).map((row) => row.id)),
      analytics: new Set((analytics.data ?? []).map((row) => row.id)),
      audits: new Set((audits.data ?? []).map((row) => row.id)),
    };
  }

  beforeAll(async () => {
    if (paidStickerRequired && (!localHttpReady || !localStickersEnabled)) {
      throw new Error("Paid-sticker HTTP requires local auth and the verified sticker flag window");
    }
    verifiedLocalFixtureDbContainer();
    const service = createServiceClient();
    await assertIsolatedOperator(service, []);
    admin = service;
    eventBaseline = await readEventIds();
    const owner = await createSyntheticUser(admin, emails.owner, (user) => users.push(user.id));
    const other = await createSyntheticUser(admin, emails.other, (user) => users.push(user.id));
    const operator = await createSyntheticUser(admin, emails.operator, (user) =>
      users.push(user.id),
    );
    await setRole(admin, operator.user.id, "operator");
    await seedOperator(admin, ids.operator, operator.user.id, "V4-3-C sticker operator");
    await seedCharacter(admin, ids.character, "V4-3-C sticker character");
    await insertRow(admin, "character_operator_assignments", {
      character_id: ids.character,
      operator_id: ids.operator,
    });
    await seedConversation(admin, ids.conversation, owner.user.id, ids.character, ids.operator);
    // This character has no collection of its own and no holder. A paid Gift
    // from the original character must still appear, unlike its ordinary stickers.
    await seedCharacter(admin, ids.secondCharacter, "V4-3-C second sticker character");
    await seedConversation(admin, ids.secondConversation, owner.user.id, ids.secondCharacter);
    await insertRow(admin, "conversation_work_items", {
      id: ids.workItem,
      conversation_id: ids.conversation,
      client_id: owner.user.id,
      character_id: ids.character,
      status: "assigned",
      responsible_operator_id: ids.operator,
      assigned_at: new Date().toISOString(),
    });
    await insertRow(admin, "conversation_handling_cycles", {
      conversation_id: ids.conversation,
      work_item_id: ids.workItem,
      operator_id: ids.operator,
    });
    await seedStickerFixture(admin, ids.collection, stickers, ids.character);
    await seedWallet(admin, owner.user.id, 20);
    await seedWallet(admin, other.user.id, 20);
    await seedWallet(admin, operator.user.id, 0);
    ownerClient = await signInSyntheticUser(emails.owner, owner.password);
    otherClient = await signInSyntheticUser(emails.other, other.password);
    scope = {
      owner: owner.user.id,
      other: other.user.id,
      operatorUser: operator.user.id,
      operator: ids.operator,
      conversation: ids.conversation,
      idempotency: ids.idempotency,
    };
    beforeSend = await readEventIds();
  });

  // Gift points are global, not restricted to character assignments. Require
  // an isolated recipient set before even the deliberately denied requests.
  async function assertIsolatedOperator(
    client = admin,
    expected = [{ id: ids.operator, user_id: scope.operatorUser }],
  ) {
    const { data, count, error } = await client
      .from("operators")
      .select("id,user_id", { count: "exact" })
      .eq("is_active", true)
      .is("deleted_at", null)
      .eq("presence_status", "online");
    if (error) throw error;
    expect(count).toBe(expected.length);
    expect(data).toEqual(expected);
  }

  afterAll(async () => {
    if (!admin) return;
    await runCleanupSteps([
      {
        label: "Gift point allocations, receipts and charges",
        run: async () => {
          if (scope) await cleanupPaidStickerReceipts(scope);
        },
      },
      {
        label: "notifications",
        run: async () => deleteByEq(admin, "notifications", "conversation_id", ids.conversation),
      },
      {
        label: "fixture event cleanup",
        run: async () => {
          if (!eventBaseline) throw new Error("paid-sticker event baseline is missing");
          const [notifications, analytics, audits] = await Promise.all([
            admin.from("notifications").select("id,type,user_id,metadata", { count: "exact" }),
            admin
              .from("analytics_events")
              .select("id,event_name,actor_user_id,conversation_id,character_id,operator_id", {
                count: "exact",
              }),
            admin.from("audit_logs").select("id,action", { count: "exact" }),
          ]);
          for (const result of [notifications, analytics, audits]) {
            if (result.error) throw result.error;
            if (result.count !== result.data?.length) throw new Error("incomplete event window");
          }
          const newNotifications = (notifications.data ?? []).filter(
            (row) => !eventBaseline.notifications.has(row.id),
          );
          const newAnalytics = (analytics.data ?? []).filter(
            (row) => !eventBaseline.analytics.has(row.id),
          );
          const newAudits = (audits.data ?? []).filter((row) => !eventBaseline.audits.has(row.id));
          const expectedAnalytics = [
            "client_message_sent",
            "conversation_started",
            "conversation_started",
            "first_message_sent",
            "new_claimed",
            "signup_completed",
            "signup_completed",
            "signup_completed",
          ];
          const tokens = [
            ...users,
            ids.character,
            ids.operator,
            ids.conversation,
            ids.secondCharacter,
            ids.secondConversation,
          ];
          if (
            ![ids.conversation, ids.secondConversation].every((id) =>
              newAnalytics.some(
                (row) => row.event_name === "conversation_started" && row.conversation_id === id,
              ),
            ) ||
            ![...newNotifications, ...newAnalytics].every((row) =>
              fixtureEventRowBelongsToOwnership(row, tokens),
            ) ||
            newAnalytics.some((row) => row.event_name === "paid_sticker_payout_completed") ||
            newNotifications.length !== 1 ||
            newNotifications[0]?.type !== "character_assignment" ||
            newAudits.length !== 0 ||
            newAnalytics
              .map((row) => row.event_name)
              .sort()
              .join("|") !== expectedAnalytics.sort().join("|")
          ) {
            throw new Error("paid-sticker fixture events do not match the isolated test window");
          }
          for (const row of newNotifications)
            await deleteByEq(admin, "notifications", "id", row.id);
          for (const row of newAnalytics) await deleteByEq(admin, "analytics_events", "id", row.id);
        },
      },
      {
        label: "messages",
        run: async () => deleteByEq(admin, "messages", "conversation_id", ids.conversation),
      },
      {
        label: "handling cycles",
        run: async () =>
          deleteByEq(admin, "conversation_handling_cycles", "conversation_id", ids.conversation),
      },
      {
        label: "work item",
        run: async () => deleteByEq(admin, "conversation_work_items", "id", ids.workItem),
      },
      {
        label: "conversation",
        run: async () => deleteByEq(admin, "conversations", "id", ids.conversation),
      },
      {
        label: "second conversation",
        run: async () => deleteByEq(admin, "conversations", "id", ids.secondConversation),
      },
      ...Object.values(stickers).map((id) => ({
        label: "sticker",
        run: () => deleteByEq(admin, "stickers", "id", id),
      })),
      {
        label: "sticker collection",
        run: async () => deleteByEq(admin, "sticker_collections", "id", ids.collection),
      },
      {
        label: "character assignments",
        run: async () =>
          deleteByEq(admin, "character_operator_assignments", "character_id", ids.character),
      },
      {
        label: "character",
        run: async () => deleteByEq(admin, "characters", "id", ids.character),
      },
      {
        label: "second character",
        run: async () => deleteByEq(admin, "characters", "id", ids.secondCharacter),
      },
      {
        label: "operator",
        run: async () => deleteByEq(admin, "operators", "id", ids.operator),
      },
      ...users.map((userId) => ({
        label: `wallet ${userId}`,
        run: async () => deleteByEq(admin, "credit_wallets", "user_id", userId),
      })),
      ...users.flatMap((userId) => [
        {
          label: `user role ${userId}`,
          run: async () => deleteByEq(admin, "user_roles", "user_id", userId),
        },
        {
          label: `profile ${userId}`,
          run: async () => deleteByEq(admin, "profiles", "user_id", userId),
        },
        {
          label: `Auth user ${userId}`,
          run: async () => deleteAuthUser(admin, userId),
        },
      ]),
      {
        label: "restore exact notification, analytics and audit baseline",
        run: async () => {
          expect(await readEventIds()).toEqual(eventBaseline);
        },
      },
    ]);
  });

  async function assertWallets(spent: number) {
    const { data, error } = await admin
      .from("credit_wallets")
      .select("user_id,balance,lifetime_earned,lifetime_spent")
      .in("user_id", users);
    expect(error).toBeNull();
    expect(data).toHaveLength(3);
    expect(data).toEqual(
      expect.arrayContaining([
        { user_id: scope.owner, balance: 20 - spent, lifetime_earned: 20, lifetime_spent: spent },
        { user_id: scope.other, balance: 20, lifetime_earned: 20, lifetime_spent: 0 },
        { user_id: scope.operatorUser, balance: 0, lifetime_earned: 0, lifetime_spent: 0 },
      ]),
    );
  }

  async function assertNoSendEffects() {
    const empty = await Promise.all([
      admin
        .from("messages")
        .select("id")
        .in("conversation_id", [ids.conversation, ids.secondConversation]),
      admin.from("message_stickers").select("id").in("sticker_id", Object.values(stickers)),
      admin
        .from("credit_transactions")
        .select("id")
        .in("user_id", users)
        .in("type", ["sticker_spend", "sticker_payout"]),
      admin.from("operator_point_transactions").select("id").eq("operator_id", ids.operator),
      admin.from("operator_point_wallets").select("operator_id").eq("operator_id", ids.operator),
      admin.from("client_level_progress").select("client_id").in("client_id", users),
    ]);
    for (const { data, error } of empty) {
      expect(error).toBeNull();
      expect(data).toEqual([]);
    }
    await assertWallets(0);
    expect(await readEventIds()).toEqual(beforeSend);
    expect(readPaidStickerState(scope)).toEqual({ attempts: 0, limits: 0, levels: 0, rewards: [] });
  }

  it("lists only the global paid Gift for both characters and rejects a zero-priced Gift", async () => {
    const invalid = await admin.from("stickers").update({ is_gift: true }).eq("id", stickers.free);
    expect(invalid.error?.code).toBe("23514");
    expect(invalid.error?.message).toContain("stickers_gift_positive_price_check");

    for (const conversation of [ids.conversation, ids.secondConversation]) {
      const { data, error } = await ownerClient
        .rpc("get_conversation_stickers", { _conversation_id: conversation })
        .eq("collection_id", ids.collection);
      expect(error).toBeNull();
      expect(data).toEqual([
        expect.objectContaining({ sticker_id: stickers.gift, price_credits: 7, scope: "global" }),
      ]);
      const unlocks = await ownerClient
        .rpc("get_conversation_gifts", { _conversation_id: conversation })
        .in("gift_id", Object.values(stickers));
      expect(unlocks.error).toBeNull();
      expect(unlocks.data).toEqual([
        expect.objectContaining({ gift_id: stickers.gift, price_credits: 7 }),
      ]);
    }
    await assertNoSendEffects();
  });

  it("denies another Client before any send effect, even with the correct price", async () => {
    await assertIsolatedOperator();
    for (const args of [request, purchase]) {
      const denied = await otherClient.rpc("send_client_sticker_message", args);
      assertSafeBusinessError(denied.error, "conversation_access_denied");
      expect(denied.data).toBeNull();
    }
    await assertNoSendEffects();
  });

  it("rejects free and paid non-Gifts on both APIs and missing, zero or stale Gift prices", async () => {
    await assertIsolatedOperator();
    for (const [sticker, price] of [
      [stickers.free, 0],
      [stickers.paid, 7],
    ] as const) {
      const ordinary = { ...request, _sticker_id: sticker };
      for (const args of [ordinary, { ...ordinary, _accepted_price_credits: price }]) {
        const denied = await ownerClient.rpc("send_client_sticker_message", args);
        assertSafeBusinessError(denied.error, "sticker_not_available");
        expect(denied.data).toBeNull();
      }
    }
    for (const args of [
      request,
      { ...request, _accepted_price_credits: 0 },
      { ...request, _accepted_price_credits: 6 },
    ]) {
      const denied = await ownerClient.rpc("send_client_sticker_message", args);
      assertSafeBusinessError(denied.error, "sticker_price_changed");
      expect(denied.data).toBeNull();
    }
    await assertNoSendEffects();
  });

  it("charges one Gift, replays its receipt and rejects reuse for a different item", async () => {
    await assertIsolatedOperator();
    const send = () => ownerClient.rpc("send_client_sticker_message", purchase);
    const responses = await Promise.all([send(), send()]);
    for (const result of responses) expect(result.error).toBeNull();
    const [first, concurrent] = responses.sort(
      (a, b) => Number(a.data.already_sent) - Number(b.data.already_sent),
    );
    expect(concurrent.data).toEqual({ ...first.data, already_sent: true });
    const retry = await ownerClient.rpc("send_client_sticker_message", purchase);
    expect(retry.error).toBeNull();
    expect(first.data).toMatchObject({
      already_sent: false,
      balance: 13,
      message: { id: expect.any(String) },
      message_sticker: { sticker_id: stickers.gift },
    });
    const messageId = first.data.message.id;
    expect(messageId).toBeTruthy();
    expect(retry.data).toEqual({ ...first.data, already_sent: true });
    expect(first.data.message_sticker.message_id).toBe(messageId);

    const abuse = await ownerClient.rpc("send_client_sticker_message", {
      ...purchase,
      _sticker_id: stickers.paid,
    });
    assertSafeBusinessError(abuse.error, "sticker_idempotency_key_reused");
    expect(abuse.data).toBeNull();

    const { data: messages, error: messagesError } = await admin
      .from("messages")
      .select("id,conversation_id,sender_id,content")
      .eq("conversation_id", ids.conversation);
    expect(messagesError).toBeNull();
    expect(messages).toEqual([
      {
        id: messageId,
        conversation_id: ids.conversation,
        sender_id: scope.owner,
        content: "[sticker]",
      },
    ]);

    const { data: stickerRows, error: stickerError } = await admin
      .from("message_stickers")
      .select(
        "id,message_id,sticker_id,is_gift_purchase,price_credits_snapshot,charged_transaction_id,payout_transaction_id,payer_client_id,payout_operator_id",
      )
      .eq("message_id", messageId);
    expect(stickerError).toBeNull();
    expect(stickerRows).toEqual([
      {
        id: first.data.message_sticker.id,
        message_id: messageId,
        sticker_id: stickers.gift,
        is_gift_purchase: true,
        price_credits_snapshot: 7,
        charged_transaction_id: expect.any(String),
        payer_client_id: scope.owner,
        payout_transaction_id: null,
        payout_operator_id: null,
      },
    ]);
    const chargeId = stickerRows?.[0].charged_transaction_id;

    const { data: transactions, error: transactionError } = await admin
      .from("credit_transactions")
      .select("id,message_id,user_id,type,amount,balance_after,reason")
      .eq("message_id", messageId);
    expect(transactionError).toBeNull();
    expect(transactions).toEqual([
      {
        id: chargeId,
        message_id: messageId,
        user_id: scope.owner,
        type: "sticker_spend",
        amount: -7,
        balance_after: 13,
        reason: "regular_gift_purchase",
      },
    ]);
    await assertWallets(7);

    const { data: points, error: pointsError } = await admin
      .from("operator_point_transactions")
      .select("id,event_type,amount,balance_after,gift_reward_event_id,source_client_message_id")
      .eq("operator_id", ids.operator);
    expect(pointsError).toBeNull();
    expect(points).toEqual([
      {
        id: expect.any(String),
        event_type: "gift_pool",
        amount: 0.7,
        balance_after: 0.7,
        gift_reward_event_id: expect.any(String),
        source_client_message_id: null,
      },
    ]);
    const { data: pointWallet, error: pointWalletError } = await admin
      .from("operator_point_wallets")
      .select("balance,lifetime_earned,lifetime_adjusted")
      .eq("operator_id", ids.operator);
    expect(pointWalletError).toBeNull();
    expect(pointWallet).toEqual([{ balance: 0.7, lifetime_earned: 0.7, lifetime_adjusted: 0 }]);
    expect(readPaidStickerState(scope)).toEqual({
      attempts: 1,
      limits: 1,
      levels: 1,
      rewards: [
        {
          actor: scope.owner,
          message: messageId,
          charge: chargeId,
          gift: true,
          status: "succeeded",
          price: 7,
          payout: null,
          payee: null,
          event: points?.[0].gift_reward_event_id,
          pool: 0.7,
          distributed: 0.7,
          unallocated: 0,
          eligible: 1,
          operator: ids.operator,
          amount: 0.7,
          transaction: points?.[0].id,
        },
      ],
    });
  });
});
