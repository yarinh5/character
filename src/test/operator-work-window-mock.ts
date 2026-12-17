import { PostgrestClient } from "@supabase/postgrest-js";

export function operatorWindowRpcMock(
  userId: string,
  operatorId: string,
  onRequest?: (name: string) => void,
) {
  const token = "ce081c55-ac23-4262-b705-da50752ce299";
  const rest = new PostgrestClient("https://synthetic.invalid", {
    fetch: async (url, init) => {
      const name = new URL(String(url)).pathname.split("/").at(-1)!;
      onRequest?.(name);
      if (name === "acquire_operator_work_window") {
        return Response.json({ acquired: true, user_id: userId, window_token: token });
      }
      if (new Headers(init?.headers).get("x-operator-window") !== token) {
        return Response.json({ message: "operator_work_window_required" }, { status: 403 });
      }
      if (name === "operator_heartbeat") {
        return Response.json({ operator_id: operatorId, presence_status: "online" });
      }
      if (name === "operator_work_window_current") return Response.json(true);
      if (name === "release_operator_work_window") return Response.json(true);
      throw new Error(`Unexpected RPC: ${name}`);
    },
  });
  return { rest, rpc: rest.rpc.bind(rest) };
}
