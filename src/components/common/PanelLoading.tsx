export function PanelLoading({ label, contained = false }: { label: string; contained?: boolean }) {
  return (
    <div
      role="status"
      aria-label={label}
      className={`flex flex-col items-center justify-center gap-3 bg-background p-4 text-sm text-muted-foreground ${contained ? "min-h-48" : "min-h-screen"}`}
    >
      <span
        aria-hidden="true"
        className="size-7 rounded-full border-2 border-accent border-t-primary motion-safe:animate-spin"
      />
      <span aria-hidden="true">{label}…</span>
    </div>
  );
}
