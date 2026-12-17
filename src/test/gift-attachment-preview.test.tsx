import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { GiftAttachmentPreview } from "@/components/chat/GiftAttachmentPreview";

const rpc = vi.hoisted(() => vi.fn());
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));

// Synthetic single-pixel WebP used by the media authorization fixtures.
const tiny = "UklGRjYAAABXRUJQVlA4ICoAAABwAQCdASoBAAEAAUAmJaACdAFAAAD+7U3CMNGv/20P//bQ//9tD/pQAAA=";
const attachmentId = "00000000-0000-4000-8000-000000061101";

beforeEach(() => {
  rpc.mockReset();
});

describe("gift-locked attachment preview", () => {
  it("requests only a derivative by attachment ID while enabled and hides a broken image", async () => {
    rpc.mockResolvedValue({ data: tiny, error: null });
    const view = render(<GiftAttachmentPreview attachmentId={attachmentId} enabled={false} />);
    expect(rpc).not.toHaveBeenCalled();
    view.rerender(<GiftAttachmentPreview attachmentId={attachmentId} enabled />);
    const image = await screen.findByRole("img", { name: "תצוגה מטושטשת של תמונה נעולה" });
    expect(image).toHaveAttribute("src", `data:image/webp;base64,${tiny}`);
    fireEvent.error(image);
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
    expect(rpc.mock.calls).toEqual([
      ["get_gift_attachment_preview", { _attachment_id: attachmentId }],
    ]);
  });

  it.each([
    { data: null, error: null },
    { data: tiny, error: { message: "access denied" } },
    { data: "https://example.test/private.webp", error: null },
    { data: { url: "https://example.test/private.webp" }, error: null },
    { data: btoa("not an image"), error: null },
    { data: tiny.repeat(20), error: null },
  ])("renders no substitute for unavailable or unexpected response %#", async (reply) => {
    rpc.mockResolvedValue(reply);
    await act(async () => {
      render(<GiftAttachmentPreview attachmentId={attachmentId} enabled />);
    });
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
  });

  it("removes a visible preview immediately when disabled", async () => {
    rpc.mockResolvedValue({ data: tiny, error: null });
    const view = render(<GiftAttachmentPreview attachmentId={attachmentId} enabled />);
    expect(await screen.findByRole("img")).toBeInTheDocument();
    view.rerender(<GiftAttachmentPreview attachmentId={attachmentId} enabled={false} />);
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("drops stale bytes on attachment or access generation changes", async () => {
    let resolve!: (result: { data: string; error: null }) => void;
    const pending = new Promise((done) => {
      resolve = done;
    });
    rpc
      .mockReturnValueOnce(pending)
      .mockResolvedValueOnce({ data: null, error: null })
      .mockResolvedValueOnce({ data: tiny, error: null })
      .mockRejectedValueOnce(new Error("offline"));
    const next = "00000000-0000-4000-8000-000000061102";
    const view = render(<GiftAttachmentPreview attachmentId={attachmentId} enabled />);
    view.rerender(<GiftAttachmentPreview attachmentId={next} enabled />);
    await act(async () => resolve({ data: tiny, error: null }));
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
    view.rerender(<GiftAttachmentPreview attachmentId={next} enabled accessGeneration={1} />);
    expect(await screen.findByRole("img")).toBeInTheDocument();
    view.rerender(<GiftAttachmentPreview attachmentId={next} enabled accessGeneration={2} />);
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
    await waitFor(() => expect(rpc).toHaveBeenCalledTimes(4));
    view.rerender(<GiftAttachmentPreview attachmentId={next} enabled={false} />);
    expect(screen.queryByRole("img")).not.toBeInTheDocument();
  });
});
