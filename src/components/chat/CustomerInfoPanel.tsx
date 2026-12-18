import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Info, Pencil, Save, X } from "lucide-react";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { Button } from "@/components/ui/button";
import { Card } from "@/components/ui/card";
import { Textarea } from "@/components/ui/textarea";

type Scope = {
  conversationId: string;
  clientId?: string;
  userId?: string;
  canEdit: boolean;
  admin?: boolean;
  generation?: number;
  cycleId?: string | null;
};

type Edit = { id: string; version: number; text: string; conflict?: boolean };
type Draft = { input: string; edit: Edit | null };
const emptyDraft: Draft = { input: "", edit: null };

async function readEntries(clientId: string, conversationId: string) {
  const { data, error } = await supabase
    .from("customer_info_entries")
    .select(
      "id, client_id, conversation_id, content, created_at, updated_by, updated_at, version, operators(full_name)",
    )
    .eq("client_id", clientId)
    .eq("conversation_id", conversationId)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false });
  if (error || !data) throw error;
  const scoped = data.filter(
    (row) => row.client_id === clientId && row.conversation_id === conversationId,
  );

  // A null conversation on a historical row never implies permission to share.
  const { data: sharedRows, error: sharedError } = await supabase.rpc("get_shared_customer_info", {
    _conversation_id: conversationId,
  });
  if (sharedError || !sharedRows) throw sharedError;
  const shared = sharedRows.filter((row) => row.client_id === clientId);
  const users = new Set(
    [...scoped, ...shared].flatMap((row) => (row.updated_by ? [row.updated_by] : [])),
  );
  for (const row of shared) users.add(row.created_by_user_id);
  const names = new Map<string, string>();
  if (users.size) {
    const { data: operators } = await supabase
      .from("operators")
      .select("user_id, full_name")
      .in("user_id", [...users]);
    for (const row of operators ?? []) names.set(row.user_id, row.full_name);
  }
  const editor = (id: string | null) => (id ? (names.get(id) ?? "עובד") : null);
  return {
    scoped: scoped.map((row) => ({
      ...row,
      author: row.operators?.full_name,
      editor: editor(row.updated_by),
    })),
    shared: shared.map((row) => ({
      ...row,
      author: names.get(row.created_by_user_id),
      editor: editor(row.updated_by),
    })),
  };
}

type Entries = Awaited<ReturnType<typeof readEntries>>;
type Box = keyof Entries;
const blankEntries: Entries = { scoped: [], shared: [] };

function retainDraft(draft: Draft, rows: Entries[Box]): Draft {
  if (!draft.edit || rows.some((row) => row.id === draft.edit?.id && row.content !== "[deleted]")) {
    return draft;
  }
  return emptyDraft;
}

