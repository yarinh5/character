import { createFileRoute } from "@tanstack/react-router";
import { CloserEntry } from "@/components/closer/CloserEntry";

export const Route = createFileRoute("/register")({
  head: () => ({ meta: [{ title: "הרשמה — Closer" }] }),
  component: () => <CloserEntry mode="register" />,
});
