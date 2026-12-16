/**
 * @description Sends one Account file, classic attachment or classic note at a time to the
 *              reading service selected in Leitura_Arquivo_Config__mdt (see LeituraArquivoConfig),
 *              then records the reply on the parent Account (N8N_Response__c /
 *              N8N_Last_File_Status__c and the CNH fields). Two paths, resolved ONCE per job in
 *              execute() (a chained job reads the metadata again):
 *              - N8N    : POST to the N8N webhook (Named Credential N8N_Webhook), Base64 inside JSON
 *                         (contract below, unchanged).
 *              - OPENAI : POST to the OpenAI Responses API (Named Credential OpenAI_API, path
 *                         /responses; the API key lives only in External Credential OpenAI_EC).
 *                         Only PDF (input_file) and images png/jpg/jpeg/webp/gif (input_image) are
 *                         sent; any other type (classic Notes .txt included) is an ERROR without a
 *                         callout (the "Validar Arquivos" button already skips these items; this
 *                         check stays as a defence). Maximum size on this path is 2 MB
 *                         (OPENAI_MAX_FILE_BYTES; N8N keeps 3 MB): larger content is an ERROR
 *                         "File too large" without reading the body. The request asks for a strict
 *                         json_schema 'documento' (the 10 CNH keys at the top level - e_cnh plus the
 *                         9 data keys, cat_hab and nacionalidade included - plus
 *                         tipo_documento = cnh | nota_fiscal | rg | outro, the nota_fiscal object with
 *                         the 11 NFS-e keys and the rg object with the 5 RG keys: 13 top-level keys),
 *                         store = false, and the reply goes through the SAME parseResponse rules,
 *                         except that no response-body excerpt is ever shown. Every detail of this
 *                         path starts with "OpenAI: ".
 *              Automatic sending (enqueue, used by the triggers) happens only on the N8N path; when
 *              Rest Open AI is the active path, enqueue() sends nothing and only the "Validar
 *              Arquivos" button (enqueueOnDemand) processes files. In tests without an override the
 *              path is always N8N.
 *              Each execution processes SEVERAL work items in a loop and chains a new job for
 *              the rest as soon as one of the per-job budgets is reached (items, heap, callouts,
 *              cumulative callout time). This keeps the number of chained jobs low, which matters
 *              in orgs with a short Queueable chain depth (Developer Edition: 5).
 *              All callouts of a job run first; the Account results are written in ONE DML at
 *              the end (a callout is not allowed after uncommitted DML in the same transaction).
 *              Items that cannot be chained are never dropped silently: their Account gets
 *              N8N_Response__c = 'ERROR' and a "Not sent: queue limit" status.
 *
 *              Request body : {"fileName": "...", "fileExtension": "...", "fileBody": "<base64>",
 *                              "accountId": "<18-character Account Id>"} (accountId omitted when null)
 *              Accepted replies (2xx):
 *              1. Legacy object: {"response": "sim"} or {"response": "não"} (no CNH field touched).
 *              2. n8n "Respond to Webhook" reply (array with one object, Responses-API style):
 *                 [{"output":[{"type":"message","content":[{"type":"output_text","text":<data>}]}]}]
 *                 where <data> is a JSON object, or a string with JSON (optionally inside ```json
 *                 fences), e.g. (fictitious values only):
 *                 {"e_cnh":true,"nome":"FULANO DE TAL","cpf":"111.444.777-35",
 *                  "filiacao":["CICLANO DE TAL","BELTRANA DE TAL"],"numero_registro":"00000000000",
 *                  "validade":"14/03/2029","data_emissao":"14/03/2019","doc_identidade":"000000000 XXX UF",
 *                  "cat_hab":"AB","nacionalidade":"BRASILEIRA"}
 *                 The top-level 'nacionalidade' is the CNH one (Account.Nacionalidade__c); the one
 *                 inside the rg object is the RG one (Account.Nacionalidade_rg__c).
 *              3. The data object itself (e_cnh at the top level).
 *              Precedence: CNH > NF > RG > não.
 *              e_cnh true -> 'sim', CNH__c = true and the CNH fields are written (nota_fiscal and rg
 *              ignored).
 *              e_cnh false:
 *                - tipo_documento = 'nota_fiscal' and nota_fiscal is an object -> 'Nota fiscal' and
 *                  the 11 Nota fiscal fields are written (never CNH__c nor a CNH / RG field; rg
 *                  ignored); when no NF value could be read -> 'ERROR' "Unrecognized response: NF
 *                  data not found";
 *                - tipo_documento = 'rg' and rg is an object -> 'RG' and the 7 fields of the
 *                  "Carteira de identidade" section are written (Carteira_de_identidade__c = true,
 *                  Tipo_Documento__c = 'RG' and the 5 values read; never a CNH / NF field;
 *                  nota_fiscal ignored); when no RG value could be read -> 'ERROR'
 *                  "Unrecognized response: RG data not found" and nothing is written;
 *                - tipo_documento present with any other value -> 'não', "OK - not a CNH or NF";
 *                - no tipo_documento (legacy / current n8n shape) -> 'não', "OK - not a CNH".
 *              The current n8n reply has no tipo_documento, so the N8N path is unchanged; an RG is
 *              only read when the reply carries tipo_documento 'rg' and the rg object.
 *              Nota fiscal SLOTS (button only): items sent by enqueueOnDemand ("Validar Arquivos",
 *              WorkItem.onDemand = true) write EVERY 'Nota fiscal' of the click, in processing
 *              order, into numbered slots of the Account: slot 1 = the 11 current fields
 *              (CPF_CNPJ__c ... Codigo_Servico__c), slot n (2..MAX_NF_SLOTS = 10) = <Field>_<n>__c
 *              (e.g. CPF_CNPJ_2__c). The slot counter per Account starts at 1 on every click and
 *              travels to the chained job, so job 2 continues after the last slot used by job 1.
 *              'não', 'sim', 'RG' and ERROR results never consume a slot. From the 11th NF of the
 *              click on, no value is written: N8N_Response__c stays 'Nota fiscal' and the detail is
 *              DETAIL_NF_NOT_STORED_LIMIT (no values).
 *              Slot CLEARING (button only): in the FIRST job of a click that processes button items
 *              of an Account (its key is not yet in the click counter), the 11 fields of slots
 *              1..MAX_NF_SLOTS are set to null BEFORE the NFs of that job are written, in the same
 *              Account DML, so the Account shows only the NFs of the last click (a reused slot never
 *              mixes old and new fields). This also happens when the click has no NF at all (e.g.
 *              only RG / CNH / 'não' / ERROR files): the result of that click is "no NF". Chained
 *              jobs of the same click never clear again (the key is already in the counter, even
 *              with value 0), so the NFs written by the previous job are kept. Trigger items never
 *              clear anything.
 *              Items sent by enqueue (triggers) keep the single-slot rule: the last 'Nota fiscal'
 *              of the job is written into slot 1.
 *              A 'não' NEVER changes CNH__c nor any CNH / NF / RG field (an Account whose CNH was
 *              already read keeps it); only N8N_Response__c and the status are written.
 *              Anything else -> 'ERROR' with a reason. A CNH reply never writes an NF or RG field.
 *              PRIVACY (LGPD): CNH / NF / RG values are written ONLY to their Account fields. They never
 *              reach System.debug, N8N_Last_File_Status__c, N8N_Response__c or exception messages
 *              (details carry JSON key NAMES only, and body excerpts go through a redaction guard).
 *              Request bodies (Base64, prompt) and raw replies are never logged, on both paths.
 *              A JSON reply without CNH data gets "; keys: <names>" (shape diagnostic, see
 *              describeKeys): key names only, never a value.
 * @group N8N Integration
 */
