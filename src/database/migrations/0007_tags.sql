-- MarksFin — tags de lançamentos (agrupamentos livres: "Cartão de crédito", "Viagem", ...).
--
-- Diferente da categoria (uma por lançamento, separa receita de despesa), a tag é transversal:
-- um lançamento pode ter várias, de qualquer tipo, e uma tag junta lançamentos de categorias e
-- contas diferentes. Serve para responder "quanto passou no cartão este mês?" sem criar uma
-- conta falsa.
--
-- AINDA NÃO VALIDADA CONTRA UM MARIADB REAL. Roteiro em src/database/validation/tags.sql.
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

-- Vínculo lançamento × tag. Arquivar a tag não apaga os vínculos (o histórico continua
-- agrupado). Numa transferência, as duas pontas recebem as mesmas tags.
CREATE TABLE IF NOT EXISTS transaction_tags (
  transaction_id CHAR(36) NOT NULL,
  tag_id CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (transaction_id, tag_id),
  KEY transaction_tags_tag_idx (tag_id),
  CONSTRAINT fk_transaction_tags_transaction FOREIGN KEY (transaction_id) REFERENCES transactions (id) ON DELETE CASCADE,
  CONSTRAINT fk_transaction_tags_tag FOREIGN KEY (tag_id) REFERENCES tags (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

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

-- Objeto JSON de uma tag, com quantos lançamentos ativos a usam.
CREATE PROCEDURE sp_tag_json(IN p_tag_id CHAR(36), OUT p_json JSON)
BEGIN
  SET p_json = (
    SELECT JSON_OBJECT(
             'id', t.id,
             'name', t.name,
             'color', t.color,
             'is_archived', IF(t.is_archived, 1, 0),
             'transactions_count', (
               SELECT COUNT(*) FROM transaction_tags tt
                 JOIN transactions tr ON tr.id = tt.transaction_id
                WHERE tt.tag_id = t.id AND tr.deleted_at IS NULL
             )
           )
      FROM tags t
     WHERE t.id = p_tag_id
  );
END$$

DROP PROCEDURE IF EXISTS sp_lancamento_tags_definir$$

-- Auxiliar para as PBDs de lançamento (lancamento_criar / lancamento_atualizar, ainda não
-- escritas): substitui o conjunto de tags de um lançamento por `p_tag_ids` (array JSON de ids).
-- Se o lançamento for uma transferência, aplica às duas pontas. Não abre transação — roda dentro
-- da transação de quem chama. Devolve p_erro = 'TAG_NAO_ENCONTRADA' se algum id não for uma tag
-- ativa do espaço, ou 'TAGS_DEMAIS' acima de 10, e nesse caso não altera nada.
CREATE PROCEDURE sp_lancamento_tags_definir(
  IN p_space_id CHAR(36),
  IN p_transaction_id CHAR(36),
  IN p_tag_ids JSON,
  OUT p_erro VARCHAR(40)
)
BEGIN
  DECLARE v_total INT;
  DECLARE v_i INT DEFAULT 0;
  DECLARE v_tag_id CHAR(36);
  DECLARE v_group_id CHAR(36);

  SET p_erro = NULL;
  SET v_total = COALESCE(JSON_LENGTH(p_tag_ids), 0);

  IF v_total > 10 THEN
    SET p_erro = 'TAGS_DEMAIS';
  ELSE
    DROP TEMPORARY TABLE IF EXISTS tmp_tag_ids;
    CREATE TEMPORARY TABLE tmp_tag_ids (tag_id CHAR(36) NOT NULL PRIMARY KEY);

    WHILE v_i < v_total DO
      SET v_tag_id = JSON_UNQUOTE(JSON_EXTRACT(p_tag_ids, CONCAT('$[', v_i, ']')));
      IF EXISTS (
        SELECT 1 FROM tags t
         WHERE t.id = v_tag_id AND t.space_id = p_space_id AND t.is_archived = FALSE
      ) THEN
        INSERT IGNORE INTO tmp_tag_ids (tag_id) VALUES (v_tag_id);
      ELSE
        SET p_erro = 'TAG_NAO_ENCONTRADA';
      END IF;
      SET v_i = v_i + 1;
    END WHILE;

    IF p_erro IS NULL THEN
      SET v_group_id = (
        SELECT tr.transfer_group_id FROM transactions tr
         WHERE tr.id = p_transaction_id AND tr.space_id = p_space_id
         LIMIT 1
      );

      DELETE tt FROM transaction_tags tt
        JOIN transactions tr ON tr.id = tt.transaction_id
       WHERE tr.space_id = p_space_id
         AND (tr.id = p_transaction_id OR (v_group_id IS NOT NULL AND tr.transfer_group_id = v_group_id));

      INSERT INTO transaction_tags (transaction_id, tag_id)
      SELECT tr.id, x.tag_id
        FROM transactions tr
       CROSS JOIN tmp_tag_ids x
       WHERE tr.space_id = p_space_id
         AND (tr.id = p_transaction_id OR (v_group_id IS NOT NULL AND tr.transfer_group_id = v_group_id));
    END IF;

    DROP TEMPORARY TABLE IF EXISTS tmp_tag_ids;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_tags_listar$$

-- pbd_id: tags_listar — membro do espaço. Ativas primeiro, por nome. `include_archived` = true
-- traz também as arquivadas (tela de gestão); o seletor de tags do lançamento usa só as ativas.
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
             'transactions_count', (
               SELECT COUNT(*) FROM transaction_tags tt
                 JOIN transactions tr ON tr.id = tt.transaction_id
                WHERE tt.tag_id = t.id AND tr.deleted_at IS NULL
             )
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
        'meta', JSON_OBJECT('created', v_created)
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

-- pbd_id: tag_arquivar — só OWNER. "Exclusão" da tag: some do seletor, mas os lançamentos
-- continuam vinculados e o filtro por ela segue funcionando no histórico.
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
  ('tags_listar', 'sp_pbd_tags_listar', 'Lista tags do espaco com contagem de lancamentos.'),
  ('tag_criar', 'sp_pbd_tag_criar', 'Cria tag (ou reativa arquivada com o mesmo nome).'),
  ('tag_atualizar', 'sp_pbd_tag_atualizar', 'Renomeia, troca cor ou reativa tag.'),
  ('tag_arquivar', 'sp_pbd_tag_arquivar', 'Arquiva tag mantendo os vinculos com lancamentos.')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
