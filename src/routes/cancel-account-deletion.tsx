import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { AlertTriangle, Loader2 } from "lucide-react";
import { useAuth } from "@/lib/auth";
import { supabase } from "@/integrations/supabase/client";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { toast } from "sonner";

type DeletionStatus = {
  id: string;
  status: string;
  requested_at: string;
  confirmed_at: string | null;
  cancellation_deadline: string | null;
  content_deletion_due_at: string | null;
  active_system_completed_at: string | null;
  failure_code: string | null;
};

export const Route = createFileRoute("/cancel-account-deletion")({
  validateSearch: (search: Record<string, unknown>) => ({
    request: typeof search.request === "string" ? search.request : null,
    token: typeof search.token === "string" ? search.token : null,
  }),
  component: CancelAccountDeletionPage,
});

function readDeletionStatus(value: unknown): DeletionStatus | null {
  const row = Array.isArray(value) ? value[0] : null;
  if (!row || typeof row !== "object") return null;
  const candidate = row as Record<string, unknown>;
  if (
    typeof candidate.id !== "string" ||
    typeof candidate.status !== "string" ||
    typeof candidate.requested_at !== "string"
  ) {
    throw new Error("account_deletion_status_malformed");
  }
  return candidate as DeletionStatus;
}

export function CancelAccountDeletionPage() {
  const { loading, session, signOut } = useAuth();
  const navigate = useNavigate();
  const identityId = session?.user.id;

  if (loading) {
    return <PageMessage icon={<Loader2 className="h-5 w-5 animate-spin" />} text="מאמת זהות…" />;
  }
  if (!identityId) {
    return (
      <PageMessage
        icon={<AlertTriangle className="h-5 w-5" />}
        text="כדי לצפות בבקשה או לבטל אותה יש להתחבר מחדש לחשבון המאומת."
        action={<Button onClick={() => void navigate({ to: "/login" })}>כניסה לחשבון</Button>}
      />
    );
  }
  return <OwnerDeletionStatus key={identityId} identityId={identityId} signOut={signOut} />;
}

