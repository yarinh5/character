import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  acquireOperatorWindow,
  cleanupPaidStickerReceipts,
  type HttpClient,
  seedStickerFixture,
  verifiedLocalFixtureDbContainer,
} from "../../supabase/tests/http/v4_3_http_fixtures";

const id = "a".repeat(64);
const project = "isolated-http-fixture";
const engine = "11111111-2222-4333-8444-555555555555";

describe("synthetic operator work window", () => {
  const worker = "00000000-0000-4000-8000-000000000101";
  const other = "00000000-0000-4000-8000-000000000102";
  const token = "00000000-0000-4000-8000-000000000103";
  const grant = { acquired: true, user_id: worker, window_token: token };

  function tab(userId: string, data: unknown = grant) {
    const getSession = vi.fn(async () => ({
      data: { session: { user: { id: userId } } },
      error: null,
    }));
    const setHeader = vi.fn(() => ({ data: { reservation_id: "same" }, error: null }));
    const rpc = vi.fn((name: string) =>
      name === "acquire_operator_work_window" ? { data, error: null } : { setHeader },
    );
    return {
      client: { auth: { getSession }, rpc } as unknown as HttpClient,
      rpc,
      setHeader,
      getSession,
    };
  }

  it("uses one verified grant for both parallel requests without modifying plain RPCs", async () => {
    const primary = tab(worker);
    const parallel = tab(worker);
    const write = await acquireOperatorWindow(primary.client, worker);
    const args = { _conversation_id: "conversation", _asset_id: "asset" };
    await Promise.all([
      write("reserve_character_media_for_delivery", args),
      write("reserve_character_media_for_delivery", args, parallel.client),
    ]);
    primary.client.rpc("get_operator_new_queue");
    expect(primary.rpc.mock.calls).toEqual([
      ["acquire_operator_work_window"],
      ["reserve_character_media_for_delivery", args],
      ["get_operator_new_queue"],
    ]);
    expect(parallel.rpc.mock.calls).toEqual([["reserve_character_media_for_delivery", args]]);
    for (const writer of [primary, parallel]) {
      expect(writer.setHeader.mock.calls).toEqual([["x-operator-window", token]]);
    }
  });

  it("binds reads to the original account and never forwards the grant after an account change", async () => {
    const primary = tab(worker);
    const window = await acquireOperatorWindow(primary.client, worker);
    const build = vi.fn(() => ({ setHeader: primary.setHeader }));
    await window.read(build);
    expect(build).toHaveBeenCalledWith(primary.client);
    expect(primary.setHeader).toHaveBeenCalledWith("x-operator-window", token);
    primary.getSession.mockResolvedValue({
      data: { session: { user: { id: other } } },
      error: null,
    });
    await expect(window.read(build)).rejects.toThrow(/identity/);
    expect(build).toHaveBeenCalledTimes(1);
    expect(primary.setHeader).toHaveBeenCalledTimes(1);
  });

  it("rejects a different account before acquiring or forwarding the window", async () => {
    const wrong = tab(other);
    await expect(acquireOperatorWindow(wrong.client, worker)).rejects.toThrow(/identity/);
    const primary = tab(worker);
    const write = await acquireOperatorWindow(primary.client, worker);
    await expect(write("claim_new_conversation", {}, wrong.client)).rejects.toThrow(/identity/);
    expect(wrong.rpc).not.toHaveBeenCalled();
    primary.getSession.mockResolvedValue({
      data: { session: { user: { id: other } } },
      error: null,
    });
    await expect(write("claim_new_conversation", {})).rejects.toThrow(/identity/);
    expect(primary.setHeader).not.toHaveBeenCalled();
  });

  it.each([
    { acquired: false },
    { ...grant, user_id: other },
    { ...grant, window_token: undefined },
    { ...grant, window_token: "invalid" },
  ])("fails closed for denied or invalid grant %#", async (response) => {
    const primary = tab(worker, response);
    await expect(acquireOperatorWindow(primary.client, worker)).rejects.toThrow(/window/);
    expect(primary.setHeader).not.toHaveBeenCalled();
    expect(primary.rpc).toHaveBeenCalledTimes(1);
  });
});

