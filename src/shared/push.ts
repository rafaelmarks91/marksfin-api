import { env } from './env.js';

const ONESIGNAL_NOTIFICATIONS_URL = 'https://api.onesignal.com/notifications?c=push';

export interface PushMessage {
  /** IDs de usuário do MarksFin — o app (web e Android) faz `OneSignal.login(userId)`. */
  userIds: string[];
  title: string;
  body: string;
  url?: string;
}

export type PushResult = { status: 'sent' } | { status: 'skipped'; reason: string } | { status: 'failed'; reason: string };

export function isPushConfigured(): boolean {
  return Boolean(env.ONESIGNAL_APP_ID && env.ONESIGNAL_REST_API_KEY);
}

/**
 * Envia um push pelo OneSignal, mirando o alias `external_id`. Um usuário sem dispositivo
 * inscrito não é erro: o OneSignal aceita a chamada e não entrega nada.
 */
export async function sendPush(message: PushMessage): Promise<PushResult> {
  if (!isPushConfigured()) {
    return { status: 'skipped', reason: 'ONESIGNAL_APP_ID/ONESIGNAL_REST_API_KEY não configurados' };
  }

  try {
    const response = await fetch(ONESIGNAL_NOTIFICATIONS_URL, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Key ${env.ONESIGNAL_REST_API_KEY}`,
      },
      body: JSON.stringify({
        app_id: env.ONESIGNAL_APP_ID,
        target_channel: 'push',
        include_aliases: { external_id: message.userIds },
        headings: { en: message.title, pt: message.title },
        contents: { en: message.body, pt: message.body },
        url: message.url,
      }),
      signal: AbortSignal.timeout(10_000),
    });

    if (!response.ok) {
      const detail = await response.text().catch(() => '');
      return { status: 'failed', reason: `OneSignal respondeu ${response.status}: ${detail.slice(0, 300)}` };
    }

    return { status: 'sent' };
  } catch (error) {
    return { status: 'failed', reason: error instanceof Error ? error.message : String(error) };
  }
}
