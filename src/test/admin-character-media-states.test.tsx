import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { CharacterMediaDialog } from "@/components/admin/CharacterMediaDialog";

type RpcReply = { data: unknown; error: unknown };

const io = vi.hoisted(() => ({
  rpc: vi.fn<(name: string, args?: Record<string, unknown>) => Promise<RpcReply>>(),
  invoke: vi.fn(),
  previewStates: new Map<
    string,
    { status: "idle" | "loading" | "ready" | "error"; url: string | null }
  >(),
  previewRefresh: vi.fn(),
}));

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    rpc: io.rpc,
    functions: { invoke: io.invoke },
  },
}));

vi.mock("@/hooks/useMediaViewUrl", () => ({
  useMediaViewUrl: (kind: string, targetId?: string) => {
    const state =
      io.previewStates.get(`${kind}:${targetId}`) ??
      (targetId
        ? { status: "ready" as const, url: `https://example.test/${targetId}.webp` }
        : { status: "idle" as const, url: null });
    return {
      ...state,
      retryAfterImageError: vi.fn(),
      refresh: () => io.previewRefresh(kind, targetId),
    };
  },
}));

const tagOne = {
  asset_count: 2,
  created_at: "2026-01-01T00:00:00Z",
  id: "tag-one",
  is_default: true,
  name: "תגית אחת",
  sort_order: 0,
  updated_at: "2026-01-01T00:00:00Z",
};

const tagTwo = {
  ...tagOne,
  asset_count: 1,
  id: "tag-two",
  is_default: false,
  name: "תגית שתיים",
  sort_order: 1,
};

function mediaAsset(
  id: string,
  displayName: string | null,
  mediaTagId = "tag-one",
  overrides: Record<string, unknown> = {},
) {
  return {
    byte_size: 1024,
    content_type: "image/webp",
    created_at: "2026-01-01T00:00:00Z",
    disabled_at: null,
    disabled_reason: null,
    display_name: displayName,
    height: 512,
    id,
    ingest_status: "ready",
    is_global: false,
    locked_derivative_error_code: null,
    locked_derivative_status: "ready",
    locked_derivatives_generated_at: "2026-01-01T00:00:00Z",
    locked_preview_available: false,
    locked_price_credits: null,
    media_tag_id: mediaTagId,
    media_tag_name: mediaTagId === "tag-two" ? tagTwo.name : tagOne.name,
    media_tags: [
      {
        character_id: "character-a",
        id: mediaTagId,
        name: mediaTagId === "tag-two" ? tagTwo.name : tagOne.name,
      },
    ],
    character_ids: ["character-a"],
    paid_open_price_credits: null,
    preview_available: true,
    processing_attempts: 1,
    processing_error_code: null,
    processing_started_at: null,
    status: "active",
    updated_at: "2026-01-01T00:00:00Z",
    width: 512,
    ...overrides,
  };
}

const alpha = mediaAsset("asset-alpha", "Alpha Portrait");
const beta = mediaAsset("asset-beta", "Beta Portrait", "tag-two");
const unnamed = mediaAsset("asset-unnamed", null);

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

function isReadRpc(name: string) {
  return name === "get_admin_character_media_assets" || name === "get_admin_media_tags";
}

function mutationCalls() {
  return io.rpc.mock.calls.filter(([name]) => !isReadRpc(name));
}

function renderMedia(character = { id: "character-a", name: "דמות א" }) {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false, gcTime: Infinity } },
  });
  const view = render(
    <QueryClientProvider client={queryClient}>
      <CharacterMediaDialog character={character} onClose={vi.fn()} />
    </QueryClientProvider>,
  );
  return { queryClient, ...view };
}

function setDefaultReads(assets: unknown[] = [alpha, beta, unnamed], tags = [tagOne, tagTwo]) {
  io.rpc.mockImplementation(async (name) => {
    if (name === "get_admin_character_media_assets") return { data: assets, error: null };
    if (name === "get_admin_media_tags") return { data: tags, error: null };
    return { data: null, error: null };
  });
}

async function loadedAsset(name = "Alpha Portrait") {
  return screen.findByText(name);
}

const scrollIntoView = HTMLElement.prototype.scrollIntoView;

beforeAll(() => {
  HTMLElement.prototype.scrollIntoView = vi.fn();
});

afterAll(() => {
  HTMLElement.prototype.scrollIntoView = scrollIntoView;
});

beforeEach(() => {
  io.rpc.mockReset();
  io.invoke.mockReset();
  io.previewStates.clear();
  io.previewRefresh.mockReset();
  setDefaultReads();
});

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

