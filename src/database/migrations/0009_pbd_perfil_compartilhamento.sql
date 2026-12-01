-- MarksFin — tela única "Perfil e segurança" (dados da conta, troca de senha, membros e
-- convites de compartilhamento do espaço). Convite aqui é o de "visualizar meu espaço"
-- (sempre papel VIEWER) — não confundir com `signup_invitations` (convite de administrador
-- que cria conta nova, ver 0004_admin.sql).

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_auth_senha_hash_obter$$

-- pbd_id: auth_senha_hash_obter — uso interno do backend só para o fluxo de troca de senha
-- logada (verificar a senha atual com Argon2id antes de trocar). Nunca sai da API.
CREATE PROCEDURE sp_pbd_auth_senha_hash_obter(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_password_hash VARCHAR(255);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao consultar senha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));

  SELECT password_hash INTO v_password_hash FROM users WHERE id = v_usuario_id AND status = 'ACTIVE' LIMIT 1;

  IF v_password_hash IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'USUARIO_NAO_ENCONTRADO', 'message', 'Usuario nao encontrado.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Hash localizado.',
      'data', JSON_OBJECT('password_hash', v_password_hash), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_auth_senha_atualizar$$

-- pbd_id: auth_senha_atualizar — troca a senha (já com hash Argon2id calculado no backend,
-- depois de verificar a senha atual). Revoga toda sessão ativa do usuário, MENOS a atual
-- (`manter_token_hash`) — diferente de auth_redefinir_senha (fluxo de "esqueci a senha", que
-- não tem sessão atual pra preservar e revoga todas).
CREATE PROCEDURE sp_pbd_auth_senha_atualizar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_password_hash VARCHAR(255);
  DECLARE v_manter_token_hash CHAR(64);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar senha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_password_hash = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.password_hash'));
  SET v_manter_token_hash = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.manter_token_hash')), 'null');

  IF v_password_hash IS NULL OR v_password_hash = '' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe a nova senha.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    START TRANSACTION;

    UPDATE users SET password_hash = v_password_hash WHERE id = v_usuario_id;

    UPDATE sessions
       SET revoked_at = CURRENT_TIMESTAMP(3)
     WHERE user_id = v_usuario_id
       AND revoked_at IS NULL
       AND (v_manter_token_hash IS NULL OR token_hash <> v_manter_token_hash);

    COMMIT;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Senha atualizada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_espaco_membros_listar$$

