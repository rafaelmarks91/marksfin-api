-- Roteiro de validação das PBDs de investimentos, fase 1 (0017_pbd_investimentos_fase1.sql).
--
-- Rode num banco de validação com todas as migrações aplicadas — NÃO no banco de produção,
-- porque o roteiro cria (e no fim apaga) um usuário, um espaço e um ativo global de teste:
--
--   CREATE DATABASE IF NOT EXISTS marksfin_validacao CHARACTER SET utf8mb4
--   DB_NAME=marksfin_validacao npm run db:migrate
--   mariadb marksfin_validacao < src/database/validation/investimentos_fase1.sql
--
-- A última consulta lista cada caso com OK ou FALHOU. Todos precisam dar OK.
-- O cenário é o mesmo dos dados de demonstração do app (PETR4 no mock = MFVAL3 aqui).

SET @owner = UUID(), @viewer = UUID(), @stranger = UUID();
SET @space = UUID(), @broker_a = UUID(), @broker_b = UUID(), @checking = UUID();

INSERT INTO users (id, name, email, password_hash) VALUES
  (@owner, 'Validação Dono', CONCAT('dono-', @owner, '@validacao.invalid'), 'x'),
  (@viewer, 'Validação Leitor', CONCAT('leitor-', @viewer, '@validacao.invalid'), 'x'),
  (@stranger, 'Validação Estranho', CONCAT('estranho-', @stranger, '@validacao.invalid'), 'x');
INSERT INTO financial_spaces (id, name) VALUES (@space, 'Validação investimentos');
INSERT INTO space_members (id, space_id, user_id, role) VALUES
  (UUID(), @space, @owner, 'OWNER'),
  (UUID(), @space, @viewer, 'VIEWER');
INSERT INTO accounts (id, space_id, name, type, initial_balance, initial_balance_date) VALUES
  (@broker_a, @space, 'Corretora A', 'INVESTMENT', 0, '2026-01-01'),
  (@broker_b, @space, 'Corretora B', 'INVESTMENT', 0, '2026-01-01'),
  (@checking, @space, 'Conta corrente', 'CHECKING', 0, '2026-01-01');

DROP TEMPORARY TABLE IF EXISTS tmp_validacao;
CREATE TEMPORARY TABLE tmp_validacao (
  ordem INT AUTO_INCREMENT PRIMARY KEY,
  caso VARCHAR(120),
  esperado VARCHAR(120),
  obtido VARCHAR(500)
);

-- 1. Cadastro de ativo global e repetição devolvendo o mesmo ativo ---------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'ativo_cadastrar', 'usuario_id', @owner, 'space_id', @space,
  'code', 'MFVAL3', 'name', 'Ativo de validação', 'asset_class', 'STOCK'), @out);
SET @asset = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.asset.id'));
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('ativo_cadastrar cria global', 'SUCCESS/1/1', CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')),
    JSON_EXTRACT(@out, '$.meta.created'), JSON_EXTRACT(@out, '$.data.asset.is_global')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'ativo_cadastrar', 'usuario_id', @owner, 'space_id', @space,
  'code', 'mfval3', 'name', 'Outro nome', 'asset_class', 'STOCK'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('ativo_cadastrar repetido devolve o existente', 'SUCCESS/0/igual',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_EXTRACT(@out, '$.meta.created'),
     IF(JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.asset.id')) = @asset, 'igual', 'diferente')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'ativos_buscar', 'usuario_id', @viewer, 'space_id', @space,
  'search', 'mfv'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('ativos_buscar acha por prefixo (leitor)', 'MFVAL3', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.assets[0].code')));

-- 2. Compras, venda e preço médio --------------------------------------------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'BUY', 'trade_date', '2026-03-12',
  'quantity', '100', 'unit_price', '36.80', 'fees', '4.90'), @out);
SET @buy1 = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.operation.id'));
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('compra 1 gravada com valor bruto', 'SUCCESS/3680.00',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.operation.gross_amount'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'BUY', 'trade_date', '2026-06-03',
  'quantity', '100', 'unit_price', '39.10', 'fees', '4.90'), @out);
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'SELL', 'trade_date', '2026-08-20',
  'quantity', '50', 'unit_price', '41.20', 'fees', '4.90'), @out);
