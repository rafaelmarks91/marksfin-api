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

/** Mapa código-da-procedure → status HTTP. Default 422 (regra de negócio não satisfeita). */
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

/** Uma stored procedure (PBD) retornou `success: false`. Ver ADR-001. */
export class ProcedureError extends AppError {
  public readonly procedureErrors: unknown[];

  constructor(code = 'PROCEDURE_ERROR', message = 'Procedure retornou erro.', procedureErrors: unknown[] = []) {
    super(message, PROCEDURE_ERROR_STATUS[code] ?? 422, code);
    this.name = 'ProcedureError';
    this.procedureErrors = procedureErrors;
  }
}

/** Falha de infraestrutura ao acessar o banco (conexão, timeout) — não é erro de regra. */
export class DatabaseError extends AppError {
  constructor(message = 'Banco de dados indisponível.') {
    super(message, 503, 'DATABASE_ERROR');
    this.name = 'DatabaseError';
  }
}
