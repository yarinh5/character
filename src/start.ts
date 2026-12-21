import { createStart, createMiddleware, createCsrfMiddleware } from "@tanstack/react-start";

import { renderErrorPage } from "./lib/error-page";
import { attachSupabaseAuth } from "./integrations/supabase/auth-attacher";
import { rejectStaleWrite, WRITE_HEADERS } from "../supabase/functions/_shared/write-contract";

const clientContract = createMiddleware({ type: "function" }).client(({ next }) =>
  next({ headers: WRITE_HEADERS }),
);

const checkContract = createMiddleware().server(({ request, handlerType, next }) => {
  if (handlerType === "serverFn") {
    const rejection = rejectStaleWrite(request);
    if (rejection) return rejection;
  }
  return next();
});

const errorMiddleware = createMiddleware().server(async ({ next }) => {
  try {
    return await next();
  } catch (error) {
    if (error != null && typeof error === "object" && "statusCode" in error) {
      throw error;
    }
    console.error(error);
    return new Response(renderErrorPage(), {
      status: 500,
      headers: { "content-type": "text/html; charset=utf-8" },
    });
  }
});

const csrfMiddleware = createCsrfMiddleware({
  filter: (ctx) => ctx.handlerType === "serverFn",
});

export const startInstance = createStart(() => ({
  requestMiddleware: [csrfMiddleware, checkContract, errorMiddleware],
  functionMiddleware: [attachSupabaseAuth, clientContract],
}));
