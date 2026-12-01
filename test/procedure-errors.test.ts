import { describe, expect, it } from 'vitest';
import { ProcedureError, procedureErrorStatus } from '../src/shared/errors.js';

describe('procedureErrorStatus', () => {
  it.each([
    ['SESSAO_INVALIDA', 401],
    ['ACESSO_NEGADO', 403],
    ['DADOS_OBRIGATORIOS', 400],
    ['OPERACAO_NAO_ENCONTRADA', 404],
    ['ATIVO_NAO_ENCONTRADO', 404],
    ['ATIVO_JA_CADASTRADO', 409],
    ['QUANTIDADE_INSUFICIENTE', 422],
    ['PBD_NAO_ENCONTRADO', 501],
    ['ERRO_INTERNO', 500],
  ])('%s → %i', (code, status) => {
    expect(procedureErrorStatus(code)).toBe(status);
  });
});

describe('ProcedureError', () => {
  it('hides the SQL message of internal errors from the client', () => {
    const error = new ProcedureError('ERRO_INTERNO', "Table 'marksfin.x' doesn't exist");

    expect(error.statusCode).toBe(500);
    expect(error.code).toBe('INTERNAL_ERROR');
    expect(error.message).not.toContain('marksfin');
    expect(error.internalMessage).toContain("doesn't exist");
  });

  it('keeps business messages as they are', () => {
    const error = new ProcedureError('QUANTIDADE_INSUFICIENTE', 'Não há quantidade suficiente.');

    expect(error.statusCode).toBe(422);
    expect(error.code).toBe('QUANTIDADE_INSUFICIENTE');
    expect(error.message).toBe('Não há quantidade suficiente.');
  });
});