// Both operator layouts share a single subscription, draft and in-flight save.
export function useCustomerInfo({
  conversationId,
  clientId,
  userId,
  canEdit,
  admin,
  generation,
  cycleId,
  checking = false,
  revalidating = false,
}: Scope & { checking?: boolean; revalidating?: boolean }) {
  const scope = useMemo(
    () => ({ conversationId, clientId, userId, canEdit, admin, generation, cycleId }),
    [conversationId, clientId, userId, canEdit, admin, generation, cycleId],
  );
  const active = useRef<Scope | null>(null);
  const draftOwner = useRef<Scope | null>(null);
  const disconnected = useRef(false);
  const request = useRef(0);
  const write = useRef<symbol | null>(null);
  const [loaded, setLoaded] = useState<Scope | null>(null);
  const [entries, setEntries] = useState<Entries>(blankEntries);
  const [failed, setFailed] = useState(false);
  const [drafts, setDrafts] = useState({ scoped: emptyDraft, shared: emptyDraft });
  const [saving, setSaving] = useState<Box | null>(null);
  const [denied, setDenied] = useState(false);

  const clear = useCallback((keepDrafts = false) => {
    write.current = null;
    setSaving(null);
    setLoaded(null);
    setEntries(blankEntries);
    if (!keepDrafts) setDrafts({ scoped: emptyDraft, shared: emptyDraft });
  }, []);

  const refresh = useCallback(async () => {
    if (!scope.clientId || active.current !== scope || disconnected.current) return;
    const ticket = ++request.current;
    try {
      const next = await readEntries(scope.clientId, scope.conversationId);
      if (ticket !== request.current || active.current !== scope) return;
      setLoaded(scope);
      setEntries(next);
      setFailed(false);
      setDrafts((previous) => ({
        scoped: retainDraft(previous.scoped, next.scoped),
        shared: retainDraft(previous.shared, next.shared),
      }));
    } catch {
      if (ticket !== request.current || active.current !== scope) return;
      clear();
      setLoaded(scope);
      setFailed(true);
    }
  }, [scope, clear]);

  useEffect(() => {
    active.current = scope;
    disconnected.current = false;
    // On focus the route hides the conversation until the same grant is
    // revalidated. Never restore edits to another user, client or cycle.
    const prior = draftOwner.current;
    const keep =
      !!prior &&
      prior.conversationId === scope.conversationId &&
      prior.userId === scope.userId &&
      prior.generation === scope.generation &&
      prior.admin === scope.admin &&
      prior.cycleId === scope.cycleId &&
      prior.canEdit &&
      scope.canEdit &&
      (scope.clientId ? scope.clientId === prior.clientId : revalidating);
    clear(keep);
    if (scope.clientId) draftOwner.current = scope;
    else if (!keep) draftOwner.current = null;
    setFailed(false);
    setDenied(false);
    if (!scope.clientId || !scope.userId) return;
    void refresh();
    const channel = supabase
      .channel(`customer-info-${scope.conversationId}-${scope.userId}`)
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "customer_info_entries",
          filter: `conversation_id=eq.${scope.conversationId}`,
        },
        refresh,
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "customer_info_shared_updates",
          filter: `client_id=eq.${scope.clientId}`,
        },
        refresh,
      )
      .on(
        "postgres_changes",
        {
          event: "*",
          schema: "public",
          table: "user_conversation_access_versions",
          filter: `user_id=eq.${scope.userId}`,
        },
        () => {
          if (active.current !== scope) return;
          clear();
          void refresh();
        },
      )
      .subscribe((status) => {
        if (active.current !== scope) return;
        if (status === "SUBSCRIBED") {
          disconnected.current = false;
          void refresh();
        } else if (status === "CLOSED" || status === "CHANNEL_ERROR" || status === "TIMED_OUT") {
          disconnected.current = true;
          ++request.current;
          clear();
        }
      });
    window.addEventListener("focus", refresh);
    return () => {
      active.current = null;
      write.current = null;
      window.removeEventListener("focus", refresh);
      void supabase.removeChannel(channel);
    };
  }, [scope, refresh, clear, revalidating]);

  if (loaded !== scope || !clientId || !userId) return null;
  const writable = canEdit && !failed && !denied;

  function box(kind: Box) {
    const shared = kind === "shared";
    const rows = entries[kind];
    const latest = rows[0];
    const { input, edit } = drafts[kind];
    const changeDraft = (draft: Draft) => setDrafts((prev) => ({ ...prev, [kind]: draft }));
    // A first shared draft is a create, never an edit of a row that arrived mid-draft.
    const conflict = edit
      ? edit.conflict || edit.id !== latest?.id || edit.version !== latest.version
      : shared && !!latest && !!input;
    const text = (edit?.text ?? input).trim();
    const disabled =
      !writable ||
      checking ||
      !!saving ||
      conflict ||
      !text ||
      text === "[deleted]" ||
      text.length > 2000 ||
      (!!edit && text === latest?.content);

    const save = async () => {
      if (disabled || active.current !== scope || write.current) return;
      const ticket = Symbol();
      write.current = ticket;
      setSaving(kind);
      const args = { _conversation_id: conversationId, _content: text };
      try {
        const { error } = shared
          ? await supabase.rpc("save_shared_customer_info", {
              ...args,
              _expected_version: edit?.version ?? 0,
              ...(edit ? { _entry_id: edit.id } : {}),
            })
          : edit
            ? await supabase.rpc("update_customer_info_entry", {
                ...args,
                _entry_id: edit.id,
                _expected_version: edit.version,
              })
            : await supabase.rpc(
                admin ? "admin_add_customer_info_entry" : "add_operator_customer_info",
                args,
              );
        if (write.current !== ticket) return;
        if (error) {
          if (error.message === "customer_info_conflict") {
            if (edit) changeDraft({ input, edit: { ...edit, conflict: true } });
          } else if (
            error.code === "42501" ||
            /forbidden|locked_by_other|not_found|not_authenticated|admin_required/.test(
              error.message,
            )
          ) {
            setDenied(true);
            clear();
            toast.error("אין עוד הרשאה לשמור מידע לקוח בשיחה זו");
          } else {
            toast.error("שמירת מידע לקוח נכשלה");
            return;
          }
        } else {
          changeDraft({ input: edit ? input : "", edit: null });
          toast.success("מידע הלקוח נשמר");
        }
        await refresh();
      } catch {
        if (write.current === ticket) toast.error("שמירת מידע לקוח נכשלה");
      } finally {
        if (write.current === ticket) {
          write.current = null;
          setSaving(null);
        }
      }
    };

    return {
      shared,
      entries: rows,
      latest,
      writable,
      saving: saving === kind,
      disabled,
      save,
      edit,
      conflict,
      value: edit?.text ?? input,
      change: (value: string) =>
        changeDraft(
          edit ? { input, edit: { ...edit, text: value } } : { input: value, edit: null },
        ),
      cancel: () => changeDraft({ input: shared ? "" : input, edit: null }),
      begin: () => {
        if (latest && writable && saving !== kind && latest.content !== "[deleted]") {
          changeDraft({
            input: shared ? "" : input,
            edit: { id: latest.id, version: latest.version, text: latest.content },
          });
        }
      },
    };
  }
  return { failed, refresh, scoped: box("scoped"), shared: box("shared") };
}

