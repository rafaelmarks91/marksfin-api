-- Roteiro de validação das tags das linhas da planilha (0018_tags.sql). Rode num banco de validação, nunca no de
-- produção — cria e apaga um usuário e um espaço de teste:
--
--   mariadb marksfin_validacao < src/database/validation/tags.sql
--
-- A última consulta lista cada caso com OK ou FALHOU.

SET @owner = UUID(), @viewer = UUID(), @space = UUID(), @other_space = UUID(), @category = UUID();
SET @row = UUID(), @row2 = UUID(), @other_row = UUID(), @other_category = UUID();

INSERT INTO users (id, name, email, password_hash) VALUES
  (@owner, 'Validação Dono', CONCAT('dono-', @owner, '@validacao.invalid'), 'x'),
  (@viewer, 'Validação Leitor', CONCAT('leitor-', @viewer, '@validacao.invalid'), 'x');
INSERT INTO financial_spaces (id, name) VALUES (@space, 'Validação tags'), (@other_space, 'Validação tags 2');
INSERT INTO space_members (id, space_id, user_id, role) VALUES
  (UUID(), @space, @owner, 'OWNER'),
  (UUID(), @space, @viewer, 'VIEWER'),
  (UUID(), @other_space, @owner, 'OWNER');
INSERT INTO categories (id, space_id, name, type) VALUES
  (@category, @space, 'Cartões', 'EXPENSE'),
  (@other_category, @other_space, 'Cartões', 'EXPENSE');
INSERT INTO budget_rows (id, space_id, category_id, profile, description) VALUES
  (@row, @space, @category, 'PF', 'Nubank'),
  (@row2, @space, @category, 'PF', 'Itaú'),
  (@other_row, @other_space, @other_category, 'PF', 'Outro espaço');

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

-- Vínculos linha da planilha × tag
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row, 'tag_ids', JSON_ARRAY(@card, @trip, @card)), @out);
SELECT COUNT(*) INTO @n FROM budget_row_tags WHERE budget_row_id = @row;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('definir tags (ignora repetida)', 'SUCCESS/2/2',
   CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), JSON_LENGTH(JSON_EXTRACT(@out, '$.data.tag_ids')), @n));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row, 'tag_ids', JSON_ARRAY(@card, UUID())), @out);
SELECT COUNT(*) INTO @n FROM budget_row_tags WHERE budget_row_id = @row;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('tag inexistente não altera nada', 'TAG_NAO_ENCONTRADA/2', CONCAT_WS('/', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')), @n));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @viewer, 'space_id', @space,
  'row_id', @row, 'tag_ids', JSON_ARRAY()), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('leitor não altera tags da linha', 'ACESSO_NEGADO', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @other_row, 'tag_ids', JSON_ARRAY(@card)), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('linha de outro espaço', 'LINHA_NAO_ENCONTRADA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row2, 'tag_ids', JSON_ARRAY(@trip)), @out);
CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row, 'tag_ids', JSON_ARRAY(@card)), @out);
SELECT COUNT(*) INTO @n FROM budget_row_tags WHERE budget_row_id = @row;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES ('substituir conjunto de tags', '1', @n);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_tags_listar', 'usuario_id', @viewer, 'space_id', @space), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('mapa linha → tags (leitor), só deste espaço', 'ARRAY/2/ARRAY',
   CONCAT_WS('/', JSON_TYPE(JSON_EXTRACT(@out, '$.data.items')), JSON_LENGTH(JSON_EXTRACT(@out, '$.data.items')),
     JSON_TYPE(JSON_EXTRACT(@out, '$.data.items[0].tag_ids'))));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'tags_listar', 'usuario_id', @viewer, 'space_id', @space), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('listar (leitor): lista JSON, por nome, com contagem', 'ARRAY/Cartão de crédito/1/Viagem/1',
   CONCAT_WS('/', JSON_TYPE(JSON_EXTRACT(@out, '$.data.tags')),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tags[0].name')), JSON_EXTRACT(@out, '$.data.tags[0].rows_count'),
     JSON_UNQUOTE(JSON_EXTRACT(@out, '$.data.tags[1].name')), JSON_EXTRACT(@out, '$.data.tags[1].rows_count')));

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

SELECT COUNT(*) INTO @n FROM budget_row_tags WHERE tag_id = @trip;
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES ('arquivar mantém os vínculos', '1', @n);

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row, 'tag_ids', JSON_ARRAY(@card, @trip)), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('tag arquivada não entra em linha nova', 'TAG_NAO_ENCONTRADA', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

CALL sp_sys_execucao_pbd(JSON_OBJECT('pbd_id', 'planilha_linha_tags_definir', 'usuario_id', @owner, 'space_id', @space,
  'row_id', @row2, 'tag_ids', JSON_ARRAY(@trip, @card)), @out);
INSERT INTO tmp_validacao (caso, esperado, obtido) VALUES
  ('tag arquivada que a linha já tinha pode ficar', 'SUCCESS', JSON_UNQUOTE(JSON_EXTRACT(@out, '$.code')));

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

DELETE FROM financial_spaces WHERE id IN (@space, @other_space);
DELETE FROM audit_logs WHERE space_id IN (@space, @other_space);
DELETE FROM users WHERE id IN (@owner, @viewer);
DROP TEMPORARY TABLE IF EXISTS tmp_validacao;
