export const MESSAGE_PAGE_SIZE = 50;

export type PaginatedMessageBase = {
  id: string;
  created_at: string;
};

export type MessageCursor = Pick<PaginatedMessageBase, "created_at" | "id">;

type SequencedMessage = { handling_sequence?: number | null };

export function latestHandlingSequence(messages: readonly SequencedMessage[]) {
  return messages.reduce((latest, row) => Math.max(latest, row.handling_sequence ?? 0), 0);
}

export function latestDisplayedMessageId<T extends PaginatedMessageBase & SequencedMessage>(
  messages: readonly T[],
) {
  const sequenced = messages.filter((message) => message.handling_sequence != null);
  if (sequenced.length) {
    return sequenced.reduce((latest, message) =>
      (message.handling_sequence ?? 0) > (latest.handling_sequence ?? 0) ? message : latest,
    ).id;
  }
  return sortMessagesAsc([...messages]).at(-1)?.id ?? null;
}

// A delivered Realtime INSERT can be ahead of undelivered rows. Only advance
// after an ordered database page. The INSERT trigger serializes this sequence
// even when wall time moves backwards. Legacy history retains its timestamp cursor.
export function createChatReplay() {
  let cursor: number | undefined;
  let resume: (() => void) | undefined;
  return {
    seed(snapshot: readonly SequencedMessage[]) {
      if (cursor === undefined) cursor = latestHandlingSequence(snapshot);
      resume?.();
    },
    connect<T extends SequencedMessage>(
      read: (after: number) => Promise<T[]>,
      merge: (rows: T[]) => void,
      isStale: () => boolean,
      onError: () => void,
    ) {
      let requested = false;
      let running = false;
      let retryTimer: ReturnType<typeof setTimeout> | undefined;
      async function synchronize() {
        if (running || !requested || cursor === undefined || isStale()) return;
        clearTimeout(retryTimer);
        retryTimer = undefined;
        running = true;
        try {
          while (requested && !isStale()) {
            requested = false;
            const page = await read(cursor);
            if (isStale()) return;
            if (page.length) {
              const next = latestHandlingSequence(page);
              if (next <= cursor) throw new Error("missing_message_sequence");
              merge(page);
              cursor = next;
            }
            if (page.length === MESSAGE_PAGE_SIZE) requested = true;
          }
        } catch {
          if (!isStale()) {
            requested = true;
            onError();
          }
        } finally {
          running = false;
          if (requested && !isStale()) {
            retryTimer = setTimeout(() => void synchronize(), 1000);
          }
        }
      }
      resume = () => void synchronize();
      return () => {
        requested = true;
        void synchronize();
      };
    },
  };
}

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
