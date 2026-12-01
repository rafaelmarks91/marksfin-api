import { createHash } from 'node:crypto';

/**
 * Nome do cookie de sessão (opaco, HttpOnly, Secure, SameSite=Lax — ver ADR-003). As rotas de
 * login/logout, quando escritas, devem usar esta mesma constante.
 */
export const SESSION_COOKIE_NAME = 'mf_session';

/** Lê um cookie do cabeçalho `Cookie` sem dependência extra. */
export function readCookie(header: string | undefined, name: string): string | undefined {
  if (!header) return undefined;
  for (const part of header.split(';')) {
    const separator = part.indexOf('=');
    if (separator === -1) continue;
    if (part.slice(0, separator).trim() !== name) continue;
    const raw = part.slice(separator + 1).trim();
    if (!raw) return undefined;
    try {
      return decodeURIComponent(raw);
    } catch {
      return raw;
    }
  }
  return undefined;
}

/** SHA-256 do token bruto — o banco só conhece o hash (backend-backlog.md, contratos de auth). */
export function hashSessionToken(token: string): string {
  return createHash('sha256').update(token).digest('hex');
}
