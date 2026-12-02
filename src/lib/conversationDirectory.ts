import { useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import type { Database } from "@/integrations/supabase/types";

export const DIRECTORY_PAGE_SIZE = 50;
export type DirectoryCursor =
  Database["public"]["Functions"]["get_staff_conversation_directory_page"]["Returns"][number];

export async function fetchDirectoryPage(
  operatorView: boolean,
  search: string,
  status: string,
  characterId: string,
  before?: DirectoryCursor,
) {
  const { data, error } = await supabase.rpc("get_staff_conversation_directory_page", {
    _operator_view: operatorView,
    _search: search.trim(),
    _status: status === "all" ? undefined : status,
    _character_id: characterId === "all" ? undefined : characterId,
    _before_id: before?.conversation_id,
    _before_activity: before?.last_message_at ?? undefined,
    _before_unread: before?.has_unread,
  });
  if (error) throw error;
  const result = data ?? [];
  return {
    keys: result.slice(0, DIRECTORY_PAGE_SIZE),
    next: result.length > DIRECTORY_PAGE_SIZE ? result[DIRECTORY_PAGE_SIZE - 1] : undefined,
  };
}

export function useDirectoryNavigation(scope: string) {
  const [position, setPosition] = useState<{ scope: string; history: DirectoryCursor[] }>({
    scope,
    history: [],
  });
  const history = position.scope === scope ? position.history : [];
  return {
    before: history.at(-1),
    previous: () => setPosition({ scope, history: history.slice(0, -1) }),
    next: (cursor: DirectoryCursor) => setPosition({ scope, history: [...history, cursor] }),
  };
}
