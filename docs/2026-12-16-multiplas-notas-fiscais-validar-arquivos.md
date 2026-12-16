# Múltiplas Notas Fiscais por Conta (até 10) - botão "Validar Arquivos" e botão "Apagar"

**Data:** 2026-12-16
**Autor:** Documentation Agent
**Status:** Implantado na org AgentForceSDO (00DjV000006OU9ZUAW) em 2026-12-16. Fluxo ponta a ponta ainda NÃO validado manualmente (ver "Status e pendências").

---

## Status e pendências

**Deploy (2026-12-16, AgentForceSDO, 00DjV000006OU9ZUAW):**
- 99 campos novos na Account, permission set `Nota_Fiscal_Data_Access`, classes `N8NFileCalloutQueueable`, `N8NFileCalloutQueueableNfSlotsTest` e `ValidarArquivosControllerTest`, e o LWC `notasFiscaisConta`.
- Testes Apex: 391 testes, sem falhas. Cobertura de `N8NFileCalloutQueueable`: 97,9%.
- O LWC foi reimplantado depois, já com o botão "Apagar" e as correções de mensagens de erro.

**Pendências:**
- O fluxo ponta a ponta ainda NÃO foi validado manualmente: clicar em "Validar Arquivos" com várias NFs e usar o "Apagar" na tela. Os testes Apex passaram, mas não substituem essa validação.
- O usuário precisa adicionar o componente "Notas Fiscais" na Lightning Record Page da Account (Lightning App Builder). A FlexiPage não está no repositório.

---

## Visão geral

### Pedido original
"Hoje já estamos lendo arquivos de nota fiscal. Se por acaso lançarem 10 notas fiscais, não teremos onde armazenarmos esses dados no Salesforce pois não temos campos para isso. É possível, caso seja mais de uma nota fiscal, criarmos um LWC que na medida que for aumentando o número de notas fiscais irmos adicionando novas seções com os campos das Notas fiscais? Teríamos que criar no máximo no objeto Account 10 vezes os campos da nota fiscal, tipo CPF_CNPJ_1__c, CPF_CNPJ_2__c e assim em diante. Cada nova nota fiscal criaremos uma nova sessão e vamos ler e gravar nesses novos campos. Conseguimos providenciar isso. Vamos fazer, por enquanto apenas quando clicarmos no botão Validar Arquivos."

### Pedido complementar (botão Apagar)
"poderia colocar um botão para apagar as notas fiscais? Apagar todas de uma vez? Botão Apagar do lado do refresh?"

### Objetivo de negócio
Antes, apenas uma Nota Fiscal (NF) ficava gravada na Account ("a última vence"). Agora até 10 NFs lidas em um clique de "Validar Arquivos" ficam armazenadas e visíveis, uma seção por NF. O usuário também pode apagar todas de uma vez pela própria tela.

### Resumo
Foram criados 99 campos na Account (11 campos de NF x slots 2..10); o slot 1 continua sendo os 11 campos atuais. O job assíncrono N8NFileCalloutQueueable grava cada NF em um slot, e o LWC `notasFiscaisConta` mostra uma seção por slot preenchido e permite apagar todas as NFs com o botão "Apagar".

---

## Componentes

### Declarativos
| Componente | Descrição |
|---|---|
| 99 campos customizados na Account | 11 bases x slots 2..10 (`<Base>_<n>__c`), mesmo tipo/tamanho do campo atual; label "<label atual> (NF n)" |
| Permission set `Nota_Fiscal_Data_Access` | Os 99 campos adicionados (conferido: 99 entradas; total de 110 com edição), necessário para ver e apagar os dados no LWC |

Bases e tipos (slot 1 = campo atual sem sufixo):

| Base | Tipo | Exemplo slot 2 / slot 10 |
|---|---|---|
| CPF_CNPJ | Text 255 | `CPF_CNPJ_2__c` / `CPF_CNPJ_10__c` |
| Nome_Razao_Social | Text 255 | `Nome_Razao_Social_2__c` / `_10__c` |
| Endereco | Text 255 | `Endereco_2__c` / `_10__c` |
| Municipio | Text 255 | `Municipio_2__c` / `_10__c` |
| Inscricao_Municipal | Text 255 | `Inscricao_Municipal_2__c` / `_10__c` |
| Identificador_Nacional | Text 100 | `Identificador_Nacional_2__c` / `_10__c` |
| Discriminacao_Servicos | Html (Rich Text) 32768, 10 linhas | `Discriminacao_Servicos_2__c` / `_10__c` |
| Valor_Total_Servico | Text 255 | `Valor_Total_Servico_2__c` / `_10__c` |
| Aliquota | Text 255 | `Aliquota_2__c` / `_10__c` |
| Valor_ISS | Text 255 | `Valor_ISS_2__c` / `_10__c` |
| Codigo_Servico | Text 255 | `Codigo_Servico_2__c` / `_10__c` |

