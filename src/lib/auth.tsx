import * as React from "react";
import { createContext, useContext, useEffect, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import type { Session, User } from "@supabase/supabase-js";
import { supabase } from "@/integrations/supabase/client";

export type AppRole = "client" | "operator" | "admin";

interface AuthContextValue {
  session: Session | null;
  user: User | null;
  role: AppRole | null;
  loading: boolean;
  signOut: () => Promise<void>;
  refreshRole: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | undefined>(undefined);

export function AuthProvider({ children }: { children: React.ReactNode }) {
  const queryClient = useQueryClient();
  const currentIdentity = useRef<string | null>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [role, setRole] = useState<AppRole | null>(null);
  const [loading, setLoading] = useState(true);

  const fetchRole = async (userId: string) => {
    const { data, error } = await supabase.from("user_roles").select("role").eq("user_id", userId);
    if (error) {
      console.error("fetchRole error", error);
      return null;
    }
    if (!data || data.length === 0) return null;
    const order: Record<AppRole, number> = { admin: 1, operator: 2, client: 3 };
    const sorted = [...data].sort((a, b) => order[a.role as AppRole] - order[b.role as AppRole]);
    return sorted[0].role as AppRole;
  };

  const refreshRole = async () => {
    if (!session?.user) {
      setRole(null);
      return;
    }
    const r = await fetchRole(session.user.id);
    if (currentIdentity.current === session.user.id) setRole(r);
  };

  useEffect(() => {
    let disposed = false;
    let receivedEvent = false;
    let generation = 0;
    const applySession = (newSession: Session | null) => {
      if (disposed) return;
      const id = newSession?.user.id ?? null;
      const revision = ++generation;
      if (id !== currentIdentity.current) {
        currentIdentity.current = id;
        queryClient.clear();
        setRole(null);
        setLoading(!!id);
      }
      setSession(newSession);
      if (!id) {
        setLoading(false);
        return;
      }
      // Auth-js holds its session lock while notifying listeners.
      setTimeout(async () => {
        if (disposed || revision !== generation) return;
        const nextRole = await fetchRole(id);
        if (disposed || revision !== generation) return;
        setRole(nextRole);
        setLoading(false);
      }, 0);
    };
    const { data: sub } = supabase.auth.onAuthStateChange((_event, newSession) => {
      receivedEvent = true;
      applySession(newSession);
    });
    supabase.auth.getSession().then(({ data: { session: existing } }) => {
      if (!receivedEvent) applySession(existing);
    });
    return () => {
      disposed = true;
      sub.subscription.unsubscribe();
    };
  }, [queryClient]);

  const signOut = async () => {
    const { error } = await supabase.auth.signOut();
    if (error) throw error;
  };

  return (
    <AuthContext.Provider
      value={{
        session,
        user: session?.user ?? null,
        role,
        loading,
        signOut,
        refreshRole,
      }}
    >
      <React.Fragment key={session?.user.id ?? "signed-out"}>{children}</React.Fragment>
    </AuthContext.Provider>
  );
}

export function useAuth() {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuth must be used within AuthProvider");
  return ctx;
}

export function rolePath(role: AppRole | null): string {
  if (role === "admin") return "/admin";
  if (role === "operator") return "/operator";
  return "/app/characters";
}