function OwnerDeletionStatus({
  identityId,
  signOut,
}: {
  identityId: string;
  signOut: () => Promise<void>;
}) {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const [submitting, setSubmitting] = useState<"cancel" | "resume" | null>(null);
  const [unconfirmedRequest, setUnconfirmedRequest] = useState<string | null>(null);
  const [expiredDeadline, setExpiredDeadline] = useState<number | null>(null);
  const submission = useRef<"idle" | "pending" | "inactive">("inactive");
  const search = Route.useSearch();
  const proof =
    search.request && search.token ? { request_id: search.request, token: search.token } : null;

  useLayoutEffect(() => {
    submission.current = "idle";
    return () => {
      submission.current = "inactive";
    };
  }, []);

  const statusQuery = useQuery({
    queryKey: ["my-account-deletion", identityId],
    retry: false,
    queryFn: async () => {
      const { data, error } = await supabase.rpc("get_my_account_deletion_status");
      if (error) throw error;
      return readDeletionStatus(data);
    },
  });

  const request = statusQuery.data;
  const canCancel = request?.status === "cancellation_window";
  const reviewPending = canCancel && unconfirmedRequest === request.id;
  const resumeDeadline =
    request &&
    !statusQuery.isError &&
    canCancel &&
    request.failure_code === "auth_session_revocation_failed" &&
    !search.request &&
    !search.token &&
    !reviewPending
      ? getRecoveryDeadline(request)
      : null;
  const canResume =
    resumeDeadline !== null && resumeDeadline !== expiredDeadline && resumeDeadline > Date.now();

  useEffect(() => {
    if (!canResume || resumeDeadline === null) return;
    const delay = resumeDeadline - Date.now();
    if (delay > 2_147_483_647) return;
    const timer = setTimeout(() => setExpiredDeadline(resumeDeadline), delay);
    return () => clearTimeout(timer);
  }, [canResume, resumeDeadline]);

  const isOwnerActive = () => submission.current !== "inactive";

  const finishSubmission = () => {
    if (!isOwnerActive()) return;
    submission.current = "idle";
    setSubmitting(null);
  };

  const cancel = async () => {
    if (!request || !canCancel || reviewPending || submission.current !== "idle") return;
    const reportUnconfirmed = () => {
      if (!isOwnerActive()) return;
      if (proof) {
        setUnconfirmedRequest(request.id);
        void statusQuery.refetch();
        return;
      }
      toast.error("ביטול בקשת המחיקה נכשל");
    };
    submission.current = "pending";
    setSubmitting("cancel");
    try {
      const functionName = proof ? "account-deletion-cancel" : "account-deletion-cancel-request";
      const { data, error } = await supabase.functions.invoke(functionName, { body: proof ?? {} });
      if (!isOwnerActive()) return;
      const confirmed =
        functionName === "account-deletion-cancel" &&
        data &&
        typeof data === "object" &&
        data.status === "cancelled" &&
        data.requires_new_login === true;
      const emailPrepared =
        functionName === "account-deletion-cancel-request" &&
        data &&
        typeof data === "object" &&
        data.request_id === request.id &&
        data.delivery_status === "provider_requested";
      if (error || (!confirmed && !emailPrepared)) {
        reportUnconfirmed();
        return;
      }
      if (confirmed) {
        await queryClient.invalidateQueries({ queryKey: ["my-account-deletion", identityId] });
        if (!isOwnerActive()) return;
        toast.success("בקשת המחיקה בוטלה. יש להתחבר מחדש כדי להמשיך.");
      } else {
        toast.success("בקשת קישור הביטול הועברה לספק הדוא״ל");
      }
      await signOut();
      await navigate({ to: "/login", replace: true });
    } catch {
      reportUnconfirmed();
    } finally {
      finishSubmission();
    }
  };

  const resume = async () => {
    if (
      !request ||
      !canResume ||
      resumeDeadline === null ||
      resumeDeadline <= Date.now() ||
      submission.current !== "idle"
    )
      return;

    submission.current = "pending";
    setSubmitting("resume");
    try {
      const { data, error } = await supabase.functions.invoke("account-deletion-request", {
        body: { resume_request_id: request.id },
      });
      if (error || !isRecoveryAcknowledged(data, request.id)) {
        throw new Error("account_deletion_recovery_unconfirmed");
      }
      if (isOwnerActive()) toast.success("בקשת קישור האימות הועברה לספק הדוא״ל");
    } catch {
      if (isOwnerActive()) toast.error("לא התקבל אישור לבקשת קישור אימות חדש");
    } finally {
      finishSubmission();
    }
  };

  if (statusQuery.isLoading) {
    return (
      <PageMessage icon={<Loader2 className="h-5 w-5 animate-spin" />} text="טוען את מצב הבקשה…" />
    );
  }
  if (statusQuery.isError) {
    return (
      <PageMessage
        icon={<AlertTriangle className="h-5 w-5" />}
        text="טעינת מצב בקשת המחיקה נכשלה."
        action={<Button onClick={() => void statusQuery.refetch()}>נסה שוב</Button>}
      />
    );
  }

  if (!request) return <PageMessage text="לא נמצאה בקשת מחיקה לחשבון זה." />;
  return (
    <main className="mx-auto flex min-h-screen max-w-xl items-center p-4" dir="rtl">
      <Card className="w-full">
        <CardHeader>
          <CardTitle>מצב מחיקת החשבון</CardTitle>
          <CardDescription>
            המצב מוצג לפי נתוני השרת. סיום במערכת הפעילה אינו מבטיח פקיעה מיידית מגיבויים.
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-4">
          <dl className="grid gap-2 text-sm">
            <div className="flex justify-between gap-3">
              <dt>מצב</dt>
              <dd>{statusLabel(request.status)}</dd>
            </div>
            {request.cancellation_deadline && (
              <div className="flex justify-between gap-3">
                <dt>ניתן לבטל עד</dt>
                <dd>{new Date(request.cancellation_deadline).toLocaleString("he-IL")}</dd>
              </div>
            )}
            {request.content_deletion_due_at && (
              <div className="flex justify-between gap-3">
                <dt>יעד טיפול בתוכן אישי</dt>
                <dd>{new Date(request.content_deletion_due_at).toLocaleString("he-IL")}</dd>
              </div>
            )}
          </dl>
          {request.failure_code && (
            <p role="alert" className="rounded-md border border-destructive/40 p-3 text-sm">
              הטיפול נעצר ונדרש בירור מורשה. לא דווחה השלמת מחיקה.
            </p>
          )}
          {reviewPending && (
            <p role="alert">
              לא התקבל אישור לביטול. אפשר לבדוק את מצב הבקשה בלי לשלוח שוב את הקישור.
            </p>
          )}
          {canCancel ? (
            <Button
              className="w-full"
              onClick={() => (reviewPending ? void statusQuery.refetch() : void cancel())}
              disabled={submitting !== null || (reviewPending && statusQuery.isFetching)}
            >
              {submitting === "cancel"
                ? "מאמת…"
                : reviewPending
                  ? "בדיקת מצב הבקשה"
                  : proof
                    ? "אשר ביטול לאחר אימות"
                    : "שלח קישור לביטול הבקשה"}
            </Button>
          ) : (
            <p className="text-sm text-muted-foreground">
              הבקשה אינה נמצאת בחלון שבו ניתן לבטל אותה דרך המסלול הרגיל.
            </p>
          )}
          {canResume && (
            <Button
              variant="outline"
              className="h-auto min-h-9 w-full whitespace-normal py-2"
              disabled={submitting !== null}
              onClick={() => void resume()}
            >
              שלח קישור אימות חדש להמשך המחיקה
            </Button>
          )}
        </CardContent>
      </Card>
    </main>
  );
}

