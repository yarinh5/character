import { WRITE_HEADERS } from "../../supabase/functions/_shared/write-contract";

export const MESSAGE_CREDITS = 10;
export const UPDATE_PAGE = "המחיר או גרסת האתר השתנו. יש לרענן את העמוד, לבדוק את המחיר ולאשר שוב.";
export const MAINTENANCE = "המערכת בתחזוקה מתוכננת. יש לרענן את העמוד בסיום התחזוקה.";

export function writeIssue(code?: string | null) {
  if (code?.includes("planned_maintenance")) return MAINTENANCE;
  if (code?.includes("price_changed") || code?.includes("client_update_required"))
    return UPDATE_PAGE;
}

// The generated client has no options hook. Like the operator window, set
// the REST headers before builders copy them. Edge uses a separate header bag.
export function bindWriteContract(client: object) {
  const rest = Reflect.get(client, "rest") as { headers: Headers };
  rest.headers.set("X-Client-Info", WRITE_HEADERS["X-Client-Info"]);
  Object.assign(Reflect.get(client, "headers"), WRITE_HEADERS);
}
