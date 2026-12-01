import { describe, expect, it } from 'vitest';
import { groupPushesByUser, saoPauloNow, type PendingNotification } from '../src/jobs/reminderMessages.js';

function pending(id: string, userId: string, kind: PendingNotification['kind'], title: string): PendingNotification {
  return { id, userId, kind, title, body: `corpo ${id}` };
}

describe('saoPauloNow', () => {
  it('uses São Paulo local date, not UTC', () => {
    // 02:30 UTC de 11/11 ainda é 23:30 de 10/11 em São Paulo (UTC-3).
    expect(saoPauloNow(new Date('2026-11-11T02:30:00Z'))).toEqual({ date: '2026-11-10', hour: 23 });
    expect(saoPauloNow(new Date('2026-11-11T12:00:00Z'))).toEqual({ date: '2026-11-11', hour: 9 });
  });
});

describe('groupPushesByUser', () => {
  it('keeps a single reminder as is', () => {
    const [push] = groupPushesByUser([pending('a', 'u1', 'DUE_TODAY', 'IPTU vence hoje')]);
    expect(push).toEqual({ userId: 'u1', notificationIds: ['a'], title: 'IPTU vence hoje', body: 'corpo a' });
  });

  it('merges several reminders of the same user into one push', () => {
    const pushes = groupPushesByUser([
      pending('a', 'u1', 'OVERDUE', 'Cartão: pagamento atrasado'),
      pending('b', 'u1', 'DUE_SOON', 'Luz vence em 12/11'),
      pending('c', 'u2', 'DUE_SOON', 'Água vence em 13/11'),
    ]);

    expect(pushes).toHaveLength(2);
    expect(pushes[0]).toEqual({
      userId: 'u1',
      notificationIds: ['a', 'b'],
      title: '2 contas pedem atenção (1 atrasada)',
      body: 'Cartão: pagamento atrasado · Luz vence em 12/11',
    });
    expect(pushes[1].notificationIds).toEqual(['c']);
  });
});