it("seeds ready Gift, paid non-Gift and free non-Gift controls in the same collection", async () => {
  const stickers: unknown[] = [];
  const client = {
    from: (table: string) => ({
      insert: (row: unknown) => {
        if (table === "stickers") stickers.push(row);
        return { error: null };
      },
    }),
  } as unknown as HttpClient;
  await seedStickerFixture(
    client,
    "collection",
    { gift: "gift", paid: "paid", free: "free" },
    "character",
  );
  const ready = { collection_id: "collection", is_active: true, ingest_status: "ready" };
  expect(stickers).toHaveLength(3);
  expect(stickers).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ ...ready, id: "gift", is_gift: true, price_credits: 7 }),
      expect.objectContaining({ ...ready, id: "paid", is_gift: false, price_credits: 7 }),
      expect.objectContaining({ ...ready, id: "free", is_gift: false, price_credits: 0 }),
    ]),
  );
});

const inspect = (label = project, name = project) =>
  JSON.stringify([
    {
      Id: id,
      Name: `/supabase_db_${name}`,
      Config: { Labels: { "com.supabase.cli.project": label } },
      State: { Running: true },
    },
  ]);

describe("local HTTP fixture DB target", () => {
  beforeEach(() => {
    vi.stubEnv("SUPABASE_LOCAL_DB_CONTAINER", id);
    vi.stubEnv("PRODUCT_TEST_PROJECT_ID", project);
    vi.stubEnv("PRODUCT_TEST_ENGINE_ID", engine);
  });

  afterEach(() => {
    vi.unstubAllEnvs();
  });

  it("rejects malformed Gift receipt cleanup scope before resolving the DB target", async () => {
    vi.stubEnv("SUPABASE_LOCAL_DB_CONTAINER", undefined);
    const scope = {
      conversation: engine,
      operator: engine,
      owner: engine,
      other: engine,
      operatorUser: engine,
      idempotency: engine,
    };
    for (const field of Object.keys(scope)) {
      await expect(cleanupPaidStickerReceipts({ ...scope, [field]: "invalid" })).rejects.toThrow(
        /complete UUID scope/,
      );
    }
    await expect(cleanupPaidStickerReceipts(scope)).rejects.toThrow(/identity is missing/);
  });

  it("uses only the admitted container ID after the Engine and label match", () => {
    const command = vi.fn().mockReturnValueOnce(`${engine}\n`).mockReturnValueOnce(inspect());

    expect(verifiedLocalFixtureDbContainer(command)).toBe(id);
    expect(command.mock.calls.map(([args]) => args)).toEqual([
      ["info", "--format", "{{.ID}}"],
      ["inspect", id],
    ]);
  });

  it("blocks partial and QA pins without querying Docker", () => {
    const command = vi.fn();
    vi.stubEnv("PRODUCT_TEST_ENGINE_ID", undefined);
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/paired non-QA/);
    vi.stubEnv("PRODUCT_TEST_ENGINE_ID", engine);
    vi.stubEnv("PRODUCT_TEST_PROJECT_ID", "qmgkmsarzfjnqltljkjl");
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/paired non-QA/);
    expect(command).not.toHaveBeenCalled();
  });

  it("blocks a changed Engine or a container belonging to QA", () => {
    const command = vi.fn();
    command.mockReturnValueOnce("22222222-2222-4333-8444-555555555555\n");
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/Engine identity changed/);
    expect(command).toHaveBeenCalledTimes(1);

    command.mockReset();
    command
      .mockReturnValueOnce(`${engine}\n`)
      .mockReturnValueOnce(inspect("qmgkmsarzfjnqltljkjl", "qmgkmsarzfjnqltljkjl"));
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/does not match/);
    expect(command.mock.calls.map(([args]) => args)).toEqual([
      ["info", "--format", "{{.ID}}"],
      ["inspect", id],
    ]);
  });

  it("blocks missing or malformed runner-selected DB identity", () => {
    const command = vi.fn();
    vi.stubEnv("SUPABASE_LOCAL_DB_CONTAINER", undefined);
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/identity is missing/);
    vi.stubEnv("SUPABASE_LOCAL_DB_CONTAINER", "supabase_db_qmgkmsarzfjnqltljkjl");
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/identity is missing/);
    expect(command).not.toHaveBeenCalled();
  });

  it("does not infer QA when no runner supplied a project", () => {
    const command = vi.fn();
    vi.stubEnv("PRODUCT_TEST_PROJECT_ID", undefined);
    vi.stubEnv("PRODUCT_TEST_ENGINE_ID", undefined);
    vi.stubEnv("PRODUCT_PROJECT_ID", undefined);
    vi.stubEnv("SUPABASE_LOCAL_PROJECT_ID", undefined);
    expect(() => verifiedLocalFixtureDbContainer(command)).toThrow(/identity is missing/);
    expect(command).not.toHaveBeenCalled();
  });
});
