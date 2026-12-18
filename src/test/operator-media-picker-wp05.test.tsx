import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useRef, useState } from "react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { OperatorMediaPicker } from "@/components/operator/OperatorMediaPicker";
import { toast } from "sonner";

const rpc = vi.hoisted(() => vi.fn());
const isMobile = vi.hoisted(() => vi.fn(() => false));

vi.mock("@/integrations/supabase/client", () => ({ supabase: { rpc } }));
vi.mock("@/hooks/use-mobile", () => ({ useIsMobile: isMobile }));
vi.mock("@/hooks/useMediaViewUrl", () => ({
  useMediaViewUrl: () => ({
    status: "idle",
    url: null,
    retryAfterImageError: vi.fn(),
  }),
}));
vi.mock("sonner", () => ({ toast: { error: vi.fn(), success: vi.fn() } }));

const conversationA = "00000000-0000-4000-8000-000000000101";
const conversationB = "00000000-0000-4000-8000-000000000102";

function asset(
  id: string,
  name: string,
  mediaTags: Array<{ id: string; name: string; character_id: string }>,
) {
  return {
    byte_size: 1024,
    character_ids: ["character-a"],
    content_type: "image/webp",
    display_name: name,
    height: 512,
    id,
    ingest_status: "ready",
    is_global: false,
    is_locked_reservable: false,
    is_reservable: true,
    is_reserved_by_me: false,
    locked_derivative_status: "ready",
    locked_images_enabled: false,
    locked_price_credits: null,
    media_tag_id: mediaTags[0]?.id ?? "legacy-tag",
    media_tag_name: mediaTags[0]?.name ?? "Legacy",
    media_tags: mediaTags,
    my_reservation_access_mode: null,
    my_reservation_expires_at: null,
    my_reservation_id: null,
    paid_open_price_credits: null,
    status: "available",
    width: 512,
  };
}

const portrait = asset("asset-portrait", "Portrait", [
  { id: "tag-shared", name: "Shared", character_id: "character-a" },
  { id: "tag-portrait", name: "Portraits", character_id: "character-a" },
]);
const landscape = asset("asset-landscape", "Landscape", [
  { id: "tag-shared", name: "Shared", character_id: "character-a" },
  { id: "tag-landscape", name: "Landscapes", character_id: "character-a" },
]);
const shared = { ...portrait, is_global: true, character_ids: ["character-b", "character-a"] };
const general = {
  ...asset("asset-general", "General", []),
  is_global: true,
  character_ids: ["character-b"],
};

function picker(props: Partial<React.ComponentProps<typeof OperatorMediaPicker>> = {}) {
  return (
    <OperatorMediaPicker conversationId={conversationA} open onOpenChange={vi.fn()} {...props} />
  );
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((next) => {
    resolve = next;
  });
  return { promise, resolve };
}

async function findAssetButton(name: string) {
  const button = (await screen.findByText(name)).closest("button");
  expect(button).not.toBeNull();
  return button as HTMLButtonElement;
}

beforeEach(() => {
  rpc.mockReset();
  isMobile.mockReturnValue(false);
  vi.mocked(toast.error).mockReset();
});

