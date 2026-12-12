// @lovable.dev/vite-tanstack-config already includes the following — do NOT add them manually
// or the app will break with duplicate plugins:
//   - tanstackStart, viteReact, tailwindcss, tsConfigPaths, cloudflare (build-only),
//     componentTagger (dev-only), VITE_* env injection, @ path alias, React/TanStack dedupe,
//     error logger plugins, and sandbox detection (port/host/strictPort).
// You can pass additional config via defineConfig({ vite: { ... } }) if needed.
import { defineConfig } from "@lovable.dev/vite-tanstack-config";

// Redirect TanStack Start's bundled server entry to src/server.ts (our SSR error wrapper).
// @cloudflare/vite-plugin builds from this — wrangler.jsonc main alone is insufficient.
export default defineConfig({
  vite: {
    server: {
      host: "127.0.0.1",
      port: 3000,
      strictPort: true,
      // Private acceptance runs contain copies of the repo, not live application source.
      watch: { ignored: ["**/.codex-task", "**/.codex-task/**"] },
    },
    environments: {
      client: {
        optimizeDeps: {
          // Start's generated hydration entry imports these after Vite's initial dependency scan.
          include: [
            "@tanstack/router-core/isServer",
            "@tanstack/router-core/ssr/client",
            "@tanstack/router-core",
            "seroval",
          ],
        },
      },
    },
  },
  tanstackStart: {
    server: { entry: "server" },
  },
});
