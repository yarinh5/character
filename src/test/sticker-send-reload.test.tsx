import { act, renderHook } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { useStickerSend } from "@/hooks/useStickerSend";

const requests = vi.hoisted(() => [] as { key: string; conversation: string }[]);
const response = vi.hoisted(() => ({ lost: true }));
vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: async (_name: string, args: { _idempotency_key: string; _conversation_id: string }) => {
      requests.push({ key: args._idempotency_key, conversation: args._conversation_id });
      return response.lost
        ? { data: null, error: { message: "response_unavailable" } }
        : {
            data: { message: { id: "message-a" }, already_sent: requests.length > 1 },
            error: null,
          };
    },
  },
}));

beforeEach(() => {
  sessionStorage.clear();
  requests.length = 0;
  response.lost = true;
});

it("uses a new key for a deliberate second purchase after the first receipt is confirmed", async () => {
  const first = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-a"));
  await act(async () => {
    await first.result.current.send("gift-a", 20);
  });
  first.unmount();

  response.lost = false;
  const retry = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-a"));
  await act(async () => {
    await retry.result.current.send("gift-a", 20);
  });
  retry.unmount();

  const next = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-a"));
  await act(async () => {
    await next.result.current.send("gift-a", 20);
  });
  expect(requests[1].key).toBe(requests[0].key);
  expect(requests[2].key).not.toBe(requests[0].key);
});

it("keeps a client's uncertain send key after remount and isolates other users and chats", async () => {
  const first = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-a"));
  await act(async () => {
    await first.result.current.send("gift-a", 20);
  });
  first.unmount();

  const retry = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-a"));
  await act(async () => {
    await retry.result.current.send("gift-a", 20);
  });
  retry.unmount();

  const otherChat = renderHook(() => useStickerSend("chat-b", "client", null, 0, "client-a"));
  await act(async () => {
    await otherChat.result.current.send("gift-a", 20);
  });
  otherChat.unmount();

  const otherUser = renderHook(() => useStickerSend("chat-a", "client", null, 0, "client-b"));
  await act(async () => {
    await otherUser.result.current.send("gift-a", 20);
  });

  expect(requests[1].key).toBe(requests[0].key);
  expect(requests[2].key).not.toBe(requests[0].key);
  expect(requests[3].key).not.toBe(requests[0].key);
});