-- pbd_id: espaco_membros_listar — GET /spaces/:spaceId/members. Qualquer membro ativo.
CREATE PROCEDURE sp_pbd_espaco_membros_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_membro CHAR(36);
  DECLARE v_members JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar participantes.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', sm.id, 'userId', u.id, 'name', u.name, 'email', u.email, 'role', sm.role,
             'joinedAt', DATE_FORMAT(CONVERT_TZ(sm.joined_at, @@session.time_zone, '+00:00'), '%Y-%m-%dT%H:%i:%s.000Z')
           )), JSON_ARRAY())
      INTO v_members
      FROM space_members sm
      JOIN users u ON u.id = sm.user_id
     WHERE sm.space_id = v_space_id AND sm.revoked_at IS NULL
     ORDER BY sm.joined_at ASC;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Participantes listados.',
      'data', JSON_OBJECT('members', JSON_EXTRACT(v_members, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_espaco_membro_remover$$

-- pbd_id: espaco_membro_remover — DELETE /spaces/:spaceId/members/:userId. OWNER remove
-- qualquer membro, ou o próprio membro sai sozinho; nunca remove o último OWNER.
CREATE PROCEDURE sp_pbd_espaco_membro_remover(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_target_user_id CHAR(36);
  DECLARE v_actor_role VARCHAR(20);
  DECLARE v_target_member_id CHAR(36);
  DECLARE v_target_role VARCHAR(20);
  DECLARE v_owner_count INT;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao remover participante.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_target_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.target_user_id'));

  SELECT role INTO v_actor_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_actor_role IS NULL OR (v_actor_role <> 'OWNER' AND v_usuario_id <> v_target_user_id) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Voce nao pode remover este participante.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT id, role INTO v_target_member_id, v_target_role FROM space_members
     WHERE space_id = v_space_id AND user_id = v_target_user_id AND revoked_at IS NULL LIMIT 1;

    IF v_target_member_id IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'USUARIO_NAO_ENCONTRADO', 'message', 'Participante nao encontrado neste espaco.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_target_role = 'OWNER' THEN
      SELECT COUNT(*) INTO v_owner_count FROM space_members
       WHERE space_id = v_space_id AND role = 'OWNER' AND revoked_at IS NULL;

      IF v_owner_count <= 1 THEN
        SET p_object_output = JSON_OBJECT(
          'success', FALSE, 'code', 'OPERACAO_INVALIDA', 'message', 'O espaco precisa de pelo menos um proprietario.',
          'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSE
        UPDATE space_members SET revoked_at = CURRENT_TIMESTAMP(3) WHERE id = v_target_member_id;
        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Participante removido.',
          'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      END IF;
    ELSE
      UPDATE space_members SET revoked_at = CURRENT_TIMESTAMP(3) WHERE id = v_target_member_id;
      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Participante removido.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_convite_criar$$

-- pbd_id: convite_criar — POST /spaces/:spaceId/invitations. Só OWNER; sempre papel VIEWER
-- (convite de "ver meu espaço" — diferente do convite de cadastro do admin). Invalida convites
-- pendentes anteriores do mesmo e-mail neste espaço antes de criar um novo.
CREATE PROCEDURE sp_pbd_convite_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_email VARCHAR(190);
  DECLARE v_token_hash CHAR(64);
  DECLARE v_expires_at DATETIME(3);
  DECLARE v_role VARCHAR(20);
  DECLARE v_existing_member CHAR(36);
  DECLARE v_invite_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar convite.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_email = LOWER(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.email'))));
  SET v_token_hash = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.token_hash'));
  SET v_expires_at = CONVERT_TZ(REPLACE(REPLACE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.expires_at')), 'T', ' '), 'Z', ''), '+00:00', @@session.time_zone);

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode convidar.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_email IS NULL OR v_email = '' OR v_token_hash IS NULL OR v_expires_at IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe o e-mail do convidado.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT sm.id INTO v_existing_member
      FROM space_members sm JOIN users u ON u.id = sm.user_id
     WHERE sm.space_id = v_space_id AND sm.revoked_at IS NULL AND u.email = v_email
     LIMIT 1;

    IF v_existing_member IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'EMAIL_JA_CADASTRADO', 'message', 'Este e-mail ja tem acesso a este espaco.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      SET v_invite_id = UUID();

      START TRANSACTION;

      UPDATE invitations SET revoked_at = CURRENT_TIMESTAMP(3)
       WHERE space_id = v_space_id AND email = v_email AND accepted_at IS NULL AND revoked_at IS NULL;

      INSERT INTO invitations (id, space_id, invited_by, email, role, token_hash, expires_at)
        VALUES (v_invite_id, v_space_id, v_usuario_id, v_email, 'VIEWER', v_token_hash, v_expires_at);

      COMMIT;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Convite criado.',
        'data', JSON_OBJECT('invitation_id', v_invite_id, 'email', v_email, 'expires_at', v_expires_at),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_convites_listar$$

-- pbd_id: convites_listar — GET /spaces/:spaceId/invitations. Só OWNER.
CREATE PROCEDURE sp_pbd_convites_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(20);
  DECLARE v_invites JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar convites.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode ver os convites.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', i.id, 'email', i.email, 'role', i.role,
             'status', CASE
               WHEN i.accepted_at IS NOT NULL THEN 'ACCEPTED'
               WHEN i.revoked_at IS NOT NULL THEN 'REVOKED'
               WHEN i.expires_at <= CURRENT_TIMESTAMP(3) THEN 'EXPIRED'
               ELSE 'PENDING'
             END,
             'createdAt', DATE_FORMAT(CONVERT_TZ(i.created_at, @@session.time_zone, '+00:00'), '%Y-%m-%dT%H:%i:%s.000Z')
           )), JSON_ARRAY())
      INTO v_invites
      FROM invitations i
     WHERE i.space_id = v_space_id
     ORDER BY i.created_at DESC;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Convites listados.',
      'data', JSON_OBJECT('invitations', JSON_EXTRACT(v_invites, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_convite_revogar$$

-- pbd_id: convite_revogar — DELETE /spaces/:spaceId/invitations/:id. Só OWNER.
CREATE PROCEDURE sp_pbd_convite_revogar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_invitation_id CHAR(36);
  DECLARE v_role VARCHAR(20);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao revogar convite.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_invitation_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.invitation_id'));

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode revogar convites.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    UPDATE invitations SET revoked_at = CURRENT_TIMESTAMP(3)
     WHERE id = v_invitation_id AND space_id = v_space_id AND accepted_at IS NULL AND revoked_at IS NULL;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Convite revogado.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('auth_senha_hash_obter', 'sp_pbd_auth_senha_hash_obter', 'Devolve o hash da senha atual (uso interno, troca de senha logada).'),
  ('auth_senha_atualizar', 'sp_pbd_auth_senha_atualizar', 'Atualiza a senha e revoga as demais sessoes.'),
  ('espaco_membros_listar', 'sp_pbd_espaco_membros_listar', 'Lista participantes ativos do espaco.'),
  ('espaco_membro_remover', 'sp_pbd_espaco_membro_remover', 'Remove um participante (OWNER ou o proprio saindo).'),
  ('convite_criar', 'sp_pbd_convite_criar', 'Convida um e-mail para visualizar o espaco (papel VIEWER, so OWNER).'),
  ('convites_listar', 'sp_pbd_convites_listar', 'Lista convites de compartilhamento do espaco (so OWNER).'),
  ('convite_revogar', 'sp_pbd_convite_revogar', 'Revoga um convite de compartilhamento pendente (so OWNER).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
