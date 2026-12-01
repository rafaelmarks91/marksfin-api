import { AppError } from '../../shared/errors.js';
import { isCalendarDate } from '../../shared/dates.js';

/** Posição da paginação de operações: última linha da página (trade_date DESC, id DESC). */
export interface OperationsCursor {
  date: string;
  id: string;
}

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** O cliente recebe o cursor opaco (base64url) e só o devolve, nunca o monta. */
export function encodeOperationsCursor(cursor: OperationsCursor): string {
  return Buffer.from(JSON.stringify({ d: cursor.date, i: cursor.id }), 'utf8').toString(
    'base64url',
  );
}

export function decodeOperationsCursor(value: string): OperationsCursor {
  const invalid = new AppError('Cursor de paginação inválido.', 400, 'VALIDATION_ERROR', {
    cursor: 'Cursor inválido.',
  });

  let parsed: unknown;
  try {
    parsed = JSON.parse(Buffer.from(value, 'base64url').toString('utf8'));
  } catch {
    throw invalid;
  }

  if (!parsed || typeof parsed !== 'object') throw invalid;
  const { d, i } = parsed as { d?: unknown; i?: unknown };
  if (
    typeof d !== 'string' ||
    !isCalendarDate(d) ||
    typeof i !== 'string' ||
    !UUID_PATTERN.test(i)
  ) {
    throw invalid;
  }
  return { date: d, id: i };
}
