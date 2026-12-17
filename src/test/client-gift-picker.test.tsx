import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { it, expect, vi } from "vitest";
import { StickerPicker } from "@/components/chat/StickerPicker";

const { rpc } = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
vi.mock("@/hooks/use-mobile", () => ({ useIsMobile: () => false }));
vi.mock("@/hooks/useStickerViewUrl", () => ({
  useConversationStickerViewUrl: () => ({ status: "ready", url: "/mock-sticker" }),
}));

it("a Client can only confirm a positively priced Gift, even with a cached free item", async () => {
  rpc
    .mockResolvedValueOnce({
      data: [
        { sticker_id: "old", collection_name: "אוסף", name: "חינם", price_credits: 0 },
        { sticker_id: "flower", collection_name: "אוסף", name: "פרח", price_credits: 20 },
      ],
      error: null,
    })
    .mockResolvedValueOnce({ data: { message: { id: "sent" } }, error: null });
  const onSent = vi.fn();
  render(
    <StickerPicker
      conversationId="chat"
      open
      role="client"
      onSent={onSent}
      onOpenChange={vi.fn()}
    />,
  );
  const gift = await screen.findByRole("button", { name: /פרח/ });
  expect(screen.queryByText("חינם")).not.toBeInTheDocument();
  expect(screen.getByText("20 קרדיטים")).toBeVisible();
  fireEvent.click(gift);
  expect(screen.getByRole("alertdialog")).toHaveTextContent("שליחת מתנה");
  expect(rpc).toHaveBeenCalledTimes(1);
  fireEvent.click(screen.getByRole("button", { name: "שלח" }));
  await waitFor(() => expect(onSent).toHaveBeenCalledTimes(1));
  expect(rpc).toHaveBeenLastCalledWith("send_client_sticker_message", {
    _sticker_id: "flower",
    _conversation_id: "chat",
    _accepted_price_credits: 20,
    _idempotency_key: expect.any(String),
  });
});
