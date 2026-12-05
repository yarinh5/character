import { createFileRoute } from "@tanstack/react-router";
import { CloserEntry } from "@/components/closer/CloserEntry";

export const Route = createFileRoute("/login")({
  head: () => ({ meta: [{ title: "התחברות — Closer" }] }),
  component: () => <CloserEntry mode="login" />,
});
