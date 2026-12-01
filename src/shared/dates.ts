/** Fuso padrão dos espaços financeiros (financial_spaces.timezone nasce com este valor). */
export const DEFAULT_SPACE_TIMEZONE = 'America/Sao_Paulo';

/** Data de hoje (YYYY-MM-DD) num fuso — a "data financeira" que as PBDs recebem. */
export function todayInTimeZone(timeZone = DEFAULT_SPACE_TIMEZONE, now = new Date()): string {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(now);
}

/** true para uma data de calendário real no formato YYYY-MM-DD (rejeita 2026-02-30). */
export function isCalendarDate(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === value;
}