11 bases x 9 slots (2..10) = 99 campos. Nenhuma alteração em page layout.

### Código
| Componente | Tipo | Descrição |
|---|---|---|
| `N8NFileCalloutQueueable` | Apex (Queueable) | WorkItem.onDemand, mapa nfSlotsUsed, assignNfSlots, clearNfSlots, NfData.applyToSlot, writeOutcomes |
| `ValidarArquivosController` | Apex | Sem mudança de lógica; usa `enqueueOnDemand` (marca onDemand = true) |
| `N8NFileCalloutQueueableNfSlotsTest` | Teste Apex | Cerca de 36 métodos para slots, encadeamento, limite, limpeza e LGPD |
| `ValidarArquivosControllerTest` | Teste Apex | Reimplantado junto (deploy de 2026-12-16) |
| `lwc/notasFiscaisConta` | LWC | Exibição das NFs (accordion) e botão Apagar; alvo `lightning__RecordPage` da Account, API 65.0, masterLabel "Notas Fiscais" |

---

## Regras de slots

- Slot 1 = os 11 campos atuais; slots 2..10 = `<Base>_<n>__c`. Máximo de 10.
- Cada clique em "Validar Arquivos" limpa os slots 1..10 da Account (os 110 campos, via `clearNfSlots`) no primeiro job do clique, e depois grava as NFs na ordem de processamento: da mais antiga para a mais nova (ordem do controller).
- A 11ª NF do clique não é gravada. O item mantém `N8N_Response__c = 'Nota fiscal'` e o status `OK - NF; not stored: limit of 10` (sem valores).
- Resultados 'não', 'sim', 'RG' e ERROR não consomem slot.
- Itens vindos dos triggers (`enqueue`, onDemand = false) mantêm o comportamento antigo: a última NF do job vence e vai para o slot 1; nunca limpam slots.
- Clique sem nenhuma NF também limpa os slots (a Account fica sem NFs).
- Valor null de um campo não sobrescreve o campo do slot (mesma regra do applyTo atual).

## Encadeamento de jobs

Cada job processa até 10 itens (MAX_ITEMS_PER_JOB) e encadeia o restante em `chainRemaining`. O estado `Map<Id, Integer> nfSlotsUsed` (Account Id para o último slot usado no clique) é reservado em `assignNfSlots` antes do encadeamento e passado ao próximo job:

- Chave ausente: primeiro job do clique para aquela Account, então os slots 1..10 são limpos no mesmo DML (valor 0 marca "já limpo").
- Chave presente: job encadeado, não limpa de novo e continua do slot seguinte.
- Acima de 10 o contador continua crescendo, para que as NFs seguintes também sejam reconhecidas como excedentes.
- Continua 1 DML por job (AccountResultWriter, without sharing).

```
Clique "Validar Arquivos"
  -> ValidarArquivosController (até 50 itens, do mais antigo ao mais novo)
  -> enqueueOnDemand (onDemand = true)
  -> Job 1: callouts -> assignNfSlots (limpa 1..10, reserva slots) -> writeOutcomes (1 DML)
  -> chainRemaining(nfSlotsUsed) -> Job 2: continua no slot seguinte, sem limpar
  -> Account com NFs nos slots 1..N
  -> LWC notasFiscaisConta (após atualizar a página)
```

## LWC notasFiscaisConta

### Exibição
- Lê os 110 campos via `getRecord` com `optionalFields` (campos sem FLS são ignorados) e labels do slot 1 via `getObjectInfo`.
- Uma seção de accordion "Nota Fiscal n" por slot com pelo menos um campo preenchido; slots vazios não aparecem. Sem NFs: "Nenhuma nota fiscal lida." Título do card mostra a quantidade.
- Discriminação de serviços com `lightning-formatted-rich-text`.
- Botão de atualizar (`notifyRecordUpdateAvailable`).
- O tratamento de erros do componente ignora com segurança formatos de erro inesperados.
- Como usar: adicionar o componente "Notas Fiscais" na Lightning Record Page da Account pelo Lightning App Builder (a FlexiPage não está no repositório; passo pendente do usuário). Como o job é assíncrono, atualizar a página (ou o botão do componente) depois de alguns instantes.

