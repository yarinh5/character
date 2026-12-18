import { z } from "zod";
import { supabase } from "@/integrations/supabase/client";

const giftSale = z.object({
  gift_id: z.string().uuid(),
  gift_name: z.string().min(1),
  quantity: z.number().int().positive(),
  value_credits: z.number().int().positive(),
  customer_names: z.array(z.string()),
});
export type GiftSalesViewer = { role: "operator" | "admin"; userId: string };

export async function fetchOperatorGiftSales(operatorId: string) {
  const { data, error } = await supabase.rpc("get_operator_gift_sales", {
    _operator_id: operatorId,
  });
  if (error) throw error;

  // The RPC decides access. Strip unexpected fields before caching in either view.
  const rows = giftSale.array().parse(data);
  return {
    rows,
    quantity: rows.reduce((sum, row) => sum + row.quantity, 0),
    credits: rows.reduce((sum, row) => sum + row.value_credits, 0),
  };
}

type CharacterAssignment = {
  character_id: string;
  characters: {
    id: string;
    name: string;
    avatar_url: string | null;
    availability_status: string;
  } | null;
};

type PerformanceMessage = {
  conversation_id: string;
  sender_type: string;
  operator_id: string | null;
  created_at: string;
};

export type OperatorPerformanceSummary = {
  operator: {
    id: string;
    full_name: string;
    availability_status: "available" | "busy" | "offline";
    is_active: boolean;
  } | null;
  currentMonthKey: string;
  availablePoints: number;
  currentPoints: number;
  currentScoredMessages: number;
  previousMonthPoints: number;
  monthlyPointChange: number;
  monthlyMessageChange: number;
  avgResponseSec: number;
  assignedCharacters: CharacterAssignment[];
  monthlyHistory: Array<{
    month: string;
    monthLabel: string;
    points: number;
    scoredMessages: number;
  }>;
  chartData: Array<{
    month: string;
    points: number;
    scoredMessages: number;
  }>;
};

