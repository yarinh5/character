import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { supabase } from "@/integrations/supabase/client";

export type MessageAttachmentAccess = {
  interrupted?: true;
  access_mode: string;
  render_state: string;
  price_credits_snapshot: number | null;
  is_unlocked: boolean | null;
  session_expires_at: string | null;
  view_mode: string;
  required_gift_id: string | null;
  required_gift_name: string | null;
  required_gift_price_credits: number | null;
  available_purchase_id: string | null;
};

export type MessageAttachmentAccessStatus = "loading" | "ready" | "error" | "offline";

const ATTACHMENT_ACCESS_BATCH_SIZE = 100;

function accessDenied(result: { status: number; error: { code: string } | null }) {
  return result.status === 401 || result.status === 403 || result.error?.code === "42501";
}

function normalizeAttachmentIds(attachmentIds: readonly string[]) {
  return [...new Set(attachmentIds)].sort();
}

function chunkAttachmentIds(attachmentIds: readonly string[]) {
  return Array.from(
    { length: Math.ceil(attachmentIds.length / ATTACHMENT_ACCESS_BATCH_SIZE) },
    (_, index) =>
      attachmentIds.slice(
        index * ATTACHMENT_ACCESS_BATCH_SIZE,
        (index + 1) * ATTACHMENT_ACCESS_BATCH_SIZE,
      ),
  );
}

export function useMessageAttachmentAccessMap(
  attachmentIds: readonly string[],
  enabled = true,
  accessGeneration = 0,
) {
  const attachmentIdsKey = attachmentIds.join(",");
  const normalizedAttachmentIds = useMemo(
    () => normalizeAttachmentIds(attachmentIdsKey ? attachmentIdsKey.split(",") : []),
    [attachmentIdsKey],
  );
  const [accessByAttachmentId, setAccessByAttachmentId] = useState<
    Record<string, MessageAttachmentAccess>
  >({});
  const [isLoading, setIsLoading] = useState(false);
  const requestSequenceRef = useRef(0);
  const accessGenerationRef = useRef(accessGeneration);
  accessGenerationRef.current = accessGeneration;
  const batchRequestVersionRef = useRef(0);
  const latestRequestByAttachmentIdRef = useRef(new Map<string, number>());

  const refresh = useCallback(async () => {
    const requestVersion = ++requestSequenceRef.current;
    const requestAccessGeneration = accessGeneration;
    batchRequestVersionRef.current = requestVersion;
    if (!enabled || normalizedAttachmentIds.length === 0) {
      setAccessByAttachmentId({});
      setIsLoading(false);
      return;
    }

    normalizedAttachmentIds.forEach((attachmentId) => {
      latestRequestByAttachmentIdRef.current.set(attachmentId, requestVersion);
    });
    setIsLoading(true);
    const batches = chunkAttachmentIds(normalizedAttachmentIds);
    const results = await Promise.all(
      batches.map((ids) => supabase.rpc("get_message_attachment_access", { _attachment_ids: ids })),
    );
    if (
      requestVersion !== batchRequestVersionRef.current ||
      requestAccessGeneration !== accessGenerationRef.current
    )
      return;

    const currentAttachmentIds = normalizedAttachmentIds.filter(
      (attachmentId) => latestRequestByAttachmentIdRef.current.get(attachmentId) === requestVersion,
    );
    const currentAttachmentIdSet = new Set(currentAttachmentIds);

    if (results.some(accessDenied)) {
      setAccessByAttachmentId({});
      setIsLoading(false);
      return;
    }

    const offline = new Set(
      results.flatMap(({ error, status }, index) => (error && status === 0 ? batches[index] : [])),
    );
    const nextAccessByAttachmentId = Object.fromEntries(
      results
        .flatMap(({ data, error }) => (error ? [] : (data ?? [])))
        .filter((access) => currentAttachmentIdSet.has(access.attachment_id))
        .map((access) => [
          access.attachment_id,
          {
            access_mode: access.access_mode,
            render_state: access.render_state,
            price_credits_snapshot: access.price_credits_snapshot,
            is_unlocked: access.is_unlocked,
            session_expires_at: access.session_expires_at,
            view_mode: access.view_mode,
            required_gift_id: access.required_gift_id,
            required_gift_name: access.required_gift_name,
            required_gift_price_credits: access.required_gift_price_credits,
            available_purchase_id: access.available_purchase_id,
          } satisfies MessageAttachmentAccess,
        ]),
    );
    setAccessByAttachmentId((previous) => {
      const next = { ...previous };
      for (const id of currentAttachmentIds) {
        const prior = previous[id];
        // Keep the mounted gift's identity, not permission to start another view.
        if (offline.has(id) && prior?.required_gift_id && prior.view_mode === "paid_open") {
          next[id] = { ...prior, interrupted: true };
        } else {
          delete next[id];
        }
      }
      return { ...next, ...nextAccessByAttachmentId };
    });
    setIsLoading(false);
  }, [accessGeneration, enabled, normalizedAttachmentIds]);

  const refreshAttachment = useCallback(
    async (attachmentId: string) => {
      if (!enabled) return null;
      const requestVersion = ++requestSequenceRef.current;
      const requestAccessGeneration = accessGeneration;
      latestRequestByAttachmentIdRef.current.set(attachmentId, requestVersion);
      const result = await supabase.rpc("get_message_attachment_access", {
        _attachment_ids: [attachmentId],
      });
      if (
        latestRequestByAttachmentIdRef.current.get(attachmentId) !== requestVersion ||
        requestAccessGeneration !== accessGenerationRef.current
      ) {
        return null;
      }

      if (accessDenied(result)) {
        setAccessByAttachmentId({});
        return null;
      }
      const access = result.data?.[0];
      if (result.error || access?.attachment_id !== attachmentId) {
        setAccessByAttachmentId((previous) => {
          const next = { ...previous };
          delete next[attachmentId];
          return next;
        });
        return null;
      }
      const resolvedAccess: MessageAttachmentAccess = {
        access_mode: access.access_mode,
        render_state: access.render_state,
        price_credits_snapshot: access.price_credits_snapshot,
        is_unlocked: access.is_unlocked,
        session_expires_at: access.session_expires_at,
        view_mode: access.view_mode,
        required_gift_id: access.required_gift_id,
        required_gift_name: access.required_gift_name,
        required_gift_price_credits: access.required_gift_price_credits,
        available_purchase_id: access.available_purchase_id,
      };
      setAccessByAttachmentId((previous) => ({ ...previous, [attachmentId]: resolvedAccess }));
      return resolvedAccess;
    },
    [accessGeneration, enabled],
  );

  const getAccessStatus = useCallback(
    (attachmentId: string): MessageAttachmentAccessStatus => {
      if (accessByAttachmentId[attachmentId]?.interrupted) return "offline";
      if (accessByAttachmentId[attachmentId]) return "ready";
      if (isLoading) return "loading";
      return "error";
    },
    [accessByAttachmentId, isLoading],
  );

  useEffect(() => {
    void refresh();
  }, [refresh]);

  return {
    accessByAttachmentId,
    getAccessStatus,
    refreshAttachment,
  };
}
