-- MarksFin — PBDs de edição e exclusão: categorias (completa o CRUD de 0005) e linhas da
-- planilha (0006).
-- Editar: nome, ícone e cor. O tipo não muda — linhas, regras e lançamentos dependem dele.
-- Excluir: apaga a categoria e, em cascata, as linhas da planilha, as regras e os lançamentos
-- dela. Com lançamentos, só exclui com `confirmar = true` (a 1ª chamada devolve
-- CATEGORIA_EM_USO com a contagem, para o app pedir confirmação).

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_atualizar$$

-- pbd_id: categoria_atualizar — PATCH /spaces/:spaceId/categories/:categoryId. Só OWNER.
CREATE PROCEDURE sp_pbd_categoria_atualizar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_name VARCHAR(80);
  DECLARE v_icon VARCHAR(40);
  DECLARE v_color CHAR(7);
  DECLARE v_has_icon BOOLEAN;
  DECLARE v_has_color BOOLEAN;
  DECLARE v_role VARCHAR(20);
  DECLARE v_found CHAR(36);
  DECLARE v_type VARCHAR(10);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar categoria.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.category_id'));
  SET v_name = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name')), 'null');
  -- Ícone e cor aceitam null explícito (limpar); ausentes = não mexe.
  SET v_has_icon = JSON_CONTAINS_PATH(p_payload, 'one', '$.icon');
  SET v_has_color = JSON_CONTAINS_PATH(p_payload, 'one', '$.color');
  SET v_icon = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.icon')), 'null');
  SET v_color = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.color')), 'null');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  SELECT id, type INTO v_found, v_type FROM categories
   WHERE id = v_category_id AND space_id = v_space_id LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode editar categorias.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CATEGORIA_NAO_ENCONTRADA', 'message', 'Categoria nao encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_name IS NOT NULL AND TRIM(v_name) = '' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe o nome da categoria.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    IF v_name IS NOT NULL THEN
      SELECT id INTO v_existing_id FROM categories
       WHERE space_id = v_space_id AND type = v_type AND name = v_name AND is_archived = FALSE
         AND id <> v_category_id LIMIT 1;
    END IF;

    IF v_existing_id IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CATEGORIA_DUPLICADA', 'message', 'Ja existe uma categoria ativa com este nome e tipo.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      UPDATE categories
         SET name = COALESCE(v_name, name),
             icon = IF(v_has_icon, v_icon, icon),
             color = IF(v_has_color, v_color, color)
       WHERE id = v_category_id;

      SELECT JSON_OBJECT(
               'success', TRUE, 'code', 'SUCCESS', 'message', 'Categoria atualizada.',
               'data', JSON_OBJECT('category', JSON_OBJECT(
                 'id', c.id, 'name', c.name, 'type', c.type, 'icon', c.icon, 'color', c.color,
                 'isArchived', (c.is_archived = TRUE)
               )),
               'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
             )
        INTO p_object_output
        FROM categories c WHERE c.id = v_category_id;
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_excluir$$

