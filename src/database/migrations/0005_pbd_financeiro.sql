-- MarksFin — PBDs do módulo financeiro (espaços e categorias).
--
-- Categoria TRANSFER = transferência PJ→PF (pró-labore, antecipação de lucros...): só é
-- lançada na planilha PJ e o mesmo registro conta como entrada na PF.

ALTER TABLE categories MODIFY COLUMN type ENUM('INCOME', 'EXPENSE', 'TRANSFER') NOT NULL;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_espacos_listar$$

-- pbd_id: espacos_listar — GET /spaces. Espaços do usuário autenticado.
CREATE PROCEDURE sp_pbd_espacos_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_spaces JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar espacos.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));

  SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
           'id', fs.id, 'name', fs.name, 'currency', fs.currency, 'timezone', fs.timezone, 'role', sm.role
         )), JSON_ARRAY())
    INTO v_spaces
    FROM space_members sm
    JOIN financial_spaces fs ON fs.id = sm.space_id
   WHERE sm.user_id = v_usuario_id AND sm.revoked_at IS NULL
   ORDER BY fs.created_at ASC;

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Espacos listados.',
    'data', JSON_OBJECT('spaces', JSON_EXTRACT(v_spaces, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DROP PROCEDURE IF EXISTS sp_pbd_categorias_listar$$

-- pbd_id: categorias_listar — GET /spaces/:spaceId/categories.
CREATE PROCEDURE sp_pbd_categorias_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_incluir_arquivadas BOOLEAN;
  DECLARE v_membro CHAR(36);
  DECLARE v_categories JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar categorias.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_incluir_arquivadas = COALESCE(JSON_EXTRACT(p_payload, '$.incluir_arquivadas') = TRUE, FALSE);

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', c.id, 'name', c.name, 'type', c.type, 'icon', c.icon, 'color', c.color, 'isArchived', (c.is_archived = TRUE)
           )), JSON_ARRAY())
      INTO v_categories
      FROM categories c
     WHERE c.space_id = v_space_id AND (v_incluir_arquivadas OR c.is_archived = FALSE)
     ORDER BY c.created_at ASC;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Categorias listadas.',
      'data', JSON_OBJECT('categories', JSON_EXTRACT(v_categories, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_criar$$

-- pbd_id: categoria_criar — POST /spaces/:spaceId/categories. Só OWNER; nome único por
-- espaço+tipo entre categorias ativas.
CREATE PROCEDURE sp_pbd_categoria_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_name VARCHAR(80);
  DECLARE v_type VARCHAR(10);
  DECLARE v_icon VARCHAR(40);
  DECLARE v_color CHAR(7);
  DECLARE v_role VARCHAR(20);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar categoria.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_name = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name'));
  SET v_type = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.type'));
  SET v_icon = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.icon')), 'null');
  SET v_color = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.color')), 'null');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode criar categorias.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_name IS NULL OR v_name = '' OR v_type NOT IN ('INCOME', 'EXPENSE', 'TRANSFER') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe nome e tipo da categoria.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT id INTO v_existing_id FROM categories
     WHERE space_id = v_space_id AND type = v_type AND name = v_name AND is_archived = FALSE LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CATEGORIA_DUPLICADA', 'message', 'Ja existe uma categoria ativa com este nome e tipo.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      SET v_category_id = UUID();

      INSERT INTO categories (id, space_id, name, type, icon, color)
        VALUES (v_category_id, v_space_id, v_name, v_type, v_icon, v_color);

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Categoria criada.',
        'data', JSON_OBJECT(
          'category', JSON_OBJECT('id', v_category_id, 'name', v_name, 'type', v_type, 'icon', v_icon, 'color', v_color, 'isArchived', FALSE)
        ),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('espacos_listar', 'sp_pbd_espacos_listar', 'Espacos do usuario autenticado.'),
  ('categorias_listar', 'sp_pbd_categorias_listar', 'Lista categorias do espaco.'),
  ('categoria_criar', 'sp_pbd_categoria_criar', 'Cria categoria no espaco (so OWNER).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
