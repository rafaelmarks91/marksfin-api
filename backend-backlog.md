# Backend Backlog — PBD pendentes

Lista de `pbd_id` previstos para o MVP, na ordem do [BACKLOG-MVP.md](../marksfin-app/BACKLOG-MVP.md),
cada um mapeado para o endpoint do [CONTRATO-API.md](../marksfin-app/CONTRATO-API.md) que vai
chamá-lo via `sp_sys_execucao_pbd`. Os marcados com `[x]` já têm procedure escrita e validada
contra o banco (`ativo=1` em `sys_pbd_ctrl`); o resto fica `missing-functional-procedure` até ser
escrito — ver [ADR-004](./architecture-decisions.md#adr-004-falha-explícita-para-pbd-ausente).

Schema único `marksfin` (sem separação por domínio — projeto não comercializado, ver ADR-001).
Cada `pbd_id` vira uma procedure própria seguindo o padrão de nome `sp_pbd_<pbd_id>`, registrada
em `sys_pbd_ctrl` para o executor encontrar.

## P0 — Autenticação ✅ escrito em `0003_pbd_auth.sql`

- [x] `auth_cadastrar` — `POST /auth/register`. Cria usuário (senha com Argon2id, hash feito no
  backend antes de chamar o PBD) e o espaço financeiro inicial na mesma transação.
- [x] `auth_login` — `POST /auth/login`. Localiza usuário ativo por e-mail normalizado; devolve
  hash de senha para verificação Argon2id no backend (mesmo padrão do TeraOdonto) e a lista de
  espaços. Única procedure que devolve `password_hash` — o backend descarta logo após verificar.
- [x] `sessao_criar` (infra, não estava no backlog original) — cria a sessão depois que o backend
  confirma a senha com Argon2id. Chamada separada de `auth_login` de propósito: login só
  autentica, quem decide se cria sessão é o backend.
- [x] `sessao_validar` (infra, não estava no backlog original) — middleware de autenticação
  genérico, usado por toda rota protegida (não só `/auth/me`). Recebe `token_hash`, nunca o
  cookie.
- [x] `auth_logout` — `POST /auth/logout`. Revoga a sessão pelo hash do token. Sempre retorna
  sucesso (idempotente — não revela se o token era válido).
- [x] `auth_me` — `GET /auth/me`. Usuário atual (sem `password_hash`) e espaços disponíveis.
- [x] `auth_esqueci_senha` — `POST /auth/forgot-password`. Gera token de recuperação (hash
  salvo) e invalida tokens anteriores não usados do mesmo usuário. Resposta é idêntica exista ou
  não o e-mail — `data.deve_enviar_email`/`data.user_id`/`data.nome` são só para a fila de
  e-mail do backend, nunca aparecem na resposta HTTP (`204` sempre).
- [x] `auth_redefinir_senha` — `POST /auth/reset-password`. Valida token (expiração + uso único),
  atualiza senha e revoga todas as sessões ativas do usuário, tudo numa transação.

**Contratos que o backend precisa respeitar ao chamar essas procedures** (achados testando
contra o servidor de verdade, não só lidos na documentação):

- **Datas**: passe `expires_at` como `Date.toISOString()` (ISO 8601, ex.:
  `2026-09-29T11:48:43.362Z`) — a procedure remove o `T`/`Z` antes de converter. Não formate a
  mão nem mande no formato `YYYY-MM-DD HH:MM:SS` do MariaDB.
- **`ip_hash`**: nunca mande o IP cru nem um hash simples (`SHA-256(ip)` sozinho é reversível por
  força bruta — o espaço de IPv4 é pequeno). Calcule `HMAC-SHA256(SESSION_SECRET, ip)` no
  backend antes de chamar `sessao_criar`.
- **`token_hash`**: sempre `SHA-256` do token bruto gerado com `crypto.randomBytes` (mínimo 32
  bytes). O token bruto nunca é persistido — só existe em memória no backend (pro cookie) ou no
  corpo do e-mail (pro link de recuperação).
- **`password_hash`**: sempre Argon2id, calculado no backend antes de qualquer chamada de PBD.
  MariaDB não tem Argon2 nativo, então isso nunca pode acontecer dentro de uma procedure.

## P0 — Espaços e autorização

- [x] `espacos_listar` — `GET /spaces`. Espaços do usuário autenticado. Escrito em
  `0005_pbd_financeiro.sql`, rota em `src/modules/spaces/spaces.routes.ts`.
- `espaco_obter` — `GET /spaces/:spaceId`. Falha se o usuário não for membro ativo.
- `espaco_atualizar` — `PATCH /spaces/:spaceId`. Só `OWNER`.
- [x] `espaco_membros_listar` / `espaco_membro_remover` — `GET/DELETE /spaces/:spaceId/members`,
  escritas em `0009_pbd_perfil_compartilhamento.sql`. `OWNER` remove qualquer um, ou o próprio
  membro sai sozinho; nunca remove o último `OWNER` (bloqueado com `OPERACAO_INVALIDA`).

## P0 — Compartilhamento (tela única "Perfil e segurança")

- [x] `convite_criar` / `convites_listar` / `convite_revogar` —
  `POST/GET /spaces/:spaceId/invitations`, `DELETE .../invitations/:id`. Só `OWNER`; sempre
  papel `VIEWER` (convite de "ver meu espaço" — diferente do `signup_invitations` do admin, que
  cria conta nova). Token aleatório, só o hash é persistido; convites pendentes anteriores do
  mesmo e-mail são revogados ao criar um novo.
- [x] `auth_senha_hash_obter` / `auth_senha_atualizar` — troca de senha logada
  (`POST /auth/change-password`), verifica a senha atual com Argon2id no backend antes de
  trocar; revoga as demais sessões, mantém a atual (diferente de `auth_redefinir_senha`, que é
  o fluxo de "esqueci a senha" e revoga todas).
- `convite_obter_por_token` — `GET /invitations/:token`. Público; valida expiração/uso. Ainda
  não escrito — falta a tela de aceite de convite no front (fora do escopo da tela de perfil).
- `convite_aceitar` — `POST /invitations/:token/accept`. Idem; confirma que o e-mail
  autenticado corresponde ao destinatário antes de criar o `space_member`.

## P0 — Financeiro

Só existem duas contas fixas, PJ e PF (o `profile` dos lançamentos) — ver
[ADR-008](./architecture-decisions.md#adr-008-o-app-é-o-fluxo-mensal-pjpf-não-um-gerenciador-financeiro-genérico).
As PBDs de contas avulsas (`contas_listar`, `conta_criar`, `conta_ajustar_saldo`,
`planilha_saldo_obter`) e de lançamentos por conta (`lancamentos_listar`, `lancamento_criar`)
foram removidas junto com a tela "Contas".

- [x] `categorias_listar` / `categoria_criar` — `/spaces/:spaceId/categories`, mesma migração e
  roteadas em `src/modules/categories/categories.routes.ts`. Tipos `INCOME`, `EXPENSE` e
  `TRANSFER` (transferência PJ→PF). Nome único por espaço+tipo entre ativas. Faltam
  `categoria_obter` / `categoria_atualizar` / `categoria_arquivar`.

### Planilha de lançamentos (substituiu a lista/filtro de lançamentos na tela)

Decisão de produto: a tela de Lançamentos virou uma grade estilo Excel (categoria × mês, uma
célula = um lançamento sem conta específica, só PF/PJ). Ver `0006_pbd_planilha.sql` e ADR novo
em [architecture-decisions.md](./architecture-decisions.md).

- [x] `planilha_linhas_listar` / `planilha_linha_criar` / `planilha_linha_atualizar` —
  `GET/POST /spaces/:spaceId/budget-rows`, `PATCH /spaces/:spaceId/budget-rows/:rowId`. Uma
  linha por categoria+profile (`budget_rows`), com descrição livre.
- [x] `planilha_valores_listar` / `planilha_valor_definir` —
  `GET/PUT /spaces/:spaceId/budget-entries`. Cada célula é um lançamento com `account_id NULL`;
  definir de novo substitui o valor (nunca soma), e `amount` nulo/zero limpa a célula.

### Regras entre categorias (imposto automático)

Ex.: receita da PJ gera Imposto na própria PJ no mês seguinte, como % do valor. A alíquota é
informada uma vez (na regra ou no primeiro lançamento) e reaplicada sozinha. O antigo modo
`MIRROR` (pró-labore → Salário na PF) foi substituído pela categoria `TRANSFER`. Ver
`0007_pbd_regras_categoria.sql`.

- [x] `categoria_links_listar` / `categoria_link_criar` / `categoria_link_remover` —
  `GET/POST /spaces/:spaceId/category-links`, `DELETE .../category-links/:id`. Uma regra por
  categoria+profile de origem.
- [x] `planilha_valor_definir` (redefinida) — depois de salvar/limpar a célula de origem,
  aplica a regra encontrada (se houver): cria/atualiza/remove o lançamento derivado
  (`transactions.source_transaction_id`), garantindo que a linha de destino exista em
  `budget_rows`. Nunca dispara em cadeia (só a escrita direta consulta `category_links`).

### Fluxo mensal PJ→PF

- [x] `resumo_mensal_obter` — `GET /spaces/:spaceId/monthly-summary?from=&to=` (1 a 36 meses),
  em `0010_pbd_dashboard.sql`. Por mês e por conta: saldo inicial, receitas, despesas,
  transferência, resultado e saldo final, acumulando desde o primeiro lançamento.
- [x] `dashboard_obter` — `GET /spaces/:spaceId/dashboard?month=`. Despesas do mês por
  categoria, separadas por conta. Totais e saldos vêm do resumo mensal.

### Vencimentos e lembretes de pagamento

Ver [ADR-009](./architecture-decisions.md#adr-009-lembretes-de-pagamento-gerados-no-banco-push-via-onesignal)
e `0012_pbd_notificacoes.sql`.

- [x] `planilha_linha_atualizar` (parcial) — `dueDay` (1–31, só despesas) além da descrição.
- [x] `planilha_pagamento_definir` — `PUT /spaces/:spaceId/budget-entries/payment`.
- [x] `notificacoes_gerar` / `notificacoes_marcar_enviadas` — agendador da API (sem rota).
- [x] `notificacoes_listar` / `notificacoes_marcar_lidas` — `GET /notifications`,
  `POST /notifications/:id/read`, `POST /notifications/read-all`.

### Lançamentos recorrentes (mês limite)

`0013_pbd_recorrencia.sql` (colunas em `0006_pbd_planilha.sql`; `recurrence_generated` em
`transactions`). Substituiu o modelo antigo (agendador copiando mês a mês).

- [x] `planilha_lancamento_criar` — `POST /budget-entries`: linha (criada se faltar) + valor do
  mês + recorrência até `recurringUntil`, replicada na hora.
- [x] `planilha_linha_atualizar` — `recurring`/`recurringUntil`; mudar replica/recolhe já.
- [x] `recorrencias_gerar` — interno: replica o valor-base até o limite e remove cópias em
  aberto fora do período. Valor digitado e despesa paga nunca são tocados.
- [x] Exclusão: `categoria_excluir` e `planilha_linha_excluir` (`0014_pbd_editar_excluir.sql`).

- `relatorio_categorias` — `GET /spaces/:spaceId/reports/categories?from=&to=`.
- `lancamentos_exportar_csv` — `GET /spaces/:spaceId/export.csv?from=&to=`. Só `OWNER`; a
  procedure devolve os dados, o backend monta o CSV.

## P1 / P2 (depois do MVP central)

- `lancamento_duplicar` — duplicar lançamento (P1).
- Importação CSV/OFX (P1) — ainda sem PBD definido; entra quando o parsing for desenhado.
- Papel `EDITOR` (P2) — precisa de PBDs de escrita para convidado, hoje só `VIEWER` existe.
