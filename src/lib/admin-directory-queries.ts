import { infiniteQueryOptions } from "@tanstack/react-query";
import type { useServerFn } from "@tanstack/react-start";
import type { adminListUsers } from "./admin-users.functions";
import type { adminListClients } from "./admin-clients.functions";

type Cursor = { created_at: string; user_id: string };
const pageSize = 100;

function nextCursor(page: Cursor[]) {
  if (page.length <= pageSize) return undefined;
  const { created_at, user_id } = page[pageSize - 1];
  return { created_at, user_id };
}

export function usersQuery(
  list: ReturnType<typeof useServerFn<typeof adminListUsers>>,
  adminId: string | undefined,
  search = "",
  role: "all" | "admin" | "operator" | "client" = "all",
  status: "all" | "active" | "blocked" = "all",
) {
  return infiniteQueryOptions({
    queryKey: ["admin-users", adminId, search, role, status],
    initialPageParam: null as Cursor | null,
    queryFn: ({ pageParam }) =>
      list({
        data: {
          search,
          role,
          status,
          before_created_at: pageParam?.created_at ?? null,
          before_user_id: pageParam?.user_id ?? null,
          page_size: pageSize + 1,
        },
      }),
    getNextPageParam: nextCursor,
  });
}

export function clientsQuery(
  list: ReturnType<typeof useServerFn<typeof adminListClients>>,
  adminId: string,
  archived = false,
  search = "",
  filter: "all" | "active" | "inactive" | "today" = "all",
  todayWindow: { from: string; before: string } | null = null,
) {
  return infiniteQueryOptions({
    queryKey: ["admin-clients", adminId, archived, search, filter, todayWindow],
    initialPageParam: null as Cursor | null,
    queryFn: ({ pageParam }) =>
      list({
        data: {
          include_archived: archived,
          search,
          status: filter === "today" ? "all" : filter,
          created_from: todayWindow?.from ?? null,
          created_before: todayWindow?.before ?? null,
          before_created_at: pageParam?.created_at ?? null,
          before_user_id: pageParam?.user_id ?? null,
          page_size: pageSize + 1,
        },
      }),
    getNextPageParam: nextCursor,
  });
}
