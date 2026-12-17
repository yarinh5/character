import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MessageAttachment } from "@/components/chat/MessageAttachment";
import { useMessageAttachmentAccessMap } from "@/hooks/useMessageAttachmentAccessMap";

const { rpc, sign } = vi.hoisted(() => ({ rpc: vi.fn(), sign: vi.fn() }));
vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
vi.mock("@/hooks/useMessageAttachmentUrl", () => ({
  useMessageAttachmentUrl: (id: string, enabled: boolean) => {
    if (enabled) sign(id);
    return enabled ? { status: "ready", url: "blob:" + id } : { status: "idle", url: null };
  },
}));

function active(id: string, seconds: number) {
  return {
    attachment_id: id,
    access_mode: "standard",
    view_mode: "paid_open",
    render_state: "paid_open_active",
    required_gift_id: "gift-" + id,
    required_gift_name: "Gift",
    required_gift_price_credits: 20,
    available_purchase_id: null,
    session_expires_at: new Date(Date.now() + seconds * 1000).toISOString(),
  };
}

function Chat({ ids, enabled = true }: { ids: string[]; enabled?: boolean }) {
  const map = useMessageAttachmentAccessMap(ids, enabled);
  return (
    <>
      {ids.map((id) => (
        <MessageAttachment
          key={id}
          attachment={{
            id,
            message_id: id,
            kind: "image",
            position: 0,
            caption: null,
            metadata: {},
            created_at: "",
          }}
          access={map.accessByAttachmentId[id] ?? null}
          accessStatus={map.getAccessStatus(id)}
          refreshAccess={() => map.refreshAttachment(id)}
          enabled={enabled}
          actorUserId="client"
        />
      ))}
      <button onClick={() => void map.refreshAttachment("a")}>Refresh A</button>
    </>
  );
}

async function openA(ids: string[], loaded = true) {
  rpc.mockResolvedValueOnce({
    data: ids.map((id) => active(id, id === "a" ? 60 : 10)),
    error: null,
  });
  const page = render(<Chat ids={ids} />);
  await act(async () => {});
  fireEvent.click(screen.getAllByRole("button", { name: "פתח תמונה" })[0]);
  const image = screen.getByRole("img", { name: "התמונה שנפתחה במתנה" });
  if (loaded) fireEvent.load(image);
  return { page, image };
}

const offline = { data: null, error: { message: "Failed to fetch" }, status: 0 };

describe("AC15 continuous viewing across attachment refreshes", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    rpc.mockReset();
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  it("keeps A's loaded pixels to 90s when B's expiry refresh fails", async () => {
    const { image } = await openA(["a", "b"]);
    rpc.mockResolvedValueOnce(offline);
    await act(async () => vi.advanceTimersByTime(10_000));
    expect(rpc).toHaveBeenLastCalledWith("get_message_attachment_access", {
      _attachment_ids: ["b"],
    });
    await act(async () => vi.advanceTimersByTime(80_000));
    expect(image).toBeVisible();
    expect(sign).not.toHaveBeenCalledWith("b");
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it("only retains an already loaded viewer during an offline batch, never a fresh open", async () => {
    const { page, image } = await openA(["a"]);
    rpc.mockResolvedValueOnce(offline);
    await act(async () => page.rerender(<Chat ids={["a", "b"]} />));
    expect(image).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "סגור" }));
    expect(image).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "פתח תמונה" })).toBeNull();
    expect(sign).not.toHaveBeenCalledWith("b");
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it("does not keep an image still loading when the batch fails", async () => {
    const { page, image } = await openA(["a"], false);
    rpc.mockResolvedValueOnce(offline);
    await act(async () => page.rerender(<Chat ids={["a", "b"]} />));
    expect(image).not.toBeInTheDocument();
  });

  it.each([
    { data: [], error: null, status: 200 },
    { data: null, error: { message: "denied", code: "42501" }, status: 403 },
  ])("drops A on explicit access loss (status $status)", async (reply) => {
    const { image } = await openA(["a"]);
    rpc.mockResolvedValueOnce(reply);
    await act(async () => fireEvent.click(screen.getByText("Refresh A")));
    expect(image).not.toBeInTheDocument();
  });

  it("never keeps a viewer after access is disabled", async () => {
    const { page, image } = await openA(["a"]);
    page.rerender(<Chat ids={["a"]} enabled={false} />);
    expect(image).not.toBeInTheDocument();
  });

  it("does not treat an authorization failure on B as a lost connection", async () => {
    const { image } = await openA(["a", "b"]);
    rpc.mockResolvedValueOnce({
      data: null,
      error: { code: "42501", message: "denied" },
      status: 403,
    });
    await act(async () => vi.advanceTimersByTime(10_000));
    expect(image).not.toBeInTheDocument();
  });
});