SET @sell = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.operation.id'));
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('venda dentro da posição', 'SUCCESS', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'cotacoes_gravar', 'price_source', 'B3_COTAHIST',
  'prices', JSON_ARRAY(JSON_OBJECT('code', 'MFVAL3', 'date', '2026-09-30', 'close', '38.45'),
                       JSON_OBJECT('code', 'NAOEXISTE3', 'date', '2026-09-30', 'close', '1.00'))), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('cotacoes_gravar grava 1 e ignora 1', '1/1',
   CONCAT_WS('/', JSON_EXTRACT(@out, '$.data.saved'), JSON_EXTRACT(@out, '$.data.ignored')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_posicoes', 'usuario_id', @owner, 'space_id', @space,
  'date', '2026-09-30'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('posições é lista JSON (não string)', 'ARRAY', JSON_TYPE(JSON_EXTRACT(@out, '$.data.positions'))),
  ('quantidade', '150', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].quantity'))),
  ('preço médio inclui taxas', '37.999', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].average_price'))),
  ('custo', '5699.85', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].cost_basis'))),
  ('valor de mercado', '5767.50', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].market_value'))),
  ('resultado não realizado', '67.65', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].unrealized_result'))),
  ('resultado realizado', '155.15', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].realized_result'))),
  ('preço em dia', '0', JSON_EXTRACT(@out, '$.data.positions[0].price_stale')),
  ('contas é lista JSON', 'ARRAY', JSON_TYPE(JSON_EXTRACT(@out, '$.data.positions[0].accounts')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_posicoes', 'usuario_id', @owner, 'space_id', @space,
  'date', '2026-10-20'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('preço com mais de 7 dias fica desatualizado', '1', JSON_EXTRACT(@out, '$.data.positions[0].price_stale'));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_posicoes', 'usuario_id', @owner, 'space_id', @space,
  'date', '2026-04-30'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('posição em data passada só vê operações até ela', '100', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].quantity'))),
  ('sem preço até a data: valor = custo e aviso', '3684.90/1',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].market_value')), JSON_EXTRACT(@out, '$.data.positions[0].price_stale')));

-- 3. Regras que precisam recusar -----------------------------------------------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'SELL', 'trade_date', '2026-09-01',
  'quantity', '151', 'unit_price', '40'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('venda maior que a posição', 'QUANTIDADE_INSUFICIENTE', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'SELL', 'trade_date', '2026-03-01',
  'quantity', '10', 'unit_price', '40'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('venda retroativa antes da primeira compra', 'QUANTIDADE_INSUFICIENTE', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_b, 'asset_id', @asset, 'type', 'SELL', 'trade_date', '2026-09-01',
  'quantity', '10', 'unit_price', '40'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('venda numa corretora sem o ativo', 'QUANTIDADE_INSUFICIENTE', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_excluir', 'usuario_id', @owner, 'space_id', @space,
  'operation_id', @buy1), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('excluir compra quando a venda ainda cabe', 'SUCCESS', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

SELECT COUNT(*) INTO @deleted_flag FROM investment_operations WHERE id = @buy1 AND deleted_at IS NOT NULL;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES ('exclusão é lógica', '1', @deleted_flag);

-- Volta a compra 1 para os próximos casos.
UPDATE investment_operations SET deleted_at = NULL WHERE id = @buy1;

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_atualizar', 'usuario_id', @owner, 'space_id', @space,
  'operation_id', @sell, 'quantity', '201'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('alterar venda para mais do que existe', 'QUANTIDADE_INSUFICIENTE', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

SELECT CAST(quantity AS CHAR) INTO @sell_qty FROM investment_operations WHERE id = @sell;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('alteração recusada não fica gravada', '50.00000000', @sell_qty);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_atualizar', 'usuario_id', @owner, 'space_id', @space,
  'operation_id', @buy1, 'notes', 'nota de corretagem 123'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('atualizar só a observação', 'nota de corretagem 123', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.operation.notes')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @checking, 'asset_id', @asset, 'type', 'BUY', 'trade_date', '2026-09-01',
  'quantity', '1', 'unit_price', '40'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('operação em conta que não é de investimento', 'CONTA_INVALIDA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @viewer, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'BUY', 'trade_date', '2026-09-01',
  'quantity', '1', 'unit_price', '40'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('leitor não escreve', 'ACESSO_NEGADO', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_resumo', 'usuario_id', @stranger, 'space_id', @space,
  'date', '2026-09-30'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('quem não é membro não lê', 'ACESSO_NEGADO', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

-- 4. Transferência de custódia não muda o preço médio ------------------------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_a, 'asset_id', @asset, 'type', 'TRANSFER_OUT', 'trade_date', '2026-09-10',
  'quantity', '50', 'unit_price', '0'), @out);
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacao_criar', 'usuario_id', @owner, 'space_id', @space,
  'account_id', @broker_b, 'asset_id', @asset, 'type', 'TRANSFER_IN', 'trade_date', '2026-09-10',
  'quantity', '50', 'unit_price', '0'), @out);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_posicoes', 'usuario_id', @viewer, 'space_id', @space,
  'date', '2026-09-30'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('transferência: quantidade total igual', '150', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].quantity'))),
  ('transferência: preço médio igual', '37.999', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].average_price'))),
  ('transferência: quantidade por corretora', '100/50',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].accounts[0].quantity')),
                  JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.positions[0].accounts[1].quantity'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'carteira_resumo', 'usuario_id', @viewer, 'space_id', @space,
  'date', '2026-09-30'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('resumo: valor e alocação', '5767.50/STOCK/100.00',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.market_value')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.allocation[0].asset_class')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.allocation[0].percent'))));

-- 5. Listagem paginada ----------------------------------------------------------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacoes_listar', 'usuario_id', @viewer, 'space_id', @space,
  'limit', 2), @out);
SET @cursor_date = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.next_cursor.date'));
SET @cursor_id = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.next_cursor.id'));
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('listagem: 2 itens e cursor', '2/2026-09-10',
   CONCAT_WS('/', JSON_LENGTH(JSON_EXTRACT(@out, '$.data.items')), @cursor_date));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacoes_listar', 'usuario_id', @viewer, 'space_id', @space,
  'limit', 2, 'cursor_date', @cursor_date, 'cursor_id', @cursor_id), @out);
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'operacoes_listar', 'usuario_id', @viewer, 'space_id', @space,
  'limit', 2, 'cursor_date', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.next_cursor.date')),
  'cursor_id', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.next_cursor.id'))), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('listagem: última página sem cursor', '1/null',
   CONCAT_WS('/', JSON_LENGTH(JSON_EXTRACT(@out, '$.data.items')), COALESCE(JSON_EXTRACT(@out, '$.data.next_cursor'), 'null')));

-- Corretoras --------------------------------------------------------------------------------------
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'corretora_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Corretora C'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('cadastrar corretora (PF padrão)', 'SUCCESS/PF',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.broker.profile'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'corretora_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Corretora A'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('corretora com nome repetido', 'CORRETORA_JA_CADASTRADA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'corretora_criar', 'usuario_id', @viewer, 'space_id', @space,
  'name', 'Corretora D'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('leitor não cadastra corretora', 'ACESSO_NEGADO', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'corretoras_listar', 'usuario_id', @viewer, 'space_id', @space), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('listar corretoras: só INVESTMENT, por nome', 'ARRAY/3/Corretora A',
   CONCAT_WS('/', JSON_TYPE(JSON_EXTRACT(@out, '$.data.items')), JSON_LENGTH(JSON_EXTRACT(@out, '$.data.items')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.items[0].name'))));

-- Resultado ---------------------------------------------------------------------------------------
SELECT ordem, caso, esperado, obtido, IF(obtido <=> esperado, 'OK', 'FALHOU') AS status
  FROM tmp_validacao ORDER BY ordem;

-- Limpeza (o espaço leva junto membros, contas, operações e auditoria) ----------------------------
DELETE FROM financial_spaces WHERE id = @space;
DELETE FROM asset_prices WHERE asset_id = @asset;
DELETE FROM assets WHERE id = @asset;
DELETE FROM users WHERE id IN (@owner, @viewer, @stranger);
DROP TEMPORARY TABLE IF EXISTS tmp_validacao;