describe("admin character media read states", () => {
  it("filters the unique global and character union together with tags and search", async () => {
    const shared = mediaAsset("asset-shared", "Shared Portrait", "tag-two", {
      is_global: true,
      character_ids: ["character-b", "character-a"],
    });
    const general = mediaAsset("asset-global", "Global Only", "tag-one", {
      is_global: true,
      character_ids: ["character-b"],
      media_tags: [],
    });
    const unrelated = mediaAsset("other", "Other only", "tag-one", {
      character_ids: ["character-b"],
    });
    setDefaultReads([alpha, shared, general, unrelated]);
    renderMedia();
    await loadedAsset();
    expect(screen.getByRole("radio", { name: "כל התיקיות" })).toBeChecked();
    expect(screen.getAllByText("Shared Portrait")).toHaveLength(1);
    expect(screen.getByText("Global Only")).toBeInTheDocument();
    expect(screen.queryByText("Other only")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("radio", { name: "תיקיית הדמות" }));
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    expect(screen.getByText("Shared Portrait")).toBeInTheDocument();
    expect(screen.queryByText("Global Only")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("radio", { name: "תיקייה כללית" }));
    expect(screen.queryByText("Alpha Portrait")).not.toBeInTheDocument();
    expect(screen.getByText("Global Only")).toBeInTheDocument();
    expect(screen.getByText("Shared Portrait")).toBeInTheDocument();

    fireEvent.change(screen.getByRole("searchbox"), { target: { value: "portrait" } });
    expect(screen.queryByText("Global Only")).not.toBeInTheDocument();
    expect(screen.queryByText("Alpha Portrait")).not.toBeInTheDocument();
    expect(screen.getByText("Shared Portrait")).toBeInTheDocument();
    const tagFilter = screen.getByRole("combobox", { name: "סינון לפי תגית" });
    fireEvent.keyDown(tagFilter, { key: "ArrowDown" });
    fireEvent.click(await screen.findByRole("option", { name: "תגית אחת" }));
    expect(screen.getByText("לא נמצאו נכסים התואמים למסננים.")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "איפוס מסננים" }));
    expect(screen.getByRole("radio", { name: "כל התיקיות" })).toBeChecked();
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    expect(screen.getByText("Global Only")).toBeInTheDocument();
    expect(mutationCalls()).toEqual([]);
    expect(io.invoke).not.toHaveBeenCalled();
  });

  it("leaves a shared asset in the general folder after removing the current assignment", async () => {
    const shared = { ...alpha, is_global: true, character_ids: ["character-a", "character-b"] };
    setDefaultReads([shared]);
    renderMedia();
    await loadedAsset();
    fireEvent.click(screen.getByRole("radio", { name: "תיקיית הדמות" }));
    setDefaultReads([{ ...shared, character_ids: ["character-b"], media_tags: [] }]);
    fireEvent.click(screen.getByRole("button", { name: "הסר מהדמות" }));
    expect(await screen.findByText("לא נמצאו נכסים התואמים למסננים.")).toBeInTheDocument();
    expect(screen.queryByText("Alpha Portrait")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("radio", { name: "תיקייה כללית" }));
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "שייך לדמות" })).toBeEnabled();
    expect(mutationCalls()).toEqual([
      [
        "set_admin_media_asset_assignments",
        {
          _asset_id: "asset-alpha",
          _character_ids: ["character-b"],
          _media_tag_ids: [],
          _is_global: true,
        },
      ],
    ]);
    expect(io.invoke).not.toHaveBeenCalled();
  });

  it("uploads through the configured gateway before processing the signed asset", async () => {
    vi.stubEnv("VITE_SUPABASE_URL", "http://127.0.0.1:62021");
    const put = vi.fn().mockResolvedValue({ ok: true });
    vi.stubGlobal("fetch", put);
    io.invoke.mockResolvedValueOnce({
      data: {
        asset_id: "new-asset",
        upload_url:
          "http://kong:8000/storage/v1/object/upload/sign/character-media/assets/new/source.webp?token=signed",
      },
      error: null,
    });
    io.invoke.mockResolvedValueOnce({ data: {}, error: null });
    renderMedia();
    const input = document.querySelector<HTMLInputElement>('input[type="file"]');
    if (!input) throw new Error("admin media file input not found");
    const file = new File(["synthetic"], "photo.webp", { type: "image/webp" });
    fireEvent.change(input, { target: { files: [file] } });
    await waitFor(() => expect(io.invoke).toHaveBeenCalledTimes(2));
    expect(put).toHaveBeenCalledWith(
      "http://127.0.0.1:62021/storage/v1/object/upload/sign/character-media/assets/new/source.webp?token=signed",
      expect.objectContaining({ body: file, method: "PUT" }),
    );
    expect(io.invoke).toHaveBeenNthCalledWith(2, "process-character-media", {
      body: { asset_id: "new-asset", mode: "standard" },
    });
  });

  it("shows initial loading without an empty state, then shows the true empty state", async () => {
    const assetsRead = deferred<RpcReply>();
    const tagsRead = deferred<RpcReply>();
    io.rpc.mockImplementation((name) =>
      name === "get_admin_character_media_assets" ? assetsRead.promise : tagsRead.promise,
    );
    renderMedia();

    expect(screen.getByRole("status", { name: "טוען מדיה" })).toBeInTheDocument();
    expect(screen.queryByText("אין מדיה לדמות זו")).not.toBeInTheDocument();
    await act(async () => {
      assetsRead.resolve({ data: [], error: null });
      tagsRead.resolve({ data: [], error: null });
    });
    expect(await screen.findByText("אין מדיה לדמות זו")).toBeInTheDocument();
  });

  it("combines a trimmed case-insensitive name search with the existing tag filter and tolerates null names", async () => {
    renderMedia();
    await loadedAsset();

    fireEvent.change(screen.getByRole("searchbox", { name: "חיפוש מדיה לפי שם" }), {
      target: { value: "  ALPHA  " },
    });
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    expect(screen.queryByText("Beta Portrait")).not.toBeInTheDocument();

    const tagFilter = screen.getByRole("combobox", { name: "סינון לפי תגית" });
    fireEvent.keyDown(tagFilter, { key: "ArrowDown" });
    fireEvent.click(await screen.findByRole("option", { name: "תגית שתיים" }));
    expect(screen.queryByText("Alpha Portrait")).not.toBeInTheDocument();
    expect(screen.getByText("לא נמצאו נכסים התואמים למסננים.")).toBeInTheDocument();
    expect(mutationCalls()).toEqual([]);
  });

  it("resets only search and tag after no results", async () => {
    renderMedia();
    await loadedAsset();
    fireEvent.change(screen.getByRole("searchbox", { name: "חיפוש מדיה לפי שם" }), {
      target: { value: "missing" },
    });
    expect(await screen.findByText("לא נמצאו נכסים התואמים למסננים.")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "איפוס מסננים" }));
    expect(screen.getByRole("searchbox", { name: "חיפוש מדיה לפי שם" })).toHaveValue("");
    expect(screen.getByRole("combobox", { name: "סינון לפי תגית" })).toHaveTextContent("כל התגיות");
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    expect(screen.getByText("Beta Portrait")).toBeInTheDocument();
  });

  it("keeps cached assets visible during refresh, reports failure, and retries the read", async () => {
    const nextAssets = deferred<RpcReply>();
    let assetReads = 0;
    io.rpc.mockImplementation((name) => {
      if (name === "get_admin_media_tags") return Promise.resolve({ data: [tagOne], error: null });
      assetReads += 1;
      if (assetReads === 1) return Promise.resolve({ data: [alpha], error: null });
      if (assetReads === 2) return nextAssets.promise;
      return Promise.resolve({ data: [beta], error: null });
    });
    const { queryClient } = renderMedia();
    await loadedAsset();
    act(() => {
      void queryClient.invalidateQueries({ queryKey: ["admin-character-media", "character-a"] });
    });
    expect(await screen.findByRole("status", { name: "מרענן את רשימת המדיה" })).toBeInTheDocument();
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    await act(async () => {
      nextAssets.resolve({ data: null, error: { message: "refresh failed" } });
    });
    expect(await screen.findByRole("alert", { name: "שגיאת טעינת מדיה" })).toHaveTextContent(
      "הנכסים המוצגים עשויים להיות לא מעודכנים",
    );
    expect(screen.getByText("Alpha Portrait")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "נסה לטעון מדיה שוב" }));
    expect(await screen.findByText("Beta Portrait")).toBeInTheDocument();
    expect(mutationCalls()).toEqual([]);
  });

  it("shows an assets failure, retries only the read, and recovers", async () => {
    let assetReads = 0;
    io.rpc.mockImplementation(async (name) => {
      if (name === "get_admin_media_tags") return { data: [tagOne], error: null };
      assetReads += 1;
      return assetReads === 1
        ? { data: null, error: { message: "assets failed" } }
        : { data: [alpha], error: null };
    });
    renderMedia();
    expect(await screen.findByRole("alert", { name: "שגיאת טעינת מדיה" })).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "נסה לטעון מדיה שוב" }));
    await loadedAsset();
    expect(assetReads).toBe(2);
    expect(mutationCalls()).toEqual([]);
    expect(io.invoke).not.toHaveBeenCalled();
  });

  it("does not treat a tags failure as an empty result and retries only the tags read", async () => {
    let tagReads = 0;
    io.rpc.mockImplementation(async (name) => {
      if (name === "get_admin_character_media_assets") return { data: [alpha], error: null };
      tagReads += 1;
      return tagReads === 1
        ? { data: null, error: { message: "tags failed" } }
        : { data: [tagOne], error: null };
    });
    renderMedia();
    expect(await screen.findByRole("alert", { name: "שגיאת טעינת תגיות" })).toBeInTheDocument();
    expect(screen.queryByText("אין תגיות מדיה לדמות זו.")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "נסה לטעון תגיות שוב" }));
    expect(await screen.findByDisplayValue("תגית אחת")).toBeInTheDocument();
    expect(tagReads).toBe(2);
    expect(mutationCalls()).toEqual([]);
  });

  it("preserves tag drafts and selection when a cached tags refresh fails", async () => {
    const failedRefresh = deferred<RpcReply>();
    let tagReads = 0;
    io.rpc.mockImplementation((name) => {
      if (name === "get_admin_character_media_assets") {
        return Promise.resolve({ data: [alpha], error: null });
      }
      tagReads += 1;
      return tagReads === 1
        ? Promise.resolve({ data: [tagOne], error: null })
        : failedRefresh.promise;
    });
    const { queryClient } = renderMedia();
    const tagName = await screen.findByDisplayValue("תגית אחת");
    fireEvent.change(tagName, { target: { value: "טיוטה שלא תאבד" } });
    const tagFilter = screen.getByRole("combobox", { name: "סינון לפי תגית" });
    fireEvent.keyDown(tagFilter, { key: "ArrowDown" });
    fireEvent.click(await screen.findByRole("option", { name: "תגית אחת" }));

    act(() => {
      void queryClient.invalidateQueries({
        queryKey: ["admin-character-media-tags", "character-a"],
      });
    });
    await act(async () => {
      failedRefresh.resolve({ data: null, error: { message: "refresh failed" } });
    });
    expect(await screen.findByRole("alert", { name: "שגיאת טעינת תגיות" })).toBeInTheDocument();
    expect(screen.getByDisplayValue("טיוטה שלא תאבד")).toBeInTheDocument();
    expect(tagFilter).toHaveTextContent("תגית אחת");
  });

  it("shows a locked preview error and uses the existing refresh contract", async () => {
    const lockedAsset = mediaAsset("asset-locked", "Locked Portrait", "tag-one", {
      locked_preview_available: true,
    });
    setDefaultReads([lockedAsset], [tagOne]);
    io.previewStates.set("admin_locked_teaser_preview:asset-locked", {
      status: "error",
      url: null,
    });
    renderMedia();
    await loadedAsset("Locked Portrait");
    const previewError = screen.getByRole("alert", { name: "שגיאת תצוגה נעולה" });
    expect(previewError).toHaveTextContent("התצוגה הנעולה אינה זמינה");
    fireEvent.click(
      within(previewError).getByRole("button", { name: "נסה לטעון תצוגה נעולה שוב" }),
    );
    expect(io.previewRefresh).toHaveBeenCalledWith("admin_locked_teaser_preview", "asset-locked");
    expect(mutationCalls()).toEqual([]);
  });

  it("does not let a late read from the previous character replace the current view", async () => {
    const oldAssets = deferred<RpcReply>();
    const oldTags = deferred<RpcReply>();
    const assetB = mediaAsset("asset-b", "דמות ב בלבד", tagOne.id, {
      character_ids: ["character-b"],
      media_tags: [{ character_id: "character-b", id: tagOne.id, name: tagOne.name }],
    });
    io.rpc.mockImplementation((name, args) => {
      const characterId = args?._character_id;
      if (characterId === "character-a") {
        return name === "get_admin_character_media_assets" ? oldAssets.promise : oldTags.promise;
      }
      return Promise.resolve(
        name === "get_admin_character_media_assets"
          ? { data: [assetB], error: null }
          : { data: [tagOne], error: null },
      );
    });
    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false, gcTime: Infinity } },
    });
    const view = render(
      <QueryClientProvider client={queryClient}>
        <CharacterMediaDialog character={{ id: "character-a", name: "דמות א" }} onClose={vi.fn()} />
      </QueryClientProvider>,
    );
    view.rerender(
      <QueryClientProvider client={queryClient}>
        <CharacterMediaDialog character={{ id: "character-b", name: "דמות ב" }} onClose={vi.fn()} />
      </QueryClientProvider>,
    );
    expect(await screen.findByText("דמות ב בלבד")).toBeInTheDocument();
    await act(async () => {
      oldAssets.resolve({ data: [{ ...alpha, is_global: true }], error: null });
      oldTags.resolve({ data: [tagTwo], error: null });
    });
    expect(screen.getByText("דמות ב בלבד")).toBeInTheDocument();
    expect(screen.queryByText("Alpha Portrait")).not.toBeInTheDocument();
  });

  it("starts with clean filters after the dialog closes and opens again", async () => {
    const first = renderMedia();
    await loadedAsset();
    fireEvent.change(screen.getByRole("searchbox", { name: "חיפוש מדיה לפי שם" }), {
      target: { value: "missing" },
    });
    expect(await screen.findByText("לא נמצאו נכסים התואמים למסננים.")).toBeInTheDocument();
    first.unmount();

    renderMedia();
    await loadedAsset();
    expect(screen.getByRole("searchbox", { name: "חיפוש מדיה לפי שם" })).toHaveValue("");
    expect(screen.queryByText("לא נמצאו נכסים התואמים למסננים.")).not.toBeInTheDocument();
  });

  it("preserves the existing disable action signature", async () => {
    setDefaultReads([alpha], [tagOne]);
    renderMedia();
    await loadedAsset();
    fireEvent.click(screen.getByRole("button", { name: "השבתה" }));
    await waitFor(() =>
      expect(io.rpc).toHaveBeenCalledWith("disable_character_media_asset", {
        _asset_id: "asset-alpha",
      }),
    );
  });

  it("filters by every canonical tag assigned to an asset", async () => {
    const multiTagged = mediaAsset("asset-multi", "Multi Tagged", "tag-one", {
      media_tags: [
        { character_id: "character-a", id: "tag-one", name: tagOne.name },
        { character_id: "character-a", id: "tag-two", name: tagTwo.name },
      ],
    });
    setDefaultReads([multiTagged], [tagOne, tagTwo]);
    renderMedia();
    await loadedAsset("Multi Tagged");
    const tagFilter = screen.getByRole("combobox", { name: "סינון לפי תגית" });
    fireEvent.keyDown(tagFilter, { key: "ArrowDown" });
    fireEvent.click(await screen.findByRole("option", { name: "תגית שתיים" }));
    expect(screen.getByText("Multi Tagged")).toBeInTheDocument();
  });

  it("removes the current character and only its tags, while preserving the draft after refresh failure", async () => {
    const otherTag = { character_id: "character-b", id: "tag-b", name: "תגית ב" };
    const sharedAsset = mediaAsset("asset-shared", "Shared Asset", "tag-one", {
      character_ids: ["character-a", "character-b"],
      is_global: true,
      media_tags: [{ character_id: "character-a", id: "tag-one", name: tagOne.name }, otherTag],
    });
    let assetReads = 0;
    io.rpc.mockImplementation(async (name) => {
      if (name === "get_admin_character_media_assets") {
        assetReads += 1;
        return assetReads === 1
          ? { data: [sharedAsset], error: null }
          : { data: null, error: { message: "refresh failed" } };
      }
      if (name === "get_admin_media_tags") return { data: [tagOne], error: null };
      return { data: null, error: null };
    });
    renderMedia();
    await loadedAsset("Shared Asset");
    fireEvent.click(screen.getByRole("button", { name: "הסר מהדמות" }));

    await waitFor(() =>
      expect(io.rpc).toHaveBeenCalledWith("set_admin_media_asset_assignments", {
        _asset_id: "asset-shared",
        _character_ids: ["character-b"],
        _is_global: true,
        _media_tag_ids: ["tag-b"],
      }),
    );
    expect(await screen.findByRole("alert", { name: "שגיאת טעינת מדיה" })).toHaveTextContent(
      "עשויים להיות לא מעודכנים",
    );
    expect(screen.getByText("Shared Asset")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "הסר מהדמות" })).toBeEnabled();
  });
});
