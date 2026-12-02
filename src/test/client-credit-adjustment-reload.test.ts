import { beforeEach, expect, it } from "vitest";
import { createClientCreditAdjustmentRequests } from "@/lib/admin-credit-adjustment";

beforeEach(() => sessionStorage.clear());

it("reuses an unconfirmed credit adjustment after reload and clears it after a receipt", async () => {
  const first = await createClientCreditAdjustmentRequests("admin-a")(
    "client-a",
    25,
    "manual correction",
  );
  const retry = await createClientCreditAdjustmentRequests("admin-a")(
    "client-a",
    25,
    "manual correction",
  );
  const otherClient = await createClientCreditAdjustmentRequests("admin-a")(
    "client-b",
    25,
    "manual correction",
  );
  const otherAdmin = await createClientCreditAdjustmentRequests("admin-b")(
    "client-a",
    25,
    "manual correction",
  );

  expect(retry.key).toBe(first.key);
  expect(otherClient.key).not.toBe(first.key);
  expect(otherAdmin.key).not.toBe(first.key);

  retry.confirm();
  const newAdjustment = await createClientCreditAdjustmentRequests("admin-a")(
    "client-a",
    25,
    "manual correction",
  );
  expect(newAdjustment.key).not.toBe(first.key);
});