-- pbd_id: categoria_excluir — DELETE /spaces/:spaceId/categories/:categoryId. Só OWNER.
CREATE PROCEDURE sp_pbd_categoria_excluir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_confirmar BOOLEAN;
  DECLARE v_role VARCHAR(20);
  DECLARE v_found CHAR(36);
  DECLARE v_entries INT DEFAULT 0;
  DECLARE v_derived INT DEFAULT 0;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao excluir categoria.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.category_id'));
  SET v_confirmar = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.confirmar')) = 'true', FALSE);

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  SELECT id INTO v_found FROM categories
   WHERE id = v_category_id AND space_id = v_space_id LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode excluir categorias.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CATEGORIA_NAO_ENCONTRADA', 'message', 'Categoria nao encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COUNT(*) INTO v_entries FROM transactions WHERE category_id = v_category_id;

    IF v_entries > 0 AND NOT v_confirmar THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CATEGORIA_EM_USO',
        'message', CONCAT('Esta categoria tem ', v_entries,
                          IF(v_entries = 1, ' valor lancado', ' valores lancados'),
                          ' na planilha. Excluir apaga esses valores e os gerados por regras a partir deles.'),
        'data', JSON_OBJECT('entries', v_entries + 0), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;

      -- Valores gerados por regras a partir dos lançamentos desta categoria (em outras
      -- categorias): a FK só faria SET NULL e eles ficariam soltos.
      DELETE d FROM transactions d
        JOIN transactions s ON s.id = d.source_transaction_id
       WHERE s.category_id = v_category_id AND d.category_id <> v_category_id;
      SET v_derived = ROW_COUNT();

      -- Cascata: linhas da planilha, regras (origem/destino), lançamentos e notificações deles.
      DELETE FROM categories WHERE id = v_category_id;

      COMMIT;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Categoria excluida.',
        'data', JSON_OBJECT('id', v_category_id, 'entries', v_entries + 0, 'derived', v_derived + 0),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_linha_excluir$$

-- pbd_id: planilha_linha_excluir — DELETE /spaces/:spaceId/budget-rows/:rowId. Só OWNER.
-- Apaga a linha, os valores dela e os gerados por regras a partir deles (linha derivada);
-- sem a linha, esses valores sumiriam da planilha mas continuariam nos totais. As regras da
-- categoria ficam: são configuração da categoria.
-- Com valores lançados, só exclui com `confirmar = true` (senão LINHA_EM_USO).
CREATE PROCEDURE sp_pbd_planilha_linha_excluir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_row_id CHAR(36);
  DECLARE v_confirmar BOOLEAN;
  DECLARE v_role VARCHAR(20);
  DECLARE v_found CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_entries INT DEFAULT 0;
  DECLARE v_derived INT DEFAULT 0;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao excluir linha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_confirmar = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.confirmar')) = 'true', FALSE);

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  SELECT id, category_id, profile INTO v_found, v_category_id, v_profile FROM budget_rows
   WHERE id = v_row_id AND space_id = v_space_id LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode excluir linhas.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'LINHA_NAO_ENCONTRADA', 'message', 'Linha nao encontrada neste espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COUNT(*) INTO v_entries FROM transactions WHERE budget_row_id = v_row_id;

    IF v_entries > 0 AND NOT v_confirmar THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'LINHA_EM_USO',
        'message', CONCAT('Esta linha tem ', v_entries,
                          IF(v_entries = 1, ' valor lancado', ' valores lancados'),
                          '. Excluir apaga esses valores e os gerados por regras a partir deles.'),
        'data', JSON_OBJECT('entries', v_entries + 0), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;

      -- Valores gerados por regra a partir desta linha. Os que estão na linha derivada dela
      -- também sairiam pela cascata; aqui pega os que ficaram em linhas antigas (antes de 0015).
      DELETE d FROM transactions d
        JOIN transactions s ON s.id = d.source_transaction_id
       WHERE s.budget_row_id = v_row_id AND d.budget_row_id <> v_row_id;
      SET v_derived = ROW_COUNT();

      -- Cascata: valores da linha (e notificações deles) e linhas derivadas (source_row_id).
      DELETE FROM budget_rows WHERE id = v_row_id;

      COMMIT;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Linha excluida.',
        'data', JSON_OBJECT('id', v_row_id, 'entries', v_entries + 0, 'derived', v_derived + 0),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('categoria_atualizar', 'sp_pbd_categoria_atualizar', 'Edita nome, icone e cor da categoria (so OWNER).'),
  ('categoria_excluir', 'sp_pbd_categoria_excluir', 'Exclui categoria e o que depende dela (so OWNER).'),
  ('planilha_linha_excluir', 'sp_pbd_planilha_linha_excluir', 'Exclui uma linha da planilha e os valores dela (so OWNER).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