const dateTime = (value: string) =>
  new Date(value).toLocaleString("he-IL", { dateStyle: "short", timeStyle: "short" });

export function CustomerInfoPanel({ info }: { info: ReturnType<typeof useCustomerInfo> }) {
  if (!info) return null;
  if (info.failed)
    return (
      <div role="alert" className="text-sm">
        טעינת המידע נכשלה
        <Button size="sm" variant="link" onClick={info.refresh}>
          נסה שוב
        </Button>
      </div>
    );
  return (
    <>
      <CustomerInfoBox info={info.shared} />
      <CustomerInfoBox info={info.scoped} />
    </>
  );
}

function CustomerInfoBox({ info }: { info: NonNullable<ReturnType<typeof useCustomerInfo>>[Box] }) {
  const { edit, latest, entries, shared } = info;
  const editLabel = shared ? "עריכת מידע משותף" : "עריכת מידע לקוח";
  return (
    <Card className="p-4 min-w-0">
      <h3 className="font-semibold mb-3 flex items-center gap-2">
        <Info className="h-4 w-4" />{" "}
        {shared ? "מידע פנימי על הלקוח לכל הדמויות" : "מידע פנימי לשיחה זו"}
      </h3>
      {info.writable && (!shared || !latest || edit || info.conflict) && (
        <div className="space-y-2 mb-3">
          <Textarea
            aria-label={edit ? editLabel : shared ? "מידע משותף חדש" : "מידע לקוח חדש"}
            value={info.value}
            onChange={(event) => info.change(event.target.value)}
            placeholder={shared ? "מידע משותף על הלקוח..." : "מידע על הלקוח בשיחה זו..."}
            rows={edit ? 4 : 2}
            maxLength={2000}
            disabled={info.saving}
            className="resize-none text-sm"
          />
          {info.conflict && !info.saving && (
            <div role="alert" className="text-xs text-destructive">
              המידע השתנה. הטיוטה לא נשמרה.
              <Button variant="link" size="sm" onClick={info.begin} disabled={info.saving}>
                טעינת הגרסה העדכנית
              </Button>
            </div>
          )}
          <div className="flex gap-2">
            <Button size="sm" className="flex-1" onClick={info.save} disabled={info.disabled}>
              {edit && <Save />}
              {info.saving
                ? "שומר..."
                : shared
                  ? "שמירת מידע משותף"
                  : edit
                    ? "שמירת שינויים"
                    : "שמור מידע"}
            </Button>
            {(edit || info.conflict) && (
              <Button
                size="sm"
                variant="outline"
                disabled={info.saving}
                onClick={info.cancel}
                title="ביטול עריכה"
                aria-label="ביטול עריכה"
              >
                <X />
              </Button>
            )}
          </div>
        </div>
      )}
      <div className="space-y-2 max-h-64 overflow-y-auto">
        {!entries.length && (
          <p className="text-xs text-muted-foreground text-center py-2">אין מידע פנימי עדיין</p>
        )}
        {entries.map(
          (entry) =>
            entry.content !== "[deleted]" && (
              <div key={entry.id} className="text-xs p-2 rounded bg-muted">
                {info.writable && !edit && !info.conflict && entry.id === latest?.id && (
                  <Button
                    size="sm"
                    variant="ghost"
                    className="float-end"
                    disabled={info.saving}
                    title={editLabel}
                    aria-label={editLabel}
                    onClick={info.begin}
                  >
                    <Pencil />
                  </Button>
                )}
                <p className="whitespace-pre-wrap break-words">{entry.content}</p>
                <p className="text-muted-foreground mt-1 text-[10px]">
                  {entry.author ?? "עובד"} · {dateTime(entry.created_at)}
                </p>
                {entry.editor && (
                  <p className="text-muted-foreground text-[10px]">
                    נערך על ידי {entry.editor} · {dateTime(entry.updated_at)}
                  </p>
                )}
              </div>
            ),
        )}
      </div>
    </Card>
  );
}
