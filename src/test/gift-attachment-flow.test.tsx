import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { MessageAttachment } from "@/components/chat/MessageAttachment";
import { OperatorMediaPicker } from "@/components/operator/OperatorMediaPicker";
import type { MessageAttachmentAccess } from "@/hooks/useMessageAttachmentAccessMap";

const rpc = vi.hoisted(() => vi.fn());
const toastError = vi.hoisted(() => vi.fn());

vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
vi.mock("@/hooks/use-mobile", () => ({ useIsMobile: () => false }));
vi.mock("@/components/chat/GiftAttachmentPreview", () => ({
  GiftAttachmentPreview: ({ attachmentId, enabled }: { attachmentId: string; enabled: boolean }) =>
    enabled ? <img alt="תצוגה מטושטשת של תמונה נעולה" data-attachment={attachmentId} /> : null,
}));
const original = vi.hoisted(() => vi.fn());
vi.mock("@/hooks/useMessageAttachmentUrl", () => ({
  useMessageAttachmentUrl: original,
}));
vi.mock("@/hooks/useMediaViewUrl", () => ({
  useMediaViewUrl: () => ({
    status: "ready",
    url: "blob:preview",
    retryAfterImageError: vi.fn(),
  }),
}));
vi.mock("sonner", () => ({ toast: { error: toastError, success: vi.fn() } }));

const attachment = {
  id: "00000000-0000-4000-8000-000000000701",
  message_id: "00000000-0000-4000-8000-000000000702",
  kind: "image",
  position: 0,
  caption: null,
  metadata: {},
  created_at: "2026-11-05T00:00:00.000Z",
};

const giftRequired: MessageAttachmentAccess = {
  access_mode: "standard",
  render_state: "gift_purchase_required",
  price_credits_snapshot: 100,
  is_unlocked: null,
  session_expires_at: null,
  view_mode: "paid_open",
  required_gift_id: "00000000-0000-4000-8000-000000000703",
  required_gift_name: "לב",
  required_gift_price_credits: 100,
  available_purchase_id: null,
};

const giftPurchased: MessageAttachmentAccess = {
  ...giftRequired,
  render_state: "gift_purchased",
  available_purchase_id: "00000000-0000-4000-8000-000000000704",
};

function pickerAsset() {
  return {
    byte_size: 1024,
    character_ids: ["character-a"],
    content_type: "image/webp",
    display_name: "Gift image",
    height: 512,
    id: "00000000-0000-4000-8000-000000000705",
    ingest_status: "ready",
    is_global: false,
    is_locked_reservable: false,
    is_reservable: true,
    is_reserved_by_me: false,
    locked_derivative_status: "ready",
    locked_images_enabled: false,
    locked_price_credits: null,
    media_tag_id: "tag-a",
    media_tag_name: "General",
    media_tags: [{ id: "tag-a", name: "General", character_id: "character-a" }],
    my_reservation_access_mode: null,
    my_reservation_expires_at: null,
    my_reservation_id: null,
    paid_open_price_credits: null,
    status: "available",
    width: 512,
  };
}

beforeEach(() => {
  rpc.mockReset();
  original
    .mockReset()
    .mockImplementation((_id: string, enabled: boolean) =>
      enabled
        ? { status: "ready", url: "blob:only-after-access", retryAfterImageError: vi.fn() }
        : { status: "idle", url: null },
    );
  toastError.mockReset();
  sessionStorage.clear();
});

const lockedPhoto = () => screen.getByRole("button", { name: "תמונה נעולה במתנה" });
const confirmOpen = () =>
  within(screen.getByRole("alertdialog")).getByRole("button", { name: "פתח תמונה ב־100 קרדיטים" });

