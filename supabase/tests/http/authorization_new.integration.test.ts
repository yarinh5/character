import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  acquireOperatorWindow,
  assertSafeBusinessError,
  assertNoFixtureEvents,
  createServiceClient,
  createSyntheticUser,
  deleteAuthUser,
  deleteByEq,
  deleteFixtureEventsForOwnership,
  insertRow,
  localHttpReady,
  seedCharacter,
  seedClientMessage,
  seedConversation,
  seedNewWorkItem,
  seedOperator,
  seedWallet,
  setRole,
  signInSyntheticUser,
  runCleanupSteps,
  type HttpClient,
  type OperatorWindowRpc,
} from "./v4_3_http_fixtures";

const ids = {
  character: "00000000-0000-4000-8000-000000010301",
  conversation: "00000000-0000-4000-8000-000000010401",
  workItem: "00000000-0000-4000-8000-000000010501",
  message: "00000000-0000-4000-8000-000000010601",
  assignedOperator: "00000000-0000-4000-8000-000000010701",
  unassignedOperator: "00000000-0000-4000-8000-000000010702",
  blockedOperator: "00000000-0000-4000-8000-000000010703",
  competingOperator: "00000000-0000-4000-8000-000000010704",
};

const prefix = "v4-3-c-new";
const emails = {
  owner: `${prefix}-owner@example.invalid`,
  other: `${prefix}-other@example.invalid`,
  assigned: `${prefix}-assigned@example.invalid`,
  unassigned: `${prefix}-unassigned@example.invalid`,
  blocked: `${prefix}-blocked@example.invalid`,
  competing: `${prefix}-competing@example.invalid`,
};

const suite = describe.skipIf(!localHttpReady);

