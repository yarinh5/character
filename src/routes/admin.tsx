import { createFileRoute, Outlet } from "@tanstack/react-router";
import { useQueryClient } from "@tanstack/react-query";
import { useServerFn } from "@tanstack/react-start";
import { useEffect } from "react";
import { RequireAdmin } from "@/components/admin/AdminLayout";
import { clientsQuery, usersQuery } from "@/lib/admin-directory-queries";
import { adminListClients } from "@/lib/admin-clients.functions";
import { adminListUsers } from "@/lib/admin-users.functions";
import { useAuth } from "@/lib/auth";

export const Route = createFileRoute("/admin")({
  component: () => (
    <RequireAdmin>
      <AdminOutlet />
    </RequireAdmin>
  ),
});

function AdminOutlet() {
  const { user } = useAuth();
  const adminId = user?.id;
  const cache = useQueryClient();
  const listUsers = useServerFn(adminListUsers);
  const listClients = useServerFn(adminListClients);

  useEffect(() => {
    if (!adminId) return;
    const preload = () => {
      const users = usersQuery(listUsers, adminId);
      const clients = clientsQuery(listClients, adminId);
      if (!cache.getQueryState(users.queryKey)) void cache.prefetchInfiniteQuery(users);
      if (!cache.getQueryState(clients.queryKey)) void cache.prefetchInfiniteQuery(clients);
    };
    if (typeof window.requestIdleCallback === "function") {
      const id = window.requestIdleCallback(preload, { timeout: 1000 });
      return () => window.cancelIdleCallback(id);
    }
    const id = window.setTimeout(preload, 0);
    return () => window.clearTimeout(id);
  }, [adminId, cache, listUsers, listClients]);

  return <Outlet />;
}