describe("WP07 Gift attachment flow", () => {
  it("replays a lost Gift purchase after remount with the same user and attachment key", async () => {
    rpc.mockRejectedValueOnce(new Error("lost reply"));
    rpc.mockResolvedValueOnce({
      data: { purchase_id: giftPurchased.available_purchase_id, balance: 50 },
      error: null,
    });
    rpc.mockResolvedValueOnce({ data: { session_id: "restored" }, error: null });
    const props = {
      attachment,
      access: giftRequired,
      accessStatus: "ready" as const,
      refreshAccess: vi.fn().mockResolvedValue(giftPurchased),
      actorUserId: "client-a",
    };
    const page = render(<MessageAttachment {...props} />);
    fireEvent.click(lockedPhoto());
    fireEvent.click(confirmOpen());
    await waitFor(() => expect(toastError).toHaveBeenCalled());
    page.unmount();

    render(<MessageAttachment {...props} />);
    fireEvent.click(lockedPhoto());
    fireEvent.click(confirmOpen());
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(3));
    expect(rpc.mock.calls[2][0]).toBe("open_attachment_gift_purchase");
    expect(rpc.mock.calls[1][1]._idempotency_key).toBe(rpc.mock.calls[0][1]._idempotency_key);
    await waitFor(() => expect(sessionStorage.length).toBe(0));
  });

  it("one explicit price confirmation purchases and opens with independent idempotency keys", async () => {
    const active = {
      ...giftPurchased,
      render_state: "paid_open_active",
      session_expires_at: new Date(Date.now() + 60_000).toISOString(),
    };
    const refreshAccess = vi.fn().mockResolvedValue(active);
    const onBalanceChange = vi.fn();
    const onGiftSent = vi.fn();
    rpc
      .mockResolvedValueOnce({
        data: {
          purchase_id: giftPurchased.available_purchase_id,
          balance: 50,
          message: { id: "gift-message", conversation_id: "chat-a" },
        },
        error: null,
      })
      .mockResolvedValueOnce({
        data: { session_id: "session-a", expires_at: active.session_expires_at },
        error: null,
      });
    const props = {
      attachment,
      accessStatus: "ready" as const,
      refreshAccess,
      onBalanceChange,
      onGiftSent,
      conversationId: "chat-a",
    };
    const view = render(<MessageAttachment {...props} access={giftRequired} />);
    expect(lockedPhoto()).toHaveTextContent("לב · 100 קרדיטים");
    expect(lockedPhoto().querySelector(".lucide-gift")).toBeInTheDocument();
    expect(within(lockedPhoto()).getByAltText("תצוגה מטושטשת של תמונה נעולה")).toHaveAttribute(
      "data-attachment",
      attachment.id,
    );
    fireEvent.click(lockedPhoto());
    const dialog = screen.getByRole("alertdialog");
    expect(dialog).toHaveTextContent("100 קרדיטים");
    expect(within(dialog).getByAltText("תצוגה מטושטשת של תמונה נעולה")).toHaveAttribute(
      "data-attachment",
      attachment.id,
    );
    expect(confirmOpen()).toHaveTextContent("פתח תמונה ב־100 קרדיטים");
    expect(original.mock.calls.some(([, enabled]) => enabled)).toBe(false);
    expect(rpc).not.toHaveBeenCalled();
    fireEvent.click(confirmOpen());
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(2));
    expect(rpc).toHaveBeenNthCalledWith(1, "purchase_attachment_gift", {
      _attachment_id: attachment.id,
      _gift_id: giftRequired.required_gift_id,
      _accepted_price_credits: 100,
      _idempotency_key: expect.any(String),
    });
    expect(rpc).toHaveBeenNthCalledWith(2, "open_attachment_gift_purchase", {
      _attachment_id: attachment.id,
      _purchase_id: giftPurchased.available_purchase_id,
      _idempotency_key: expect.any(String),
    });
    expect(rpc.mock.calls[0][1]._idempotency_key).not.toBe(rpc.mock.calls[1][1]._idempotency_key);
    expect(onBalanceChange).toHaveBeenCalledExactlyOnceWith(50);
    expect(onGiftSent).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ id: "gift-message" }),
    );
    view.rerender(<MessageAttachment {...props} access={active} />);
    expect(await screen.findByRole("img", { name: "התמונה שנפתחה במתנה" })).toHaveAttribute(
      "src",
      "blob:only-after-access",
    );
  });

  it("after a paid but interrupted opening, retry the same entitlement, never the charge", async () => {
    rpc
      .mockResolvedValueOnce({
        data: { purchase_id: giftPurchased.available_purchase_id, balance: 0 },
        error: null,
      })
      .mockRejectedValueOnce(new Error("lost"))
      .mockResolvedValueOnce({ data: { session_id: "retry" }, error: null });
    const props = {
      attachment,
      accessStatus: "ready" as const,
      refreshAccess: vi.fn().mockResolvedValue(giftPurchased),
    };
    const page = render(<MessageAttachment {...props} access={giftRequired} />);
    fireEvent.click(lockedPhoto());
    fireEvent.click(confirmOpen());
    await waitFor(() => expect(props.refreshAccess).toHaveBeenCalled());
    page.rerender(<MessageAttachment {...props} access={giftPurchased} />);
    fireEvent.click(screen.getByRole("button", { name: "פתח תמונה" }));
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(3));
    expect(rpc.mock.calls[2]).toEqual(rpc.mock.calls[1]);
    expect(rpc.mock.calls.filter(([name]) => name === "purchase_attachment_gift")).toHaveLength(1);
  });

  it("only an already displayed photo stays open after expiry, closing does not restart the minute", async () => {
    vi.useFakeTimers();
    try {
      const active = {
        ...giftRequired,
        render_state: "paid_open_active",
        session_expires_at: new Date(Date.now() + 60_000).toISOString(),
      };
      const props = {
        attachment,
        accessStatus: "ready" as const,
        refreshAccess: vi.fn().mockResolvedValue(giftRequired),
      };
      const page = render(<MessageAttachment {...props} access={active} />);
      const open = () => {
        fireEvent.click(screen.getByRole("button", { name: "פתח תמונה" }));
        const image = screen.getByRole("img", { name: "התמונה שנפתחה במתנה" });
        fireEvent.load(image);
        return image;
      };
      open();
      await act(async () => vi.advanceTimersByTime(10_000));
      fireEvent.click(screen.getByRole("button", { name: "סגור" }));
      expect(screen.queryByRole("img", { name: "התמונה שנפתחה במתנה" })).toBeNull();
      const image = open();
      await act(async () => vi.advanceTimersByTime(51_000));
      page.rerender(<MessageAttachment {...props} access={giftRequired} />);
      expect(image).toBeVisible();
      fireEvent.click(screen.getByRole("button", { name: "סגור" }));
      expect(image).not.toBeInTheDocument();
      expect(lockedPhoto()).toBeEnabled();
      expect(rpc).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it("resumes after refresh and reconnect only until the original server deadline", async () => {
    vi.useFakeTimers();
    try {
      const props = {
        attachment,
        accessStatus: "ready" as const,
        refreshAccess: vi.fn().mockResolvedValue(giftRequired),
        access: {
          ...giftRequired,
          render_state: "paid_open_active",
          session_expires_at: new Date(Date.now() + 60_000).toISOString(),
        },
      };
      const resume = () => {
        fireEvent.click(screen.getByRole("button", { name: "פתח תמונה" }));
        fireEvent.load(screen.getByRole("img", { name: "התמונה שנפתחה במתנה" }));
        fireEvent.click(screen.getByRole("button", { name: "סגור" }));
      };
      const page = render(<MessageAttachment {...props} />);
      resume();
      await act(async () => vi.advanceTimersByTime(20_000));
      page.unmount();
      const refreshed = render(<MessageAttachment {...props} />);
      resume();
      await act(async () => vi.advanceTimersByTime(39_000));
      refreshed.rerender(<MessageAttachment {...props} accessGeneration={1} />);
      resume();
      expect(props.refreshAccess).not.toHaveBeenCalled();
      await act(async () => vi.advanceTimersByTime(1_000));
      expect(props.refreshAccess).toHaveBeenCalledTimes(1);
      expect(screen.queryByRole("button", { name: "פתח תמונה" })).not.toBeInTheDocument();
      expect(rpc).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it.each([null, 0, -1, NaN])("blocks a locked photo with invalid gift price %s", (price) => {
    render(
      <MessageAttachment
        attachment={attachment}
        access={{ ...giftRequired, required_gift_price_credits: price }}
        accessStatus="ready"
        refreshAccess={vi.fn()}
      />,
    );
    expect(lockedPhoto()).toBeDisabled();
    expect(lockedPhoto()).not.toHaveTextContent("קרדיטים");
    fireEvent.click(lockedPhoto());
    expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument();
    expect(rpc).not.toHaveBeenCalled();
    expect(original).not.toHaveBeenCalled();
  });

  it("clears an ambiguous purchase key once the server finds its paid entitlement", () => {
    const slot = `gift-purchase:client-a:${attachment.id}:${giftRequired.required_gift_id}`;
    sessionStorage.setItem(slot, "pending");
    render(
      <MessageAttachment
        attachment={attachment}
        actorUserId="client-a"
        access={giftPurchased}
        accessStatus="ready"
        refreshAccess={vi.fn()}
      />,
    );
    expect(screen.getByRole("button", { name: "פתח תמונה" })).toBeEnabled();
    expect(sessionStorage.getItem(slot)).toBeNull();
  });

  it("does not refresh away a loaded viewer when its minute expires offline", async () => {
    vi.useFakeTimers();
    try {
      const active = {
        ...giftRequired,
        render_state: "paid_open_active",
        session_expires_at: new Date(Date.now() + 60000).toISOString(),
      };
      const refreshAccess = vi.fn().mockRejectedValue(new Error("connection failed"));
      render(
        <MessageAttachment
          attachment={attachment}
          accessStatus="ready"
          access={active}
          refreshAccess={refreshAccess}
        />,
      );
      fireEvent.click(screen.getByRole("button", { name: "פתח תמונה" }));
      const image = screen.getByRole("img", { name: "התמונה שנפתחה במתנה" });
      fireEvent.load(image);
      await act(async () => vi.advanceTimersByTime(61000));
      expect(refreshAccess).not.toHaveBeenCalled();
      expect(image).toBeVisible();
      fireEvent.click(screen.getByRole("button", { name: "סגור" }));
      await act(async () => vi.advanceTimersByTime(10));
      expect(refreshAccess).toHaveBeenCalledTimes(1);
      expect(image).not.toBeInTheDocument();
    } finally {
      vi.useRealTimers();
    }
  });

  it("does not strand a stale open window when the server still sees time remaining", async () => {
    vi.useFakeTimers();
    try {
      const active = {
        ...giftRequired,
        render_state: "paid_open_active",
        session_expires_at: new Date(Date.now() - 1000).toISOString(),
      };
      const refreshAccess = vi.fn().mockResolvedValueOnce(active).mockResolvedValue(giftRequired);
      render(
        <MessageAttachment
          attachment={attachment}
          accessStatus="ready"
          access={active}
          refreshAccess={refreshAccess}
        />,
      );
      await act(async () => vi.advanceTimersByTime(10));
      expect(refreshAccess).toHaveBeenCalledTimes(1);
      expect(screen.getByRole("button", { name: "בדיקת זכאות מחדש" })).toBeEnabled();
      await act(async () =>
        fireEvent.click(screen.getByRole("button", { name: "בדיקת זכאות מחדש" })),
      );
      expect(refreshAccess).toHaveBeenCalledTimes(2);
      expect(rpc).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it.each(["Escape", "Cancel"])(
    "restores the actual trigger on %s without purchasing",
    async (action) => {
      const user = userEvent.setup();
      render(
        <MessageAttachment
          attachment={attachment}
          access={giftRequired}
          accessStatus="ready"
          refreshAccess={vi.fn()}
        />,
      );
      const trigger = lockedPhoto();
      trigger.focus();
      await user.keyboard("{Enter}");
      const cancel = await screen.findByRole("button", { name: "ביטול" });
      expect(cancel).toHaveFocus();
      await user.keyboard(action === "Escape" ? "{Escape}" : "{Enter}");
      await waitFor(() => expect(trigger).toHaveFocus());
      expect(rpc).not.toHaveBeenCalled();
    },
  );

  it.each(["rejected promise", "network response"])(
    "leaves the Gift purchase outcome unconfirmed after a %s and reuses its retry key",
    async (failure) => {
      const refreshAccess = vi.fn().mockResolvedValue(giftPurchased);
      if (failure === "rejected promise") {
        rpc.mockRejectedValueOnce(new Error("transport unavailable"));
      } else {
        rpc.mockResolvedValueOnce({
          data: null,
          error: { code: "", message: "TypeError: Failed to fetch" },
          status: 0,
        });
      }
      rpc.mockResolvedValueOnce({
        data: { purchase_id: giftPurchased.available_purchase_id, balance: 50 },
        error: null,
      });

      render(
        <MessageAttachment
          attachment={attachment}
          access={giftRequired}
          accessStatus="ready"
          refreshAccess={refreshAccess}
        />,
      );

      fireEvent.click(lockedPhoto());
      const confirm = confirmOpen();
      fireEvent.click(confirm);

      await waitFor(() =>
        expect(toastError).toHaveBeenCalledWith(
          "לא התקבל אישור לרכישת המתנה. נסו שוב לבדיקת התוצאה.",
        ),
      );
      const retry = lockedPhoto();
      expect(retry).toBeEnabled();
      fireEvent.click(retry);
      fireEvent.click(confirmOpen());

      await waitFor(() => expect(refreshAccess).toHaveBeenCalled());
      const purchaseCalls = rpc.mock.calls.filter(([name]) => name === "purchase_attachment_gift");
      expect(purchaseCalls).toHaveLength(2);
      expect(purchaseCalls[0][1]._idempotency_key).toBe(purchaseCalls[1][1]._idempotency_key);
    },
  );

  async function selectGift(actor: "operator" | "admin") {
    const reserve =
      actor === "admin"
        ? "reserve_admin_character_media_asset"
        : "reserve_character_media_for_delivery";
    rpc.mockImplementation(async (name: string) => {
      if (name === `get_${actor}_media_catalog`) return { data: [pickerAsset()], error: null };
      if (name === reserve) {
        return {
          data: {
            reservation_id: "00000000-0000-4000-8000-000000000706",
            expires_at: "2099-01-01T00:00:00.000Z",
            intended_access_mode: actor === "operator" ? "standard" : undefined,
          },
          error: null,
        };
      }
      if (name === "get_conversation_gifts") {
        return {
          data: [
            { gift_id: "free", name: "חינם", price_credits: 0 },
            { gift_id: giftRequired.required_gift_id, name: "לב", price_credits: 100 },
          ],
          error: null,
        };
      }
      if (name === "send_operator_gift_media_message" || name === "send_operator_media_message") {
        return {
          data: { message: { id: attachment.message_id }, already_sent: false },
          error: null,
        };
      }
      if (
        name === "release_character_media_reservation" ||
        name === "release_admin_character_media_reservation"
      ) {
        return { data: { released: true }, error: null };
      }
      throw new Error(`Unexpected RPC: ${name}`);
    });

    render(
      <OperatorMediaPicker
        actor={actor}
        characterId="character-a"
        conversationId="00000000-0000-4000-8000-000000000707"
        expectedCycleId="00000000-0000-4000-8000-000000000708"
        open
        onSent={() => true}
        onOpenChange={vi.fn()}
      />,
    );
    fireEvent.click(await screen.findByRole("button", { name: /Gift image/ }));
    await screen.findByRole("button", { name: "שלח מדיה" });
    const open = screen.getByRole("button", { name: "תמונה פתוחה" });
    expect(open).toHaveAttribute("aria-pressed", "true");
    const gift = screen.getByRole("button", { name: "במתנה" });
    fireEvent.click(gift);
    expect(gift).toHaveAttribute("aria-pressed", "true");
    const choices = await screen.findByLabelText("מתנה נדרשת לפתיחה");
    expect(screen.getByRole("button", { name: "שלח מדיה" })).toBeDisabled();
    expect(screen.queryByRole("spinbutton")).not.toBeInTheDocument();
    expect(screen.queryByRole("option", { name: /חינם/ })).not.toBeInTheDocument();
    expect(screen.getByRole("option", { name: /לב.*100 קרדיטים/ })).toBeVisible();
    fireEvent.change(choices, {
      target: { value: giftRequired.required_gift_id },
    });
  }

  it.each(["operator", "admin"] as const)(
    "%s binds the selected Gift to the reserved attachment send",
    async (actor) => {
      await selectGift(actor);
      fireEvent.click(screen.getByRole("button", { name: "שלח מדיה" }));

      await waitFor(() =>
        expect(rpc).toHaveBeenCalledWith("send_operator_gift_media_message", {
          _caption: "",
          _expected_cycle_id: "00000000-0000-4000-8000-000000000708",
          _gift_id: giftRequired.required_gift_id,
          _reservation_id: "00000000-0000-4000-8000-000000000706",
        }),
      );
      expect(rpc).not.toHaveBeenCalledWith("send_operator_media_message", expect.anything());
    },
  );

  it.each([
    ["admin", "תמונה פתוחה", "permanent"],
    ["operator", "תמונה פתוחה", "permanent"],
    ["operator", "צפייה חד-פעמית", "view_once"],
  ] as const)(
    "%s can switch from Gift to %s without binding a gift",
    async (actor, label, mode) => {
      await selectGift(actor);
      fireEvent.click(screen.getByRole("button", { name: label }));
      expect(screen.queryByLabelText("מתנה נדרשת לפתיחה")).not.toBeInTheDocument();
      fireEvent.click(screen.getByRole("button", { name: "שלח מדיה" }));
      await waitFor(() =>
        expect(rpc).toHaveBeenCalledWith("send_operator_media_message", {
          _caption: "",
          _expected_cycle_id: "00000000-0000-4000-8000-000000000708",
          _reservation_id: "00000000-0000-4000-8000-000000000706",
          _view_mode: mode,
        }),
      );
      expect(rpc).not.toHaveBeenCalledWith("send_operator_gift_media_message", expect.anything());
    },
  );
});
