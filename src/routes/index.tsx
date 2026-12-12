import { createFileRoute } from "@tanstack/react-router";
import { CloserEntry } from "@/components/closer/CloserEntry";

export const Route = createFileRoute("/")({
  head: () => ({ meta: [{ title: "Closer — שיחות חדשות מתחילות כאן" }] }),
  component: () => <CloserEntry mode="home" />,
});
