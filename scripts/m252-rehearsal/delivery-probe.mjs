// Inert on import. Use a dedicated, already authenticated SDK client, never
// a service key or the UI's channel (the SDK reuses channels by topic).
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const hosted = "https://qmgkmsarzfjnqltljkjl.supabase.co";
const local = "http://127.0.0.1:63301";
function requireProbe(ok, reason) {
  if (!ok) throw new Error("M252 delivery probe: " + reason);
}

export async function openProbe(client, { target, mode, conversation, account }) {
  requireProbe(
    (target === local || target === hosted) && client.supabaseUrl === target,
    "wrong target",
  );
  requireProbe(client.getChannels().length === 0, "use a separate observer");
  const warm = mode === "partition";
  const notice = mode === "notification";
  const staff = mode === "operator";
  requireProbe(warm || notice || staff || mode === "client", "unknown mode");
  if (!warm) {
    requireProbe(uuid.test(account) && (notice || uuid.test(conversation)), "scope required");
    const user = await client.auth.getUser();
    requireProbe(!user.error && user.data.user?.id === account, "wrong account");
  }
  const topic = warm
    ? "partition-check-" + crypto.randomUUID()
    : notice
      ? "notif-" + account
      : staff
        ? "op-chat-" + conversation
        : "client-chat:" + account + ":" + conversation;
  const channel = client.channel(topic, { config: { private: !warm && !staff } });
  let joined = false,
    changeFeedReady = !staff,
    interrupted = false,
    invalid = false,
    noticeCount = 0;
  const messages = new Map();
  const record = (id) => {
    if (!uuid.test(id)) {
      invalid = true;
      return;
    }
    messages.set(id, (messages.get(id) ?? 0) + 1);
  };
  if (staff) {
    // A successful Phoenix join can precede the Postgres subscription.
    channel.on("system", {}, ({ extension, status }) => {
      if (extension !== "postgres_changes") return;
      changeFeedReady = status === "ok";
      if (!changeFeedReady) interrupted = true;
    });
    channel.on(
      "postgres_changes",
      {
        event: "INSERT",
        schema: "public",
        table: "messages",
        filter: "conversation_id=eq." + conversation,
      },
      ({ new: row }) => {
        if (row?.conversation_id !== conversation) {
          invalid = true;
          return;
        }
        record(row.id);
      },
    );
  } else if (!warm) {
    channel.on("broadcast", { event: "INSERT" }, ({ payload }) => {
      if (!payload || Object.keys(payload).some((k) => k !== "id")) {
        invalid = true;
        return;
      }
      // Supabase can add an envelope UUID to an empty bell invalidation.
      // Never treat it as a notification row ID.
      if (notice) noticeCount++;
      else record(payload.id);
    });
  }
  const close = () => client.removeChannel(channel);
  try {
    await new Promise((resolve, reject) => {
      channel.subscribe((status) => {
        joined = status === "SUBSCRIBED";
        if (joined) resolve();
        else {
          interrupted = true;
          reject(new Error("M252 delivery probe: join failed"));
        }
      });
    });
  } catch (error) {
    await close();
    throw error;
  }
  const isLive = () => joined && changeFeedReady && !interrupted && !invalid;
  return {
    close,
    isLive,
    // Supply an independently confirmed, newly created row ID from the
    // controlled action. A read alone is not delivery evidence.
    async confirm(id) {
      requireProbe(!warm && uuid.test(id) && isLive(), "unusable observation");
      requireProbe(notice ? noticeCount > 0 : messages.get(id) === 1, "missing or repeated signal");
      const result = await client
        .from(notice ? "notifications" : "messages")
        .select("id")
        .eq("id", id)
        .eq(notice ? "user_id" : "conversation_id", notice ? account : conversation);
      requireProbe(
        isLive() && !result.error && result.data?.length === 1 && result.data[0].id === id,
        "authorized read failed",
      );
      requireProbe(notice || messages.get(id) === 1, "repeated signal");
      return { authorized: true, signals: notice ? noticeCount : 1 };
    },
  };
}
