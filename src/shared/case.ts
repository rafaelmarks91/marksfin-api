/**
 * As PBDs devolvem `data` em snake_case (padrão dos módulos de auth e admin); o contrato HTTP
 * usa camelCase. Este conversor também corrige dois detalhes do MariaDB:
 *   - JSON_OBJECT não tem booleano: flags chegam como 0/1 (ou "0"/"1", quando a procedure
 *     serializa uma variável local) e viram true/false aqui;
 *   - JSON aninhado vindo de subconsulta pode chegar como string escapada: chaves conhecidas
 *     que deveriam conter objeto/lista são reinterpretadas.
 */

const BOOLEAN_KEYS = new Set(['is_global', 'price_stale', 'created', 'is_archived']);

const NESTED_JSON_KEYS = new Set([
  'accounts',
  'allocation',
  'asset',
  'assets',
  'broker',
  'items',
  'next_cursor',
  'operation',
  'positions',
  'tag',
  'tag_ids',
  'tags',
]);

function snakeToCamel(key: string): string {
  return key.replace(/_([a-z0-9])/g, (_match, char: string) => char.toUpperCase());
}

function parseNestedJson(value: unknown): unknown {
  if (typeof value !== 'string') return value;
  const trimmed = value.trim();
  if (!trimmed.startsWith('[') && !trimmed.startsWith('{')) return value;
  try {
    return JSON.parse(trimmed) as unknown;
  } catch {
    return value;
  }
}

export function camelizeProcedureData(value: unknown, key?: string): unknown {
  if (
    key &&
    BOOLEAN_KEYS.has(key) &&
    (value === 0 || value === 1 || value === '0' || value === '1')
  ) {
    return value === 1 || value === '1';
  }

  const resolved = key && NESTED_JSON_KEYS.has(key) ? parseNestedJson(value) : value;

  if (Array.isArray(resolved)) return resolved.map((item) => camelizeProcedureData(item));

  if (resolved && typeof resolved === 'object') {
    return Object.fromEntries(
      Object.entries(resolved as Record<string, unknown>).map(([entryKey, entryValue]) => [
        snakeToCamel(entryKey),
        camelizeProcedureData(entryValue, entryKey),
      ]),
    );
  }

  return resolved;
}
