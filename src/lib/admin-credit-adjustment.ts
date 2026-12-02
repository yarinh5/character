export function createAdminCreditAdjustmentRequests() {
  const pending = new Map<string, string>();
  return (userId: string, amount: number, reason: string) => {
    const payload = JSON.stringify([userId, amount, reason]);
    const key = pending.get(payload) ?? crypto.randomUUID();
    pending.set(payload, key);
    return {
      key,
      confirm: () => {
        if (pending.get(payload) === key) pending.delete(payload);
      },
    };
  };
}

export function createOperatorPointAdjustmentRequests(adminId: string) {
  const beginInMemory = createAdminCreditAdjustmentRequests();
  return async (operatorId: string, amount: number, reason: string) => {
    const request = beginInMemory(operatorId, amount, reason);
    try {
      // Preserve a lost receipt across a tab refresh without storing the adjustment reason.
      const payload = new TextEncoder().encode(JSON.stringify([operatorId, amount, reason]));
      const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", payload));
      const fingerprint = Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
      const slot = `operator-point-adjustment:${adminId}:${fingerprint}`;
      const key = sessionStorage.getItem(slot) ?? request.key;
      sessionStorage.setItem(slot, key);
      return {
        key,
        confirm: () => {
          request.confirm();
          if (sessionStorage.getItem(slot) === key) sessionStorage.removeItem(slot);
        },
      };
    } catch {
      return request;
    }
  };
}

export function createClientCreditAdjustmentRequests(adminId: string) {
  const beginInMemory = createAdminCreditAdjustmentRequests();
  return async (clientId: string, amount: number, reason: string) => {
    const request = beginInMemory(clientId, amount, reason);
    const payload = new TextEncoder().encode(JSON.stringify([clientId, amount, reason]));
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", payload));
    const fingerprint = Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
    const slot = `client-credit-adjustment:${adminId}:${fingerprint}`;
    const key = sessionStorage.getItem(slot) ?? request.key;
    sessionStorage.setItem(slot, key);
    return {
      key,
      confirm: () => {
        request.confirm();
        if (sessionStorage.getItem(slot) === key) sessionStorage.removeItem(slot);
      },
    };
  };
}

export function isAdminCreditAdjustmentReceipt(value: unknown, key: string): boolean {
  return (
    typeof value === "object" &&
    value !== null &&
    "transaction_id" in value &&
    value.transaction_id === key
  );
}

export const creditAdjustmentUnconfirmed =
  "לא התקבל אישור לעדכון היתרה. כדי לבדוק שוב, נסו עם אותם פרטי פעולה.";
