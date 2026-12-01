# Architecture Decisions

## ADR-001: Backend chama apenas stored procedures (PBD)

Toda regra de negócio do MarksFin vive em stored procedures no MariaDB — mesmo padrão adotado
no TeraOdonto. O backend não executa `INSERT`/`UPDATE`/`DELETE` direto nas tabelas de negócio, e
evita `SELECT` direto sempre que a consulta envolve regra (saldo, permissão, agregação). A única
chamada operacional para regra de negócio é:

```sql
CALL sp_sys_execucao_pbd(?, @object_output);
SELECT @object_output AS object_output;
```

Diferente do TeraOdonto (que separa por vários schemas), o MarksFin não é um produto
comercializado — todas as tabelas e procedures ficam num schema único, o próprio banco
`marksfin` já usado pela aplicação. Isso evita overhead de versionamento/GRANTs entre múltiplos
schemas sem necessidade real para o tamanho do projeto.

O primeiro parâmetro é um JSON com pelo menos `sys_id`, `pbd_id` (identifica qual operação
executar), `pbd_versao` e os parâmetros específicos da operação. A procedure escreve o resultado
como JSON em `@object_output`, no formato:

```json
{
  "success": true,
  "code": "SUCCESS",
  "message": "Operação realizada.",
  "data": {},
  "errors": [],
  "meta": {}
}
```

**Por quê:** manter a regra de negócio no banco, não no backend — centralizada, auditável e
protegida mesmo se outro cliente (script, outro serviço) acessar o banco diretamente. O
backend fica fino: valida forma de entrada (Zod), chama o PBD certo, mapeia o envelope de volta
para o formato HTTP do [CONTRATO-API.md](../marksfin-app/CONTRATO-API.md), sem decidir regra.

## ADR-002: Espaço ativo sempre validado pela procedure

O front-end informa `spaceId` na URL, mas o backend nunca confia só nesse valor. Todo PBD que
opera sobre um espaço financeiro recebe `usuario_id` (do usuário autenticado) e `space_id`, e a
própria procedure valida se existe associação ativa em `space_members` antes de ler ou escrever
qualquer coisa. Um `space_id` de outro usuário deve resultar em erro de contrato (ex.:
`SPACE_ACCESS_DENIED`), nunca em dado vazado.

## ADR-003: Sessão validada no banco, não só no cookie

A sessão usa cookie opaco (`HttpOnly`, `Secure`, `SameSite=Lax`) — o backend nunca decodifica um
JWT para saber "quem é o usuário". Cada requisição autenticada chama um PBD de validação de
sessão (hash do token → usuário + espaços), que também checa expiração e revogação direto na
tabela `sessions`. Revogar acesso (troca de senha, remoção de participante) é revogar a sessão no
banco — o efeito é imediato na próxima requisição, sem esperar o cookie expirar.

## ADR-004: Falha explícita para PBD ausente

Enquanto uma procedure funcional não existir para um `pbd_id`, o repository continua chamando o
PBD esperado — nunca simula sucesso no backend. O service retorna erro de contrato
(`PROCEDURE_NOT_IMPLEMENTED` ou equivalente) e a pendência fica registrada em
[backend-backlog.md](./backend-backlog.md). Isso evita que uma tela pareça funcionar com dado
fake enquanto a regra real ainda não foi escrita no banco.

## ADR-005: API atrás do Apache, nunca exposta direto

