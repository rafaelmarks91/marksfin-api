-- MarksFin — tags das linhas da planilha (agrupamentos livres: "Cartão de crédito", "Viagem", ...).
--
-- Em produção os lançamentos são a planilha categoria × mês (ADR-007/008): cada linha
-- (`budget_rows`) é uma despesa ou receita com valores por mês. A tag é transversal à
-- categoria — uma linha pode ter várias tags, e uma tag junta linhas de categorias e perfis
-- diferentes. Serve para responder "quanto passou no cartão este mês?" somando os valores das
-- linhas marcadas, sem criar uma categoria falsa.
--
-- As procedures da planilha não mudam: as tags têm PBDs próprias (listar o mapa linha → tags e
-- definir as tags de uma linha). Roteiro de validação em src/database/validation/tags.sql.
-- Comentários fora dos blocos DELIMITER nunca terminam linha com ponto e vírgula (o runner de
-- migração corta ali).

CREATE TABLE IF NOT EXISTS tags (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  name VARCHAR(40) NOT NULL,
  color CHAR(7) NOT NULL,
  is_archived BOOLEAN NOT NULL DEFAULT FALSE,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  UNIQUE KEY tags_space_name_unique (space_id, name),
  KEY tags_space_archived_idx (space_id, is_archived),
  CONSTRAINT fk_tags_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Vínculo linha da planilha × tag. Arquivar a tag não apaga os vínculos (o histórico continua
-- agrupado). Apagar a linha apaga os vínculos dela.
CREATE TABLE IF NOT EXISTS budget_row_tags (
  budget_row_id CHAR(36) NOT NULL,
  tag_id CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (budget_row_id, tag_id),
  KEY budget_row_tags_tag_idx (tag_id),
  CONSTRAINT fk_budget_row_tags_row FOREIGN KEY (budget_row_id) REFERENCES budget_rows (id) ON DELETE CASCADE,
  CONSTRAINT fk_budget_row_tags_tag FOREIGN KEY (tag_id) REFERENCES tags (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Versão anterior deste arquivo (nunca aplicada em produção) ligava tags a lançamentos.
DROP TABLE IF EXISTS transaction_tags;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_tag_papel$$

-- Papel ativo do usuário no espaço (OWNER, VIEWER) ou NULL. Mesma regra de sp_inv_papel, que
-- fica no módulo de investimentos — duplicada aqui para as tags não dependerem daquele módulo.
CREATE PROCEDURE sp_tag_papel(IN p_space_id CHAR(36), IN p_user_id CHAR(36), OUT p_role VARCHAR(10))
BEGIN
  SET p_role = (
    SELECT sm.role
      FROM space_members sm
      JOIN users u ON u.id = sm.user_id
     WHERE sm.space_id = p_space_id
       AND sm.user_id = p_user_id
       AND sm.revoked_at IS NULL
       AND u.status = 'ACTIVE'
     LIMIT 1
  );
END$$

DROP PROCEDURE IF EXISTS sp_tag_json$$

-- Objeto JSON de uma tag, com quantas linhas da planilha a usam.
CREATE PROCEDURE sp_tag_json(IN p_tag_id CHAR(36), OUT p_json JSON)
BEGIN
  SET p_json = (
    SELECT JSON_OBJECT(
             'id', t.id,
             'name', t.name,
             'color', t.color,
             'is_archived', IF(t.is_archived, 1, 0),
             'rows_count', (SELECT COUNT(*) FROM budget_row_tags brt WHERE brt.tag_id = t.id)
           )
      FROM tags t
     WHERE t.id = p_tag_id
  );
END$$

DROP PROCEDURE IF EXISTS sp_lancamento_tags_definir$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_tags_listar$$

-- pbd_id: planilha_tags_listar — membro do espaço. Mapa linha → tags de todas as linhas do
-- espaço que têm alguma tag (as arquivadas incluídas, para o histórico continuar agrupado).
-- O app junta com planilha_linhas_listar.
CREATE PROCEDURE sp_pbd_planilha_tags_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_items JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar tags da planilha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_items = (
      SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT('row_id', x.budget_row_id, 'tag_ids', JSON_EXTRACT(x.tag_ids, '$'))), JSON_ARRAY())
        FROM (
          SELECT brt.budget_row_id, JSON_ARRAYAGG(brt.tag_id) AS tag_ids
            FROM budget_row_tags brt
            JOIN budget_rows br ON br.id = brt.budget_row_id
           WHERE br.space_id = v_space_id
           GROUP BY brt.budget_row_id
        ) x
    );

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Tags da planilha listadas.',
      'data', JSON_OBJECT('items', JSON_EXTRACT(v_items, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_linha_tags_definir$$

-- pbd_id: planilha_linha_tags_definir — só OWNER. Substitui o conjunto de tags de uma linha por
-- `tag_ids` (array JSON, vazio limpa). Até 10 tags. Toda tag nova precisa ser ativa e do mesmo
-- espaço — uma tag arquivada que a linha já tinha pode ficar.
CREATE PROCEDURE sp_pbd_planilha_linha_tags_definir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_row_id CHAR(36);
  DECLARE v_found CHAR(36);
  DECLARE v_tag_ids JSON;
  DECLARE v_total INT;
  DECLARE v_i INT DEFAULT 0;
  DECLARE v_tag_id CHAR(36);
  DECLARE v_erro VARCHAR(40) DEFAULT NULL;
  DECLARE v_result JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    DROP TEMPORARY TABLE IF EXISTS tmp_tag_ids;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao definir tags da linha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_tag_ids = JSON_EXTRACT(p_payload, '$.tag_ids');

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);
  SET v_found = (SELECT br.id FROM budget_rows br WHERE br.id = v_row_id AND br.space_id = v_space_id LIMIT 1);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode alterar as tags.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'LINHA_NAO_ENCONTRADA', 'message', 'Linha da planilha não encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_tag_ids IS NULL OR JSON_TYPE(v_tag_ids) <> 'ARRAY' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe a lista de tags.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_total = JSON_LENGTH(v_tag_ids);

    DROP TEMPORARY TABLE IF EXISTS tmp_tag_ids;
    CREATE TEMPORARY TABLE tmp_tag_ids (tag_id CHAR(36) NOT NULL PRIMARY KEY);

    WHILE v_i < v_total DO
      SET v_tag_id = JSON_UNQUOTE(JSON_EXTRACT(v_tag_ids, CONCAT('$[', v_i, ']')));
      IF EXISTS (
        SELECT 1 FROM tags t
         WHERE t.id = v_tag_id AND t.space_id = v_space_id
           AND (t.is_archived = FALSE
                OR EXISTS (SELECT 1 FROM budget_row_tags brt WHERE brt.budget_row_id = v_row_id AND brt.tag_id = t.id))
      ) THEN
        INSERT IGNORE INTO tmp_tag_ids (tag_id) VALUES (v_tag_id);
      ELSE
        SET v_erro = 'TAG_NAO_ENCONTRADA';
      END IF;
      SET v_i = v_i + 1;
    END WHILE;

    IF v_erro IS NULL AND (SELECT COUNT(*) FROM tmp_tag_ids) > 10 THEN
      SET v_erro = 'TAGS_DEMAIS';
    END IF;

    IF v_erro IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', v_erro,
        'message', IF(v_erro = 'TAGS_DEMAIS', 'Use no máximo 10 tags por linha.', 'Tag não encontrada neste espaço.'),
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;
      DELETE FROM budget_row_tags WHERE budget_row_id = v_row_id;
      INSERT INTO budget_row_tags (budget_row_id, tag_id) SELECT v_row_id, x.tag_id FROM tmp_tag_ids x;
      INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
      VALUES (v_space_id, v_user_id, 'budget_row.tags_set', 'budget_row', v_row_id,
              JSON_OBJECT('tag_ids', JSON_EXTRACT(v_tag_ids, '$')));
      COMMIT;

      SET v_result = (
        SELECT COALESCE(JSON_ARRAYAGG(x.tag_id), JSON_ARRAY()) FROM tmp_tag_ids x
      );
      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Tags da linha atualizadas.',
        'data', JSON_OBJECT('row_id', v_row_id, 'tag_ids', JSON_EXTRACT(v_result, '$')),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;

    DROP TEMPORARY TABLE IF EXISTS tmp_tag_ids;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_tags_listar$$

-- pbd_id: tags_listar — membro do espaço. Ativas primeiro, por nome. `include_archived` = true
-- traz também as arquivadas (tela de gestão); o seletor de tags da linha usa só as ativas.
CREATE PROCEDURE sp_pbd_tags_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_include_archived TINYINT;
  DECLARE v_tags JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar tags.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_include_archived = IF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.include_archived')) IN ('true', '1'), 1, 0);

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', t.id,
             'name', t.name,
             'color', t.color,
             'is_archived', IF(t.is_archived, 1, 0),
             'rows_count', (SELECT COUNT(*) FROM budget_row_tags brt WHERE brt.tag_id = t.id)
           ) ORDER BY t.is_archived, t.name), JSON_ARRAY())
      INTO v_tags
      FROM tags t
     WHERE t.space_id = v_space_id
       AND (v_include_archived = 1 OR t.is_archived = FALSE);

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Tags listadas.',
      'data', JSON_OBJECT('tags', JSON_EXTRACT(v_tags, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_tag_criar$$

-- pbd_id: tag_criar — só OWNER. Nome único no espaço. Se já existir uma tag arquivada com o
-- mesmo nome, ela é reativada (com a cor nova) em vez de dar conflito — o histórico volta junto.
CREATE PROCEDURE sp_pbd_tag_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_name VARCHAR(40);
  DECLARE v_color CHAR(7);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_existing_archived TINYINT;
  DECLARE v_tag_id CHAR(36);
  DECLARE v_created TINYINT DEFAULT 1;
  DECLARE v_tag JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar tag.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_name = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name'))), '');
  SET v_color = UPPER(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.color')));

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode criar tags.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_name IS NULL OR v_color IS NULL OR v_color NOT REGEXP '^#[0-9A-F]{6}$' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe o nome e uma cor válida para a tag.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_existing_id = (SELECT t.id FROM tags t WHERE t.space_id = v_space_id AND t.name = v_name LIMIT 1);
    SET v_existing_archived = (SELECT IF(t.is_archived, 1, 0) FROM tags t WHERE t.id = v_existing_id);

    IF v_existing_id IS NOT NULL AND v_existing_archived = 0 THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'TAG_JA_CADASTRADA', 'message', 'Já existe uma tag com este nome.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;

      IF v_existing_id IS NOT NULL THEN
        SET v_tag_id = v_existing_id;
        SET v_created = 0;
        UPDATE tags SET is_archived = FALSE, color = v_color WHERE id = v_tag_id;
      ELSE
        SET v_tag_id = UUID();
        INSERT INTO tags (id, space_id, name, color) VALUES (v_tag_id, v_space_id, v_name, v_color);
      END IF;

      INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
      VALUES (v_space_id, v_user_id, IF(v_created = 1, 'tag.created', 'tag.restored'), 'tag', v_tag_id,
              JSON_OBJECT('name', v_name));
      COMMIT;

      CALL sp_tag_json(v_tag_id, v_tag);
      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', IF(v_created = 1, 'Tag criada.', 'Tag reativada.'),
        'data', JSON_OBJECT('tag', JSON_EXTRACT(v_tag, '$')), 'errors', JSON_ARRAY(),
        'meta', JSON_OBJECT('created', v_created + 0)
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_tag_atualizar$$

-- pbd_id: tag_atualizar — só OWNER. Renomeia, troca a cor ou reativa (`is_archived` = false).
-- Campos ausentes mantêm o valor atual.
CREATE PROCEDURE sp_pbd_tag_atualizar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_tag_id CHAR(36);
  DECLARE v_found CHAR(36);
  DECLARE v_name VARCHAR(40);
  DECLARE v_color CHAR(7);
  DECLARE v_raw_archived TEXT;
  DECLARE v_tag JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar tag.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_tag_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.tag_id'));
  SET v_name = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name'))), '');
  SET v_color = UPPER(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.color')));
  SET v_raw_archived = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.is_archived'));

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);
  SET v_found = (SELECT t.id FROM tags t WHERE t.id = v_tag_id AND t.space_id = v_space_id LIMIT 1);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode alterar tags.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'TAG_NAO_ENCONTRADA', 'message', 'Tag não encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_color IS NOT NULL AND v_color NOT REGEXP '^#[0-9A-F]{6}$' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_INVALIDOS', 'message', 'Cor inválida.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_name IS NOT NULL AND EXISTS (
    SELECT 1 FROM tags t WHERE t.space_id = v_space_id AND t.name = v_name AND t.id <> v_tag_id
  ) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'TAG_JA_CADASTRADA', 'message', 'Já existe uma tag com este nome.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    UPDATE tags
       SET name = COALESCE(v_name, name),
           color = COALESCE(v_color, color),
           is_archived = CASE
             WHEN v_raw_archived IN ('true', '1') THEN TRUE
             WHEN v_raw_archived IN ('false', '0') THEN FALSE
             ELSE is_archived
           END
     WHERE id = v_tag_id;

    CALL sp_tag_json(v_tag_id, v_tag);
    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Tag atualizada.',
      'data', JSON_OBJECT('tag', JSON_EXTRACT(v_tag, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_tag_arquivar$$

-- pbd_id: tag_arquivar — só OWNER. "Exclusão" da tag: some do seletor, mas as linhas
-- continuam vinculadas e o filtro por ela segue funcionando no histórico.
CREATE PROCEDURE sp_pbd_tag_arquivar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_tag_id CHAR(36);
  DECLARE v_found CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao arquivar tag.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_tag_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.tag_id'));

  CALL sp_tag_papel(v_space_id, v_user_id, v_role);
  SET v_found = (SELECT t.id FROM tags t WHERE t.id = v_tag_id AND t.space_id = v_space_id LIMIT 1);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode arquivar tags.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'TAG_NAO_ENCONTRADA', 'message', 'Tag não encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    START TRANSACTION;
    UPDATE tags SET is_archived = TRUE WHERE id = v_tag_id;
    INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (v_space_id, v_user_id, 'tag.archived', 'tag', v_tag_id, JSON_OBJECT());
    COMMIT;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Tag arquivada.',
      'data', JSON_OBJECT('id', v_tag_id), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('tags_listar', 'sp_pbd_tags_listar', 'Lista tags do espaco com contagem de linhas da planilha.'),
  ('tag_criar', 'sp_pbd_tag_criar', 'Cria tag (ou reativa arquivada com o mesmo nome).'),
  ('tag_atualizar', 'sp_pbd_tag_atualizar', 'Renomeia, troca cor ou reativa tag.'),
  ('tag_arquivar', 'sp_pbd_tag_arquivar', 'Arquiva tag mantendo os vinculos com linhas da planilha.'),
  ('planilha_tags_listar', 'sp_pbd_planilha_tags_listar', 'Mapa linha da planilha -> tags.'),
  ('planilha_linha_tags_definir', 'sp_pbd_planilha_linha_tags_definir', 'Substitui as tags de uma linha da planilha.')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
