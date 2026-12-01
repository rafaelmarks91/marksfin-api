import { createHash, createHmac, randomBytes } from 'node:crypto';
import argon2 from 'argon2';
import { env } from './env.js';

export async function hashPassword(password: string): Promise<string> {
  return argon2.hash(password, { type: argon2.argon2id });
}

export async function verifyPassword(hash: string, password: string): Promise<boolean> {
  try {
    return await argon2.verify(hash, password);
  } catch {
    return false;
  }
}

export function generateOpaqueToken(): string {
  return randomBytes(32).toString('hex');
}

export function hashToken(token: string): string {
  return createHash('sha256').update(token).digest('hex');
}

/** Nunca SHA-256 simples: o espaço de IPv4 é pequeno demais pra resistir a força bruta sem chave. */
export function hashIp(ip: string): string {
  return createHmac('sha256', env.SESSION_SECRET).update(ip).digest('hex');
}
