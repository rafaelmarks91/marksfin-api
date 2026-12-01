-- Roteiro de validação das tags (0007_tags.sql). Rode num banco de validação, nunca no de
-- produção — cria e apaga um usuário e um espaço de teste:
--
--   mariadb marksfin_validacao < src/database/validation/tags.sql
--
-- A última consulta lista cada caso com OK ou FALHOU.

SET @owner = UUID(), @viewer = UUID(), @space = UUID(), @account = UUID(), @savings = UUID();
SET @expense = UUID(), @transfer_out = UUID(), @transfer_in = UUID(), @group = UUID();

INSERT INTO users (id, name, email, password_hash) VALUES
  (@owner, 'Validação Dono', CONCAT('dono-', @owner, '@validacao.invalid'), 'x'),
  (@viewer, 'Validação Leitor', CONCAT('leitor-', @viewer, '@validacao.invalid'), 'x');
INSERT INTO financial_spaces (id, name) VALUES (@space, 'Validação tags');
INSERT INTO space_members (id, space_id, user_id, role) VALUES
  (UUID(), @space, @owner, 'OWNER'),
  (UUID(), @space, @viewer, 'VIEWER');
INSERT INTO accounts (id, space_id, name, type, initial_balance, initial_balance_date) VALUES
  (@account, @space, 'Conta', 'CHECKING', 0, '2026-01-01'),
  (@savings, @space, 'Reserva', 'SAVINGS', 0, '2026-01-01');
-- Lançamentos inseridos direto: as PBDs de lançamento ainda não existem.
INSERT INTO transactions (id, space_id, account_id, type, amount, description, transaction_date, transfer_group_id, created_by) VALUES
  (@expense, @space, @account, 'EXPENSE', 612.40, 'Supermercado', '2026-09-08', NULL, @owner),
  (@transfer_out, @space, @account, 'TRANSFER_OUT', 1000, 'Para reserva', '2026-09-14', @group, @owner),
  (@transfer_in, @space, @savings, 'TRANSFER_IN', 1000, 'Da conta', '2026-09-14', @group, @owner);

DROP TEMPORARY TABLE IF EXISTS tmp_validacao;
CREATE TEMPORARY TABLE tmp_validacao (
  ordem INT AUTO_INCREMENT PRIMARY KEY,
  caso VARCHAR(120),
  esperado VARCHAR(120),
  obtido VARCHAR(500)
);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Cartão de crédito', 'color', '#5b5fef'), @out);
SET @card = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.id'));
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('criar tag (cor normalizada)', 'SUCCESS/1/#5B5FEF',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_EXTRACT(@out, '$.meta.created'),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.color'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'cartão de CRÉDITO', 'color', '#000000'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('nome repetido (sem diferenciar maiúsculas)', 'TAG_JA_CADASTRADA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Viagem', 'color', 'azul'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('cor inválida', 'DADOS_OBRIGATORIOS', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @viewer, 'space_id', @space,
  'name', 'Viagem', 'color', '#FFB020'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('leitor não cria', 'ACESSO_NEGADO', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Viagem', 'color', '#FFB020'), @out);
SET @trip = JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.id'));

-- Vínculos (auxiliar usada pelas futuras PBDs de lançamento)
CALL sp_lancamento_tags_definir(@space, @expense, JSON_ARRAY(@card, @trip, @card), @erro);
SELECT COUNT(*) INTO @n FROM transaction_tags WHERE transaction_id = @expense;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('definir tags (ignora repetida)', 'sem erro/2', CONCAT_WS('/', COALESCE(@erro, 'sem erro'), @n));

CALL sp_lancamento_tags_definir(@space, @expense, JSON_ARRAY(@card, UUID()), @erro);
SELECT COUNT(*) INTO @n FROM transaction_tags WHERE transaction_id = @expense;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('tag inexistente não altera nada', 'TAG_NAO_ENCONTRADA/2', CONCAT_WS('/', @erro, @n));

CALL sp_lancamento_tags_definir(@space, @transfer_out, JSON_ARRAY(@trip), @erro);
SELECT COUNT(*) INTO @n FROM transaction_tags WHERE tag_id = @trip AND transaction_id IN (@transfer_out, @transfer_in);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('transferência: as duas pontas recebem a tag', '2', @n);

CALL sp_lancamento_tags_definir(@space, @expense, JSON_ARRAY(@card), @erro);
SELECT COUNT(*) INTO @n FROM transaction_tags WHERE transaction_id = @expense;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES ('substituir conjunto de tags', '1', @n);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tags_listar', 'usuario_id', @viewer, 'space_id', @space), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('listar (leitor): lista JSON, por nome, com contagem', 'ARRAY/Cartão de crédito/1/Viagem/2',
   CONCAT_WS('/', JSON_TYPE(JSON_EXTRACT(@out, '$.data.tags')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tags[0].name')), JSON_EXTRACT(@out, '$.data.tags[0].transactions_count'),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tags[1].name')), JSON_EXTRACT(@out, '$.data.tags[1].transactions_count')));

-- Arquivar, listar e reativar
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_arquivar', 'usuario_id', @owner, 'space_id', @space,
  'tag_id', @trip), @out);
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tags_listar', 'usuario_id', @owner, 'space_id', @space), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('arquivada some da lista padrão', '1', JSON_LENGTH(JSON_EXTRACT(@out, '$.data.tags')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tags_listar', 'usuario_id', @owner, 'space_id', @space,
  'include_archived', TRUE), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('com include_archived aparece por último', '2/Viagem/1',
   CONCAT_WS('/', JSON_LENGTH(JSON_EXTRACT(@out, '$.data.tags')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tags[1].name')), JSON_EXTRACT(@out, '$.data.tags[1].is_archived')));

SELECT COUNT(*) INTO @n FROM transaction_tags WHERE tag_id = @trip;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES ('arquivar mantém os vínculos', '2', @n);

CALL sp_lancamento_tags_definir(@space, @expense, JSON_ARRAY(@trip), @erro);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('tag arquivada não entra em lançamento', 'TAG_NAO_ENCONTRADA', @erro);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_criar', 'usuario_id', @owner, 'space_id', @space,
  'name', 'Viagem', 'color', '#23855B'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('criar com nome de arquivada reativa a mesma', 'SUCCESS/0/igual/#23855B',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_EXTRACT(@out, '$.meta.created'),
     IF(JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.id')) = @trip, 'igual', 'diferente'),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.color'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_atualizar', 'usuario_id', @owner, 'space_id', @space,
  'tag_id', @trip, 'name', 'Cartão de crédito'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('renomear para nome existente', 'TAG_JA_CADASTRADA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tag_atualizar', 'usuario_id', @owner, 'space_id', @space,
  'tag_id', @trip, 'name', 'Viagem 2026'), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('renomear mantém a cor', 'Viagem 2026/#23855B',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.name')), JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tag.color'))));

SELECT ordem, caso, esperado, obtido, IF(obtido <=> esperado, 'OK', 'FALHOU') AS status
  FROM tmp_validacao ORDER BY ordem;

DELETE FROM financial_spaces WHERE id = @space;
DELETE FROM users WHERE id IN (@owner, @viewer);
DROP TEMPORARY TABLE IF EXISTS tmp_validacao;
