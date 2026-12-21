import { useQuery } from "@tanstack/react-query";
import type { ReactNode } from "react";
import { supabase } from "@/integrations/supabase/client";
import { MAINTENANCE, UPDATE_PAGE } from "@/lib/write-contract";
import { WRITE_CONTRACT } from "../../supabase/functions/_shared/write-contract";
import { Button } from "@/components/ui/button";

export function WriteAccessGate({ children }: { children: ReactNode }) {
  const state = useQuery({
    queryKey: ["character-write-state", WRITE_CONTRACT],
    queryFn: async () => {
      const { data, error } = await supabase.rpc("get_character_write_state", {}, { get: true });
      if (error || !data) throw error ?? new Error("write_state_missing");
      return data;
    },
    retry: false,
    refetchOnWindowFocus: false,
    refetchOnReconnect: false,
  });
  if (state.isPending)
    return (
      <p role="status" className="p-6 text-center">
        בודק את גרסת האתר…
      </p>
    );
  if (!state.isError && state.data.contract === WRITE_CONTRACT && state.data.paused === false)
    return <>{children}</>;
  return (
    <main className="mx-auto max-w-lg p-6 text-center" dir="rtl">
      <p role="alert">
        {state.data?.paused
          ? MAINTENANCE
          : state.isError
            ? "לא ניתן לאמת את גרסת האתר. יש לרענן את העמוד לפני המשך הפעילות."
            : UPDATE_PAGE}
      </p>
      <Button className="mt-4" onClick={() => window.location.reload()}>
        רענון העמוד
      </Button>
    </main>
  );
}