describe("WP05 operator media catalog", () => {
  it.each(["operator", "admin"] as const)(
    "shows the union once and filters by global or exact character membership for %s",
    async (actor) => {
      isMobile.mockReturnValue(actor === "operator");
      const disabled = { ...general, status: "disabled", is_reservable: false };
      const other = { ...asset("other", "Other only", []), character_ids: ["character-c"] };
      rpc.mockResolvedValue({ data: [shared, landscape, disabled, other], error: null });
      const view = render(picker({ actor, characterId: "character-a" }));

      expect(await findAssetButton("Portrait")).toBeEnabled();
      expect(screen.getByRole("radio", { name: "כל התיקיות" })).toBeChecked();
      expect(screen.getAllByText("Portrait")).toHaveLength(1);
      expect(screen.getByText("Landscape")).toBeInTheDocument();
      expect(screen.queryByText("Other only")).not.toBeInTheDocument();
      expect(await findAssetButton("General")).toBeDisabled();

      fireEvent.click(screen.getByRole("radio", { name: "תיקייה כללית" }));
      expect(screen.getByText("Portrait")).toBeInTheDocument();
      expect(await findAssetButton("General")).toBeDisabled();
      expect(screen.queryByText("Landscape")).not.toBeInTheDocument();

      fireEvent.click(screen.getByRole("radio", { name: "תיקיית הדמות" }));
      expect(screen.getByText("Portrait")).toBeInTheDocument();
      expect(screen.getByText("Landscape")).toBeInTheDocument();
      expect(screen.queryByText("General")).not.toBeInTheDocument();
      expect(rpc).toHaveBeenCalledTimes(1);
      expect(rpc).toHaveBeenCalledWith(`get_${actor}_media_catalog`, {
        _conversation_id: conversationA,
      });

      view.rerender(picker({ actor, characterId: "character-b", conversationId: conversationB }));
      expect(await findAssetButton("General")).toBeDisabled();
      expect(screen.getByRole("radio", { name: "כל התיקיות" })).toBeChecked();
      expect(screen.queryByText("Landscape")).not.toBeInTheDocument();
      fireEvent.click(screen.getByRole("radio", { name: "תיקיית הדמות" }));
      expect(screen.getByText("General")).toBeInTheDocument();
      expect(screen.getByText("Portrait")).toBeInTheDocument();
    },
  );

  it("intersects the folder with the selected tag without losing either filter", async () => {
    rpc.mockResolvedValue({ data: [shared, general, landscape], error: null });
    render(picker({ characterId: "character-a" }));
    await findAssetButton("Portrait");
    fireEvent.click(screen.getByRole("button", { name: "Landscapes" }));
    fireEvent.click(screen.getByRole("radio", { name: "תיקייה כללית" }));
    expect(screen.getByText("לא נמצאה מדיה התואמת למסננים.")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Shared" }));
    expect(screen.getByText("Portrait")).toBeInTheDocument();
    expect(screen.queryByText("Landscape")).not.toBeInTheDocument();
    expect(screen.queryByText("General")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("radio", { name: "כל התיקיות" }));
    expect(screen.getByText("Landscape")).toBeInTheDocument();
    expect(screen.queryByText("General")).not.toBeInTheDocument();
  });

  it("does not release a reservation when the same conversation gains character context", async () => {
    const reserved = {
      ...shared,
      is_reserved_by_me: true,
      is_reservable: false,
      my_reservation_id: "active-reservation",
      my_reservation_expires_at: new Date(Date.now() + 60000).toISOString(),
      my_reservation_access_mode: "standard",
    };
    rpc.mockImplementation(async (name: string) => {
      if (name === "get_operator_media_catalog") return { data: [reserved], error: null };
      if (name === "release_character_media_reservation") return { data: null, error: null };
      throw new Error(`Unexpected RPC: ${name}`);
    });
    const view = render(picker());
    const caption = await screen.findByPlaceholderText("כיתוב אופציונלי");
    fireEvent.change(caption, { target: { value: "טיוטה" } });
    view.rerender(picker({ characterId: "character-a" }));
    expect(rpc).not.toHaveBeenCalledWith("release_character_media_reservation", {
      _reservation_id: "active-reservation",
    });
    expect(screen.getByPlaceholderText("כיתוב אופציונלי")).toHaveValue("טיוטה");
  });

  it("keeps one reservation across folders, requires a preview and cancels without sending", async () => {
    const pending = deferred<{ data: Record<string, string>; error: null }>();
    rpc.mockImplementation((name: string) => {
      if (name === "get_operator_media_catalog") return { data: [shared, landscape], error: null };
      if (name === "reserve_character_media_for_delivery") return pending.promise;
      if (name === "release_character_media_reservation") return { data: null, error: null };
      throw new Error(`Unexpected RPC: ${name}`);
    });
    render(picker({ characterId: "character-a" }));
    await findAssetButton("Portrait");
    fireEvent.click(screen.getByRole("radio", { name: "תיקייה כללית" }));
    fireEvent.click(await findAssetButton("Portrait"));
    expect(rpc).toHaveBeenCalledWith("reserve_character_media_for_delivery", {
      _asset_id: "asset-portrait",
      _conversation_id: conversationA,
      _intended_access_mode: "standard",
    });
    fireEvent.click(screen.getByRole("radio", { name: "תיקיית הדמות" }));
    expect(await findAssetButton("Portrait")).toBeDisabled();
    expect(await findAssetButton("Landscape")).toBeDisabled();
    await act(async () =>
      pending.resolve({
        data: {
          reservation_id: "reserved-portrait",
          expires_at: new Date(Date.now() + 60000).toISOString(),
          intended_access_mode: "standard",
        },
        error: null,
      }),
    );
    expect(screen.getByRole("button", { name: "שלח מדיה" })).toBeDisabled();
    fireEvent.click(screen.getByRole("button", { name: "ביטול בחירת המדיה" }));
    expect(await findAssetButton("Portrait")).toBeEnabled();
    expect(screen.getByRole("radio", { name: "תיקיית הדמות" })).toBeChecked();
    expect(rpc).toHaveBeenCalledWith("release_character_media_reservation", {
      _reservation_id: "reserved-portrait",
    });
    expect(rpc.mock.calls.map(([name]) => name)).toEqual([
      "get_operator_media_catalog",
      "reserve_character_media_for_delivery",
      "release_character_media_reservation",
      "get_operator_media_catalog",
    ]);
  });

  it.each([false, true])("returns to the opener on dismissal (mobile: %s)", async (mobile) => {
    isMobile.mockReturnValue(mobile);
    rpc.mockResolvedValue({ data: [], error: null });
    const user = userEvent.setup();
    function Harness() {
      const opener = useRef<HTMLButtonElement>(null);
      const [open, setOpen] = useState(false);
      return (
        <>
          <button ref={opener} onClick={() => setOpen(true)}>
            Open picker
          </button>
          {picker({ open, onOpenChange: setOpen, returnFocusRef: opener })}
        </>
      );
    }
    render(<Harness />);
    const opener = screen.getByRole("button", { name: "Open picker" });
    await user.click(opener);
    await screen.findByRole("dialog", { name: "בחירת מדיה" });
    if (mobile) {
      const cancel = screen.getByRole("button", { name: "ביטול" });
      cancel.focus();
      await user.keyboard("{Enter}");
    } else {
      await user.keyboard("{Escape}");
    }
    await waitFor(() => expect(opener).toHaveFocus());
  });

  it("filters assets through every canonical tag, including a shared tag", async () => {
    rpc.mockResolvedValue({ data: [portrait, landscape], error: null });
    render(picker());

    expect(await findAssetButton("Portrait")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Portraits" }));
    expect(screen.getByText("Portrait")).toBeInTheDocument();
    expect(screen.queryByText("Landscape")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Shared" }));
    expect(screen.getByText("Portrait")).toBeInTheDocument();
    expect(screen.getByText("Landscape")).toBeInTheDocument();
  });

  it("keeps cached catalog data visible when refresh fails and replaces it after retry", async () => {
    let reads = 0;
    rpc.mockImplementation(async (name: string) => {
      if (name !== "get_operator_media_catalog") throw new Error(`Unexpected RPC: ${name}`);
      reads += 1;
      if (reads === 1) return { data: [portrait], error: null };
      if (reads === 2) return { data: null, error: { message: "refresh_failed" } };
      return { data: [landscape], error: null };
    });
    const view = render(picker());
    expect(await findAssetButton("Portrait")).toBeInTheDocument();

    view.rerender(picker({ open: false }));
    view.rerender(picker({ open: true }));
    const alert = await screen.findByRole("alert");
    expect(alert).toHaveTextContent("הרשימה הקודמת נשארה זמינה");
    expect(screen.getByText("Portrait")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "נסה שוב" }));
    expect(await findAssetButton("Landscape")).toBeInTheDocument();
    expect(screen.queryByText("Portrait")).not.toBeInTheDocument();
  });

  it("removes an already-delivered asset after the next catalog refresh", async () => {
    rpc
      .mockResolvedValueOnce({ data: [portrait], error: null })
      .mockResolvedValueOnce({ data: [], error: null });
    const view = render(picker());
    expect(await findAssetButton("Portrait")).toBeInTheDocument();
    view.rerender(picker({ open: false }));
    view.rerender(picker({ open: true }));
    expect(await screen.findByText("אין מדיה זמינה עבור הדמות בשלב זה.")).toBeInTheDocument();
    expect(screen.queryByText("Portrait")).not.toBeInTheDocument();
  });

  it("clears the old conversation immediately and ignores its late catalog completion", async () => {
    const oldRead = deferred<{ data: (typeof portrait)[]; error: null }>();
    rpc.mockImplementation((name: string, args: { _conversation_id: string }) => {
      if (name !== "get_operator_media_catalog") throw new Error(`Unexpected RPC: ${name}`);
      return args._conversation_id === conversationA
        ? oldRead.promise
        : Promise.resolve({ data: [landscape], error: null });
    });
    const view = render(picker());
    view.rerender(picker({ conversationId: conversationB, operatorSendGeneration: 1 }));
    expect(await findAssetButton("Landscape")).toBeInTheDocument();
    await act(async () => oldRead.resolve({ data: [portrait], error: null }));
    expect(screen.queryByText("Portrait")).not.toBeInTheDocument();
  });

  it("reports an asset already delivered to this client without selecting it", async () => {
    rpc.mockImplementation((name: string) => {
      if (name === "get_operator_media_catalog")
        return Promise.resolve({ data: [portrait], error: null });
      if (name === "reserve_character_media_for_delivery")
        return Promise.resolve({
          data: null,
          error: { message: "media_asset_already_delivered_to_client" },
        });
      throw new Error(`Unexpected RPC: ${name}`);
    });
    render(picker());
    fireEvent.click(await findAssetButton("Portrait"));
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith("המדיה כבר נמסרה ללקוח הזה"));
    expect(screen.queryByText("שלח מדיה")).not.toBeInTheDocument();
  });
});