export async function fetchOperatorPerformance(
  operatorId: string,
): Promise<OperatorPerformanceSummary> {
  const currentMonth = getMonthStart(new Date());
  const previousMonth = addMonths(currentMonth, -1);
  const currentMonthKey = toMonthKey(currentMonth);
  const previousMonthKey = toMonthKey(previousMonth);
  const currentMonthIso = currentMonth.toISOString();
  const historyStart = toMonthKey(addMonths(currentMonth, -11));

  const [operatorResult, assignmentsResult] = await Promise.all([
    supabase
      .from("operators")
      .select("id, user_id, full_name, availability_status, is_active")
      .eq("id", operatorId)
      .maybeSingle(),
    supabase
      .from("character_operator_assignments")
      .select("character_id, characters(id, name, avatar_url, availability_status)")
      .eq("operator_id", operatorId),
  ]);

  if (operatorResult.error) throw operatorResult.error;
  if (assignmentsResult.error) throw assignmentsResult.error;

  const monthlyResult = operatorResult.data
    ? await supabase.rpc("get_operator_performance_months", {
        _operator_id: operatorResult.data.id,
        _from_month: historyStart,
      })
    : { data: [], error: null };
  if (monthlyResult.error) throw monthlyResult.error;

  const walletResult = operatorResult.data
    ? await supabase
        .from("operator_point_wallets")
        .select("balance")
        .eq("operator_id", operatorResult.data.id)
        .maybeSingle()
    : { data: null, error: null };
  if (walletResult.error) throw walletResult.error;

  const monthlyPoints = new Map(
    (monthlyResult.data ?? []).map((row) => [
      row.month,
      { points: row.points, count: row.scored_messages },
    ]),
  );
  const assignedCharacters = (assignmentsResult.data ?? []) as CharacterAssignment[];

  const currentScore = monthlyPoints.get(currentMonthKey);
  const previousScore = monthlyPoints.get(previousMonthKey);
  const chartRows = [...monthlyPoints.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map((row) => ({
      month: formatMonthLabel(row[0]),
      points: row[1].points,
      scoredMessages: row[1].count,
    }));

  return {
    operator: operatorResult.data
      ? {
          id: operatorResult.data.id,
          full_name: operatorResult.data.full_name,
          availability_status: operatorResult.data.availability_status,
          is_active: operatorResult.data.is_active,
        }
      : null,
    currentMonthKey,
    availablePoints: walletResult.data?.balance ?? 0,
    currentPoints: currentScore?.points ?? 0,
    currentScoredMessages: currentScore?.count ?? 0,
    previousMonthPoints: previousScore?.points ?? 0,
    monthlyPointChange: (currentScore?.points ?? 0) - (previousScore?.points ?? 0),
    monthlyMessageChange: (currentScore?.count ?? 0) - (previousScore?.count ?? 0),
    avgResponseSec: await fetchAverageResponseSeconds(
      operatorId,
      assignedCharacters,
      currentMonthIso,
    ),
    assignedCharacters,
    monthlyHistory: [...monthlyPoints.entries()]
      .sort(([a], [b]) => b.localeCompare(a))
      .map(([month, row]) => ({
        month,
        monthLabel: formatMonthLabel(month),
        points: row.points,
        scoredMessages: row.count,
      })),
    chartData: chartRows,
  };
}

async function fetchAverageResponseSeconds(
  operatorId: string,
  assignedCharacters: CharacterAssignment[],
  sinceIso: string,
) {
  const characterIds = assignedCharacters.map((assignment) => assignment.character_id);
  if (characterIds.length === 0) return 0;

  const { data: conversations, error: conversationsError } = await supabase
    .from("conversations")
    .select("id")
    .in("character_id", characterIds);
  if (conversationsError) throw conversationsError;

  const conversationIds = (conversations ?? []).map((conversation) => conversation.id);
  if (conversationIds.length === 0) return 0;

  const { data: messages, error: messagesError } = await supabase
    .from("messages")
    .select("conversation_id, sender_type, operator_id, created_at")
    .in("conversation_id", conversationIds)
    .gte("created_at", sinceIso)
    .order("created_at", { ascending: true })
    .limit(1500);
  if (messagesError) throw messagesError;

  return calculateAverageResponseSeconds((messages ?? []) as PerformanceMessage[], operatorId);
}

export function calculateAverageResponseSeconds(
  messages: PerformanceMessage[],
  operatorId: string,
) {
  const byConversation = new Map<string, PerformanceMessage[]>();
  messages.forEach((message) => {
    const list = byConversation.get(message.conversation_id) ?? [];
    list.push(message);
    byConversation.set(message.conversation_id, list);
  });

  let totalMs = 0;
  let pairs = 0;
  byConversation.forEach((list) => {
    let pendingClientAt: number | null = null;
    list.forEach((message) => {
      if (message.sender_type === "client") {
        pendingClientAt = +new Date(message.created_at);
      } else if (
        message.sender_type === "operator" &&
        message.operator_id === operatorId &&
        pendingClientAt !== null
      ) {
        totalMs += +new Date(message.created_at) - pendingClientAt;
        pairs += 1;
        pendingClientAt = null;
      }
    });
  });

  return pairs > 0 ? Math.round(totalMs / pairs / 1000) : 0;
}

export function formatResponseTime(seconds: number) {
  if (!seconds) return "אין נתונים";
  if (seconds < 60) return `${seconds} שניות`;
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} דקות`;
  const hours = Math.round(minutes / 60);
  return `${hours} שעות`;
}

export function formatChange(value: number) {
  if (value > 0) return `+${value}`;
  return `${value}`;
}

function getMonthStart(date: Date) {
  const next = new Date(date);
  next.setUTCDate(1);
  next.setUTCHours(0, 0, 0, 0);
  return next;
}

function addMonths(date: Date, amount: number) {
  const next = new Date(date);
  next.setUTCMonth(next.getUTCMonth() + amount);
  return next;
}

function toMonthKey(date: Date) {
  const year = date.getUTCFullYear();
  const month = String(date.getUTCMonth() + 1).padStart(2, "0");
  return `${year}-${month}-01`;
}

function normalizeMonthKey(value: string) {
  return value.slice(0, 10);
}

function formatMonthLabel(value: string) {
  return new Intl.DateTimeFormat("he-IL", {
    timeZone: "UTC",
    month: "short",
    year: "2-digit",
  }).format(new Date(normalizeMonthKey(value)));
}
