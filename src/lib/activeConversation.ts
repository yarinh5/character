import { useEffect, useRef } from "react";
import { supabase } from "@/integrations/supabase/client";
import { useAuth, type AppRole } from "@/lib/auth";

export function useActiveConversation(
  conversationId: string | undefined,
  roleOverride?: AppRole | null,
  enabled = true,
  accessGeneration = 0,
) {
  const { user, role } = useAuth();
  const userId = user?.id;
  const activeRole = roleOverride ?? role;
  const writes = useRef(Promise.resolve());
  const viewId = useRef(crypto.randomUUID());

  useEffect(() => {
    if (!enabled || !userId || !conversationId || !activeRole) return;
    if (activeRole !== "client" && activeRole !== "operator" && activeRole !== "admin") return;

    const viewToken = viewId.current;
    let active = true;
    const touch = () => {
      writes.current = writes.current
        .then(async () => {
          if (active) {
            await supabase.rpc("touch_active_conversation", {
              _conversation_id: conversationId,
              _role: activeRole,
              _view_id: viewToken,
            });
          }
        })
        .catch(() => undefined);
    };

    touch();
    const timer = window.setInterval(touch, 25000);

    return () => {
      active = false;
      window.clearInterval(timer);
      writes.current = writes.current
        .then(async () => {
          await supabase.rpc("leave_active_conversation", {
            _conversation_id: conversationId,
            _view_id: viewToken,
          });
        })
        .catch(() => undefined);
    };
  }, [accessGeneration, activeRole, conversationId, enabled, userId]);
}
