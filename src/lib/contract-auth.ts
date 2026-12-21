import { createMiddleware } from "@tanstack/react-start";
import { requireSupabaseAuth as authenticate } from "@/integrations/supabase/auth-middleware";
import { bindWriteContract } from "./write-contract";

// The global serverFn gate runs first. Keep the caller's own JWT on downstream RPCs.
export const requireSupabaseAuth = createMiddleware({ type: "function" })
  .middleware([authenticate])
  .server(({ context, next }) => {
    bindWriteContract(context.supabase);
    return next();
  });
