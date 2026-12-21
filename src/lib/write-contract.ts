import { WRITE_HEADERS } from "../../supabase/functions/_shared/write-contract";

// The generated client has no options hook. Like the operator window, set
// the REST headers before builders copy them. Edge uses a separate header bag.
export function bindWriteContract(client: object) {
  const rest = Reflect.get(client, "rest") as { headers: Headers };
  rest.headers.set("X-Client-Info", WRITE_HEADERS["X-Client-Info"]);
  Object.assign(Reflect.get(client, "headers"), WRITE_HEADERS);
}
