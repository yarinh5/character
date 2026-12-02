export const MESSAGE_PAGE_SIZE = 50;

export type PaginatedMessageBase = {
  id: string;
  created_at: string;
};

export type MessageCursor = Pick<PaginatedMessageBase, "created_at" | "id">;

function subMillisecondTime(timestamp: string) {
  const fraction = /\.(\d+)/.exec(timestamp)?.[1] ?? "";
  return Number(fraction.slice(3, 6).padEnd(3, "0"));
}

export function sortMessagesAsc<T extends PaginatedMessageBase>(messages: T[]) {
  return [...messages].sort((a, b) => {
    return (
      Date.parse(a.created_at) - Date.parse(b.created_at) ||
      subMillisecondTime(a.created_at) - subMillisecondTime(b.created_at) ||
      a.id.localeCompare(b.id)
    );
  });
}

export function mergeMessagesById<T extends PaginatedMessageBase>(current: T[], incoming: T[]) {
  const byId = new Map<string, T>();
  [...current, ...incoming].forEach((message) => {
    byId.set(message.id, { ...byId.get(message.id), ...message });
  });
  return sortMessagesAsc([...byId.values()]);
}

export function getOldestMessageCursor(messages: PaginatedMessageBase[]): MessageCursor | null {
  const oldestMessage = messages[0];
  return oldestMessage ? { created_at: oldestMessage.created_at, id: oldestMessage.id } : null;
}

export function isNearScrollBottom(element: HTMLElement | null, threshold = 120) {
  if (!element) return true;
  return element.scrollHeight - element.scrollTop - element.clientHeight <= threshold;
}