### Botão "Apagar"
Apaga todas as NFs da Account de uma vez, sem Apex.

- **Posição e aparência:** no `slot="actions"` do card, ao lado (à direita) do botão de atualizar. `lightning-button` com label "Apagar", `variant="destructive-text"` (vermelho) e ícone de lixeira `utility:delete`; title "Apagar todas as notas fiscais".
- **Confirmação:** `LightningConfirm` (`lightning/confirm`), tema `warning`, título "Apagar notas fiscais". Mensagem: "Todas as notas fiscais desta conta (N) serão apagadas. Esta ação não pode ser desfeita. Se houver uma validação de arquivos em andamento, novas notas podem aparecer depois. Deseja continuar?" (N = quantidade de notas exibidas). Cancelar ou fechar o diálogo não faz nada. Os rótulos dos botões do diálogo são os padrão da plataforma (OK/Cancelar).
- **Gravação:** um único `updateRecord` (LDS) com `Id` e os 110 campos de NF (11 bases x slots 1..10) com `null`. Tudo ou nada: se qualquer campo falhar, nada é apagado. Não há Apex. Os 110 nomes vêm do mesmo laço usado na leitura (`CAMPOS_NF_API`), sem lista duplicada.
- **Campos preservados:** nenhum campo `N8N_*` (`N8N_Response__c`, `N8N_Last_File_Status__c` etc.) nem outros campos extraídos (CNH, RG etc.) são alterados.
- **Atualização da tela:** o `updateRecord` atualiza o cache do LDS; o `@wire(getRecord)` reemite, a lista de notas fica vazia e aparece "Nenhuma nota fiscal lida." Não precisa de refresh manual. Enquanto apaga, um `lightning-spinner` ("Apagando") cobre o corpo do card.
- **Estados desabilitados** (o botão fica visível, porém desabilitado), quando:
  - não há notas (`!hasNotas`);
  - o componente está carregando (`isLoading`);
  - uma exclusão está em andamento (`isDeleting`);
  - uma atualização está em andamento (`isRefreshing`);
  - o usuário não pode editar Account (`objectInfo.updateable` diferente de true; falso até o `getObjectInfo` responder).
  O botão Atualizar também fica desabilitado enquanto apaga (`refreshDisabled`).
- **Toasts:**
  - Sucesso: "Notas fiscais apagadas." (variant success).
  - Erro: título "Não foi possível apagar as notas fiscais." (variant error) com a mensagem conforme a tabela abaixo.

| Situação do erro | Mensagem do toast |
|---|---|
| Falta de permissão de campo (FLS): códigos `INVALID_FIELD`, `INVALID_FIELD_FOR_INSERT_UPDATE` (ou texto `invalid_field`) | "Você não tem permissão para editar todos os campos de Nota Fiscal. Peça o permission set Nota_Fiscal_Data_Access ao administrador." (cita o permission set) |
| Falta de acesso ao registro: `INSUFFICIENT_ACCESS`, `INSUFFICIENT_ACCESS_OR_READONLY`, `INSUFFICIENT_ACCESS_ON_CROSS_REFERENCE_ENTITY` (ou texto "insufficient access") | "Você não tem permissão para editar esta conta. Verifique seu acesso ao registro com o administrador (compartilhamento ou registro somente leitura)." (NÃO cita o permission set, pois o problema não é de FLS) |
| Regra de validação ou outro erro de gravação | O texto da própria regra/erro, vindo de `body.output.errors` e `body.output.fieldErrors` (inclusive os erros por campo), sem repetir mensagens iguais; senão `body.message`, `error.message` ou "Erro inesperado ao apagar as notas fiscais." |

A falta de FLS tem prioridade sobre a falta de acesso ao registro. Erros de validação (ex.: `FIELD_CUSTOM_VALIDATION_EXCEPTION`) não são tratados como permissão. Os toasts usam apenas o texto de mensagem da plataforma, nunca os valores de NF.

