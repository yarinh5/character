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