A API escuta apenas `127.0.0.1` (`HOST=127.0.0.1` em produção) e usa `fastify.register(cors)`
restrito ao domínio da aplicação. A exposição pública é feita por um vhost Apache local, que faz
`ProxyPass /api/v1` para o processo Node gerenciado pelo PM2. Ver
[README.md](./README.md#production-pm2--apache) para o exemplo de vhost e a alocação de porta no
servidor compartilhado com o TeraOdonto.

## ADR-006: Cadastro fechado + painel admin em SPA separada

MarksFin deixa de ter cadastro público. Só um usuário com `users.is_admin = TRUE` cria contas
novas, via convite (`signup_invitations` — tabela e regras diferentes de `invitations`, que dá
acesso somente-leitura a um espaço já existente; aqui o convite cria conta e espaço do zero).
`sp_pbd_auth_cadastrar` exige um `convite_token_hash` válido, cujo e-mail bate exatamente com o
e-mail cadastrado.

A administração roda numa **SPA separada** (`master.marksfin.com.br`, repositório
`marksfin-master`), não numa rota dentro do app principal (`app.marksfin.com.br`). As duas SPAs
chamam a mesma API (`marksfin-api`) — não é um backend novo, só rotas novas sob `/admin`,
protegidas checando `is_admin` (a própria procedure valida isso, nunca só o backend — mesmo
espírito do ADR-002). Ver `0004_admin.sql` e o módulo "Administração" em
[backend-backlog.md](./backend-backlog.md).

**Por quê:** o projeto é pensado desde já pra eventualmente ser compartilhado com amigos, cada
um com conta própria e independente — não como acesso somente-leitura à conta de quem convidou
(isso já existe via `invitations`). Fechar o cadastro e ter um painel de administração evita que
qualquer pessoa com o link do app crie uma conta sozinha.

O primeiro admin não passa pelo fluxo de convite (não existe admin nenhum pra convidar o
primeiro) — nasce por `npm run db:seed-admin`, que lê `ADMIN_NAME`/`ADMIN_EMAIL`/
`ADMIN_PASSWORD` do ambiente e nunca fica versionado.

## ADR-007: Lançamentos viram uma planilha (categoria × mês), sem conta obrigatória

A tela de Lançamentos deixou de ser uma lista/filtro de transações individuais e virou uma
grade editável estilo Excel: linhas são categorias (com uma descrição livre), colunas são
meses, e cada célula é o valor lançado naquela categoria naquele mês — editável clicando,
salvo ao sair da célula ou navegar com as setas do teclado. Decisão do usuário: *"Deixe o
registro das entradas/saídas sempre nessa tabela de excel"* — a lista antiga foi removida do
front, não só escondida.

Isso força `transactions.account_id` a ser opcional (`NULL`): um lançamento criado pela
planilha não pertence a nenhuma conta bancária específica, só à separação `profile` (PF/PJ) —
que por isso também migrou de `accounts` para uma coluna direta em `transactions` (replicada a
partir da conta, para lançamentos "de verdade" continuarem filtráveis por profile sem JOIN).
Uma célula é identificada por `(space_id, category_id, profile, transaction_date)` com
`account_id IS NULL`; defini-la de novo substitui o valor (nunca soma), e um valor vazio/zero
apaga a linha. A descrição da planilha não fica no lançamento — fica em `budget_rows`
(categoria+profile+descrição), pra não precisar reescrever todos os meses quando o texto muda.

Ver `0006_pbd_planilha.sql` e [backend-backlog.md](./backend-backlog.md#planilha-de-lançamentos-substituiu-a-lista-filtro-de-lançamentos-na-tela).

## ADR-008: O app é o fluxo mensal PJ→PF, não um gerenciador financeiro genérico

Decisão de escopo do usuário (2026-11-10): o MarksFin controla despesas mês a mês de exatamente
duas contas, diferente dos apps de gestão financeira de mercado. A PJ recebe (prestação de
serviços), paga as despesas da empresa (imposto, contador, prestadores) e transfere para a PF; a
PF paga as despesas pessoais (IPTU, cartões, água, luz) com o que recebeu.

Consequências no modelo:

- **Transferência é um tipo de categoria** (`categories.type = 'TRANSFER'`), não uma regra. É
  lançada só na planilha PJ e gravada como **um único** `TRANSFER_OUT` com `profile = 'PJ'`; a PF
  lê o mesmo registro como entrada. Isso substitui a regra `MIRROR` (pró-labore → Salário na PF),
  que gravava dois lançamentos e podia dessincronizar. As procedures recusam `TRANSFER` na PF
  (`TRANSFERENCIA_SO_PJ`) e em regras.
- **Saldo acumula mês a mês** por conta: o saldo final de um mês é o inicial do seguinte, desde
  o primeiro lançamento. `sp_pbd_resumo_mensal_obter` calcula tudo (window function sobre o
  grid de meses), e tanto o rodapé da planilha quanto o dashboard usam esse resumo.
- **Imposto automático** continua em `category_links`, só no modo `PERCENTAGE`, e reaplica
  `default_percentage` sozinho — a alíquota é informada uma vez, não a cada lançamento.
- **A tela "Contas" saiu** (contas avulsas com ajuste manual de saldo, usadas só nos gráficos).
  As rotas, PBDs e a tela foram removidas; a tabela `accounts` continua no schema só porque
  `transactions.account_id` aponta para ela (sempre `NULL` nos lançamentos da planilha).

Como as migrações 0005–0010 nunca foram para produção, as procedures removidas e as
redefinições foram editadas direto nesses arquivos em vez de empilhar uma migração nova.

## ADR-009: Lembretes de pagamento gerados no banco, push via OneSignal

Despesas da planilha ganharam dia de vencimento (na linha) e status pago/em aberto (por mês).
Os lembretes ficam numa caixa de entrada (`notifications`) e saem por push.

- **Geração no banco, agendamento no Node.** `sp_pbd_notificacoes_gerar` decide o que lembrar
  (3 dias antes, no dia, e diariamente enquanto atrasada, até 30 dias) e é idempotente pelo
  índice único — pode rodar mais de uma vez no dia sem duplicar. O agendador
  (`src/jobs/paymentReminders.ts`) roda dentro do processo da API: o PM2 tem uma instância só, e
  a checagem a cada 15 min cobre reinícios depois de `REMINDER_HOUR`. A data de "hoje" vem do
  Node no fuso America/Sao_Paulo, porque o servidor do banco não é a fonte de verdade do fuso.
  `npm run reminders:run [--date=AAAA-MM-DD]` roda a rotina na mão.
- **OneSignal em vez de Web Push puro.** Decisão do usuário: gratuito para o volume de um
  usuário, e o mesmo envio serve o PWA hoje e o app Android nativo depois. O backend nunca
  guarda token de dispositivo: o app faz `OneSignal.login(userId)` e o envio mira o alias
  `external_id`. Sem `ONESIGNAL_APP_ID`/`ONESIGNAL_REST_API_KEY` o push é pulado com log, e os
  lembretes continuam na caixa de entrada. Um push por usuário por rodada (vários vencimentos
  viram uma mensagem). `pushed_at` só é marcado quando o OneSignal aceita.
- **Service worker em escopo próprio.** O do OneSignal fica em `/push/onesignal/` para não
  disputar a raiz com o service worker do PWA (vite-plugin-pwa).
- **Histórico nasce pago.** Despesa lançada num mês anterior ao atual entra com `paid_at`
  preenchido, para que preencher meses antigos não gere uma enxurrada de "atrasada".

Para ativar: criar um app Web Push no OneSignal com a URL do site (e "local testing" para
localhost), preencher `ONESIGNAL_APP_ID` e `ONESIGNAL_REST_API_KEY` na API e
`VITE_ONESIGNAL_APP_ID` no app.

## ADR-010: B3 por importação de extratos, não pela API oficial

A B3 oferece APIs da Área do Investidor (Posição, Movimentação, Negociação etc.) em que o
investidor autoriza o repasse dos próprios dados a um terceiro. O acesso é contratado por
instituições e fintechs, com avaliação, tarifação e homologação no B3 for Developers — não é
um caminho para um app pessoal e auto-hospedado como o MarksFin.

O módulo de investimentos usa então duas fontes:

1. **Extratos que o próprio investidor baixa** na Área do Investidor (Negociação, Movimentação,
   Posição) e envia ao MarksFin. A API lê a planilha em memória, normaliza as linhas e chama
   `investimentos_importar`; o arquivo bruto nunca é persistido. Cada linha recebe um
   `source_row_hash`, o que torna a reimportação de períodos sobrepostos segura.
2. **Dados públicos para preços e índices** — `COTAHIST` da B3, Tesouro Transparente, informe
   diário da CVM e SGS do Banco Central — buscados por um processo PM2 separado
   (`marksfin-jobs`), nunca pela API durante uma requisição.

As regras (preço médio, eventos, proventos, rentabilidade) ficam nas procedures, como no ADR-001.
O backend só faz o que o MariaDB não faz bem: ler planilhas e arquivos de texto, baixar arquivos
e agendar.

**Por quê:** os extratos são oficiais, gratuitos e cobrem o mesmo conteúdo da API. Se um dia o
MarksFin tiver CNPJ e contrato com a B3, a API oficial entra como mais uma origem de linhas
para o mesmo `investimentos_importar`, sem mudar o schema. Especificação completa em
[MODULO-INVESTIMENTOS.md](../marksfin-app/MODULO-INVESTIMENTOS.md).