### Riscos e limitações do botão Apagar
- **Job de "Validar Arquivos" em andamento:** o job grava somente os campos que ele toca. Se o usuário apagar antes do primeiro job do clique, esse job limpa e grava de novo (as NFs reaparecem). Se apagar entre jobs encadeados, os jobs seguintes continuam o contador e gravam nos slots seguintes, podendo deixar lacunas (ex.: só "Nota Fiscal 4" e "Nota Fiscal 5" na tela). Mitigação: o aviso no texto da confirmação. Não há bloqueio por job em andamento (exigiria Apex e bloquearia por qualquer job da org).
- **`UNABLE_TO_LOCK_ROW`:** update concorrente na mesma Account pode causar esse erro; é raro e cai no toast de erro.
- **`N8N_Response__c`:** não é alterado, portanto pode continuar 'Nota fiscal' sem nenhuma NF gravada (inconsistência cosmética aceita).
- **Regras da org:** regras de validação ou automações em Account que existam só na org podem bloquear o update; nesse caso o texto da regra aparece no toast.
- Sem testes Jest (não solicitado).

## LGPD

Valores de NF nunca vão para `System.debug`, `N8N_Last_File_Status__c`, `N8N_Response__c` ou mensagens de exceção; o status de limite não contém valores. O LWC exibe respeitando FLS e as mensagens/toasts do Apagar não incluem valores de NF.

## Testes

- Deploy de 2026-12-16 na AgentForceSDO: 391 testes, sem falhas; cobertura de `N8NFileCalloutQueueable` 97,9%.
- `N8NFileCalloutQueueableNfSlotsTest` (cerca de 36 métodos) cobre: 3 NFs intercaladas nos slots 1..3, NF única, resultados não-NF sem consumir slot, várias Accounts com contadores próprios, encadeamento e contador, limite da 11ª NF, slot 10, NF parcial (null não sobrescreve), `enqueue` sem onDemand, `enqueueOnDemand` com entradas nulas/vazias, itens de trigger (última vence, slot 1), limpeza (clique com menos NFs, sem NF, job encadeado, só Accounts do clique) e privacidade (status sem valores).
- O LWC (incluindo o botão Apagar) não tem testes automatizados; não há Apex novo para o Apagar.
- Validação manual ponta a ponta (Validar Arquivos com várias NFs e Apagar na tela): pendente.

## Segurança

Service classes `with sharing`; gravação final pelo AccountResultWriter (without sharing, SYSTEM_MODE); leitura nos controllers com `WITH USER_MODE`. O LWC respeita FLS e CRUD: o Apagar usa `updateRecord` (LDS), sujeito a edição dos 110 campos (permission set `Nota_Fiscal_Data_Access`, que concede edição em todos) e à permissão de editar o registro da Account.

## Observações

- Falha de DML no primeiro job pode deixar slots antigos (a limpeza e a gravação estão no mesmo DML do job).
- Mudança de semântica: a NF 1 (campos atuais) agora é a mais antiga do clique, antes era a mais nova.
- NF só é reconhecida com `tipo_documento = 'nota_fiscal'`; hoje isso ocorre no caminho OpenAI. No caminho N8N exige mudança no workflow externo.
- Verificar limites da Account (campos customizados e long/rich text: 10 x 32.768 caracteres).
- Melhorias futuras: atualização automática do LWC (polling/Platform Event), testes Jest, incluir campos no page layout, modal próprio com botões "Apagar"/"Cancelar", bloqueio do Apagar com job em andamento.

## Arquivos

| Tipo | Caminho |
|---|---|
| Campos | `force-app/main/default/objects/Account/fields/` |
| Permission set | `force-app/main/default/permissionsets/Nota_Fiscal_Data_Access.permissionset-meta.xml` |
| Apex | `force-app/main/default/classes/N8NFileCalloutQueueable.cls`, `N8NFileCalloutQueueableNfSlotsTest.cls`, `ValidarArquivosControllerTest.cls` |
| LWC | `force-app/main/default/lwc/notasFiscaisConta/` |
| Design do Apagar | `agent-output/design-requirements-apagar-notas-fiscais.md` |

## Histórico

| Data | Autor | Mudança |
|---|---|---|
| 2026-12-16 | Documentation Agent | Criação inicial |
| 2026-12-16 | Documentation Agent | Deploy na AgentForceSDO, resultados de testes, botão Apagar, mensagens de erro e pendências |
