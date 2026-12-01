export interface PendingNotification {
  id: string;
  userId: string;
  kind: 'DUE_SOON' | 'DUE_TODAY' | 'OVERDUE';
  title: string;
  body: string;
}

export interface UserPush {
  userId: string;
  notificationIds: string[];
  title: string;
  body: string;
}

const TIME_ZONE = 'America/Sao_Paulo';

/** Data (AAAA-MM-DD) e hora em São Paulo — os vencimentos são datas locais, não UTC. */
export function saoPauloNow(now: Date = new Date()): { date: string; hour: number } {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: TIME_ZONE,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(now);
  const get = (type: string) => parts.find((part) => part.type === type)?.value ?? '';
  return { date: `${get('year')}-${get('month')}-${get('day')}`, hour: Number(get('hour')) };
}

/** Um push por usuário por rodada: vários vencimentos viram uma mensagem só. */
export function groupPushesByUser(pending: PendingNotification[]): UserPush[] {
  const byUser = new Map<string, PendingNotification[]>();
  for (const notification of pending) {
    const list = byUser.get(notification.userId) ?? [];
    list.push(notification);
    byUser.set(notification.userId, list);
  }

  return [...byUser.entries()].map(([userId, items]) => {
    if (items.length === 1) {
      return { userId, notificationIds: [items[0].id], title: items[0].title, body: items[0].body };
    }
    const overdue = items.filter((item) => item.kind === 'OVERDUE').length;
    return {
      userId,
      notificationIds: items.map((item) => item.id),
      title: overdue > 0 ? `${items.length} contas pedem atenção (${overdue} atrasada${overdue > 1 ? 's' : ''})` : `${items.length} contas vencendo`,
      body: items.map((item) => item.title).join(' · '),
    };
  });
}
