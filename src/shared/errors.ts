export class AppError extends Error {
  public readonly statusCode: number;
  public readonly code: string;
  public readonly fields?: Record<string, string>;

  constructor(
    message: string,
    statusCode = 400,
    code = 'APP_ERROR',
    fields?: Record<string, string>,
  ) {
    super(message);
    this.name = 'AppError';
    this.statusCode = statusCode;
    this.code = code;
    this.fields = fields;
  }
}

/** Códigos com status fixo, que não seguem a convenção de nome abaixo. */
const PROCEDURE_ERROR_STATUS: Record<string, number> = {
  CREDENCIAIS_INVALIDAS: 401,
  SESSAO_INVALIDA: 401,
  ACESSO_NEGADO: 403,
  SPACE_ACCESS_DENIED: 403,
  EMAIL_JA_CADASTRADO: 409,
  CATEGORIA_DUPLICADA: 409,
  CATEGORIA_EM_USO: 409,
  LINHA_EM_USO: 409,
  LINHA_DUPLICADA: 409,
  REGRA_DUPLICADA: 409,
  OPERACAO_INVALIDA: 409,
  USUARIO_NAO_ENCONTRADO: 404,
  LINHA_NAO_ENCONTRADA: 404,
  CATEGORIA_NAO_ENCONTRADA: 404,
  DADOS_OBRIGATORIOS: 400,
  RECORRENCIA_SEM_LIMITE: 400,
  RECORRENCIA_LONGA_DEMAIS: 400,
};

/** Códigos de PBD que significam falha interna — a mensagem original (texto de erro do SQL) nunca vai para o cliente. */
const INTERNAL_PROCEDURE_CODES = new Set([
  'ERRO_INTERNO',
  'PBD_EXECUTION_ERROR',
  'PBD_ID_OBRIGATORIO',
]);

/** Procedure ainda não escrita ou desativada em sys_pbd_ctrl (ADR-004). */
const NOT_IMPLEMENTED_PROCEDURE_CODES = new Set(['PBD_NAO_ENCONTRADO', 'PBD_INATIVO']);

/**
 * Status HTTP para o `code` devolvido por uma PBD, conforme CONTRATO-API.md. Códigos novos
 * seguem as convenções de nome (`*_NAO_ENCONTRADO`, `*_JA_CADASTRADO`); o resto é regra de
 * negócio não satisfeita (422).
 */
export function procedureErrorStatus(code: string): number {
  const fixed = PROCEDURE_ERROR_STATUS[code];
  if (fixed !== undefined) return fixed;
  if (INTERNAL_PROCEDURE_CODES.has(code)) return 500;
  if (NOT_IMPLEMENTED_PROCEDURE_CODES.has(code)) return 501;
  if (code === 'SESSAO_INVALIDA' || code === 'CREDENCIAIS_INVALIDAS') return 401;
  if (code === 'ACESSO_NEGADO') return 403;
  if (code === 'DADOS_OBRIGATORIOS' || code === 'DADOS_INVALIDOS') return 400;
  if (/_NAO_ENCONTRAD[OA]$/.test(code)) return 404;
  if (/_JA_CADASTRAD[OA]$/.test(code)) return 409;
  return 422;
}

/** Uma stored procedure (PBD) retornou `success: false`. Ver ADR-001. */
export class ProcedureError extends AppError {
  public readonly procedureErrors: unknown[];
  /** Mensagem original da procedure quando ela é escondida do cliente (erro interno). */
  public readonly internalMessage?: string;

  constructor(
    code = 'PROCEDURE_ERROR',
    message = 'Procedure retornou erro.',
    procedureErrors: unknown[] = [],
  ) {
    const status = procedureErrorStatus(code);
    const publicCode =
      status === 500 ? 'INTERNAL_ERROR' : status === 501 ? 'PROCEDURE_NOT_IMPLEMENTED' : code;
    const publicMessage =
      status === 500
        ? 'Ocorreu um erro inesperado. Tente novamente mais tarde.'
        : status === 501
          ? 'Esta funcionalidade ainda não está disponível.'
          : message;
    super(publicMessage, status, publicCode);
    this.name = 'ProcedureError';
    this.procedureErrors = procedureErrors;
    if (publicMessage !== message) this.internalMessage = `${code}: ${message}`;
  }
}

/** Falha de infraestrutura ao acessar o banco (conexão, timeout) — não é erro de regra. */
export class DatabaseError extends AppError {
  constructor(message = 'Banco de dados indisponível.') {
    super(message, 503, 'DATABASE_ERROR');
    this.name = 'DatabaseError';
  }
}
