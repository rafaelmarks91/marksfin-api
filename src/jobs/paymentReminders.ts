import { executePbd } from '../database/stored-procedure.executor.js';
import { env } from '../shared/env.js';
import { sendPush } from '../shared/push.js';
import { groupPushesByUser, saoPauloNow, type PendingNotification } from './reminderMessages.js';

interface Logger {
  info: (obj: object, msg: string) => void;
  warn: (obj: object, msg: string) => void;
  error: (obj: object, msg: string) => void;
}

interface NotificacoesGerarData {
  created: number;
  pending: PendingNotification[];
}

const CHECK_INTERVAL_MS = 15 * 60 * 1000;

/**
 * Rotina diária: gera os lembretes do dia e envia por push o que ainda não foi enviado. Tudo
 * idempotente. (Lançamentos recorrentes já nascem replicados até o mês limite — ver 0013.)
 */
export async function runPaymentReminders(logger: Logger, today = saoPauloNow().date) {
  const envelope = await executePbd<NotificacoesGerarData>(
    { pbd_id: 'notificacoes_gerar', hoje: today },
    { logger },
  );
  const pushes = groupPushesByUser(envelope.data.pending);
  const sentIds: string[] = [];

  for (const push of pushes) {
    const result = await sendPush({
      userIds: [push.userId],
      title: push.title,
      body: push.body,
      url: `${env.APP_URL}/notificacoes`,
    });

    if (result.status === 'sent') {
      sentIds.push(...push.notificationIds);
    } else if (result.status === 'skipped') {
      logger.warn({ userId: push.userId, reason: result.reason }, 'push de lembrete não enviado');
    } else {
      logger.error(
        { userId: push.userId, reason: result.reason },
        'falha ao enviar push de lembrete',
      );
    }
  }

  if (sentIds.length > 0) {
    await executePbd({ pbd_id: 'notificacoes_marcar_enviadas', ids: sentIds }, { logger });
  }

  const summary = {
    today,
    created: envelope.data.created,
    pending: envelope.data.pending.length,
    pushed: sentIds.length,
  };
  logger.info(summary, 'lembretes de pagamento processados');
  return summary;
}

/**
 * Roda os lembretes uma vez por dia, a partir de REMINDER_HOUR em São Paulo. Checa a cada 15
 * min em vez de agendar um horário exato: se a API reiniciar depois do horário, roda na hora
 * (a geração é idempotente e o push só sai uma vez por notificação). Devolve a função de parar.
 */
export function startPaymentReminderScheduler(logger: Logger): () => void {
  let lastRunDate: string | null = null;
  let running = false;

  const tick = async () => {
    const { date, hour } = saoPauloNow();
    if (running || hour < env.REMINDER_HOUR || lastRunDate === date) return;
    running = true;
    try {
      await runPaymentReminders(logger, date);
      lastRunDate = date;
    } catch (error) {
      logger.error({ err: error }, 'falha ao processar lembretes de pagamento');
    } finally {
      running = false;
    }
  };

  const interval = setInterval(() => void tick(), CHECK_INTERVAL_MS);
  interval.unref();
  void tick();

  return () => clearInterval(interval);
}