public with sharing class N8NFileCalloutQueueable implements Queueable, Database.AllowsCallouts {

    /** @description Default maximum content size (bytes). Kept for reference and as the default of maxFileSizeBytes. */
    @TestVisible
    static final Integer MAX_FILE_SIZE_BYTES = 3000000;

    /** @description Effective maximum content size (bytes). Larger content is not sent. Tests may lower it. */
    @TestVisible
    static Integer maxFileSizeBytes = MAX_FILE_SIZE_BYTES;

    /**
     * @description Default maximum content size (bytes) on the OpenAI path: 2 MB. The Base64 data
     *              URL (+33%) and the JSON request must stay well inside the 6 MB async callout
     *              request limit and the 12 MB async heap. The N8N path keeps MAX_FILE_SIZE_BYTES.
     */
    @TestVisible
    static final Integer OPENAI_MAX_FILE_BYTES = 2 * 1024 * 1024;

    /**
     * @description Effective maximum content size (bytes) on the OpenAI path. The OpenAI path uses
     *              the SMALLER of this value and maxFileSizeBytes. Tests may lower it.
     */
    @TestVisible
    static Integer openAiMaxFileSizeBytes = OPENAI_MAX_FILE_BYTES;

    /** @description Default maximum number of work items processed by one job. */
    @TestVisible
    static final Integer MAX_ITEMS_PER_JOB = 10;

    /** @description Default heap (bytes) above which the job stops and chains the rest. */
    @TestVisible
    static final Integer MAX_HEAP_BYTES_PER_JOB = 4000000;

    /** @description Default number of callouts after which the job stops and chains the rest. */
    @TestVisible
    static final Integer MAX_CALLOUTS_PER_JOB = 10;

    /** @description Effective item cap per job. Tests may lower it. */
    @TestVisible
    static Integer maxItemsPerJob = MAX_ITEMS_PER_JOB;

    /** @description Effective heap threshold per job. Tests may lower it. */
    @TestVisible
    static Integer maxHeapBytesPerJob = MAX_HEAP_BYTES_PER_JOB;

    /** @description Effective callout cap per job. Tests may lower it. */
    @TestVisible
    static Integer maxCalloutsPerJob = MAX_CALLOUTS_PER_JOB;

    /**
     * @description Test-only switch: when true, enqueue() and the chaining step behave as if
     *              System.enqueueJob had thrown (chain depth / limit), so the failure paths can
     *              be covered. Ignored outside tests.
     */
    @TestVisible
    static Boolean simulateEnqueueFailure = false;

    @TestVisible
    static final String NAMED_CREDENTIAL_ENDPOINT = 'callout:N8N_Webhook';

    // ---- OpenAI path (Responses API). The API key is NEVER in code: External Credential OpenAI_EC.
    /** @description Endpoint of the OpenAI Responses API through Named Credential OpenAI_API. */
    @TestVisible
    static final String OPENAI_ENDPOINT = 'callout:OpenAI_API/responses';

    /** @description OpenAI model (must accept PDF/image input and strict json_schema output). */
    @TestVisible
    static final String OPENAI_MODEL = 'gpt-4.1-mini';

    /** @description Prefix of every detail written by the OpenAI path. */
    @TestVisible
    static final String OPENAI_DETAIL_PREFIX = 'OpenAI: ';

    /** @description Detail for a file type the OpenAI path does not send (no callout). */
    @TestVisible
    static final String DETAIL_UNSUPPORTED_FILE_TYPE = 'unsupported file type';

    /** @description Name of the json_schema in the OpenAI request. */
    @TestVisible
    static final String OPENAI_SCHEMA_NAME = 'documento';

    /** @description User text sent next to the document. */
    @TestVisible
    static final String OPENAI_USER_TEXT = 'Leia o documento anexado.';

    /** @description Generic file name sent to OpenAI (the real title is not needed and is not sent). */
    private static final String OPENAI_FILE_NAME = 'documento';

    private static final String OPENAI_PDF_EXTENSION = 'pdf';
    private static final String OPENAI_PDF_MIME = 'application/pdf';

    /** @description Supported image extensions (lower case) and the MIME type sent in the data URL. */
    private static final Map<String, String> OPENAI_IMAGE_MIME_BY_EXTENSION = new Map<String, String>{
        'png' => 'image/png',
        'jpg' => 'image/jpeg',
        'jpeg' => 'image/jpeg',
        'webp' => 'image/webp',
        'gif' => 'image/gif'
    };

    @TestVisible
    static final Integer CALLOUT_TIMEOUT_MS = 120000;

    /** @description Platform cap on cumulative callout time per transaction (ms). */
    @TestVisible
    static final Integer TRANSACTION_CALLOUT_BUDGET_MS = 120000;

    /** @description Minimum callout time left (ms) required to start another item in this job. */
    @TestVisible
    static final Integer MIN_CALLOUT_TIME_LEFT_MS = 20000;

    @TestVisible
    static final String RESPONSE_SIM = 'sim';

    @TestVisible
    static final String RESPONSE_NAO = 'não';

    @TestVisible
    static final String RESPONSE_ERROR = 'ERROR';

    /**
     * @description N8N_Response__c value for a Nota Fiscal read with at least one value. Must match
     *              EXACTLY the API name of the value in the restricted picklist.
     */
    @TestVisible
    static final String RESPONSE_NOTA_FISCAL = 'Nota fiscal';

    /**
     * @description N8N_Response__c value for an RG (Carteira de identidade) read with at least one
     *              value. Must match EXACTLY the API name of the value in the restricted picklist.
     */
    @TestVisible
    static final String RESPONSE_RG = 'RG';

    @TestVisible
    static final String DETAIL_OK = 'OK';

    @TestVisible
    static final String DETAIL_FILE_TOO_LARGE = 'File too large';

    @TestVisible
    static final String DETAIL_NOT_SENT_QUEUE_LIMIT = 'Not sent: queue limit';

    private static final String RESPONSE_KEY = 'response';
    private static final String NOTE_EXTENSION = 'txt';
    private static final String STATUS_SEPARATOR = ' | ';
    private static final String TIMESTAMP_FORMAT = 'yyyy-MM-dd HH:mm:ss';
    private static final Integer STATUS_MAX_LENGTH = 255;
    private static final Integer DETAIL_MAX_LENGTH = 120;

    /** @description Maximum length of a response-body excerpt (ellipsis included). */
    @TestVisible
    static final Integer BODY_EXCERPT_MAX_LENGTH = 120;

    /** @description Only this many leading characters of the response body are ever inspected. */
    private static final Integer BODY_SCAN_LIMIT = 2000;
    private static final String ELLIPSIS = '...';
    private static final String MESSAGE_KEY = 'message';
    private static final String HTTP_PREFIX = 'HTTP ';
    private static final String DETAIL_INVALID_JSON = 'Invalid JSON response';
    private static final String DETAIL_UNEXPECTED_RESPONSE = 'Unexpected response: ';
    private static final String EXCERPT_SEPARATOR = ': ';

    /** @description Detail when a 2xx reply has neither a "response" key nor a CNH data object. */
    @TestVisible
    static final String DETAIL_CNH_NOT_FOUND = 'Unrecognized response: CNH data not found';

    // ---- Key-name diagnostic appended to DETAIL_CNH_NOT_FOUND (key NAMES only, never values)
    /** @description Separator between the not-found detail and the key-name list. */
    @TestVisible
    static final String KEYS_SEPARATOR = '; keys: ';

    /** @description Deepest nesting level whose key names are listed (root object keys = 1). */
    @TestVisible
    static final Integer KEY_DIAGNOSTIC_MAX_DEPTH = 4;

    /** @description Maximum number of key names listed. */
    @TestVisible
    static final Integer KEY_DIAGNOSTIC_MAX_NAMES = 25;

    /** @description Marker for a list (suffix of a list-valued key, prefix when the root is a list). */
    @TestVisible
    static final String LIST_MARKER = '[]';

    /** @description Shown instead of a key name that does not look like a plain identifier. */
    @TestVisible
    static final String REDACTED_KEY = '?';

    /** @description A key name is shown only when it is a plain identifier of at most 40 characters. */
    private static final Pattern SAFE_KEY_NAME = Pattern.compile('^[A-Za-z_][A-Za-z0-9_]{0,39}$');

    /** @description Detail when the CNH data object has an e_cnh that is not a JSON boolean. */
    @TestVisible
    static final String DETAIL_INVALID_E_CNH = 'Unrecognized response: invalid e_cnh';

    /** @description Detail when the reply was parsed but interpreting it failed unexpectedly (type name appended). */
    @TestVisible
    static final String DETAIL_UNRECOGNIZED_PREFIX = 'Unrecognized response: ';

    /** @description Detail for e_cnh = false (the document is not a CNH). */
    @TestVisible
    static final String DETAIL_NOT_A_CNH = 'OK - not a CNH';

    /** @description Prefix of the detail for a CNH reply where some values were missing/invalid. */
    @TestVisible
    static final String DETAIL_CNH_PREFIX = 'OK - CNH ';

    /**
     * @description Number of CNH data keys (the e_cnh flag is not counted): nome, cpf, filiacao,
     *              numero_registro, validade, data_emissao, doc_identidade, cat_hab, nacionalidade.
     */
    @TestVisible
    static final Integer CNH_DATA_KEY_COUNT = 9;

    /** @description Detail for a reply with tipo_documento that is neither a CNH nor a Nota Fiscal. */
    @TestVisible
    static final String DETAIL_NOT_CNH_NOR_NF = 'OK - not a CNH or NF';

    /** @description Detail for a Nota Fiscal reply where all 11 values were accepted. */
    @TestVisible
    static final String DETAIL_NF_OK = 'OK - NF';

    /** @description Prefix of the detail for a Nota Fiscal reply where some values were missing/invalid. */
    @TestVisible
    static final String DETAIL_NF_PREFIX = 'OK - NF ';

    /** @description Detail when a Nota Fiscal reply carries no readable value. */
    @TestVisible
    static final String DETAIL_NF_NOT_FOUND = 'Unrecognized response: NF data not found';

    /** @description Maximum number of Nota fiscal slots per Account (slot 1 + <Field>_2__c .. <Field>_10__c). */
    @TestVisible
    static final Integer MAX_NF_SLOTS = 10;

    /**
     * @description Detail for a button 'Nota fiscal' beyond MAX_NF_SLOTS in the same click: no
     *              value was written (no values in the text).
     */
    @TestVisible
    static final String DETAIL_NF_NOT_STORED_LIMIT = 'OK - NF; not stored: limit of ' + MAX_NF_SLOTS;

    /**
     * @description Base API names of the 11 Nota fiscal fields. Slot 1 = '<base>__c' (the current
     *              fields); slot n >= 2 = '<base>_<n>__c'. Order matches NfData.slotValues().
     */
    private static final List<String> NF_FIELD_BASE_NAMES = new List<String>{
        'CPF_CNPJ',
        'Nome_Razao_Social',
        'Endereco',
        'Municipio',
        'Inscricao_Municipal',
        'Identificador_Nacional',
        'Discriminacao_Servicos',
        'Valor_Total_Servico',
        'Aliquota',
        'Valor_ISS',
        'Codigo_Servico'
    };

    /** @description Number of Nota Fiscal data keys (inside the nota_fiscal object). */
    @TestVisible
    static final Integer NF_DATA_KEY_COUNT = 11;

    /** @description Detail for an RG reply where all 5 values were accepted. */
    @TestVisible
    static final String DETAIL_RG_OK = 'OK - RG';

    /** @description Prefix of the detail for an RG reply where some values were missing/invalid. */
    @TestVisible
    static final String DETAIL_RG_PREFIX = 'OK - RG ';

    /** @description Detail when an RG reply carries no readable value (nothing is written). */
    @TestVisible
    static final String DETAIL_RG_NOT_FOUND = 'Unrecognized response: RG data not found';

    /**
     * @description Number of RG data keys read from the document (inside the rg object).
     *              Carteira_de_identidade__c and Tipo_Documento__c are fixed, not counted.
     */
    @TestVisible
    static final Integer RG_DATA_KEY_COUNT = 5;

    /** @description Fixed value written to Account.Tipo_Documento__c when an RG is read. */
    @TestVisible
    static final String TIPO_DOCUMENTO_RG_VALUE = 'RG';

    // ---- CNH reply: JSON key names (compared in lower case; the single place to change them)
    private static final String KEY_E_CNH = 'e_cnh';
    private static final String KEY_NOME = 'nome';
    private static final String KEY_CPF = 'cpf';
    private static final String KEY_FILIACAO = 'filiacao';
    private static final String KEY_NUMERO_REGISTRO = 'numero_registro';
    private static final String KEY_VALIDADE = 'validade';
    private static final String KEY_DATA_EMISSAO = 'data_emissao';
    private static final String KEY_DOC_IDENTIDADE = 'doc_identidade';
    /** @description CNH category ("CAT HAB"), as printed -> Account.CAT_HAB__c. */
    private static final String KEY_CAT_HAB = 'cat_hab';
    // The CNH nationality (top level, -> Account.Nacionalidade__c) reuses KEY_NACIONALIDADE (declared
    // with the RG keys below); inside the rg object the same key maps to Nacionalidade_rg__c.
    private static final String KEY_OUTPUT = 'output';
    private static final String KEY_CONTENT = 'content';
    private static final String KEY_TEXT = 'text';
    private static final String MARKER_OUTPUT_TEXT = 'output_text';

    // ---- Document type and Nota Fiscal reply: JSON key names (lower case; single place to change them)
    private static final String KEY_TIPO_DOCUMENTO = 'tipo_documento';
    private static final String KEY_NOTA_FISCAL = 'nota_fiscal';
    private static final String KEY_CPF_CNPJ = 'cpf_cnpj';
    private static final String KEY_NOME_RAZAO_SOCIAL = 'nome_razao_social';
    private static final String KEY_ENDERECO = 'endereco';
    private static final String KEY_MUNICIPIO = 'municipio';
    private static final String KEY_INSCRICAO_MUNICIPAL = 'inscricao_municipal';
    private static final String KEY_IDENTIFICADOR_NACIONAL = 'identificador_nacional';
    private static final String KEY_DISCRIMINACAO_SERVICOS = 'discriminacao_servicos';
    private static final String KEY_VALOR_TOTAL_SERVICO = 'valor_total_servico';
    private static final String KEY_ALIQUOTA = 'aliquota';
    private static final String KEY_VALOR_ISS = 'valor_iss';
    private static final String KEY_CODIGO_SERVICO = 'codigo_servico';

    // ---- RG (Carteira de identidade) reply: JSON key names (lower case; filiacao reuses KEY_FILIACAO)
    private static final String KEY_RG = 'rg';
    private static final String KEY_NUMERO_RG = 'numero_rg';
    private static final String KEY_ORGAO_EMISSOR = 'orgao_emissor';
    private static final String KEY_NATURALIDADE = 'naturalidade';
    private static final String KEY_NACIONALIDADE = 'nacionalidade';

    // ---- Values of tipo_documento (compared case-insensitively)
    private static final String TIPO_CNH = 'cnh';
    private static final String TIPO_NOTA_FISCAL = 'nota_fiscal';
    private static final String TIPO_RG = 'rg';
    private static final String TIPO_OUTRO = 'outro';

    /** @description The 11 Nota Fiscal keys in mapping order (schema properties and required list). */
    private static final List<String> NF_KEYS = new List<String>{
        KEY_CPF_CNPJ, KEY_NOME_RAZAO_SOCIAL, KEY_ENDERECO, KEY_MUNICIPIO, KEY_INSCRICAO_MUNICIPAL,
        KEY_IDENTIFICADOR_NACIONAL, KEY_DISCRIMINACAO_SERVICOS, KEY_VALOR_TOTAL_SERVICO,
        KEY_ALIQUOTA, KEY_VALOR_ISS, KEY_CODIGO_SERVICO
    };

    /** @description The 5 RG keys in mapping order (schema properties, required list and details). */
    private static final List<String> RG_KEYS = new List<String>{
        KEY_NUMERO_RG, KEY_ORGAO_EMISSOR, KEY_FILIACAO, KEY_NATURALIDADE, KEY_NACIONALIDADE
    };

    /**
     * @description Fixed instructions of the OpenAI request (declared AFTER the KEY_* / TIPO_*
     *              constants, which it uses: static initializers run in declaration order).
     *              The party of a Nota Fiscal is the TOMADOR (service taker), never the prestador.
     */
    @TestVisible
    static final String OPENAI_INSTRUCTIONS =
        'Você classifica o documento anexado e extrai os dados dele. '
        + 'Responda somente com o JSON do schema. '
        + 'Preencha ' + KEY_TIPO_DOCUMENTO + ' com "' + TIPO_CNH + '" se o documento for uma CNH (Carteira Nacional '
        + 'de Habilitação) brasileira, "' + TIPO_NOTA_FISCAL + '" se for uma Nota Fiscal de Serviço eletrônica '
        + '(NFS-e, municipal ou do padrão nacional), "' + TIPO_RG + '" se for uma Carteira de Identidade brasileira '
        + '(RG - Registro Geral, emitida pelos estados, inclusive a Carteira de Identidade Nacional - CIN) ou "'
        + TIPO_OUTRO + '" para qualquer outro documento (inclusive passaporte). '
        + 'Se o documento for uma CNH, use ' + KEY_E_CNH + '=true, null em todos os campos de ' + KEY_NOTA_FISCAL
        + ' e de ' + KEY_RG + ' e preencha: '
        + KEY_NOME + ' (nome completo do condutor), '
        + KEY_CPF + ' (no formato 000.000.000-00), '
        + KEY_NUMERO_REGISTRO + ' (número de registro da CNH, só dígitos), '
        + KEY_VALIDADE + ' e ' + KEY_DATA_EMISSAO + ' (no formato dd/MM/yyyy), '
        + KEY_DOC_IDENTIDADE + ' (documento de identidade com órgão emissor e UF, como impresso), '
        + KEY_FILIACAO + ' (lista com os nomes de pai e/ou mãe), '
        + KEY_CAT_HAB + ' (categoria de habilitação do campo "CAT HAB", como impressa, ex.: AB) e '
        + KEY_NACIONALIDADE + ' (nacionalidade do condutor como impressa, ex.: BRASILEIRA; null se não estiver '
        + 'impressa, nunca deduza). '
        + 'Se o documento for uma Nota Fiscal de Serviço, use ' + KEY_E_CNH + '=false, null em todos os campos da CNH '
        + '(inclusive ' + KEY_FILIACAO + ', ' + KEY_CAT_HAB + ' e ' + KEY_NACIONALIDADE + ' do nível de cima), '
        + 'null em todos os campos de ' + KEY_RG + ' e preencha o objeto '
        + KEY_NOTA_FISCAL + '. '
        + 'A parte da nota é o TOMADOR do serviço, nunca o prestador ou emitente: '
        + KEY_CPF_CNPJ + ' (CPF do tomador no formato 000.000.000-00 ou CNPJ do tomador no formato 00.000.000/0000-00), '
        + KEY_NOME_RAZAO_SOCIAL + ' (nome ou razão social do tomador, como impresso), '
        + KEY_ENDERECO + ' (endereço do tomador em uma linha, como impresso), '
        + KEY_MUNICIPIO + ' (município do tomador com a UF, no formato "CIDADE - UF"), '
        + KEY_INSCRICAO_MUNICIPAL + ' (inscrição municipal do tomador, como impressa; null se estiver em branco). '
        + 'Dados da própria nota e do serviço: '
        + KEY_IDENTIFICADOR_NACIONAL + ' (chave de acesso da NFS-e; se não houver chave de acesso, o número da NFS-e, '
        + 'como impresso), '
        + KEY_DISCRIMINACAO_SERVICOS + ' (texto do quadro de discriminação ou descrição dos serviços, com as quebras '
        + 'de linha, sem HTML), '
        + KEY_VALOR_TOTAL_SERVICO + ' (valor total ou bruto do serviço) e ' + KEY_VALOR_ISS + ' (valor do ISS), ambos '
        + 'no formato brasileiro sem "R$" (ex.: 1.000,00), '
        + KEY_ALIQUOTA + ' (alíquota do ISS como impressa, com %, ex.: 2,00%) e '
        + KEY_CODIGO_SERVICO + ' (código de tributação nacional ou item da lista de serviços, como impresso, ex.: 01.01; '
        + 'se houver mais de um, o primeiro). '
        + 'Nunca use dados do prestador nos campos do tomador. '
        + 'Se o documento for uma Carteira de Identidade (RG), use ' + KEY_E_CNH + '=false, null em todos os campos '
        + 'da CNH (inclusive ' + KEY_FILIACAO + ', ' + KEY_CAT_HAB + ' e ' + KEY_NACIONALIDADE + ' do nível de cima) '
        + 'e de ' + KEY_NOTA_FISCAL + ' e preencha o objeto '
        + KEY_RG + ': '
        + KEY_NUMERO_RG + ' (número do Registro Geral como impresso, com pontos, hífen e dígito, ex.: 11.222.333-4; '
        + 'na CIN, o número de registro), '
        + KEY_ORGAO_EMISSOR + ' (órgão expedidor e UF como impressos, ex.: SSP/UF), '
        + KEY_FILIACAO + ' (lista com os nomes de pai e/ou mãe, como impressos), '
        + KEY_NATURALIDADE + ' (cidade e UF de nascimento como impressas, ex.: CIDADE EXEMPLO - UF) e '
        + KEY_NACIONALIDADE + ' (como impressa, ex.: BRASILEIRA; null se não estiver impressa, nunca deduza). '
        + 'Não extraia nome, CPF nem datas do RG. '
        + 'Se o documento não for CNH, Nota Fiscal de Serviço nem RG, use ' + KEY_E_CNH + '=false e null em todos os '
        + 'demais campos, inclusive ' + KEY_CAT_HAB + ' e ' + KEY_NACIONALIDADE + ' do nível de cima e os de '
        + KEY_NOTA_FISCAL + ' e de ' + KEY_RG + '. '
        + 'Use null para qualquer campo ilegível ou ausente; nunca invente valores.';

    // ---- CNH field lengths on Account
    private static final Integer NOME_MAX_LENGTH = 255;
    private static final Integer CPF_MAX_LENGTH = 14;
    private static final Integer FILIACAO_MAX_LENGTH = 1000;
    private static final Integer NUMERO_REGISTRO_MAX_LENGTH = 255;
    private static final Integer DOC_IDENTIDADE_MAX_LENGTH = 255;
    /** @description CAT_HAB__c is Text 30: a longer cat_hab is cut (like the other CNH texts). */
    @TestVisible
    static final Integer CAT_HAB_MAX_LENGTH = 30;
    // The CNH nationality (Nacionalidade__c, Text 100) reuses NACIONALIDADE_MAX_LENGTH (declared below).

    // ---- Nota Fiscal field lengths on Account
    private static final Integer NF_TEXT_MAX_LENGTH = 255;
    private static final Integer IDENTIFICADOR_NACIONAL_MAX_LENGTH = 100;

    /** @description Discriminacao_Servicos__c is Rich Text (Html) 32768: limit of the stored HTML. */
    @TestVisible
    static final Integer DISCRIMINACAO_MAX_LENGTH = 32768;

    // ---- RG (Carteira de identidade) field lengths on Account
    /** @description Personal_Number__c is Text 20: a longer numero_rg is INVALID (never truncated). */
    @TestVisible
    static final Integer PERSONAL_NUMBER_MAX_LENGTH = 20;
    @TestVisible
    static final Integer ORGAO_EMISSOR_MAX_LENGTH = 200;
    @TestVisible
    static final Integer NATURALIDADE_MAX_LENGTH = 100;
    @TestVisible
    static final Integer NACIONALIDADE_MAX_LENGTH = 100;
    /** @description Filiacao_Identidade__c is Long Text Area 32768. */
    @TestVisible
    static final Integer FILIACAO_IDENTIDADE_MAX_LENGTH = 32768;

    /** @description Line break used in the Rich Text value (the text itself is always HTML-escaped). */
    private static final String HTML_LINE_BREAK = '<br>';

    /** @description Currency symbol removed from the start of valor_total_servico / valor_iss. */
    private static final String CURRENCY_SYMBOL = 'R$';

    /** @description Salesforce Date range: years outside it are rejected as invalid. */
    private static final Integer MIN_DATE_YEAR = 1700;
    private static final Integer MAX_DATE_YEAR = 4000;

    /** @description Fixed locale for every lower-casing used in matching (independent of the user locale). */
    private static final String MATCH_LOCALE = 'en';

    /**
     * @description Text that disqualifies a body excerpt: any CNH key name or a variant of it.
     *              Markers are compared after normalizeForMatch (fixed-locale lower case, accents
     *              removed), against the text as is and with runs of spaces/hyphens turned into
     *              '_'; accented entries are listed for readability and are normalized too ...
     */
    private static final List<String> SENSITIVE_MARKERS = new List<String>{
        KEY_E_CNH, 'ecnh',
        KEY_NOME,
        KEY_CPF,
        KEY_FILIACAO, 'filiação',
        KEY_NUMERO_REGISTRO, 'número_registro', 'numeroregistro',
        KEY_VALIDADE,
        KEY_DATA_EMISSAO, 'data_emissão', 'dataemissao',
        KEY_DOC_IDENTIDADE, 'documento_identidade', 'docidentidade',
        KEY_CAT_HAB,
        MARKER_OUTPUT_TEXT, 'outputtext',
        // Nota Fiscal keys and variants (can only drop an excerpt, never expose one)
        KEY_TIPO_DOCUMENTO,
        KEY_NOTA_FISCAL,
        KEY_CPF_CNPJ, 'cnpj',
        'razao_social',
        KEY_INSCRICAO_MUNICIPAL,
        KEY_IDENTIFICADOR_NACIONAL,
        'discriminacao',
        KEY_VALOR_ISS,
        'valor_total',
        // RG keys and Account field names (never the short 'rg': substring of 'org', 'large'...)
        KEY_NUMERO_RG,
        KEY_ORGAO_EMISSOR,
        KEY_NATURALIDADE,
        KEY_NACIONALIDADE,
        'personal_number',
        'carteira_de_identidade'
    };

    /** @description ... a CPF-like value (with or without punctuation) or a run of 9+ digits ... */
    private static final Pattern SENSITIVE_PATTERN = Pattern.compile('\\d{3}\\.?\\d{3}\\.?\\d{3}-?\\d{2}|\\d{9,}');

    /**
     * @description ... or this many digit characters IN TOTAL, whatever separates them
     *              (e.g. a CPF written '111 444 777 35'). False positives only drop the excerpt.
     */
    @TestVisible
    static final Integer MIN_SENSITIVE_DIGIT_COUNT = 9;

    /** @description Optional time part after a date (ignored): " HH:mm[:ss[.fff]]" or ISO "THH:mm..." with Z/offset. */
    private static final String TIME_PART_REGEX =
        '(?:[ T]\\d{1,2}:\\d{2}(?::\\d{2}(?:[.,]\\d+)?)?\\s?(?:Z|[+-]\\d{2}(?::?\\d{2})?)?)?';

    /** @description dd/MM/yyyy (day and month may have one digit), optional time part. */
    private static final Pattern DAY_FIRST_DATE = Pattern.compile('^(\\d{1,2})/(\\d{1,2})/(\\d{4})' + TIME_PART_REGEX + '$');

    /** @description yyyy-MM-dd, optional time part. */
    private static final Pattern ISO_DATE = Pattern.compile('^(\\d{4})-(\\d{2})-(\\d{2})' + TIME_PART_REGEX + '$');

    /** @description Bodies longer than this (characters) are never parsed only to build an excerpt. */
    @TestVisible
    static final Integer MAX_PARSE_LENGTH = 100000;

    /** @description 2xx bodies longer than this (characters) are rejected without being deserialized. */
    @TestVisible
    static final Integer MAX_RESPONSE_BODY_LENGTH = 200000;

    /** @description Detail for a 2xx body longer than MAX_RESPONSE_BODY_LENGTH (no excerpt, no value). */
    @TestVisible
    static final String DETAIL_RESPONSE_TOO_LARGE = 'Response too large';

    private static final String CODE_FENCE = '```';
    private static final String CODE_FENCE_LANGUAGE = 'json';
    private static final String LINE_BREAK = '\n';
    private static final String LIST_SEPARATOR = ',';

    /**
     * @description Work items remaining after this job. Exposed to tests because chained
     *              Queueables cannot be executed (or enqueued) inside a unit test.
     */
    @TestVisible
    static List<WorkItem> chainedWorkItems;

    /**
     * @description Nota fiscal slot counter handed to the chained job (Account Id -> last slot
     *              number consumed in this click; a key with value 0 = slots already cleared, no
     *              NF yet). Exposed to tests for the same reason as chainedWorkItems. Never holds
     *              NF values.
     */
    @TestVisible
    static Map<Id, Integer> chainedNfSlotsUsed;

    /**
     * @description Source of the content to send.
     */
    public enum SourceType {
        FILE,
        ATTACHMENT,
        NOTE
    }

    /**
     * @description A single record to send to N8N.
     */
    public class WorkItem {
        /** @description SourceType name: 'FILE', 'ATTACHMENT' or 'NOTE'. */
        public String sourceType;
        /** @description ContentDocumentId (FILE), Attachment Id or Note Id. */
        public Id recordId;
        /** @description Parent Account Id that receives the result. */
        public Id accountId;
        /**
         * @description True when the item was sent by the "Validar Arquivos" button
         *              (enqueueOnDemand): its 'Nota fiscal' result is written into the next free
         *              Nota fiscal slot of this click. False for the triggers (enqueue): the last
         *              'Nota fiscal' of the job is written into slot 1. Kept across chained jobs.
         */
        public Boolean onDemand = false;

        /**
         * @description Builds a work item.
         * @param source    SourceType of the record
         * @param recordId  ContentDocumentId, Attachment Id or Note Id
         * @param accountId Parent Account Id
         */
        public WorkItem(SourceType source, Id recordId, Id accountId) {
            this.sourceType = source?.name();
            this.recordId = recordId;
            this.accountId = accountId;
        }
    }

    /**
     * @description Internal holder for the content that will be sent.
     */
    private class FilePayload {
        String fileName;
        String fileExtension;
        Integer sizeBytes;
        Blob content;
        /** @description 18-character Id of the Account the content is linked to (JSON key accountId). */
        String accountId;
    }

    /**
     * @description Internal holder for the result of one item.
     */
    @TestVisible
    private class CalloutResult {
        @TestVisible
        String response = RESPONSE_ERROR;
        @TestVisible
        String detail;
        /**
         * @description CNH values from the new reply shape; null for legacy replies and failures.
         *              PRIVATE DATA: never print this object (writeOutcomes logs response/detail only).
         */
        @TestVisible
        CnhData cnh;
        /**
         * @description Nota Fiscal values ('Nota fiscal' results only); null otherwise.
         *              PRIVATE DATA: never print this object.
         */
        @TestVisible
        NfData nf;
        /**
         * @description RG values ('RG' results only); null otherwise.
         *              PRIVATE DATA: never print this object.
         */
        @TestVisible
        RgData rg;

        CalloutResult(String response, String detail) {
            this.response = response;
            this.detail = detail;
        }
    }

    /**
     * @description CNH values read from the n8n data object, already converted for the Account
     *              fields. A null value means "do not touch the field" (key missing, blank or
     *              invalid). Only key NAMES are kept in missingKeys / invalidKeys.
     *              PRIVATE DATA (LGPD): never pass this object or its values to System.debug,
     *              status/detail texts or exception messages.
     */
    @TestVisible
    private class CnhData {
        /** @description Value of e_cnh (true = CNH, false = not a CNH). */
        @TestVisible
        Boolean isCnh;
        @TestVisible
        String nome;
        @TestVisible
        String cpf;
        @TestVisible
        String filiacao;
        @TestVisible
        String numeroRegistro;
        @TestVisible
        Date validade;
        @TestVisible
        Date dataEmissao;
        @TestVisible
        String docIdentidade;
        /** @description CNH category as printed (trimmed, cut to CAT_HAB_MAX_LENGTH) -> CAT_HAB__c. */
        @TestVisible
        String catHab;
        /**
         * @description CNH nationality as printed (top-level key, trimmed, cut to
         *              NACIONALIDADE_MAX_LENGTH) -> Nacionalidade__c. Never the RG one.
         */
        @TestVisible
        String nacionalidade;
        /** @description Number of data keys accepted (0..CNH_DATA_KEY_COUNT). */
        @TestVisible
        Integer acceptedCount = 0;
        /** @description JSON key names whose value was invalid (in mapping order). */
        @TestVisible
        List<String> invalidKeys = new List<String>();
        /** @description JSON key names that were absent, null or blank (in mapping order). */
        @TestVisible
        List<String> missingKeys = new List<String>();

        CnhData(Boolean isCnh) {
            this.isCnh = isCnh;
        }

        /**
         * @description Reads the 9 data keys from a data object whose keys are lower case, in
         *              mapping order: nome, cpf, filiacao, numero_registro, validade, data_emissao,
         *              doc_identidade, cat_hab, nacionalidade (top level only; rg.nacionalidade is
         *              never read here). Only called when e_cnh = true.
         * @param data Data object (lower-case keys)
         */
        void readFrom(Map<String, Object> data) {
            nome = readText(data, KEY_NOME, NOME_MAX_LENGTH, false);
            cpf = readText(data, KEY_CPF, CPF_MAX_LENGTH, false);
            filiacao = readFiliacao(data);
            numeroRegistro = readText(data, KEY_NUMERO_REGISTRO, NUMERO_REGISTRO_MAX_LENGTH, true);
            validade = readDate(data, KEY_VALIDADE);
            dataEmissao = readDate(data, KEY_DATA_EMISSAO);
            docIdentidade = readText(data, KEY_DOC_IDENTIDADE, DOC_IDENTIDADE_MAX_LENGTH, false);
            catHab = readText(data, KEY_CAT_HAB, CAT_HAB_MAX_LENGTH, false);
            nacionalidade = readText(data, KEY_NACIONALIDADE, NACIONALIDADE_MAX_LENGTH, false);
        }

        /**
         * @description Status detail with key NAMES only: "OK" when all 9 values were accepted,
         *              otherwise "OK - CNH n/9[; invalid: k1,k2][; missing: k3]". "OK - not a CNH"
         *              when e_cnh is false.
         * @return Detail text (no values)
         */
        String detail() {
            if (isCnh != true) {
                return DETAIL_NOT_A_CNH;
            }
            if (invalidKeys.isEmpty() && missingKeys.isEmpty()) {
                return DETAIL_OK;
            }
            String text = DETAIL_CNH_PREFIX + acceptedCount + '/' + CNH_DATA_KEY_COUNT;
            if (!invalidKeys.isEmpty()) {
                text += '; invalid: ' + String.join(invalidKeys, LIST_SEPARATOR);
            }
            if (!missingKeys.isEmpty()) {
                text += '; missing: ' + String.join(missingKeys, LIST_SEPARATOR);
            }
            return text;
        }

        /**
         * @description For a CNH (isCnh = true): sets CNH__c = true and copies every non-null value
         *              onto the Account. Null values are not put on the sObject, so the existing
         *              field values are kept. For isCnh != true NOTHING is written (a document that
         *              is not a CNH never unchecks CNH__c nor touches a CNH field, CAT_HAB__c and
         *              Nacionalidade__c included). Never writes a Nota Fiscal or RG field (the CNH
         *              nationality goes to Nacionalidade__c, never to Nacionalidade_rg__c).
         * @param target Account that is about to be updated
         */
        void applyTo(Account target) {
            if (isCnh != true) {
                return;
            }
            target.CNH__c = true;
            if (nome != null) {
                target.Nome_CNH__c = nome;
            }
            if (cpf != null) {
                target.CPF_CNH__c = cpf;
            }
            if (filiacao != null) {
                target.Filiacao_CNH__c = filiacao;
            }
            if (numeroRegistro != null) {
                target.Numero_Registro_CNH__c = numeroRegistro;
            }
            if (validade != null) {
                target.Data_Validade_CNH__c = validade;
            }
            if (dataEmissao != null) {
                target.Data_Emissao_CNH__c = dataEmissao;
            }
            if (docIdentidade != null) {
                target.Doc_Identidade_CNH__c = docIdentidade;
            }
            if (catHab != null) {
                target.CAT_HAB__c = catHab;
            }
            if (nacionalidade != null) {
                target.Nacionalidade__c = nacionalidade;
            }
        }

        /**
         * @description Text value: trimmed and cut to maxLength. Non-string values are invalid,
         *              except JSON numbers when allowNumber is true (Decimal.toPlainString()).
         */
        private String readText(Map<String, Object> data, String key, Integer maxLength, Boolean allowNumber) {
            Object value = data.get(key);
            if (value == null) {
                return missing(key);
            }
            String text;
            if (value instanceof String) {
                text = (String) value;
            } else if (allowNumber && N8NFileCalloutQueueable.isJsonNumber(value)) {
                text = N8NFileCalloutQueueable.numberToText(value);
            } else {
                return invalid(key);
            }
            text = text.trim();
            if (String.isBlank(text)) {
                return missing(key);
            }
            acceptedCount++;
            return text.left(maxLength).trim();
        }

        /**
         * @description filiacao: array of names -> non-blank trimmed items joined with a line
         *              break; string -> line breaks normalized to \n and trimmed. Cut to 1000.
         */
        private String readFiliacao(Map<String, Object> data) {
            Object value = data.get(KEY_FILIACAO);
            if (value == null) {
                return missing(KEY_FILIACAO);
            }
            String text;
            if (value instanceof String) {
                text = ((String) value).replace('\r\n', LINE_BREAK).replace('\r', LINE_BREAK).trim();
            } else if (value instanceof List<Object>) {
                List<String> names = new List<String>();
                for (Object item : (List<Object>) value) {
                    if (item == null) {
                        continue;
                    }
                    if (!(item instanceof String)) {
                        return invalid(KEY_FILIACAO);
                    }
                    String name = ((String) item).trim();
                    if (String.isNotBlank(name)) {
                        names.add(name);
                    }
                }
                text = String.join(names, LINE_BREAK);
            } else {
                return invalid(KEY_FILIACAO);
            }
            if (String.isBlank(text)) {
                return missing(KEY_FILIACAO);
            }
            acceptedCount++;
            return text.left(FILIACAO_MAX_LENGTH).trim();
        }

        /**
         * @description Date value (string only): see parseCnhDate. Unparseable -> invalid.
         */
        private Date readDate(Map<String, Object> data, String key) {
            Object value = data.get(key);
            if (value == null) {
                return missingDate(key);
            }
            if (!(value instanceof String)) {
                return invalidDate(key);
            }
            String text = ((String) value).trim();
            if (String.isBlank(text)) {
                return missingDate(key);
            }
            Date parsed = N8NFileCalloutQueueable.parseCnhDate(text);
            if (parsed == null) {
                return invalidDate(key);
            }
            acceptedCount++;
            return parsed;
        }

        private String missing(String key) {
            missingKeys.add(key);
            return null;
        }

        private String invalid(String key) {
            invalidKeys.add(key);
            return null;
        }

        private Date missingDate(String key) {
            missingKeys.add(key);
            return null;
        }

        private Date invalidDate(String key) {
            invalidKeys.add(key);
            return null;
        }
    }

    /**
     * @description Nota Fiscal (NFS-e) values read from the nota_fiscal object, already converted
     *              for the 11 Account fields of the "Nota fiscal" section. The party fields are the
     *              TOMADOR's. A null value means "do not touch the field" (key missing, blank or
     *              invalid). Only key NAMES are kept in missingKeys / invalidKeys.
     *              Never writes CNH__c nor a CNH field.
     *              PRIVATE DATA (LGPD): never pass this object or its values to System.debug,
     *              status/detail texts or exception messages.
     */
    @TestVisible
    private class NfData {
        @TestVisible
        String cpfCnpj;
        @TestVisible
        String nomeRazaoSocial;
        @TestVisible
        String endereco;
        @TestVisible
        String municipio;
        @TestVisible
        String inscricaoMunicipal;
        @TestVisible
        String identificadorNacional;
        /** @description Rich Text value: HTML-escaped text with <br> line breaks. */
        @TestVisible
        String discriminacaoServicos;
        @TestVisible
        String valorTotalServico;
        @TestVisible
        String aliquota;
        @TestVisible
        String valorIss;
        @TestVisible
        String codigoServico;
        /** @description Number of data keys accepted (0..NF_DATA_KEY_COUNT). */
        @TestVisible
        Integer acceptedCount = 0;
        /** @description JSON key names whose value was invalid (in mapping order). */
        @TestVisible
        List<String> invalidKeys = new List<String>();
        /** @description JSON key names that were absent, null or blank (in mapping order). */
        @TestVisible
        List<String> missingKeys = new List<String>();

        /**
         * @description Reads the 11 keys from the nota_fiscal object whose keys are lower case.
         *              JSON numbers are accepted (as plain text) only where a number is plausible.
         * @param data nota_fiscal object (lower-case keys)
         */
        void readFrom(Map<String, Object> data) {
            cpfCnpj = readText(data, KEY_CPF_CNPJ, NF_TEXT_MAX_LENGTH, false, false);
            nomeRazaoSocial = readText(data, KEY_NOME_RAZAO_SOCIAL, NF_TEXT_MAX_LENGTH, false, false);
            endereco = readText(data, KEY_ENDERECO, NF_TEXT_MAX_LENGTH, false, false);
            municipio = readText(data, KEY_MUNICIPIO, NF_TEXT_MAX_LENGTH, false, false);
            inscricaoMunicipal = readText(data, KEY_INSCRICAO_MUNICIPAL, NF_TEXT_MAX_LENGTH, true, false);
            identificadorNacional = readText(data, KEY_IDENTIFICADOR_NACIONAL, IDENTIFICADOR_NACIONAL_MAX_LENGTH, true, false);
            discriminacaoServicos = readDiscriminacao(data);
            valorTotalServico = readText(data, KEY_VALOR_TOTAL_SERVICO, NF_TEXT_MAX_LENGTH, true, true);
            aliquota = readText(data, KEY_ALIQUOTA, NF_TEXT_MAX_LENGTH, true, false);
            valorIss = readText(data, KEY_VALOR_ISS, NF_TEXT_MAX_LENGTH, true, true);
            codigoServico = readText(data, KEY_CODIGO_SERVICO, NF_TEXT_MAX_LENGTH, true, false);
        }

        /**
         * @description Status detail with key NAMES only: "OK - NF" when all 11 values were
         *              accepted, otherwise "OK - NF n/11[; invalid: k1,k2][; missing: k3]".
         * @return Detail text (no values)
         */
        String detail() {
            if (invalidKeys.isEmpty() && missingKeys.isEmpty()) {
                return DETAIL_NF_OK;
            }
            String text = DETAIL_NF_PREFIX + acceptedCount + '/' + NF_DATA_KEY_COUNT;
            if (!invalidKeys.isEmpty()) {
                text += '; invalid: ' + String.join(invalidKeys, LIST_SEPARATOR);
            }
            if (!missingKeys.isEmpty()) {
                text += '; missing: ' + String.join(missingKeys, LIST_SEPARATOR);
            }
            return text;
        }

        /**
         * @description Copies every non-null value onto the Account (existing values are kept for
         *              null ones). Writes ONLY the 11 Nota fiscal fields.
         * @param target Account that is about to be updated
         */
        void applyTo(Account target) {
            if (cpfCnpj != null) {
                target.CPF_CNPJ__c = cpfCnpj;
            }
            if (nomeRazaoSocial != null) {
                target.Nome_Razao_Social__c = nomeRazaoSocial;
            }
            if (endereco != null) {
                target.Endereco__c = endereco;
            }
            if (municipio != null) {
                target.Municipio__c = municipio;
            }
            if (inscricaoMunicipal != null) {
                target.Inscricao_Municipal__c = inscricaoMunicipal;
            }
            if (identificadorNacional != null) {
                target.Identificador_Nacional__c = identificadorNacional;
            }
            if (discriminacaoServicos != null) {
                target.Discriminacao_Servicos__c = discriminacaoServicos;
            }
            if (valorTotalServico != null) {
                target.Valor_Total_Servico__c = valorTotalServico;
            }
            if (aliquota != null) {
                target.Aliquota__c = aliquota;
            }
            if (valorIss != null) {
                target.Valor_ISS__c = valorIss;
            }
            if (codigoServico != null) {
                target.Codigo_Servico__c = codigoServico;
            }
        }

        /**
         * @description Copies every non-null value onto the Nota fiscal slot n of the Account,
         *              with the same rule as applyTo (null = the field is not touched). Slot 1 uses
         *              the current 11 fields (applyTo); slot n in 2..MAX_NF_SLOTS uses
         *              '<base>_<n>__c' (e.g. CPF_CNPJ_2__c) through SObject.put (putNfField: a
         *              field that cannot be set is skipped and logged by NAME only; never throws).
         *              A slot outside 1..MAX_NF_SLOTS writes nothing. Writes ONLY Nota fiscal fields.
         * @param target Account that is about to be updated
         * @param slot   Slot number (1..MAX_NF_SLOTS)
         */
        void applyToSlot(Account target, Integer slot) {
            if (target == null || slot == null || slot < 1 || slot > MAX_NF_SLOTS) {
                return;
            }
            if (slot == 1) {
                applyTo(target);
                return;
            }
            List<String> values = slotValues();
            for (Integer i = 0; i < NF_FIELD_BASE_NAMES.size(); i++) {
                if (values[i] != null) {
                    // Guarded: a missing / non-writable field skips only that field (never the job).
                    putNfField(target, nfSlotFieldName(NF_FIELD_BASE_NAMES[i], slot), values[i]);
                }
            }
        }

        /**
         * @description The 11 values in the order of NF_FIELD_BASE_NAMES (nulls kept).
         */
        private List<String> slotValues() {
            return new List<String>{
                cpfCnpj,
                nomeRazaoSocial,
                endereco,
                municipio,
                inscricaoMunicipal,
                identificadorNacional,
                discriminacaoServicos,
                valorTotalServico,
                aliquota,
                valorIss,
                codigoServico
            };
        }

        /**
         * @description Single-line text value: line breaks become spaces, trimmed and cut to
         *              maxLength. Non-string values are invalid, except JSON numbers when
         *              allowNumber is true (plain text). With stripCurrency, a leading "R$" is removed.
         */
        private String readText(Map<String, Object> data, String key, Integer maxLength, Boolean allowNumber,
                Boolean stripCurrency) {
            Object value = data.get(key);
            if (value == null) {
                return missing(key);
            }
            String text;
            if (value instanceof String) {
                text = (String) value;
            } else if (allowNumber && N8NFileCalloutQueueable.isJsonNumber(value)) {
                text = N8NFileCalloutQueueable.numberToText(value);
            } else {
                return invalid(key);
            }
            text = text.replaceAll('[\\r\\n]+', ' ').trim();
            if (stripCurrency && text.startsWithIgnoreCase(CURRENCY_SYMBOL)) {
                text = text.substring(CURRENCY_SYMBOL.length()).trim();
            }
            if (String.isBlank(text)) {
                return missing(key);
            }
            acceptedCount++;
            return text.left(maxLength).trim();
        }

        /**
         * @description discriminacao_servicos (string only): line breaks normalized to \n,
         *              trimmed, then converted by toRichText (HTML-escaped, <br>, <= 32768).
         */
        private String readDiscriminacao(Map<String, Object> data) {
            Object value = data.get(KEY_DISCRIMINACAO_SERVICOS);
            if (value == null) {
                return missing(KEY_DISCRIMINACAO_SERVICOS);
            }
            if (!(value instanceof String)) {
                return invalid(KEY_DISCRIMINACAO_SERVICOS);
            }
            String text = ((String) value).replace('\r\n', LINE_BREAK).replace('\r', LINE_BREAK).trim();
            if (String.isBlank(text)) {
                return missing(KEY_DISCRIMINACAO_SERVICOS);
            }
            acceptedCount++;
            return N8NFileCalloutQueueable.toRichText(text, DISCRIMINACAO_MAX_LENGTH);
        }

        private String missing(String key) {
            missingKeys.add(key);
            return null;
        }

        private String invalid(String key) {
            invalidKeys.add(key);
            return null;
        }
    }

    /**
     * @description RG (Carteira de identidade, CIN included) values read from the rg object,
     *              already converted for the Account fields of the "Carteira de identidade"
     *              section: Personal_Number__c, Orgao_Emissor__c, Filiacao_Identidade__c,
     *              Naturalidade__c and Nacionalidade_rg__c (plus the fixed
     *              Carteira_de_identidade__c = true and Tipo_Documento__c = 'RG').
     *              A null value means "do not touch the field" (key missing, blank or invalid).
     *              Only key NAMES are kept in missingKeys / invalidKeys. Name, CPF and dates are
     *              never read. Never writes CNH__c, a CNH field or a Nota fiscal field.
     *              PRIVATE DATA (LGPD): never pass this object or its values to System.debug,
     *              status/detail texts or exception messages.
     */
    @TestVisible
    private class RgData {
        /** @description Value for Personal_Number__c (at most 20 characters, never truncated). */
        @TestVisible
        String numeroRg;
        @TestVisible
        String orgaoEmissor;
        /** @description Names joined with \n (value for Filiacao_Identidade__c). */
        @TestVisible
        String filiacao;
        @TestVisible
        String naturalidade;
        @TestVisible
        String nacionalidade;
        /** @description Number of data keys accepted (0..RG_DATA_KEY_COUNT). */
        @TestVisible
        Integer acceptedCount = 0;
        /** @description JSON key names whose value was invalid (in mapping order). */
        @TestVisible
        List<String> invalidKeys = new List<String>();
        /** @description JSON key names that were absent, null or blank (in mapping order). */
        @TestVisible
        List<String> missingKeys = new List<String>();

        /**
         * @description Reads the 5 keys from the rg object whose keys are lower case
         *              (mapping order: numero_rg, orgao_emissor, filiacao, naturalidade, nacionalidade).
         * @param data rg object (lower-case keys)
         */
        void readFrom(Map<String, Object> data) {
            numeroRg = readNumeroRg(data);
            orgaoEmissor = readText(data, KEY_ORGAO_EMISSOR, ORGAO_EMISSOR_MAX_LENGTH);
            filiacao = readFiliacao(data);
            naturalidade = readText(data, KEY_NATURALIDADE, NATURALIDADE_MAX_LENGTH);
            nacionalidade = readText(data, KEY_NACIONALIDADE, NACIONALIDADE_MAX_LENGTH);
        }

        /**
         * @description Status detail with key NAMES only: "OK - RG" when all 5 values were
         *              accepted, otherwise "OK - RG n/5[; invalid: k1,k2][; missing: k3]".
         * @return Detail text (no values)
         */
        String detail() {
            if (invalidKeys.isEmpty() && missingKeys.isEmpty()) {
                return DETAIL_RG_OK;
            }
            String text = DETAIL_RG_PREFIX + acceptedCount + '/' + RG_DATA_KEY_COUNT;
            if (!invalidKeys.isEmpty()) {
                text += '; invalid: ' + String.join(invalidKeys, LIST_SEPARATOR);
            }
            if (!missingKeys.isEmpty()) {
                text += '; missing: ' + String.join(missingKeys, LIST_SEPARATOR);
            }
            return text;
        }

        /**
         * @description Sets Carteira_de_identidade__c = true and Tipo_Documento__c = 'RG' and
         *              copies every non-null value onto the Account (existing values are kept for
         *              null ones). Writes ONLY the 7 "Carteira de identidade" fields. Callers only
         *              apply an RgData with at least one accepted value (see notACnhResult).
         * @param target Account that is about to be updated
         */
        void applyTo(Account target) {
            target.Carteira_de_identidade__c = true;
            target.Tipo_Documento__c = TIPO_DOCUMENTO_RG_VALUE;
            if (numeroRg != null) {
                target.Personal_Number__c = numeroRg;
            }
            if (orgaoEmissor != null) {
                target.Orgao_Emissor__c = orgaoEmissor;
            }
            if (filiacao != null) {
                target.Filiacao_Identidade__c = filiacao;
            }
            if (naturalidade != null) {
                target.Naturalidade__c = naturalidade;
            }
            if (nacionalidade != null) {
                target.Nacionalidade_rg__c = nacionalidade;
            }
        }

        /**
         * @description numero_rg: string or JSON number (plain text); line breaks become spaces;
         *              trimmed. Longer than PERSONAL_NUMBER_MAX_LENGTH -> INVALID (a cut number
         *              would be wrong data, so it is never truncated).
         */
        private String readNumeroRg(Map<String, Object> data) {
            Object value = data.get(KEY_NUMERO_RG);
            if (value == null) {
                return missing(KEY_NUMERO_RG);
            }
            String text;
            if (value instanceof String) {
                text = (String) value;
            } else if (N8NFileCalloutQueueable.isJsonNumber(value)) {
                text = N8NFileCalloutQueueable.numberToText(value);
            } else {
                return invalid(KEY_NUMERO_RG);
            }
            text = text.replaceAll('[\\r\\n]+', ' ').trim();
            if (String.isBlank(text)) {
                return missing(KEY_NUMERO_RG);
            }
            if (text.length() > PERSONAL_NUMBER_MAX_LENGTH) {
                return invalid(KEY_NUMERO_RG);
            }
            acceptedCount++;
            return text;
        }

        /**
         * @description Single-line text value (string only): line breaks become spaces,
         *              trimmed and cut to maxLength.
         */
        private String readText(Map<String, Object> data, String key, Integer maxLength) {
            Object value = data.get(key);
            if (value == null) {
                return missing(key);
            }
            if (!(value instanceof String)) {
                return invalid(key);
            }
            String text = ((String) value).replaceAll('[\\r\\n]+', ' ').trim();
            if (String.isBlank(text)) {
                return missing(key);
            }
            acceptedCount++;
            return text.left(maxLength).trim();
        }

        /**
         * @description filiacao (same rule as the CNH): array of names -> non-blank trimmed items
         *              joined with a line break (a non-string item makes the key invalid); string ->
         *              line breaks normalized to \n and trimmed. Cut to 32768.
         */
        private String readFiliacao(Map<String, Object> data) {
            Object value = data.get(KEY_FILIACAO);
            if (value == null) {
                return missing(KEY_FILIACAO);
            }
            String text;
            if (value instanceof String) {
                text = ((String) value).replace('\r\n', LINE_BREAK).replace('\r', LINE_BREAK).trim();
            } else if (value instanceof List<Object>) {
                List<String> names = new List<String>();
                for (Object item : (List<Object>) value) {
                    if (item == null) {
                        continue;
                    }
                    if (!(item instanceof String)) {
                        return invalid(KEY_FILIACAO);
                    }
                    String name = ((String) item).trim();
                    if (String.isNotBlank(name)) {
                        names.add(name);
                    }
                }
                text = String.join(names, LINE_BREAK);
            } else {
                return invalid(KEY_FILIACAO);
            }
            if (String.isBlank(text)) {
                return missing(KEY_FILIACAO);
            }
            acceptedCount++;
            return text.left(FILIACAO_IDENTIDADE_MAX_LENGTH).trim();
        }

        private String missing(String key) {
            missingKeys.add(key);
            return null;
        }

        private String invalid(String key) {
            invalidKeys.add(key);
            return null;
        }
    }

    /**
     * @description Plain text -> safe Rich Text: cut to maxLength characters, HTML-escaped
     *              (escapeHtml4: no HTML coming from the reply is ever stored as HTML) and line
     *              breaks turned into <br>. When escaping makes it longer than maxLength, the result
     *              is cut without leaving an HTML entity or a <br> tag in half.
     * @param plainText Text with \n line breaks; blank -> ''
     * @param maxLength Maximum length of the returned HTML
     * @return The HTML value (at most maxLength characters)
     */
    @TestVisible
    private static String toRichText(String plainText, Integer maxLength) {
        if (String.isBlank(plainText) || maxLength == null || maxLength <= 0) {
            return '';
        }
        String html = plainText.left(maxLength).escapeHtml4().replace(LINE_BREAK, HTML_LINE_BREAK);
        if (html.length() <= maxLength) {
            return html;
        }
        String cut = html.left(maxLength);
        Integer ampersand = cut.lastIndexOf('&');
        if (ampersand >= 0 && cut.indexOf(';', ampersand) < 0) {
            cut = cut.left(ampersand);
        }
        Integer tagStart = cut.lastIndexOf('<');
        if (tagStart >= 0 && cut.indexOf('>', tagStart) < 0) {
            cut = cut.left(tagStart);
        }
        return cut;
    }

    /**
     * @description Signals an expected, recordable failure (no callout or invalid reply).
     */
    private class N8NCalloutException extends Exception {}

    /**
     * @description Result of one processed item, kept until the single Account DML at the end.
     */
    private class ItemOutcome {
        WorkItem item;
        String fileLabel;
        CalloutResult result;
        /**
         * @description Nota fiscal slot reserved by assignNfSlots (button 'Nota fiscal' only);
         *              null otherwise. Above MAX_NF_SLOTS = limit reached (nothing written).
         */
        Integer nfSlot;

        ItemOutcome(WorkItem item, String fileLabel, CalloutResult result) {
            this.item = item;
            this.fileLabel = fileLabel;
            this.result = result;
        }
    }

    private List<WorkItem> workItems;

    /**
     * @description Nota fiscal slot counter of the current click (Account Id -> last slot number
     *              consumed by a button 'Nota fiscal'). Empty for a new click; received from the
     *              previous job when chained, and handed to the next one by chainRemaining.
     *              A key PRESENT (even with value 0) means the slots of that Account were already
     *              cleared in this click, so a chained job never clears them again. A job
     *              serialized before this rule existed may carry null (treated as empty) or a map
     *              without the key of an Account that had no NF yet (that Account is then cleared
     *              once, when no NF of the click has been written for it).
     */
    private Map<Id, Integer> nfSlotsUsed;

    /** @description Cumulative wall-clock time (ms) spent in callouts by this job. */
    private Long calloutMillisUsed = 0;

    /**
     * @description "<fileName>.<ext>" of the item being loaded, recorded by assertSupportedType
     *              just before it rejects the type (OpenAI path only), so the status keeps the
     *              file name. Reset by processItem for every item; never holds file content.
     */
    private String rejectedFileLabel;

    /**
     * @description Reading path of this job, resolved once at the start of execute(). Null
     *              (before execute) is treated as N8N.
     */
    private LeituraArquivoConfig.Caminho caminho;

    /**
     * @description Creates the job.
     * @param workItems Items to send. Null or empty lists are allowed (the job does nothing).
     */
    public N8NFileCalloutQueueable(List<WorkItem> workItems) {
        this(workItems, null);
    }

    /**
     * @description Creates the job continuing a click: the Nota fiscal slot counter of the
     *              previous job is kept, so the next 'Nota fiscal' goes to the following slot.
     * @param workItems   Items to send. Null or empty lists are allowed (the job does nothing).
     * @param nfSlotsUsed Account Id -> last Nota fiscal slot used in this click; null = new click
     */
    @TestVisible
    private N8NFileCalloutQueueable(List<WorkItem> workItems, Map<Id, Integer> nfSlotsUsed) {
        this.workItems = workItems == null ? new List<WorkItem>() : workItems;
        this.nfSlotsUsed = nfSlotsUsed == null ? new Map<Id, Integer>() : nfSlotsUsed;
    }

    /**
     * @description AUTOMATIC entry point used by the trigger handlers. Sends only when the active
     *              path is N8N; when Rest Open AI is the active path nothing is enqueued (files are
     *              then processed only by the "Validar Arquivos" button, see enqueueOnDemand).
     *              Otherwise enqueues like enqueueOnDemand, but WITHOUT marking the items as
     *              onDemand (a 'Nota fiscal' keeps the single-slot rule). Never throws.
     * @param workItems Items to send
     * @return The AsyncApexJob Id, or null when nothing was enqueued
     */
    public static Id enqueue(List<WorkItem> workItems) {
        if (workItems == null || workItems.isEmpty()) {
            return null;
        }
        if (LeituraArquivoConfig.caminhoAtivo() == LeituraArquivoConfig.Caminho.OPENAI) {
            System.debug(LoggingLevel.INFO, 'N8N | Rest Open AI path is active: automatic sending is off; '
                + workItems.size() + ' item(s) not enqueued (use the Validar Arquivos button)');
            return null;
        }
        return enqueueItems(workItems);
    }

    /**
     * @description ON-DEMAND entry point (the "Validar Arquivos" button): marks every item as
     *              onDemand (each 'Nota fiscal' of the click goes to its own Nota fiscal slot) and
     *              enqueues ONE job for all items, if any, whatever the active path (the job
     *              resolves the path itself), and only when the transaction still has Queueable
     *              capacity. Never throws: a sending problem must not fail or roll back the
     *              user's transaction.
     * @param workItems Items to send (their onDemand flag is set to true)
     * @return The AsyncApexJob Id, or null when nothing was enqueued
     */
    public static Id enqueueOnDemand(List<WorkItem> workItems) {
        if (workItems == null || workItems.isEmpty()) {
            return null;
        }
        for (WorkItem item : workItems) {
            if (item != null) {
                item.onDemand = true;
            }
        }
        return enqueueItems(workItems);
    }

    /**
     * @description Enqueues ONE job for all items when the transaction still has Queueable
     *              capacity. Never throws.
     * @param workItems Items to send (not empty)
     * @return The AsyncApexJob Id, or null when nothing was enqueued
     */
    private static Id enqueueItems(List<WorkItem> workItems) {
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            System.debug(LoggingLevel.ERROR,
                'N8N | Queueable limit reached; ' + workItems.size() + ' item(s) were not sent to N8N');
            return null;
        }
        try {
            return submit(workItems, null);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'N8N | Could not enqueue ' + workItems.size()
                + ' item(s); they were not sent to N8N: ' + e.getTypeName() + ': ' + e.getMessage());
            return null;
        }
    }

    /**
     * @description Processes work items until a per-job budget is reached, chains the rest,
     *              then writes all Account results in one DML.
     * @param context Queueable context
     */
    public void execute(QueueableContext context) {
        if (workItems.isEmpty()) {
            return;
        }
        // One path for every item of this job (a chained job reads the metadata again).
        caminho = LeituraArquivoConfig.caminhoAtivo();
        // Defensive: a job serialized before the slot counter existed has no map.
        if (nfSlotsUsed == null) {
            nfSlotsUsed = new Map<Id, Integer>();
        }

        List<ItemOutcome> outcomes = new List<ItemOutcome>();
        Integer processed = 0;
        while (!workItems.isEmpty() && (processed == 0 || hasBudgetForNextItem(processed))) {
            WorkItem current = workItems.remove(0);
            processed++;
            try {
                ItemOutcome outcome = processItem(current);
                if (outcome != null) {
                    outcomes.add(outcome);
                }
            } catch (Exception e) {
                // Last-resort guard: one item must never stop the others.
                String detail = e.getTypeName() + ': ' + e.getMessage();
                System.debug(LoggingLevel.ERROR, 'N8N | ' + describe(current) + ' | unexpected failure: ' + detail);
                if (isWritable(current)) {
                    outcomes.add(new ItemOutcome(current, fallbackLabel(current),
                        new CalloutResult(RESPONSE_ERROR, truncate(withPathPrefix(detail), DETAIL_MAX_LENGTH))));
                }
            }
        }

        // Nota fiscal slots of this click are reserved BEFORE chaining: the next job continues
        // from the slot after the last one used here (and knows which Accounts were cleared).
        Set<Id> accountsToClearNfSlots = assignNfSlots(outcomes);

        // Items that could not be chained are recorded as errors instead of being dropped.
        for (WorkItem notSent : chainRemaining()) {
            if (isWritable(notSent)) {
                outcomes.add(new ItemOutcome(notSent, fallbackLabel(notSent),
                    new CalloutResult(RESPONSE_ERROR, withPathPrefix(DETAIL_NOT_SENT_QUEUE_LIMIT))));
            }
        }

        writeOutcomes(outcomes, accountsToClearNfSlots);
    }

    /**
     * @description True when the job may start another item (checked before every item but
     *              the first, so every job always makes progress).
     * @param processed Items already processed by this job
     * @return True when all budgets still allow another item
     */
    private Boolean hasBudgetForNextItem(Integer processed) {
        if (processed >= maxItemsPerJob) {
            return false;
        }
        if (Limits.getHeapSize() > maxHeapBytesPerJob) {
            return false;
        }
        if (Limits.getCallouts() >= maxCalloutsPerJob) {
            return false;
        }
        return remainingCalloutMillis() >= MIN_CALLOUT_TIME_LEFT_MS;
    }

    /**
     * @description Loads content and performs the callout for one item. Performs NO DML.
     * @param item Work item to process
     * @return The outcome to record, or null for an invalid item (nothing to record)
     */
    private ItemOutcome processItem(WorkItem item) {
        if (!isWritable(item) || item.recordId == null) {
            System.debug(LoggingLevel.ERROR, 'N8N | ' + describe(item) + ' | invalid work item, skipped');
            return null;
        }

        String fileLabel = String.valueOf(item.recordId);
        CalloutResult result;
        FilePayload payload;
        rejectedFileLabel = null;
        try {
            payload = loadPayload(item);
            payload.accountId = String.valueOf(item.accountId);
            fileLabel = buildFileLabel(payload.fileName, payload.fileExtension);
            result = isOpenAiPath() ? sendToOpenAI(payload) : sendToN8N(payload);
        } catch (N8NCalloutException e) {
            result = new CalloutResult(RESPONSE_ERROR, e.getMessage());
            // Unsupported type (OpenAI): keep the file name instead of the record Id.
            if (rejectedFileLabel != null) {
                fileLabel = rejectedFileLabel;
            }
        } catch (CalloutException e) {
            result = new CalloutResult(RESPONSE_ERROR, 'Callout failed: ' + e.getMessage());
        } catch (Exception e) {
            result = new CalloutResult(RESPONSE_ERROR, e.getTypeName() + ': ' + e.getMessage());
        } finally {
            rejectedFileLabel = null;
            // Release the (possibly large) Blob before the next item is loaded.
            if (payload != null) {
                payload.content = null;
            }
            payload = null;
        }

        result.detail = truncate(withPathPrefix(result.detail), DETAIL_MAX_LENGTH);
        return new ItemOutcome(item, fileLabel, result);
    }

    /**
     * @description True when this job runs on the OpenAI path.
     */
    private Boolean isOpenAiPath() {
        return caminho == LeituraArquivoConfig.Caminho.OPENAI;
    }

    /**
     * @description Adds OPENAI_DETAIL_PREFIX on the OpenAI path (before the 120-character cut);
     *              the N8N path keeps the detail unchanged.
     * @param detail Detail text; null is treated as ''
     * @return The detail for this job's path
     */
    private String withPathPrefix(String detail) {
        if (!isOpenAiPath()) {
            return detail;
        }
        return OPENAI_DETAIL_PREFIX + (detail == null ? '' : detail);
    }

    /**
     * @description Writes all outcomes on their Accounts in one DML and logs every item.
     *              When one Account has several outcomes in this job, N8N_Response__c ('sim',
     *              'não', 'Nota fiscal', 'RG' or 'ERROR') and N8N_Last_File_Status__c follow the LAST
     *              outcome; the CNH fields come from the last 'sim' outcome and the 7 "Carteira de
     *              identidade" fields from the last 'RG' outcome, independently (a CNH, an NF and
     *              an RG in the same job are all written; two RGs are not merged field by field).
     *              Nota fiscal fields:
     *              - button items (onDemand): EVERY 'Nota fiscal' outcome is kept, in processing
     *                order, and written into the next free slot of this click (nfSlotsUsed, which
     *                continues the counter of the previous chained job): slot 1 = the current 11
     *                fields, slot n = <Field>_<n>__c. From the (MAX_NF_SLOTS + 1)th NF of the click
     *                on nothing is written and the detail becomes DETAIL_NF_NOT_STORED_LIMIT
     *                (N8N_Response__c stays 'Nota fiscal');
     *              - trigger items: the last 'Nota fiscal' outcome is written into slot 1.
     *              'não', 'sim', 'RG' and ERROR outcomes never consume a slot nor write NF values.
     *              Accounts in accountsToClearNfSlots (first job of a click with button items for
     *              that Account, see assignNfSlots) get the 11 fields of slots 1..MAX_NF_SLOTS set
     *              to null FIRST, then the NFs of this job are written on top (the new NFs win),
     *              in the same Account record: still ONE DML. Trigger items never clear slots.
     *              The log line never contains CNH / NF / RG values.
     * @param outcomes               Outcomes in processing order
     * @param accountsToClearNfSlots Accounts whose Nota fiscal slots are cleared in this job (may be null)
     */
    private void writeOutcomes(List<ItemOutcome> outcomes, Set<Id> accountsToClearNfSlots) {
        if (outcomes.isEmpty()) {
            return;
        }
        Map<Id, Account> accountsById = new Map<Id, Account>();
        Map<Id, CnhData> cnhByAccountId = new Map<Id, CnhData>();
        Map<Id, NfData> nfByAccountId = new Map<Id, NfData>();
        Map<Id, List<NfData>> nfSlotDataByAccountId = new Map<Id, List<NfData>>();
        Map<Id, List<Integer>> nfSlotNumbersByAccountId = new Map<Id, List<Integer>>();
        Map<Id, RgData> rgByAccountId = new Map<Id, RgData>();
        for (ItemOutcome outcome : outcomes) {
            Id accountId = outcome.item.accountId;
            NfData nf = nfToWrite(outcome.result);
            if (nf != null && outcome.item.onDemand == true) {
                // Button: the slot was reserved by assignNfSlots (null / over the limit = not written).
                if (outcome.nfSlot != null && outcome.nfSlot <= MAX_NF_SLOTS) {
                    if (!nfSlotDataByAccountId.containsKey(accountId)) {
                        nfSlotDataByAccountId.put(accountId, new List<NfData>());
                        nfSlotNumbersByAccountId.put(accountId, new List<Integer>());
                    }
                    nfSlotDataByAccountId.get(accountId).add(nf);
                    nfSlotNumbersByAccountId.get(accountId).add(outcome.nfSlot);
                }
            } else if (nf != null) {
                nfByAccountId.put(accountId, nf); // triggers: the last 'Nota fiscal' wins (slot 1)
            }
            accountsById.put(accountId, new Account(
                Id = accountId,
                N8N_Response__c = outcome.result.response,
                N8N_Last_File_Status__c = buildStatus(outcome.fileLabel, outcome.result.detail)
            ));
            CnhData cnh = cnhToWrite(outcome.result);
            if (cnh != null) {
                cnhByAccountId.put(accountId, cnh); // the last 'sim' wins
            }
            RgData rgValues = rgToWrite(outcome.result);
            if (rgValues != null) {
                rgByAccountId.put(accountId, rgValues); // the last 'RG' wins
            }
        }
        // Clearing runs BEFORE every NF write so the NFs of this job overwrite the nulls.
        if (accountsToClearNfSlots != null) {
            for (Id accountId : accountsToClearNfSlots) {
                clearNfSlots(accountsById.get(accountId));
            }
        }
        for (Id accountId : cnhByAccountId.keySet()) {
            cnhByAccountId.get(accountId).applyTo(accountsById.get(accountId));
        }
        for (Id accountId : nfByAccountId.keySet()) {
            nfByAccountId.get(accountId).applyTo(accountsById.get(accountId));
        }
        for (Id accountId : nfSlotDataByAccountId.keySet()) {
            Account target = accountsById.get(accountId);
            List<NfData> slotData = nfSlotDataByAccountId.get(accountId);
            List<Integer> slotNumbers = nfSlotNumbersByAccountId.get(accountId);
            for (Integer i = 0; i < slotData.size(); i++) {
                slotData[i].applyToSlot(target, slotNumbers[i]);
            }
        }
        for (Id accountId : rgByAccountId.keySet()) {
            rgByAccountId.get(accountId).applyTo(accountsById.get(accountId));
        }

        Set<Id> savedIds = new AccountResultWriter().write(accountsById.values());

        for (ItemOutcome outcome : outcomes) {
            Boolean saved = savedIds.contains(outcome.item.accountId);
            LoggingLevel level = (outcome.result.response == RESPONSE_ERROR || !saved) ? LoggingLevel.ERROR : LoggingLevel.INFO;
            System.debug(level, 'N8N | ' + describe(outcome.item) + ' | file=' + outcome.fileLabel
                + ' | response=' + outcome.result.response + ' | detail=' + outcome.result.detail
                + ' | accountSaved=' + saved);
        }
    }

    /**
     * @description CNH data that may be written for a result: only 'sim' with e_cnh = true.
     *              'não' (e_cnh = false), 'Nota fiscal', legacy replies and every ERROR path never
     *              touch the CNH fields (a non-CNH document never unchecks CNH__c).
     * @param result Callout result
     * @return The CNH data to write, or null
     */
    private static CnhData cnhToWrite(CalloutResult result) {
        if (result == null || result.cnh == null || result.cnh.isCnh != true) {
            return null;
        }
        return RESPONSE_SIM.equals(result.response) ? result.cnh : null;
    }

    /**
     * @description Nota Fiscal data that may be written for a result: only 'Nota fiscal' results
     *              that carry NfData. Every other result never touches the Nota fiscal fields.
     * @param result Callout result
     * @return The NF data to write, or null
     */
    private static NfData nfToWrite(CalloutResult result) {
        if (result == null || result.nf == null) {
            return null;
        }
        return RESPONSE_NOTA_FISCAL.equals(result.response) ? result.nf : null;
    }

    /**
     * @description RG data that may be written for a result: only 'RG' results that carry
     *              RgData. Every other result ('sim', 'Nota fiscal', 'não', ERROR, legacy) never
     *              touches the 7 "Carteira de identidade" fields.
     * @param result Callout result
     * @return The RG data to write, or null
     */
    private static RgData rgToWrite(CalloutResult result) {
        if (result == null || result.rg == null) {
            return null;
        }
        return RESPONSE_RG.equals(result.response) ? result.rg : null;
    }

    /**
     * @description Reserves, in processing order, one Nota fiscal slot of this click for every
     *              'Nota fiscal' outcome of a button item (onDemand), and sets the limit detail
     *              (DETAIL_NF_NOT_STORED_LIMIT, no values) on the ones beyond MAX_NF_SLOTS. Runs
     *              BEFORE chainRemaining so the chained job receives the updated counter. Other
     *              outcomes ('não', 'sim', 'RG', ERROR, trigger items) never consume a slot.
     *              Also decides the slot CLEARING of the click: the first time a button item
     *              (any result, NF or not) of an Account is processed in a click, i.e. its key is
     *              not yet in nfSlotsUsed, the Account is returned for clearing and its key is
     *              added with value 0. Chained jobs receive the key and never clear again. Rule
     *              for a click without any NF (only RG / CNH / 'não' / ERROR): the slots are
     *              cleared too, because the result of that click is "no NF". Trigger items
     *              (onDemand false) never add a key nor cause clearing.
     * @param outcomes Outcomes in processing order
     * @return Accounts whose 10 Nota fiscal slots must be cleared in this job (never null)
     */
    private Set<Id> assignNfSlots(List<ItemOutcome> outcomes) {
        Set<Id> accountsToClear = new Set<Id>();
        for (ItemOutcome outcome : outcomes) {
            if (outcome.item.onDemand != true) {
                continue;
            }
            Id accountId = outcome.item.accountId;
            if (!nfSlotsUsed.containsKey(accountId)) {
                nfSlotsUsed.put(accountId, 0); // marks "already cleared in this click"
                accountsToClear.add(accountId);
            }
            if (nfToWrite(outcome.result) == null) {
                continue;
            }
            outcome.nfSlot = nextNfSlot(accountId);
            if (outcome.nfSlot > MAX_NF_SLOTS) {
                outcome.result.detail = truncate(withPathPrefix(DETAIL_NF_NOT_STORED_LIMIT), DETAIL_MAX_LENGTH);
            }
        }
        return accountsToClear;
    }

    /**
     * @description Sets the 11 Nota fiscal fields of slots 1..MAX_NF_SLOTS to null on the Account
     *              about to be updated (no query, no DML). Each field goes through putNfField, so a
     *              missing / non-writable field is skipped without failing the job. Writes ONLY
     *              Nota fiscal fields; nulls only, so nothing private is handled here.
     * @param target Account that is about to be updated (null = nothing to do)
     */
    private static void clearNfSlots(Account target) {
        if (target == null) {
            return;
        }
        for (Integer slot = 1; slot <= MAX_NF_SLOTS; slot++) {
            for (String base : NF_FIELD_BASE_NAMES) {
                putNfField(target, nfSlotFieldName(base, slot), null);
            }
        }
    }

    /**
     * @description API name of a Nota fiscal field in a slot: slot 1 = '<base>__c' (the current
     *              fields), slot n >= 2 = '<base>_<n>__c' (e.g. CPF_CNPJ_2__c).
     * @param base Base name from NF_FIELD_BASE_NAMES
     * @param slot Slot number (1..MAX_NF_SLOTS)
     * @return The field API name
     */
    private static String nfSlotFieldName(String base, Integer slot) {
        return slot == 1 ? base + '__c' : base + '_' + slot + '__c';
    }

    /**
     * @description Dynamic SObject.put of one Nota fiscal field that never throws: when the field
     *              cannot be set (missing field, wrong type, etc.) only that field is skipped and
     *              the job goes on. PRIVACY (LGPD): the log carries the field NAME and the
     *              exception TYPE only, never the value nor the exception message.
     * @param target    Account that is about to be updated
     * @param fieldName Field API name
     * @param value     Value to set (null clears the field)
     * @return True when the field was set
     */
    @TestVisible
    private static Boolean putNfField(Account target, String fieldName, Object value) {
        if (target == null || String.isBlank(fieldName)) {
            return false;
        }
        try {
            target.put(fieldName, value);
            return true;
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'N8N | Nota fiscal field skipped: ' + fieldName
                + ' (' + e.getTypeName() + ')');
            return false;
        }
    }

    /**
     * @description Consumes and returns the next Nota fiscal slot of this click for the Account
     *              (1 for the first NF of the click). The counter keeps growing past
     *              MAX_NF_SLOTS, so every later NF of the click is recognized as over the limit.
     * @param accountId Account Id
     * @return The slot number (values above MAX_NF_SLOTS mean "limit reached")
     */
    private Integer nextNfSlot(Id accountId) {
        Integer used = nfSlotsUsed.get(accountId);
        Integer slot = (used == null ? 0 : used) + 1;
        nfSlotsUsed.put(accountId, slot);
        return slot;
    }

    private static Boolean isWritable(WorkItem item) {
        return item != null && item.accountId != null;
    }

    /**
     * @description Label used when the file was not loaded: "<sourceType>/<recordId>".
     */
    private static String fallbackLabel(WorkItem item) {
        return item.sourceType + '/' + item.recordId;
    }

    private Integer remainingCalloutMillis() {
        Long left = TRANSACTION_CALLOUT_BUDGET_MS - calloutMillisUsed;
        return left <= 0 ? 0 : left.intValue();
    }

    /**
     * @description Loads the content for the work item. Size is checked BEFORE the body is
     *              queried, so an oversized file never reaches the heap.
     * @param item Work item
     * @return Loaded payload
     */
    private FilePayload loadPayload(WorkItem item) {
        if (item.sourceType == SourceType.FILE.name()) {
            return loadFile(item.recordId);
        }
        if (item.sourceType == SourceType.ATTACHMENT.name()) {
            return loadAttachment(item.recordId);
        }
        if (item.sourceType == SourceType.NOTE.name()) {
            return loadNote(item.recordId);
        }
        throw new N8NCalloutException('Unknown source type: ' + item.sourceType);
    }

    /**
     * @description Loads the latest ContentVersion of a ContentDocument.
     * @param contentDocumentId ContentDocument Id
     * @return Payload
     */
    private FilePayload loadFile(Id contentDocumentId) {
        List<ContentVersion> versions = [
            SELECT Id, Title, FileExtension, ContentSize
            FROM ContentVersion
            WHERE ContentDocumentId = :contentDocumentId AND IsLatest = TRUE
            WITH USER_MODE
            LIMIT 1
        ];
        if (versions.isEmpty()) {
            throw new N8NCalloutException('File not found or not accessible');
        }

        FilePayload payload = new FilePayload();
        payload.fileExtension = versions[0].FileExtension == null ? '' : versions[0].FileExtension;
        // Titles often already contain the extension ("CNH-e.pdf" + "pdf"): avoid "CNH-e.pdf.pdf".
        payload.fileName = stripExtension(versions[0].Title, payload.fileExtension);
        payload.sizeBytes = versions[0].ContentSize;
        assertSupportedType(payload);
        assertSize(payload);

        Id versionId = versions[0].Id;
        payload.content = [
            SELECT VersionData FROM ContentVersion WHERE Id = :versionId WITH USER_MODE LIMIT 1
        ].VersionData;
        return payload;
    }

    /**
     * @description Loads a classic Attachment.
     * @param attachmentId Attachment Id
     * @return Payload
     */
    private FilePayload loadAttachment(Id attachmentId) {
        List<Attachment> attachments = [
            SELECT Id, Name, BodyLength
            FROM Attachment
            WHERE Id = :attachmentId
            WITH USER_MODE
            LIMIT 1
        ];
        if (attachments.isEmpty()) {
            throw new N8NCalloutException('Attachment not found or not accessible');
        }

        String name = attachments[0].Name == null ? '' : attachments[0].Name;
        Integer dotIndex = name.lastIndexOf('.');

        FilePayload payload = new FilePayload();
        payload.fileName = dotIndex >= 0 ? name.substring(0, dotIndex) : name;
        payload.fileExtension = attachmentExtension(name);
        payload.sizeBytes = attachments[0].BodyLength;
        assertSupportedType(payload);
        assertSize(payload);

        payload.content = [
            SELECT Body FROM Attachment WHERE Id = :attachmentId WITH USER_MODE LIMIT 1
        ].Body;
        return payload;
    }

    /**
     * @description Loads a classic Note as a .txt file.
     * @param noteId Note Id
     * @return Payload
     */
    private FilePayload loadNote(Id noteId) {
        List<Note> notes = [
            SELECT Id, Title, Body
            FROM Note
            WHERE Id = :noteId
            WITH USER_MODE
            LIMIT 1
        ];
        if (notes.isEmpty()) {
            throw new N8NCalloutException('Note not found or not accessible');
        }

        FilePayload payload = new FilePayload();
        payload.fileName = stripExtension(notes[0].Title, NOTE_EXTENSION);
        payload.fileExtension = NOTE_EXTENSION;
        assertSupportedType(payload);
        payload.content = Blob.valueOf(notes[0].Body ?? '');
        payload.sizeBytes = payload.content.size();
        assertSize(payload);
        return payload;
    }

    /**
     * @description Throws DETAIL_FILE_TOO_LARGE when the content exceeds the size limit of this
     *              job's path (see effectiveMaxFileSizeBytes). Called BEFORE the body is read for
     *              Files and Attachments, so an oversized file is never loaded nor sent.
     * @param payload Payload with sizeBytes populated
     */
    private void assertSize(FilePayload payload) {
        Integer maxBytes = effectiveMaxFileSizeBytes();
        if (payload.sizeBytes != null && maxBytes != null && payload.sizeBytes > maxBytes) {
            throw new N8NCalloutException(DETAIL_FILE_TOO_LARGE);
        }
    }

    /**
     * @description Size limit (bytes) for this job's path: N8N -> maxFileSizeBytes (3 MB by
     *              default, unchanged); OpenAI -> the smaller of maxFileSizeBytes and
     *              openAiMaxFileSizeBytes (2 MB by default). A null value is ignored.
     * @return Maximum content size in bytes, or null when no limit is configured
     */
    private Integer effectiveMaxFileSizeBytes() {
        if (!isOpenAiPath() || openAiMaxFileSizeBytes == null) {
            return maxFileSizeBytes;
        }
        if (maxFileSizeBytes == null) {
            return openAiMaxFileSizeBytes;
        }
        return Math.min(maxFileSizeBytes, openAiMaxFileSizeBytes);
    }

    /**
     * @description OpenAI path only: throws DETAIL_UNSUPPORTED_FILE_TYPE when the extension is
     *              neither PDF nor a supported image, BEFORE the content is read (no heap, no
     *              callout). The N8N path accepts every type (unchanged).
     * @param payload Payload with fileExtension populated
     */
    private void assertSupportedType(FilePayload payload) {
        if (!isOpenAiPath()) {
            return;
        }
        if (!isOpenAiSupportedExtension(payload.fileExtension)) {
            // Name/extension only (metadata already queried): keeps the file name in the status.
            rejectedFileLabel = buildFileLabel(payload.fileName, payload.fileExtension);
            throw new N8NCalloutException(DETAIL_UNSUPPORTED_FILE_TYPE);
        }
    }

    /**
     * @description True when the OpenAI path sends this extension (pdf, png, jpg, jpeg, webp, gif;
     *              case-insensitive). Public: ValidarArquivosController uses the SAME rule to skip
     *              unsupported items before enqueueing on the OpenAI path (single source of truth).
     * @param extension Extension without the dot; null/blank -> false
     * @return True when supported
     */
    public static Boolean isOpenAiSupportedExtension(String extension) {
        if (String.isBlank(extension)) {
            return false;
        }
        String lower = extension.trim().toLowerCase(MATCH_LOCALE);
        return lower == OPENAI_PDF_EXTENSION || OPENAI_IMAGE_MIME_BY_EXTENSION.containsKey(lower);
    }

    /**
     * @description Extension of a classic Attachment name: the text after the LAST dot, or ''
     *              when there is no dot (same rule used by loadAttachment). Public so that
     *              ValidarArquivosController classifies Attachments exactly like this job.
     * @param attachmentName Attachment Name; null -> ''
     * @return Extension without the dot (original case), or ''
     */
    public static String attachmentExtension(String attachmentName) {
        if (attachmentName == null) {
            return '';
        }
        Integer dotIndex = attachmentName.lastIndexOf('.');
        return dotIndex >= 0 ? attachmentName.substring(dotIndex + 1) : '';
    }

    /**
     * @description Builds the JSON body, performs the POST and parses the reply.
     * @param payload Loaded payload (content is released after encoding)
     * @return Callout result
     */
    private CalloutResult sendToN8N(FilePayload payload) {
        Map<String, Object> body = new Map<String, Object>{
            'fileName' => payload.fileName,
            'fileExtension' => payload.fileExtension,
            'fileBody' => EncodingUtil.base64Encode(payload.content == null ? Blob.valueOf('') : payload.content)
        };
        // Account Id travels ONLY in the JSON body (never in the URL or headers); omitted when null.
        if (String.isNotBlank(payload.accountId)) {
            body.put('accountId', payload.accountId);
        }
        payload.content = null; // keep only one large copy on the heap at a time

        HttpRequest request = newJsonPost(NAMED_CREDENTIAL_ENDPOINT);
        request.setBody(JSON.serialize(body));
        body = null;
        HttpResponse response = sendTimed(request);
        request = null; // release the request body before the reply is parsed

        return parseResponse(response);
    }

    /**
     * @description OpenAI path: builds the Responses API request (document as a data URL, strict
     *              json_schema 'documento': CNH keys + tipo_documento + nota_fiscal + rg, store = false),
     *              performs the POST and parses the
     *              reply with the same rules as N8N but WITHOUT any response-body excerpt.
     *              PRIVACY: the request body (Base64, prompt) and the raw reply are never logged.
     * @param payload Loaded payload (content is released after encoding)
     * @return Callout result (detail without the "OpenAI: " prefix; processItem adds it)
     */
    private CalloutResult sendToOpenAI(FilePayload payload) {
        // Defensive: the loaders already reject unsupported types before reading the content.
        if (!isOpenAiSupportedExtension(payload.fileExtension)) {
            throw new N8NCalloutException(DETAIL_UNSUPPORTED_FILE_TYPE);
        }
        String extension = payload.fileExtension.trim().toLowerCase(MATCH_LOCALE);
        Boolean isPdf = extension == OPENAI_PDF_EXTENSION;
        String mimeType = isPdf ? OPENAI_PDF_MIME : OPENAI_IMAGE_MIME_BY_EXTENSION.get(extension);

        // Keep only one large copy on the heap at a time.
        String base64 = EncodingUtil.base64Encode(payload.content == null ? Blob.valueOf('') : payload.content);
        payload.content = null;
        String dataUrl = 'data:' + mimeType + ';base64,' + base64;
        base64 = null;

        Map<String, Object> filePart = isPdf
            ? new Map<String, Object>{
                'type' => 'input_file',
                'filename' => OPENAI_FILE_NAME + '.' + extension,
                'file_data' => dataUrl
            }
            : new Map<String, Object>{
                'type' => 'input_image',
                'image_url' => dataUrl
            };
        dataUrl = null;

        Map<String, Object> body = new Map<String, Object>{
            'model' => OPENAI_MODEL,
            'store' => false,
            'instructions' => OPENAI_INSTRUCTIONS,
            'input' => new List<Object>{
                new Map<String, Object>{
                    'role' => 'user',
                    'content' => new List<Object>{
                        filePart,
                        new Map<String, Object>{ 'type' => 'input_text', 'text' => OPENAI_USER_TEXT }
                    }
                }
            },
            'text' => new Map<String, Object>{ 'format' => openAiResponseFormat() }
        };
        filePart = null;

        HttpRequest request = newJsonPost(OPENAI_ENDPOINT);
        request.setBody(JSON.serialize(body));
        body = null;
        HttpResponse response = sendTimed(request);
        request = null; // release the request body before the reply is parsed

        return parseResponse(response, false);
    }

    /**
     * @description text.format of the OpenAI request: strict json_schema 'documento' with 13
     *              top-level keys, all required, no additional properties:
     *              - the 10 CNH keys read by CnhData: e_cnh boolean; filiacao a list of names or
     *                null; the other keys (nome, cpf, numero_registro, validade, data_emissao,
     *                doc_identidade, cat_hab, nacionalidade) string or null;
     *              - tipo_documento: string enum cnh | nota_fiscal | rg | outro;
     *              - nota_fiscal: object with the 11 NF keys read by NfData (string or null), all
     *                required, no additional properties;
     *              - rg: object with the 5 RG keys read by RgData (filiacao a list of names or
     *                null; the others string or null), all required, no additional properties.
     * @return The format object
     */
    @TestVisible
    private static Map<String, Object> openAiResponseFormat() {
        Map<String, Object> nullableString = new Map<String, Object>{
            'type' => new List<Object>{ 'string', 'null' }
        };
        Map<String, Object> nullableNameList = new Map<String, Object>{
            'type' => new List<Object>{ 'array', 'null' },
            'items' => new Map<String, Object>{ 'type' => 'string' }
        };
        Map<String, Object> nfProperties = new Map<String, Object>();
        List<Object> nfRequiredKeys = new List<Object>();
        for (String nfKey : NF_KEYS) {
            nfProperties.put(nfKey, nullableString);
            nfRequiredKeys.add(nfKey);
        }
        Map<String, Object> rgProperties = new Map<String, Object>();
        List<Object> rgRequiredKeys = new List<Object>();
        for (String rgKey : RG_KEYS) {
            rgProperties.put(rgKey, KEY_FILIACAO.equals(rgKey) ? nullableNameList : nullableString);
            rgRequiredKeys.add(rgKey);
        }
        Map<String, Object> properties = new Map<String, Object>{
            KEY_E_CNH => new Map<String, Object>{ 'type' => 'boolean' },
            KEY_NOME => nullableString,
            KEY_CPF => nullableString,
            KEY_NUMERO_REGISTRO => nullableString,
            KEY_VALIDADE => nullableString,
            KEY_DATA_EMISSAO => nullableString,
            KEY_DOC_IDENTIDADE => nullableString,
            KEY_CAT_HAB => nullableString,
            KEY_NACIONALIDADE => nullableString,
            KEY_FILIACAO => nullableNameList,
            KEY_TIPO_DOCUMENTO => new Map<String, Object>{
                'type' => 'string',
                'enum' => new List<Object>{ TIPO_CNH, TIPO_NOTA_FISCAL, TIPO_RG, TIPO_OUTRO }
            },
            KEY_NOTA_FISCAL => new Map<String, Object>{
                'type' => 'object',
                'properties' => nfProperties,
                'required' => nfRequiredKeys,
                'additionalProperties' => false
            },
            KEY_RG => new Map<String, Object>{
                'type' => 'object',
                'properties' => rgProperties,
                'required' => rgRequiredKeys,
                'additionalProperties' => false
            }
        };
        List<Object> requiredKeys = new List<Object>{
            KEY_E_CNH, KEY_NOME, KEY_CPF, KEY_NUMERO_REGISTRO, KEY_VALIDADE,
            KEY_DATA_EMISSAO, KEY_DOC_IDENTIDADE, KEY_CAT_HAB, KEY_NACIONALIDADE, KEY_FILIACAO,
            KEY_TIPO_DOCUMENTO, KEY_NOTA_FISCAL, KEY_RG
        };
        return new Map<String, Object>{
            'type' => 'json_schema',
            'name' => OPENAI_SCHEMA_NAME,
            'strict' => true,
            'schema' => new Map<String, Object>{
                'type' => 'object',
                'properties' => properties,
                'required' => requiredKeys,
                'additionalProperties' => false
            }
        };
    }

    /**
     * @description JSON POST request to a Named Credential endpoint. The timeout never asks for
     *              more than what is left of the 120 s per-transaction callout budget.
     * @param endpoint 'callout:...' endpoint
     * @return The request (body not set)
     */
    private HttpRequest newJsonPost(String endpoint) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint(endpoint);
        request.setMethod('POST');
        request.setHeader('Content-Type', 'application/json; charset=UTF-8');
        Integer timeLeft = remainingCalloutMillis();
        request.setTimeout(timeLeft < CALLOUT_TIMEOUT_MS ? timeLeft : CALLOUT_TIMEOUT_MS);
        return request;
    }

    /**
     * @description Sends the request and adds the elapsed time to calloutMillisUsed (also when
     *              the callout throws).
     * @param request Request to send
     * @return HTTP response
     */
    private HttpResponse sendTimed(HttpRequest request) {
        Long startedAt = System.currentTimeMillis();
        try {
            return new Http().send(request);
        } finally {
            calloutMillisUsed += System.currentTimeMillis() - startedAt;
        }
    }

    /**
     * @description Validates and interprets the N8N reply (see the class header for the shapes).
     *              - non-2xx                     -> ERROR "HTTP <code>[: excerpt]"
     *              - 2xx body > MAX_RESPONSE_BODY_LENGTH -> ERROR DETAIL_RESPONSE_TOO_LARGE (not parsed)
     *              - not JSON                    -> ERROR "Invalid JSON response[: excerpt]"
     *              - object with "response" key  -> legacy rules ("sim"/"não", case-sensitive)
     *              - CNH data object, e_cnh true -> 'sim' + CNH values (result.cnh); nota_fiscal ignored
     *              - e_cnh false, tipo_documento 'nota_fiscal' (case-insensitive), nota_fiscal object
     *                                            -> 'Nota fiscal' + NF values (result.nf), detail
     *                                               DETAIL_NF_OK / "OK - NF n/11[; invalid..][; missing..]";
     *                                               no value read -> ERROR DETAIL_NF_NOT_FOUND
     *              - e_cnh false, tipo_documento 'rg' (case-insensitive), rg object
     *                                            -> 'RG' + RG values (result.rg), detail
     *                                               DETAIL_RG_OK / "OK - RG n/5[; invalid..][; missing..]";
     *                                               no value read -> ERROR DETAIL_RG_NOT_FOUND
     *              - e_cnh false, other tipo_documento -> 'não' DETAIL_NOT_CNH_NOR_NF
     *              - e_cnh false, no tipo_documento   -> 'não' DETAIL_NOT_A_CNH (legacy, unchanged)
     *                ('não' never writes CNH__c nor a CNH / NF / RG field, see cnhToWrite)
     *              Precedence CNH > NF > RG > não; each type writes only its own fields.
     *              - e_cnh not a JSON boolean    -> ERROR DETAIL_INVALID_E_CNH
     *              - no CNH data object          -> ERROR DETAIL_CNH_NOT_FOUND[: n8n message][; keys: <names>]
     *                (key NAMES of the parsed structure only, see describeKeys; never values)
     *              Excerpts follow summarizeBody (JSON bodies: only a "message" value; redaction
     *              guard always applied). CNH values never appear in the detail. The request
     *              payload / file content is never included.
     * @param response HTTP response
     * @return Callout result
     */
    @TestVisible
    private static CalloutResult parseResponse(HttpResponse response) {
        return parseResponse(response, true);
    }

    /**
     * @description parseResponse with control over body excerpts. With allowBodyExcerpt = false
     *              (OpenAI path) the rules are the same but NO text taken from the response body is
     *              ever put in the detail: non-2xx is exactly "HTTP <code>", invalid JSON is exactly
     *              "Invalid JSON response", "CNH data not found" carries only the key-name
     *              diagnostic, and a legacy "response" value is never echoed.
     * @param response         HTTP response
     * @param allowBodyExcerpt False to suppress every body excerpt
     * @return Callout result
     */
    @TestVisible
    private static CalloutResult parseResponse(HttpResponse response, Boolean allowBodyExcerpt) {
        Integer statusCode = response.getStatusCode();
        String rawBody = response.getBody();
        // withBodyExcerpt(prefix, null) returns exactly prefix.
        String excerptSource = allowBodyExcerpt == false ? null : rawBody;
        if (statusCode < 200 || statusCode > 299) {
            return new CalloutResult(RESPONSE_ERROR, withBodyExcerpt(HTTP_PREFIX + statusCode, excerptSource));
        }
        if (rawBody != null && rawBody.length() > MAX_RESPONSE_BODY_LENGTH) {
            // Not deserialized (heap/CPU): no excerpt, no value, no CNH data.
            return new CalloutResult(RESPONSE_ERROR, DETAIL_RESPONSE_TOO_LARGE);
        }

        Object parsed;
        try {
            parsed = JSON.deserializeUntyped(rawBody);
        } catch (Exception e) {
            return new CalloutResult(RESPONSE_ERROR, withBodyExcerpt(DETAIL_INVALID_JSON, excerptSource));
        }

        try {
            return interpretReply(parsed, excerptSource);
        } catch (Exception e) {
            // Never expose the exception message: it could echo part of the reply.
            return new CalloutResult(RESPONSE_ERROR, DETAIL_UNRECOGNIZED_PREFIX + e.getTypeName());
        }
    }

    /**
     * @description Interprets an already parsed 2xx reply.
     * @param parsed  Result of JSON.deserializeUntyped
     * @param rawBody Raw body (used only through the guarded excerpt); null = no excerpt at all
     *                (then a legacy "response" value is not echoed either)
     * @return Callout result
     */
    private static CalloutResult interpretReply(Object parsed, String rawBody) {
        Map<String, Object> root = rootObject(parsed);
        if (root != null && root.containsKey(RESPONSE_KEY)) {
            return legacyResult(root.get(RESPONSE_KEY), rawBody != null);
        }

        Map<String, Object> data = locateCnhData(parsed);
        if (data == null) {
            return new CalloutResult(RESPONSE_ERROR, cnhNotFoundDetail(parsed, rawBody));
        }

        Object flag = data.get(KEY_E_CNH);
        if (!(flag instanceof Boolean)) {
            return new CalloutResult(RESPONSE_ERROR, DETAIL_INVALID_E_CNH);
        }

        CnhData cnh = new CnhData((Boolean) flag);
        if (cnh.isCnh) {
            // e_cnh true always wins: nota_fiscal and rg are ignored even when filled in by mistake.
            cnh.readFrom(data);
        } else if (data.get(KEY_TIPO_DOCUMENTO) != null) {
            return notACnhResult(data, cnh);
        }
        CalloutResult result = new CalloutResult(cnh.isCnh ? RESPONSE_SIM : RESPONSE_NAO, cnh.detail());
        result.cnh = cnh;
        return result;
    }

    /**
     * @description e_cnh = false in a reply WITH tipo_documento (OpenAI 'documento' schema).
     *              Precedence NF > RG > não:
     *              - tipo_documento 'nota_fiscal' (trimmed, case-insensitive) and nota_fiscal is an
     *                object -> 'Nota fiscal' + NfData when at least one value was accepted,
     *                otherwise ERROR DETAIL_NF_NOT_FOUND (no data); rg is ignored;
     *              - tipo_documento 'rg' (trimmed, case-insensitive) and rg is an object -> see
     *                rgResult; nota_fiscal is ignored;
     *              - anything else (including 'rg' without an rg object) -> 'não'
     *                DETAIL_NOT_CNH_NOR_NF (no CNH / NF / RG field is written).
     * @param data   Data object with lower-case keys (e_cnh = false)
     * @param notCnh CnhData(false) kept on 'não' results (never applied, see cnhToWrite)
     * @return Callout result (details carry key names only)
     */
    private static CalloutResult notACnhResult(Map<String, Object> data, CnhData notCnh) {
        Object tipo = data.get(KEY_TIPO_DOCUMENTO);
        String tipoText = tipo instanceof String ? ((String) tipo).trim() : null;
        Object nfObject = data.get(KEY_NOTA_FISCAL);
        Boolean isNotaFiscal = tipoText != null
            && TIPO_NOTA_FISCAL.equalsIgnoreCase(tipoText)
            && nfObject instanceof Map<String, Object>;
        if (!isNotaFiscal) {
            Object rgObject = data.get(KEY_RG);
            Boolean isRg = tipoText != null
                && TIPO_RG.equalsIgnoreCase(tipoText)
                && rgObject instanceof Map<String, Object>;
            if (isRg) {
                return rgResult((Map<String, Object>) rgObject);
            }
            CalloutResult other = new CalloutResult(RESPONSE_NAO, DETAIL_NOT_CNH_NOR_NF);
            other.cnh = notCnh;
            return other;
        }
        NfData nf = new NfData();
        nf.readFrom(lowerCaseKeys((Map<String, Object>) nfObject));
        if (nf.acceptedCount == 0) {
            return new CalloutResult(RESPONSE_ERROR, DETAIL_NF_NOT_FOUND);
        }
        CalloutResult result = new CalloutResult(RESPONSE_NOTA_FISCAL, nf.detail());
        result.nf = nf;
        return result;
    }

    /**
     * @description RG reply (tipo_documento 'rg' with an rg object): 'RG' + RgData when at least
     *              one of the 5 values was accepted (detail DETAIL_RG_OK or "OK - RG n/5[; invalid..]
     *              [; missing..]"); otherwise ERROR DETAIL_RG_NOT_FOUND with no data, so nothing is
     *              written (not even Carteira_de_identidade__c).
     * @param rgObject The rg object (any key case)
     * @return Callout result (details carry key names only)
     */
    private static CalloutResult rgResult(Map<String, Object> rgObject) {
        RgData rgValues = new RgData();
        rgValues.readFrom(lowerCaseKeys(rgObject));
        if (rgValues.acceptedCount == 0) {
            return new CalloutResult(RESPONSE_ERROR, DETAIL_RG_NOT_FOUND);
        }
        CalloutResult result = new CalloutResult(RESPONSE_RG, rgValues.detail());
        result.rg = rgValues;
        return result;
    }

    /**
     * @description Legacy {"response": ...} reply: exact "sim"/"não" (trimmed, case-sensitive).
     *              Any other value is an ERROR "Unexpected response: <value>"; the value is shown
     *              only when it is a scalar and passes the redaction guard.
     * @param rawValue  Value of the "response" key
     * @param showValue False to never echo the value (OpenAI path)
     * @return Callout result
     */
    private static CalloutResult legacyResult(Object rawValue, Boolean showValue) {
        String value = rawValue == null ? null : String.valueOf(rawValue).trim();
        // String.equals is case-sensitive (== is not) so only the exact picklist values are accepted.
        if (RESPONSE_SIM.equals(value)) {
            return new CalloutResult(RESPONSE_SIM, DETAIL_OK);
        }
        if (RESPONSE_NAO.equals(value)) {
            return new CalloutResult(RESPONSE_NAO, DETAIL_OK);
        }
        Boolean structured = rawValue instanceof Map<String, Object> || rawValue instanceof List<Object>;
        if (!showValue || structured || (value != null && containsSensitiveData(value.left(BODY_SCAN_LIMIT)))) {
            return new CalloutResult(RESPONSE_ERROR, DETAIL_UNEXPECTED_RESPONSE.trim().removeEnd(':'));
        }
        // The value itself is the useful information here: no extra excerpt, only a length cap.
        return new CalloutResult(RESPONSE_ERROR, DETAIL_UNEXPECTED_RESPONSE
            + abbreviate(String.valueOf(value), excerptBudget(DETAIL_UNEXPECTED_RESPONSE)));
    }

    /**
     * @description The reply's root object: the body itself when it is an object, its first
     *              element when it is an array whose first element is an object; otherwise null.
     */
    private static Map<String, Object> rootObject(Object parsed) {
        if (parsed instanceof Map<String, Object>) {
            return (Map<String, Object>) parsed;
        }
        if (parsed instanceof List<Object>) {
            List<Object> items = (List<Object>) parsed;
            if (!items.isEmpty() && items[0] instanceof Map<String, Object>) {
                return (Map<String, Object>) items[0];
            }
        }
        return null;
    }

    /**
     * @description Detail for a 2xx JSON reply without CNH data: the existing text (with the
     *              guarded "message" excerpt, unchanged) plus "; keys: <names>" when the parsed
     *              structure has key names and there is room left within DETAIL_MAX_LENGTH.
     * @param parsed  Result of JSON.deserializeUntyped
     * @param rawBody Raw body (used only through the guarded excerpt)
     * @return Detail text, at most DETAIL_MAX_LENGTH characters
     */
    private static String cnhNotFoundDetail(Object parsed, String rawBody) {
        String base = withBodyExcerpt(DETAIL_CNH_NOT_FOUND, rawBody);
        Integer budget = DETAIL_MAX_LENGTH - base.length() - KEYS_SEPARATOR.length();
        String fitted = fitKeyList(describeKeys(parsed), budget);
        return String.isEmpty(fitted) ? base : base + KEYS_SEPARATOR + fitted;
    }

    /**
     * @description Diagnostic of the reply SHAPE: the key NAMES of the parsed structure, never a
     *              value. Starts at rootObject (the body object, or the first element when the body
     *              is a list; then the text starts with "[] "). Keys are selected breadth-first:
     *              a key whose value is an object, or a list whose first element is an object, has
     *              its own keys listed inside braces right after it ("key{sub1,sub2}"), up to
     *              KEY_DIAGNOSTIC_MAX_DEPTH levels and KEY_DIAGNOSTIC_MAX_NAMES names in total
     *              (objects not fully listed end with "..."). List-valued keys end with "[]".
     *              Values are only type-checked (instanceof): scalars, strings (even when they
     *              contain JSON) and list items other than the first object are never read or
     *              parsed. Each name passes safeKeyName. Deliberately NOT filtered by
     *              containsSensitiveData (nome, cpf, e_cnh are the names to be seen); it must never
     *              be used for values.
     *              Examples (fictitious):
     *              {"Response":"x","Nome":"y","Filiacao":["a"],"Doc":{"Tipo":"z"}}
     *                -> 'Response,Nome,Filiacao[],Doc{Tipo}'
     *              [{"output":[{"type":"m","content":[{"type":"t","text":{"e_cnh":true,"nome":"y"}}]}]}]
     *                -> '[] output[]{type,content[]{type,text{e_cnh,nome}}}'
     * @param parsed Result of JSON.deserializeUntyped (any type); null allowed
     * @return The key-name description, or '' when there is no object with keys
     */
    @TestVisible
    private static String describeKeys(Object parsed) {
        Map<String, Object> root = rootObject(parsed);
        if (root == null || root.isEmpty()) {
            return '';
        }
        // Breadth-first queue of objects; per object: its labels and the queue index of the
        // object nested under each label (-1 when none). Only key names are ever stored.
        List<Map<String, Object>> nodeMaps = new List<Map<String, Object>>{ root };
        List<Integer> nodeDepths = new List<Integer>{ 1 };
        List<List<String>> nodeLabels = new List<List<String>>{ new List<String>() };
        List<List<Integer>> nodeChildren = new List<List<Integer>>{ new List<Integer>() };
        Integer nameCount = 0;
        Integer cursor = 0;
        Boolean truncated = false;
        while (cursor < nodeMaps.size() && !truncated) {
            Map<String, Object> node = nodeMaps[cursor];
            Integer depth = nodeDepths[cursor];
            for (String keyName : node.keySet()) {
                if (nameCount >= KEY_DIAGNOSTIC_MAX_NAMES) {
                    truncated = true;
                    break;
                }
                Object child = node.get(keyName);
                String suffix = child instanceof List<Object> ? LIST_MARKER : '';
                nodeLabels[cursor].add(safeKeyName(keyName) + suffix);
                nameCount++;
                Integer childIndex = -1;
                Map<String, Object> nested = nestedObject(child);
                if (nested != null && !nested.isEmpty() && depth < KEY_DIAGNOSTIC_MAX_DEPTH) {
                    childIndex = nodeMaps.size();
                    nodeMaps.add(nested);
                    nodeDepths.add(depth + 1);
                    nodeLabels.add(new List<String>());
                    nodeChildren.add(new List<Integer>());
                }
                nodeChildren[cursor].add(childIndex);
            }
            if (!truncated) {
                cursor++;
            }
        }
        if (truncated) {
            // The object being listed and every queued object not reached yet are incomplete.
            for (Integer i = cursor; i < nodeMaps.size(); i++) {
                nodeLabels[i].add(ELLIPSIS);
                nodeChildren[i].add(-1);
            }
        }
        String rendered = renderKeyNode(0, nodeLabels, nodeChildren);
        return (parsed instanceof List<Object> ? LIST_MARKER + ' ' : '') + rendered;
    }

    /**
     * @description Renders one describeKeys object as "label1,label2{nested},..." (recursion
     *              depth bounded by KEY_DIAGNOSTIC_MAX_DEPTH).
     */
    private static String renderKeyNode(Integer index, List<List<String>> nodeLabels, List<List<Integer>> nodeChildren) {
        List<String> parts = new List<String>();
        List<String> labels = nodeLabels[index];
        List<Integer> children = nodeChildren[index];
        for (Integer i = 0; i < labels.size(); i++) {
            Integer childIndex = children[i];
            parts.add(childIndex < 0
                ? labels[i]
                : labels[i] + '{' + renderKeyNode(childIndex, nodeLabels, nodeChildren) + '}');
        }
        return String.join(parts, ',');
    }

    /**
     * @description The object to descend into for describeKeys: the value itself when it is an
     *              object, the first element when it is a list whose first element is an object;
     *              otherwise null (scalars and strings are never inspected).
     */
    private static Map<String, Object> nestedObject(Object child) {
        if (child instanceof Map<String, Object>) {
            return (Map<String, Object>) child;
        }
        if (child instanceof List<Object>) {
            List<Object> items = (List<Object>) child;
            if (!items.isEmpty() && items[0] instanceof Map<String, Object>) {
                return (Map<String, Object>) items[0];
            }
        }
        return null;
    }

    /**
     * @description A JSON key name as it may appear in the diagnostic: unchanged when it matches
     *              [A-Za-z_][A-Za-z0-9_]{0,39}, has fewer than MIN_SENSITIVE_DIGIT_COUNT digits in
     *              total and does not look like a CPF; otherwise REDACTED_KEY ('?'), because a key
     *              could carry a value.
     * @param keyName Key name; null -> '?'
     * @return The key name or '?'
     */
    @TestVisible
    private static String safeKeyName(String keyName) {
        if (keyName == null || !SAFE_KEY_NAME.matcher(keyName).matches()) {
            return REDACTED_KEY;
        }
        if (keyName.replaceAll('[^0-9]', '').length() >= MIN_SENSITIVE_DIGIT_COUNT) {
            return REDACTED_KEY;
        }
        if (SENSITIVE_PATTERN.matcher(keyName).find()) {
            return REDACTED_KEY;
        }
        return keyName;
    }

    /**
     * @description Cuts a key-name list to the budget, preferably after a whole name (at the
     *              last ',' or '{'), ending with "..." when cut.
     * @param keyList Output of describeKeys
     * @param budget  Characters available
     * @return The fitted text, or '' when the list is blank or the budget is too small
     */
    private static String fitKeyList(String keyList, Integer budget) {
        if (String.isBlank(keyList) || budget == null || budget <= ELLIPSIS.length()) {
            return '';
        }
        if (keyList.length() <= budget) {
            return keyList;
        }
        String cut = keyList.left(budget - ELLIPSIS.length());
        Integer boundary = Math.max(cut.lastIndexOf(','), cut.lastIndexOf('{'));
        if (boundary > 0) {
            cut = cut.left(boundary + 1);
        }
        return cut + ELLIPSIS;
    }

    /**
     * @description Finds the CNH data object in a parsed reply. Accepted: a root object with
     *              e_cnh at the top level, or root.output[].content[].text where text is an
     *              object or a string with JSON (``` / ```json fences removed). The first such
     *              object that has an e_cnh key wins. Keys are matched case-insensitively.
     *              The same object carries tipo_documento / nota_fiscal on the OpenAI 'documento'
     *              schema (nota_fiscal keys are lower-cased by notACnhResult).
     * @param parsed Result of JSON.deserializeUntyped (object or array)
     * @return The data object with LOWER-CASE keys, or null when not found
     */
    @TestVisible
    private static Map<String, Object> locateCnhData(Object parsed) {
        Map<String, Object> root = rootObject(parsed);
        if (root == null) {
            return null;
        }
        Map<String, Object> top = lowerCaseKeys(root);
        if (top.containsKey(KEY_E_CNH)) {
            return top;
        }
        Object output = top.get(KEY_OUTPUT);
        if (!(output instanceof List<Object>)) {
            return null;
        }
        for (Object message : (List<Object>) output) {
            if (!(message instanceof Map<String, Object>)) {
                continue;
            }
            Object content = lowerCaseKeys((Map<String, Object>) message).get(KEY_CONTENT);
            if (!(content instanceof List<Object>)) {
                continue;
            }
            for (Object part : (List<Object>) content) {
                if (!(part instanceof Map<String, Object>)) {
                    continue;
                }
                Map<String, Object> data = toDataObject(lowerCaseKeys((Map<String, Object>) part).get(KEY_TEXT));
                if (data != null) {
                    Map<String, Object> normalized = lowerCaseKeys(data);
                    if (normalized.containsKey(KEY_E_CNH)) {
                        return normalized;
                    }
                }
            }
        }
        return null;
    }

    /**
     * @description A "text" value as an object: a Map is returned as is; a String is trimmed,
     *              stripped of code fences and parsed. Anything else (or unparseable) -> null.
     *              Parse errors are swallowed on purpose: their messages may echo the text.
     */
    private static Map<String, Object> toDataObject(Object text) {
        if (text instanceof Map<String, Object>) {
            return (Map<String, Object>) text;
        }
        if (!(text instanceof String)) {
            return null;
        }
        String jsonText = stripCodeFences((String) text);
        if (!jsonText.startsWith('{')) {
            return null;
        }
        try {
            Object parsed = JSON.deserializeUntyped(jsonText);
            return parsed instanceof Map<String, Object> ? (Map<String, Object>) parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    /**
     * @description Trims a text and removes a leading ``` or ```json fence and a trailing ```.
     * @param text Text; null returns ''
     * @return The text without fences, trimmed
     */
    @TestVisible
    private static String stripCodeFences(String text) {
        String result = text == null ? '' : text.trim();
        if (!result.startsWith(CODE_FENCE)) {
            return result;
        }
        result = result.substring(CODE_FENCE.length());
        if (result.toLowerCase(MATCH_LOCALE).startsWith(CODE_FENCE_LANGUAGE)) {
            result = result.substring(CODE_FENCE_LANGUAGE.length());
        }
        result = result.trim();
        if (result.endsWith(CODE_FENCE)) {
            result = result.left(result.length() - CODE_FENCE.length());
        }
        return result.trim();
    }

    /**
     * @description Copy of a map with lower-case keys. When two keys differ only in case, the
     *              one already in lower case wins; otherwise the first one seen.
     */
    private static Map<String, Object> lowerCaseKeys(Map<String, Object> source) {
        Map<String, Object> result = new Map<String, Object>();
        for (String key : source.keySet()) {
            String lower = key.toLowerCase(MATCH_LOCALE);
            if (!result.containsKey(lower) || key.equals(lower)) {
                result.put(lower, source.get(key));
            }
        }
        return result;
    }

    /**
     * @description Parses a CNH date without any locale dependency. Accepted: dd/MM/yyyy (day
     *              and month may have one digit) and yyyy-MM-dd, each optionally followed by a
     *              time part (" HH:mm[:ss]" or ISO "THH:mm:ss[.fff][Z|+hh:mm]"), which is ignored
     *              (no time-zone conversion). Only real calendar dates in 1700..4000 are accepted.
     * @param value Text (e.g. '14/03/2029', '2029-03-14', '2029-03-14T10:00:00Z')
     * @return The date, or null when the text is blank or not a valid date
     */
    @TestVisible
    private static Date parseCnhDate(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        String text = value.trim();
        Matcher dayFirst = DAY_FIRST_DATE.matcher(text);
        if (dayFirst.matches()) {
            return buildDate(dayFirst.group(3), dayFirst.group(2), dayFirst.group(1));
        }
        Matcher iso = ISO_DATE.matcher(text);
        if (iso.matches()) {
            return buildDate(iso.group(1), iso.group(2), iso.group(3));
        }
        return null;
    }

    /**
     * @description Date.newInstance plus a round-trip check (rejects 31/02, month 13, etc.).
     */
    private static Date buildDate(String yearText, String monthText, String dayText) {
        try {
            Integer year = Integer.valueOf(yearText);
            Integer month = Integer.valueOf(monthText);
            Integer day = Integer.valueOf(dayText);
            if (year < MIN_DATE_YEAR || year > MAX_DATE_YEAR || month < 1 || month > 12 || day < 1 || day > 31) {
                return null;
            }
            Date candidate = Date.newInstance(year, month, day);
            if (candidate.year() != year || candidate.month() != month || candidate.day() != day) {
                return null;
            }
            return candidate;
        } catch (Exception e) {
            return null;
        }
    }

    private static Boolean isJsonNumber(Object value) {
        return value instanceof Integer || value instanceof Long || value instanceof Decimal || value instanceof Double;
    }

    private static String numberToText(Object value) {
        if (value instanceof Decimal) {
            return ((Decimal) value).toPlainString();
        }
        if (value instanceof Double) {
            return Decimal.valueOf((Double) value).toPlainString();
        }
        return String.valueOf(value);
    }

    /**
     * @description Redaction guard for any excerpt: true when the text contains
     *              a) a CNH key name or variant (SENSITIVE_MARKERS), case- and accent-insensitive,
     *                 locale-independent, with spaces/hyphens/underscores treated as equivalent
     *                 (e.g. 'Número Registro', 'data-emissão', 'DOC IDENTIDADE');
     *              b) a CPF-like value (\d{3}\.?\d{3}\.?\d{3}-?\d{2}) or a run of 9+ digits;
     *              c) MIN_SENSITIVE_DIGIT_COUNT (9) or more digits in total, whatever separates
     *                 them (e.g. '111 444 777 35', '111.444.777 35').
     * @param text Candidate excerpt text; null/blank -> false
     * @return True when the excerpt must be dropped
     */
    @TestVisible
    private static Boolean containsSensitiveData(String text) {
        if (String.isBlank(text)) {
            return false;
        }
        String normalized = normalizeForMatch(text);
        String underscored = normalized.replaceAll('[\\s\\-_]+', '_');
        for (String marker : SENSITIVE_MARKERS) {
            String normalizedMarker = normalizeForMatch(marker);
            if (normalized.contains(normalizedMarker) || underscored.contains(normalizedMarker)) {
                return true;
            }
        }
        if (SENSITIVE_PATTERN.matcher(text).find()) {
            return true;
        }
        return text.replaceAll('[^0-9]', '').length() >= MIN_SENSITIVE_DIGIT_COUNT;
    }

    /**
     * @description Text prepared for marker matching: lower case in a fixed locale, Portuguese
     *              accents replaced by the plain letters and combining marks removed.
     * @param text Text; null returns ''
     * @return Normalized text
     */
    @TestVisible
    private static String normalizeForMatch(String text) {
        if (text == null) {
            return '';
        }
        return text.toLowerCase(MATCH_LOCALE)
            .replaceAll('[áàâãä]', 'a')
            .replaceAll('[éèêë]', 'e')
            .replaceAll('[íìîï]', 'i')
            .replaceAll('[óòôõö]', 'o')
            .replaceAll('[úùûü]', 'u')
            .replaceAll('ç', 'c')
            .replaceAll('\\p{M}+', '');
    }

    /**
     * @description Returns "<prefix>: <excerpt>" when the body has text, otherwise exactly
     *              "<prefix>". The excerpt is capped so the whole detail fits DETAIL_MAX_LENGTH
     *              (the ellipsis stays visible instead of being cut by the final truncation).
     * @param prefix  Detail text without excerpt (e.g. "HTTP 404")
     * @param rawBody N8N response body; may be null
     * @return Detail text
     */
    private static String withBodyExcerpt(String prefix, String rawBody) {
        String excerpt = summarizeBody(rawBody, excerptBudget(prefix + EXCERPT_SEPARATOR));
        return String.isBlank(excerpt) ? prefix : prefix + EXCERPT_SEPARATOR + excerpt;
    }

    /**
     * @description Characters left for an excerpt after the given prefix, bounded by
     *              BODY_EXCERPT_MAX_LENGTH and DETAIL_MAX_LENGTH.
     */
    private static Integer excerptBudget(String prefix) {
        Integer left = DETAIL_MAX_LENGTH - prefix.length();
        return Math.min(BODY_EXCERPT_MAX_LENGTH, Math.max(left, 0));
    }

    /**
     * @description Builds a short, single-line excerpt of an N8N response body (max
     *              BODY_EXCERPT_MAX_LENGTH characters, ellipsis included when cut).
     *              PRIVACY rules:
     *              a) body that is valid JSON (any type): never the raw body; only a non-blank
     *                 scalar top-level "message" value of an object, else no excerpt;
     *              b) body that is not JSON: the raw text;
     *              c) no excerpt at all when the inspected text trips containsSensitiveData.
     *              Line breaks, control characters and runs of whitespace collapse to single spaces.
     * @param body Response body; may be null
     * @return The excerpt, or '' when the body is null/blank or no excerpt may be shown
     */
    @TestVisible
    private static String summarizeBody(String body) {
        return summarizeBody(body, BODY_EXCERPT_MAX_LENGTH);
    }

    /**
     * @description summarizeBody with an explicit maximum length.
     * @param body      Response body; may be null
     * @param maxLength Maximum excerpt length (ellipsis included)
     * @return The excerpt, or '' when the body is null/blank or maxLength is not positive
     */
    @TestVisible
    private static String summarizeBody(String body, Integer maxLength) {
        if (String.isBlank(body) || maxLength == null || maxLength <= 0) {
            return '';
        }
        String text = extractMessage(body);
        if (String.isBlank(text)) {
            return '';
        }
        Boolean cutAtScan = text.length() > BODY_SCAN_LIMIT;
        if (cutAtScan) {
            text = text.left(BODY_SCAN_LIMIT);
        }
        text = text.replaceAll('[\\s\\p{Cntrl}]+', ' ').trim();
        if (String.isBlank(text) || containsSensitiveData(text)) {
            return '';
        }
        if (cutAtScan && text.length() <= maxLength) {
            // The original text was longer than what was inspected: still mark it as cut.
            return text.length() + ELLIPSIS.length() <= maxLength
                ? text + ELLIPSIS
                : abbreviate(text + ELLIPSIS + ELLIPSIS, maxLength);
        }
        return abbreviate(text, maxLength);
    }

    /**
     * @description Candidate excerpt text for a body:
     *              - valid JSON object with a non-blank scalar "message": that message;
     *              - any other valid JSON (object, array, scalar): '' (never the raw body);
     *              - not JSON: the body unchanged;
     *              - body too large to parse: '' when it looks like JSON ({ or [), else the body.
     */
    private static String extractMessage(String body) {
        String trimmed = body.trim();
        Boolean looksLikeJson = trimmed.startsWith('{') || trimmed.startsWith('[');
        if (trimmed.length() > MAX_PARSE_LENGTH) {
            return looksLikeJson ? '' : body;
        }
        Object parsed;
        try {
            parsed = JSON.deserializeUntyped(trimmed);
        } catch (Exception e) {
            // Not valid JSON: the raw body is used (still subject to the redaction guard).
            return body;
        }
        if (parsed instanceof Map<String, Object>) {
            Object message = ((Map<String, Object>) parsed).get(MESSAGE_KEY);
            Boolean scalar = message != null && !(message instanceof Map<String, Object>) && !(message instanceof List<Object>);
            if (scalar && String.isNotBlank(String.valueOf(message))) {
                return String.valueOf(message);
            }
        }
        return '';
    }

    /**
     * @description Cuts a value to maxLength characters, ending with "..." when cut.
     * @param value     Text; null is returned as 'null' (same as string concatenation)
     * @param maxLength Maximum length (ellipsis included)
     * @return The bounded text
     */
    private static String abbreviate(String value, Integer maxLength) {
        String text = value == null ? 'null' : value;
        if (text.length() <= maxLength) {
            return text;
        }
        if (maxLength <= ELLIPSIS.length()) {
            return text.left(Math.max(maxLength, 0));
        }
        return text.left(maxLength - ELLIPSIS.length()) + ELLIPSIS;
    }

    /**
     * @description Enqueues ONE new job with all remaining items (their onDemand flag travels
     *              with them) and a copy of the Nota fiscal slot counter of this click, so the
     *              new job continues from the slot after the last one used here and does not
     *              clear again the slots of the Accounts already cleared (keys present).
     * @return Items that could NOT be chained (empty when chaining succeeded or nothing remains)
     */
    private List<WorkItem> chainRemaining() {
        if (workItems.isEmpty()) {
            return new List<WorkItem>();
        }
        List<WorkItem> remaining = workItems;
        workItems = new List<WorkItem>();
        Map<Id, Integer> slotsForNextJob = new Map<Id, Integer>(nfSlotsUsed);

        if (Test.isRunningTest() && !simulateEnqueueFailure) {
            // Chained jobs are not supported in unit tests; expose them for assertions instead.
            chainedWorkItems = remaining;
            chainedNfSlotsUsed = slotsForNextJob;
            return new List<WorkItem>();
        }
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            System.debug(LoggingLevel.ERROR,
                'N8N | Queueable limit reached; ' + remaining.size() + ' item(s) were not sent to N8N');
            return remaining;
        }
        try {
            submit(remaining, slotsForNextJob);
            return new List<WorkItem>();
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'N8N | Could not chain ' + remaining.size()
                + ' item(s) (chain depth limit?): ' + e.getTypeName() + ': ' + e.getMessage());
            return remaining;
        }
    }

    /**
     * @description Single place that calls System.enqueueJob (honours simulateEnqueueFailure in tests).
     * @param items       Items for the new job
     * @param nfSlotsUsed Nota fiscal slot counter of the click (null = new click)
     * @return The AsyncApexJob Id
     */
    private static Id submit(List<WorkItem> items, Map<Id, Integer> nfSlotsUsed) {
        if (Test.isRunningTest() && simulateEnqueueFailure) {
            throw new N8NCalloutException('Simulated enqueue failure');
        }
        return System.enqueueJob(new N8NFileCalloutQueueable(items, nfSlotsUsed));
    }

    /**
     * @description Removes a trailing ".<extension>" (case-insensitive) from a file name, so a
     *              Title that already contains its extension is not sent/labelled twice
     *              ("CNH-e.pdf" + "pdf" -> "CNH-e"). The name is returned unchanged when it is
     *              null/blank, when the extension is blank, when it does not end with the
     *              extension, or when stripping would leave nothing (e.g. ".pdf").
     * @param name      File name (ContentVersion/Note Title); may be null
     * @param extension Extension without the dot (e.g. "pdf"); may be null
     * @return The name without the trailing extension, or the original name
     */
    @TestVisible
    private static String stripExtension(String name, String extension) {
        if (String.isBlank(name) || String.isBlank(extension)) {
            return name;
        }
        String suffix = '.' + extension;
        if (!name.endsWithIgnoreCase(suffix)) {
            return name;
        }
        String stripped = name.left(name.length() - suffix.length());
        return String.isBlank(stripped) ? name : stripped;
    }

    /**
     * @description Builds "<fileName>.<ext>" (no dot when there is no extension).
     */
    private static String buildFileLabel(String fileName, String fileExtension) {
        String name = String.isBlank(fileName) ? '(no name)' : fileName;
        return String.isBlank(fileExtension) ? name : name + '.' + fileExtension;
    }

    /**
     * @description Builds "<file> | <yyyy-MM-dd HH:mm:ss> | <detail>" cut to 255 characters.
     */
    @TestVisible
    private static String buildStatus(String fileLabel, String detail) {
        String status = fileLabel + STATUS_SEPARATOR + Datetime.now().format(TIMESTAMP_FORMAT)
            + STATUS_SEPARATOR + detail;
        return truncate(status, STATUS_MAX_LENGTH);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return '';
        }
        return value.length() > maxLength ? value.left(maxLength) : value;
    }

    private static String describe(WorkItem item) {
        if (item == null) {
            return 'source=null';
        }
        return 'source=' + item.sourceType + ' | recordId=' + item.recordId + ' | accountId=' + item.accountId;
    }

    /**
     * @description Writes the N8N results on the Accounts in SYSTEM_MODE.
     *              Declared WITHOUT SHARING on purpose: AccessLevel.SYSTEM_MODE skips CRUD/FLS
     *              but record sharing still follows the class keyword, and an uploader may only
     *              have Read access on the Account (and need not have the CNH_Data_Access
     *              permission set). Only these integration fields of Accounts whose Ids came
     *              from the uploader's own trigger are written: the 2 N8N fields
     *              (N8N_Response__c, N8N_Last_File_Status__c), the 10 CNH fields (CNH__c,
     *              Nome_CNH__c, CPF_CNH__c, Filiacao_CNH__c, Numero_Registro_CNH__c,
     *              Data_Validade_CNH__c, Data_Emissao_CNH__c, Doc_Identidade_CNH__c, CAT_HAB__c,
     *              Nacionalidade__c), the 11 Nota fiscal fields of slot 1 (CPF_CNPJ__c,
     *              Nome_Razao_Social__c, Endereco__c, Municipio__c, Inscricao_Municipal__c,
     *              Identificador_Nacional__c, Discriminacao_Servicos__c, Valor_Total_Servico__c,
     *              Aliquota__c, Valor_ISS__c, Codigo_Servico__c), the same 11 fields of slots 2..10
     *              (<Field>_<n>__c, e.g. CPF_CNPJ_2__c .. Codigo_Servico_10__c; button only; on the
     *              first job of a click the 110 Nota fiscal fields of slots 1..10 are also set to
     *              null before the new NFs, in the same record and the same DML) and the 7
     *              "Carteira de identidade" fields (Carteira_de_identidade__c, Tipo_Documento__c,
     *              Personal_Number__c, Orgao_Emissor__c, Filiacao_Identidade__c, Naturalidade__c,
     *              Nacionalidade_rg__c), so the user clicking the button needs no data-access
     *              permission set for these fields.
     *              PRIVACY: failures are logged with status code and field NAMES only; DML
     *              error and exception messages are never logged (they can echo CNH / NF / RG values).
     */
    private without sharing class AccountResultWriter {
        /**
         * @description Updates the integration fields with partial success (one failing Account
         *              does not block the others). ONE DML for all Accounts.
         * @param accounts Accounts with Id, the 2 N8N fields and optionally CNH / NF / RG fields set (unique Ids)
         * @return Ids of the Accounts that were updated successfully
         */
        Set<Id> write(List<Account> accounts) {
            Set<Id> savedIds = new Set<Id>();
            if (accounts == null || accounts.isEmpty()) {
                return savedIds;
            }
            try {
                List<Database.SaveResult> results = Database.update(accounts, false, AccessLevel.SYSTEM_MODE);
                for (Integer i = 0; i < results.size(); i++) {
                    if (results[i].isSuccess()) {
                        savedIds.add(accounts[i].Id);
                        continue;
                    }
                    for (Database.Error error : results[i].getErrors()) {
                        List<String> fields = error.getFields();
                        System.debug(LoggingLevel.ERROR, 'N8N | Account ' + accounts[i].Id + ' update failed: '
                            + error.getStatusCode() + ' | fields='
                            + (fields == null ? '' : String.join(fields, LIST_SEPARATOR)));
                    }
                }
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR, 'N8N | Account update failed for ' + accounts.size()
                    + ' record(s): ' + e.getTypeName());
            }
            return savedIds;
        }
    }
}
