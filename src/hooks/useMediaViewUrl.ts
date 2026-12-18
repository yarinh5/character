import { useCallback, useEffect, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { signedMediaViewUrl } from "@/lib/signed-browser-storage-url";

export type MediaViewKind =
  | "message_attachment"
  | "message_sticker"
  | "conversation_sticker"
  | "reward_sticker"
  | "admin_sticker_preview"
  | "reserved_preview"
  | "admin_asset_preview"
  | "admin_locked_teaser_preview"
  | "admin_locked_delivery_preview";

type ViewState =
  | { status: "idle" | "loading"; url: null }
  | { status: "ready"; url: string }
  | { status: "error"; url: null };

type ViewUrlResponse = {
  url?: unknown;
  expires_at?: unknown;
};

export function useMediaViewUrl(
  kind: MediaViewKind,
  targetId?: string,
  conversationId?: string,
  enabled = true,
  accessGeneration = 0,
) {
  const [state, setState] = useState<ViewState>(() =>
    targetId && enabled ? { status: "loading", url: null } : { status: "idle", url: null },
  );
  const requestVersionRef = useRef(0);
  const accessGenerationRef = useRef(accessGeneration);
  accessGenerationRef.current = accessGeneration;
  const retriedRef = useRef(false);
  const ephemeralUrl = useRef<string | null>(null);

  const load = useCallback(async () => {
    if (ephemeralUrl.current) {
      URL.revokeObjectURL(ephemeralUrl.current);
      ephemeralUrl.current = null;
    }
    if (!targetId || !enabled) {
      setState({ status: "idle", url: null });
      return;
    }

    const requestVersion = ++requestVersionRef.current;
    const requestAccessGeneration = accessGeneration;
    setState({ status: "loading", url: null });

    const body =
      kind === "message_attachment"
        ? { kind, attachment_id: targetId }
        : kind === "message_sticker"
          ? { kind, message_sticker_id: targetId }
          : kind === "conversation_sticker"
            ? conversationId
              ? { kind, conversation_id: conversationId, sticker_id: targetId }
              : null
            : kind === "admin_sticker_preview" || kind === "reward_sticker"
              ? { kind, sticker_id: targetId }
              : kind === "reserved_preview"
                ? { kind, reservation_id: targetId }
                : { kind, asset_id: targetId };

    if (!body) {
      setState({ status: "idle", url: null });
      return;
    }

    const { data, error } = await supabase.functions.invoke("media-view-url", { body });
    if (
      requestVersion !== requestVersionRef.current ||
      requestAccessGeneration !== accessGenerationRef.current
    )
      return;

    if (kind === "message_attachment" && !error && data instanceof Blob && data.size > 0) {
      // A final fractional second cannot be represented by a signed Storage URL.
      const url = URL.createObjectURL(new Blob([data], { type: "image/webp" }));
      ephemeralUrl.current = url;
      setState({ status: "ready", url });
      return;
    }
    const response = (data ?? {}) as ViewUrlResponse;
    const url = signedMediaViewUrl(response.url);
    if (error || !url || typeof response.expires_at !== "string") {
      setState({ status: "error", url: null });
      return;
    }

    setState({ status: "ready", url });
  }, [accessGeneration, conversationId, enabled, kind, targetId]);

  useEffect(() => {
    retriedRef.current = false;
    void load();
    return () => {
      requestVersionRef.current += 1;
      if (ephemeralUrl.current) {
        URL.revokeObjectURL(ephemeralUrl.current);
        ephemeralUrl.current = null;
      }
    };
  }, [load]);

  const retryAfterImageError = useCallback(() => {
    if (retriedRef.current) {
      setState({ status: "error", url: null });
      return;
    }

    retriedRef.current = true;
    void load();
  }, [load]);

  return { ...state, retryAfterImageError, refresh: load };
}