function getRecoveryDeadline(request: DeletionStatus): number | null {
  const isTimestamp = (value: unknown): value is string =>
    typeof value === "string" &&
    /^\d{4}-\d{2}-\d{2}T.*(?:Z|[+-]\d{2}:\d{2})$/.test(value) &&
    Number.isFinite(Date.parse(value));

  if (
    !/^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(request.id) ||
    !isTimestamp(request.requested_at) ||
    !isTimestamp(request.cancellation_deadline) ||
    ![
      request.confirmed_at,
      request.content_deletion_due_at,
      request.active_system_completed_at,
    ].every((value) => value === null || isTimestamp(value))
  ) {
    return null;
  }
  return Date.parse(request.cancellation_deadline);
}

function isRecoveryAcknowledged(value: unknown, requestId: string): boolean {
  return (
    !!value &&
    typeof value === "object" &&
    "delivery_status" in value &&
    value.delivery_status === "provider_requested" &&
    "request" in value &&
    !!value.request &&
    typeof value.request === "object" &&
    "id" in value.request &&
    value.request.id === requestId &&
    "status" in value.request &&
    value.request.status === "cancellation_window"
  );
}

function statusLabel(status: string) {
  const labels: Record<string, string> = {
    awaiting_verification: "ממתינה לאימות בדוא״ל",
    cancellation_window: "מאושרת — בתוך חלון הביטול",
    cancelled: "בוטלה",
    blocked_retention: "חסומה עד להכרעת שימור",
    ready_for_deletion: "מוכנה לטיפול בלתי־הפיך",
    processing: "בטיפול",
    active_system_completed: "הושלמה במערכת הפעילה",
    failed: "נעצרה ונדרשת בדיקה",
  };
  return labels[status] ?? status;
}

function PageMessage({
  icon,
  text,
  action,
}: {
  icon?: ReactNode;
  text: string;
  action?: ReactNode;
}) {
  return (
    <main className="mx-auto flex min-h-screen max-w-xl items-center p-4" dir="rtl">
      <Card className="w-full">
        <CardContent className="flex flex-col items-center gap-4 p-8 text-center">
          {icon}
          <p>{text}</p>
          {action}
        </CardContent>
      </Card>
    </main>
  );
}