suite("V4-3-C HTTP NEW authorization", () => {
  let admin: HttpClient;
  const users: Array<{ id: string; email: string }> = [];
  let ownerClient: HttpClient;
  let otherClient: HttpClient;
  let separateTab: HttpClient;
  let displacedWrite: OperatorWindowRpc;
  let assignedWrite: OperatorWindowRpc;
  let competingWrite: OperatorWindowRpc;
  let unassignedRead: OperatorWindowRpc;
  let blockedRead: OperatorWindowRpc;

  beforeAll(async () => {
    admin = createServiceClient();
    const owner = await createSyntheticUser(admin, emails.owner, (user) =>
      users.push({ id: user.id, email: emails.owner }),
    );
    const other = await createSyntheticUser(admin, emails.other, (user) =>
      users.push({ id: user.id, email: emails.other }),
    );
    const assignedUser = await createSyntheticUser(admin, emails.assigned, (user) =>
      users.push({ id: user.id, email: emails.assigned }),
    );
    const unassignedUser = await createSyntheticUser(admin, emails.unassigned, (user) =>
      users.push({ id: user.id, email: emails.unassigned }),
    );
    const blockedUser = await createSyntheticUser(admin, emails.blocked, (user) =>
      users.push({ id: user.id, email: emails.blocked }),
    );
    const competingUser = await createSyntheticUser(admin, emails.competing, (user) =>
      users.push({ id: user.id, email: emails.competing }),
    );
    await Promise.all([
      setRole(admin, assignedUser.user.id, "operator"),
      setRole(admin, unassignedUser.user.id, "operator"),
      setRole(admin, blockedUser.user.id, "operator"),
      setRole(admin, competingUser.user.id, "operator"),
    ]);
    await Promise.all([
      seedOperator(admin, ids.assignedOperator, assignedUser.user.id, "V4-3-C assigned"),
      seedOperator(admin, ids.unassignedOperator, unassignedUser.user.id, "V4-3-C unassigned"),
      seedOperator(admin, ids.blockedOperator, blockedUser.user.id, "V4-3-C blocked"),
      seedOperator(admin, ids.competingOperator, competingUser.user.id, "V4-3-C competing"),
    ]);
    await seedCharacter(admin, ids.character, "V4-3-C HTTP character");
    await seedConversation(admin, ids.conversation, owner.user.id, ids.character);
    await seedClientMessage(admin, ids.message, ids.conversation, owner.user.id);
    await seedNewWorkItem(
      admin,
      ids.workItem,
      ids.conversation,
      owner.user.id,
      ids.character,
      ids.message,
    );
    await Promise.all([
      insertRow(admin, "character_operator_assignments", {
        character_id: ids.character,
        operator_id: ids.assignedOperator,
      }),
      insertRow(admin, "character_operator_assignments", {
        character_id: ids.character,
        operator_id: ids.blockedOperator,
      }),
      insertRow(admin, "character_operator_assignments", {
        character_id: ids.character,
        operator_id: ids.competingOperator,
      }),
      insertRow(admin, "operator_client_blocks", {
        operator_id: ids.blockedOperator,
        client_id: owner.user.id,
        reason: "V4-3-C synthetic block",
        created_by_operator_id: ids.blockedOperator,
      }),
    ]);
    const assigned = await signInSyntheticUser(emails.assigned, assignedUser.password);
    const unassigned = await signInSyntheticUser(emails.unassigned, unassignedUser.password);
    const blocked = await signInSyntheticUser(emails.blocked, blockedUser.password);
    const competing = await signInSyntheticUser(emails.competing, competingUser.password);
    unassignedRead = await acquireOperatorWindow(unassigned, unassignedUser.user.id);
    blockedRead = await acquireOperatorWindow(blocked, blockedUser.user.id);
    competingWrite = await acquireOperatorWindow(competing, competingUser.user.id);
    displacedWrite = await acquireOperatorWindow(assigned, assignedUser.user.id);
    expect(await displacedWrite("operator_work_window_current", {})).toMatchObject({
      data: true,
      error: null,
    });
    separateTab = await signInSyntheticUser(emails.assigned, assignedUser.password);
    assignedWrite = await acquireOperatorWindow(separateTab, assignedUser.user.id);
    ownerClient = await signInSyntheticUser(emails.owner, owner.password);
    otherClient = await signInSyntheticUser(emails.other, other.password);
  });

  afterAll(async () => {
    if (!admin) return;
    const ownedEventTokens = [...Object.values(ids), ...users.map((user) => user.id)];
    const steps: Array<{ label: string; run: () => Promise<void> }> = [
      {
        label: "fixture events before parent cleanup",
        run: async () => {
          await deleteFixtureEventsForOwnership(admin, ownedEventTokens);
        },
      },
      {
        label: "notifications",
        run: async () => {
          const { error } = await admin
            .from("notifications")
            .delete()
            .eq("conversation_id", ids.conversation);
          if (error) throw error;
        },
      },
      ...users
        .filter((user) => user.email === emails.owner)
        .flatMap(({ id }) => [
          {
            label: "fixture client charges",
            run: () => deleteByEq(admin, "credit_transactions", "user_id", id),
          },
          {
            label: "fixture client wallet",
            run: () => deleteByEq(admin, "credit_wallets", "user_id", id),
          },
        ]),
      {
        label: "messages",
        run: async () => {
          const { error } = await admin
            .from("messages")
            .delete()
            .eq("conversation_id", ids.conversation);
          if (error) throw error;
        },
      },
      {
        label: "handling cycles",
        run: async () =>
          deleteByEq(admin, "conversation_handling_cycles", "conversation_id", ids.conversation),
      },
      {
        label: "operator blocks",
        run: async () =>
          deleteByEq(admin, "operator_client_blocks", "client_id", users[0]?.id ?? ""),
      },
      {
        label: "character assignments",
        run: async () =>
          deleteByEq(admin, "character_operator_assignments", "character_id", ids.character),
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
        label: "character",
        run: async () => deleteByEq(admin, "characters", "id", ids.character),
      },
      ...[
        ids.assignedOperator,
        ids.unassignedOperator,
        ids.blockedOperator,
        ids.competingOperator,
      ].map((operatorId) => ({
        label: `operator ${operatorId}`,
        run: async () => deleteByEq(admin, "operators", "id", operatorId),
      })),
      ...users.flatMap((user) => [
        {
          label: `user role ${user.id}`,
          run: async () => deleteByEq(admin, "user_roles", "user_id", user.id),
        },
        {
          label: `profile ${user.id}`,
          run: async () => deleteByEq(admin, "profiles", "user_id", user.id),
        },
        {
          label: `Auth user ${user.id}`,
          run: async () => deleteAuthUser(admin, user.id),
        },
      ]),
      {
        label: "fixture events created during cleanup",
        run: async () => {
          await deleteFixtureEventsForOwnership(admin, ownedEventTokens);
        },
      },
      {
        label: "fixture event residue verification",
        run: async () => assertNoFixtureEvents(admin, ownedEventTokens),
      },
    ];
    await runCleanupSteps(steps);
  });

  it("filters NEW queue by assignment and operator block", async () => {
    const assignedResult = await assignedWrite("get_operator_new_queue", {});
    expect(assignedResult.error).toBeNull();
    expect(assignedResult.data).toHaveLength(1);
    expect(assignedResult.data?.[0]?.work_item_id).toBe(ids.workItem);

    const unassignedResult = await unassignedRead("get_operator_new_queue", {});
    expect(unassignedResult.error).toBeNull();
    expect(unassignedResult.data).toHaveLength(0);

    const blockedResult = await blockedRead("get_operator_new_queue", {});
    expect(blockedResult.error).toBeNull();
    expect(blockedResult.data).toHaveLength(0);
  });

  it("replaces the old grant, rejecting stale and headerless claims without losing the winner", async () => {
    expect(await displacedWrite("operator_work_window_current", {})).toMatchObject({
      data: false,
      error: null,
    });
    for (const result of [
      await displacedWrite("claim_new_conversation", { _work_item_id: ids.workItem }),
      await displacedWrite("operator_heartbeat", {}),
    ]) {
      expect(result.error?.code).toBe("42501");
      expect(result.error?.message).toContain("operator_work_window_required");
    }
    const denied = await separateTab.rpc("claim_new_conversation", { _work_item_id: ids.workItem });
    expect(denied.error?.code).toBe("42501");
    expect(denied.error?.message).toContain("operator_work_window_required");
    expect(await displacedWrite("release_operator_work_window", {})).toMatchObject({
      data: false,
      error: null,
    });
    expect(await assignedWrite("operator_work_window_current", {})).toMatchObject({
      data: true,
      error: null,
    });
  });

  it("does not return fresh queue data to the displaced worker window", async () => {
    const stale = await displacedWrite("get_operator_new_queue", {});
    if (stale.error) {
      expect(stale.error.code).toBe("42501");
      expect(stale.data).toBeNull();
    } else {
      expect(stale.data).toEqual([]);
    }
  });

  it("allows one assigned claim and rejects a competing operator", async () => {
    const claim = await assignedWrite("claim_new_conversation", { _work_item_id: ids.workItem });
    expect(claim.error).toBeNull();
    expect(claim.data).toMatchObject({ claimed: true, already_claimed: false });

    const competingClaim = await competingWrite("claim_new_conversation", {
      _work_item_id: ids.workItem,
    });
    assertSafeBusinessError(competingClaim.error, "conversation_already_claimed");

    const { count, error } = await admin
      .from("conversation_handling_cycles")
      .select("id", { count: "exact", head: true })
      .eq("conversation_id", ids.conversation)
      .is("ended_at", null);
    expect(error).toBeNull();
    expect(count).toBe(1);
  });

  it("keeps owner conversation and message reads private to the owner", async () => {
    const ownerConversation = await ownerClient
      .from("conversations")
      .select("id")
      .eq("id", ids.conversation);
    expect(ownerConversation.error).toBeNull();
    expect(ownerConversation.data).toHaveLength(1);

    const otherConversation = await otherClient
      .from("conversations")
      .select("id")
      .eq("id", ids.conversation);
    expect(otherConversation.error).toBeNull();
    expect(otherConversation.data).toHaveLength(0);

    const ownerMessages = await ownerClient
      .from("messages")
      .select("id")
      .eq("conversation_id", ids.conversation);
    expect(ownerMessages.error).toBeNull();
    expect(ownerMessages.data).toHaveLength(1);

    const otherMessages = await otherClient
      .from("messages")
      .select("id")
      .eq("conversation_id", ids.conversation);
    expect(otherMessages.error).toBeNull();
    expect(otherMessages.data).toHaveLength(0);
  });

  it("settles one text debit for concurrent sends and a retry after a lost response", async () => {
    const clientId = users.find((user) => user.email === emails.owner)!.id;
    await seedWallet(admin, clientId, 20);
    const args = {
      _conversation_id: ids.conversation,
      _content: "concurrent client text",
      _accepted_price_credits: 10,
      _idempotency_key: crypto.randomUUID(),
    };
    const send = () => ownerClient.rpc("send_client_message", args);
    const responses = await Promise.all([send(), send(), send(), send()]);
    const retry = await send();
    expect(retry.error).toBeNull();
    expect(retry.data).toMatchObject({
      balance: 10,
      price_credits: 10,
      message: { id: expect.any(String), content: args._content },
    });
    for (const response of responses) {
      expect(response.error).toBeNull();
      expect(response.data.message.id).toBe(retry.data.message.id);
      expect(response.data.balance).toBe(10);
    }
    const conflict = await ownerClient.rpc("send_client_message", {
      ...args,
      _content: "different",
    });
    expect(conflict.error?.message).toBe("client_text_send_idempotency_conflict");

    const [messages, ledger, wallet] = await Promise.all([
      ownerClient
        .from("messages")
        .select("id")
        .eq("conversation_id", ids.conversation)
        .eq("content", args._content),
      admin
        .from("credit_transactions")
        .select("message_id,amount,balance_after")
        .eq("user_id", clientId),
      ownerClient.from("credit_wallets").select("balance").eq("user_id", clientId).single(),
    ]);
    for (const result of [messages, ledger, wallet]) expect(result.error).toBeNull();
    expect(messages.data).toEqual([{ id: retry.data.message.id }]);
    expect(ledger.data).toEqual([
      { message_id: retry.data.message.id, amount: -10, balance_after: 10 },
    ]);
    expect(wallet.data?.balance).toBe(10);
  });
});
