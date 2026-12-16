/**
 * @description Tests for the Nota fiscal SLOTS of N8NFileCalloutQueueable (button "Validar Arquivos"):
 *              WorkItem.onDemand, assignNfSlots / nextNfSlot, NfData.applyToSlot (through writeOutcomes),
 *              the slot counter handed to the chained job (chainedNfSlotsUsed and the 2-argument
 *              constructor), the limit (MAX_NF_SLOTS / DETAIL_NF_NOT_STORED_LIMIT), enqueue vs
 *              enqueueOnDemand, the "last NF wins" rule that stays for trigger items, the slot
 *              CLEARING of the first job of a click (clearNfSlots, key present with 0 = already
 *              cleared) and the guarded dynamic put (putNfField).
 *              Jobs run on the OpenAI path by calling execute() directly. Chained jobs are never
 *              executed after a first job in the same test (DML followed by a callout is not allowed
 *              in one transaction): the continuation is tested by building the job with the counter,
 *              and a "previous click" is simulated by presetting slot values before the job.
 *              ALL DATA IS FICTITIOUS.
 * @author Unit Testing Agent
 */
@isTest
private class N8NFileCalloutQueueableNfSlotsTest {

    private static final String ACCOUNT_NAME = 'NF Slots Test Account';
    private static final String NF_NAME_PREFIX = 'EMPRESA FICTICIA ';
    private static final String NF_CNPJ_PREFIX = 'CNPJ-FICT-';

    private static final List<String> NF_BASES = new List<String>{
        'CPF_CNPJ', 'Nome_Razao_Social', 'Endereco', 'Municipio', 'Inscricao_Municipal',
        'Identificador_Nacional', 'Discriminacao_Servicos', 'Valor_Total_Servico', 'Aliquota',
        'Valor_ISS', 'Codigo_Servico'
    };

    private static final List<String> NF_KEY_NAMES = new List<String>{
        'cpf_cnpj', 'nome_razao_social', 'endereco', 'municipio', 'inscricao_municipal',
        'identificador_nacional', 'discriminacao_servicos', 'valor_total_servico', 'aliquota',
        'valor_iss', 'codigo_servico'
    };

    @TestSetup
    static void setupTestData() {
        insert new Account(Name = ACCOUNT_NAME);
    }

    // ---------------------------------------------------------------- helpers

    /** Resets every static state this class (or the code under test) may have changed. */
    private static void resetState() {
        LeituraArquivoConfig.caminhoParaTeste = null;
        N8NFileCalloutQueueable.chainedWorkItems = null;
        N8NFileCalloutQueueable.chainedNfSlotsUsed = null;
        N8NFileCalloutQueueable.simulateEnqueueFailure = false;
        N8NFileCalloutQueueable.maxItemsPerJob = N8NFileCalloutQueueable.MAX_ITEMS_PER_JOB;
        N8NFileCalloutQueueable.maxCalloutsPerJob = N8NFileCalloutQueueable.MAX_CALLOUTS_PER_JOB;
    }

    private static void useOpenAi() {
        resetState();
        LeituraArquivoConfig.caminhoParaTeste = LeituraArquivoConfig.Caminho.OPENAI;
    }

    private static Id getAccountId() {
        return [SELECT Id FROM Account WHERE Name = :ACCOUNT_NAME LIMIT 1].Id;
    }

    /** API name of the NF field of a base name in a slot (1 = original field). */
    private static String slotField(String base, Integer slot) {
        return slot == 1 ? base + '__c' : base + '_' + slot + '__c';
    }

    private static List<String> allNfFields() {
        List<String> fields = new List<String>();
        for (Integer slot = 1; slot <= 10; slot++) {
            for (String base : NF_BASES) {
                fields.add(slotField(base, slot));
            }
        }
        return fields;
    }

    private static Account getAcc(Id accountId) {
        String soql = 'SELECT Id, N8N_Response__c, N8N_Last_File_Status__c, CNH__c, '
            + String.join(allNfFields(), ', ') + ' FROM Account WHERE Id = :accountId';
        return (Account) Database.query(soql);
    }

    private static String nome(Account acc, Integer slot) {
        return (String) acc.get(slotField('Nome_Razao_Social', slot));
    }

    private static String cnpj(Account acc, Integer slot) {
        return (String) acc.get(slotField('CPF_CNPJ', slot));
    }

    /** True when every NF field of the slot is null. */
    private static Boolean slotIsEmpty(Account acc, Integer slot) {
        for (String base : NF_BASES) {
            if (acc.get(slotField(base, slot)) != null) {
                return false;
            }
        }
        return true;
    }

    /** Replies one body per callout, in order (the last body repeats). */
    private class SeqMock implements HttpCalloutMock {
        private List<String> bodies;
        private Integer index = 0;

        SeqMock(List<String> bodies) {
            this.bodies = bodies;
        }

        public HttpResponse respond(HttpRequest request) {
            String replyBody = bodies[Math.min(index, bodies.size() - 1)];
            index++;
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setHeader('Content-Type', 'application/json');
            res.setBody(replyBody);
            return res;
        }
    }

    /** The 11 NF keys with fictitious values that identify the document number n. */
    private static Map<String, Object> nfValues(Integer n) {
        return new Map<String, Object>{
            'cpf_cnpj' => NF_CNPJ_PREFIX + n,
            'nome_razao_social' => NF_NAME_PREFIX + n,
            'endereco' => 'RUA EXEMPLO ' + n,
            'municipio' => 'CIDADE EXEMPLO ' + n,
            'inscricao_municipal' => '000000' + n,
            'identificador_nacional' => '0000000000000000000000000000000000000000000' + n,
            'discriminacao_servicos' => 'SERVICO FICTICIO ' + n,
            'valor_total_servico' => '1.000,0' + n,
            'aliquota' => '2,00%',
            'valor_iss' => '20,00',
            'codigo_servico' => '01.01'
        };
    }

    private static Map<String, Object> nfNulls() {
        Map<String, Object> nullMap = new Map<String, Object>();
        for (String key : NF_KEY_NAMES) {
            nullMap.put(key, null);
        }
        return nullMap;
    }

    private static Map<String, Object> docReply(Object tipo, Object nf, Object rg) {
        return new Map<String, Object>{
            'e_cnh' => false,
            'nome' => null,
            'cpf' => null,
            'filiacao' => null,
            'numero_registro' => null,
            'validade' => null,
            'data_emissao' => null,
            'doc_identidade' => null,
            'cat_hab' => null,
            'nacionalidade' => null,
            'tipo_documento' => tipo,
            'nota_fiscal' => nf,
            'rg' => rg
        };
    }

    private static String openAiReply(Map<String, Object> data) {
        return JSON.serialize(new Map<String, Object>{
            'output' => new List<Object>{
                new Map<String, Object>{
                    'type' => 'message',
                    'content' => new List<Object>{
                        new Map<String, Object>{ 'type' => 'output_text', 'text' => JSON.serialize(data) }
                    }
                }
            }
        });
    }

    private static String nfBody(Integer n) {
        return openAiReply(docReply('nota_fiscal', nfValues(n), null));
    }

    private static String naoBody() {
        return openAiReply(docReply('outro', nfNulls(), null));
    }

    private static String simBody() {
        Map<String, Object> cnh = docReply('cnh', nfNulls(), null);
        cnh.put('e_cnh', true);
        cnh.put('nome', 'FULANO DE TAL');
        cnh.put('cpf', '000.000.000-00');
        cnh.put('filiacao', new List<Object>{ 'PAI DE TAL', 'MAE DE TAL' });
        cnh.put('numero_registro', '00000000000');
        cnh.put('validade', '14/03/2029');
        cnh.put('data_emissao', '14/03/2019');
        cnh.put('doc_identidade', '000000000 XXX UF');
        cnh.put('cat_hab', 'AB');
        cnh.put('nacionalidade', 'BRASILEIRA');
        return openAiReply(cnh);
    }

    private static String rgBody() {
        Map<String, Object> rg = new Map<String, Object>{
            'numero_rg' => '0000000',
            'orgao_emissor' => 'SSP/UF',
            'filiacao' => new List<Object>{ 'PAI DE TAL', 'MAE DE TAL' },
            'naturalidade' => 'CIDADE EXEMPLO',
            'nacionalidade' => 'BRASILEIRA'
        };
        return openAiReply(docReply('rg', nfNulls(), rg));
    }

    private static String errorBody() {
        return 'not json at all';
    }

    private static List<N8NFileCalloutQueueable.WorkItem> buildItems(Id accountId, Integer count, Boolean onDemand) {
        List<Attachment> attachments = new List<Attachment>();
        for (Integer i = 0; i < count; i++) {
            attachments.add(new Attachment(Name = 'Doc ' + i + '.pdf', Body = Blob.valueOf('x'), ParentId = accountId));
        }
        insert attachments;
        List<N8NFileCalloutQueueable.WorkItem> items = new List<N8NFileCalloutQueueable.WorkItem>();
        for (Attachment att : attachments) {
            N8NFileCalloutQueueable.WorkItem item = new N8NFileCalloutQueueable.WorkItem(
                N8NFileCalloutQueueable.SourceType.ATTACHMENT, att.Id, accountId);
            item.onDemand = onDemand;
            items.add(item);
        }
        return items;
    }

    /**
     * Runs ONE job on the OpenAI path (one attachment item per body, same Account) built with the
     * given slot counter (null = new click). Returns nothing; read the Account afterwards.
     */
    private static void runJob(List<N8NFileCalloutQueueable.WorkItem> items, List<String> bodies,
            Map<Id, Integer> slotsUsed) {
        Test.setMock(HttpCalloutMock.class, new SeqMock(bodies));
        Test.startTest();
        new N8NFileCalloutQueueable(items, slotsUsed).execute(null);
        Test.stopTest();
    }

    private static void runOnDemand(Id accountId, List<String> bodies, Map<Id, Integer> slotsUsed) {
        useOpenAi();
        runJob(buildItems(accountId, bodies.size(), true), bodies, slotsUsed);
    }

    /**
     * Simulates the values left by a previous click (or by a previous job of the same click):
     * CPF_CNPJ, Nome_Razao_Social and Municipio of each given slot get 'OLD ...' values.
     */
    private static void presetSlots(Id accountId, List<Integer> slots) {
        Account preset = new Account(Id = accountId);
        for (Integer slot : slots) {
            preset.put(slotField('CPF_CNPJ', slot), 'OLD CNPJ ' + slot);
            preset.put(slotField('Nome_Razao_Social', slot), 'OLD NOME ' + slot);
            preset.put(slotField('Municipio', slot), 'OLD MUN ' + slot);
        }
        update preset;
    }

    private static void assertSlotKeepsPreset(Account acc, Integer slot) {
        Assert.areEqual('OLD CNPJ ' + slot, cnpj(acc, slot), 'Slot ' + slot + ' cnpj kept');
        Assert.areEqual('OLD NOME ' + slot, nome(acc, slot), 'Slot ' + slot + ' name kept');
        Assert.areEqual('OLD MUN ' + slot, acc.get(slotField('Municipio', slot)), 'Slot ' + slot + ' municipio kept');
    }

    private static void assertNoNfValues(String text) {
        Assert.isFalse(text.contains(NF_NAME_PREFIX), 'No NF name in: ' + text);
        Assert.isFalse(text.contains(NF_CNPJ_PREFIX), 'No NF cnpj in: ' + text);
        Assert.isFalse(text.contains('RUA EXEMPLO'), 'No NF address in: ' + text);
    }

    // ================================================================ 1. onDemand slots

    @isTest
    static void testOnDemand_threeNfsInterleaved_goToSlots1to3() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{
            nfBody(1), naoBody(), nfBody(2), simBody(), rgBody(), nfBody(3), errorBody()
        }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'First NF in slot 1');
        Assert.areEqual(NF_NAME_PREFIX + 2, nome(acc, 2), 'Second NF in slot 2');
        Assert.areEqual(NF_NAME_PREFIX + 3, nome(acc, 3), 'Third NF in slot 3');
        Assert.areEqual(NF_CNPJ_PREFIX + 3, cnpj(acc, 3), 'All fields of slot 3 are written');
        for (Integer slot = 4; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'Other results consume no slot: slot ' + slot + ' empty');
        }
        Assert.areEqual('ERROR', acc.N8N_Response__c, 'Response follows the last outcome');
        Assert.areEqual(true, acc.CNH__c, 'The CNH of the click is still written');
        assertNoNfValues(acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testOnDemand_singleNf_goesToSlot1() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ nfBody(1) }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'Slot 1 written');
        Assert.isTrue(slotIsEmpty(acc, 2), 'Slot 2 untouched');
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response');
        Assert.isTrue(acc.N8N_Last_File_Status__c.endsWith(N8NFileCalloutQueueable.DETAIL_NF_OK),
            'Status ends with the NF OK detail: ' + acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testOnDemand_onlyNonNfResults_noSlotConsumed() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ naoBody(), simBody(), rgBody(), errorBody() }, null);

        Account acc = getAcc(accountId);
        for (Integer slot = 1; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'No NF written in slot ' + slot);
        }
    }

    @isTest
    static void testOnDemand_severalAccounts_eachHasItsOwnCounter() {
        useOpenAi();
        Account other = new Account(Name = 'NF Slots Other');
        insert other;
        Id accountId = getAccountId();
        List<N8NFileCalloutQueueable.WorkItem> items = buildItems(accountId, 2, true);
        items.addAll(buildItems(other.Id, 1, true));
        // Processing order: A1 (acc A), B1 (acc other), A2 (acc A)
        List<N8NFileCalloutQueueable.WorkItem> ordered = new List<N8NFileCalloutQueueable.WorkItem>{
            items[0], items[2], items[1]
        };
        runJob(ordered, new List<String>{ nfBody(1), nfBody(2), nfBody(3) }, null);

        Account accA = getAcc(accountId);
        Account accB = getAcc(other.Id);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(accA, 1), 'Account A slot 1');
        Assert.areEqual(NF_NAME_PREFIX + 3, nome(accA, 2), 'Account A slot 2');
        Assert.areEqual(NF_NAME_PREFIX + 2, nome(accB, 1), 'Other account starts at slot 1');
        Assert.isTrue(slotIsEmpty(accB, 2), 'Other account has no slot 2');
    }

    // ================================================================ 2. chaining

    @isTest
    static void testChaining_lowMaxItems_exposesSlotCounterAndKeepsOnDemand() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 2;
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 4, true), new List<String>{ nfBody(1), naoBody(), nfBody(2), nfBody(3) }, null);

        Assert.isNotNull(N8NFileCalloutQueueable.chainedWorkItems, 'Remaining items are chained');
        Assert.areEqual(2, N8NFileCalloutQueueable.chainedWorkItems.size(), 'Two items remain');
        for (N8NFileCalloutQueueable.WorkItem remaining : N8NFileCalloutQueueable.chainedWorkItems) {
            Assert.areEqual(true, remaining.onDemand, 'onDemand travels with the chained items');
        }
        Assert.isNotNull(N8NFileCalloutQueueable.chainedNfSlotsUsed, 'Counter handed to the chained job');
        Assert.areEqual(1, N8NFileCalloutQueueable.chainedNfSlotsUsed.get(accountId),
            'Only the first job NF consumed a slot (the "nao" did not)');

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'First job wrote slot 1');
        Assert.isTrue(slotIsEmpty(acc, 2), 'Slot 2 waits for the chained job');
    }

    @isTest
    static void testChaining_secondJobBuiltWithCounter_continuesFromNextSlot() {
        Id accountId = getAccountId();
        // Same state the chained job receives after a first job that used slot 1.
        runOnDemand(accountId, new List<String>{ nfBody(2), nfBody(3) },
            new Map<Id, Integer>{ accountId => 1 });

        Account acc = getAcc(accountId);
        Assert.isTrue(slotIsEmpty(acc, 1), 'Slot 1 (first job) is not touched by the second job');
        Assert.areEqual(NF_NAME_PREFIX + 2, nome(acc, 2), 'Second job starts at slot 2');
        Assert.areEqual(NF_NAME_PREFIX + 3, nome(acc, 3), 'Then slot 3');
        Assert.isTrue(slotIsEmpty(acc, 4), 'Slot 4 untouched');
    }

    @isTest
    static void testChaining_jobAdvancesReceivedCounter_andChainsTheNewValue() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 1;
        Id accountId = getAccountId();
        Map<Id, Integer> given = new Map<Id, Integer>{ accountId => 2 };
        runJob(buildItems(accountId, 2, true), new List<String>{ nfBody(1), nfBody(2) }, given);

        Assert.areEqual(3, N8NFileCalloutQueueable.chainedNfSlotsUsed.get(accountId), 'Counter advanced to 3');
        Assert.areEqual(3, given.get(accountId), 'The job uses the map it received');
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(getAcc(accountId), 3), 'NF of the first job in slot 3');
    }

    @isTest
    static void testChaining_triggerItems_counterStaysEmpty() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 1;
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 2, false), new List<String>{ nfBody(1), nfBody(2) }, null);

        Assert.isNotNull(N8NFileCalloutQueueable.chainedNfSlotsUsed, 'Counter exposed');
        Assert.isTrue(N8NFileCalloutQueueable.chainedNfSlotsUsed.isEmpty(), 'Trigger items never consume slots');
        Assert.areEqual(false, N8NFileCalloutQueueable.chainedWorkItems[0].onDemand, 'Flag stays false');
    }

    // ================================================================ 3. limit

    @isTest
    static void testLimit_elevenNfsInOneClick_eleventhNotStored() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 11;
        N8NFileCalloutQueueable.maxCalloutsPerJob = 11;
        Id accountId = getAccountId();
        List<String> bodies = new List<String>();
        for (Integer n = 1; n <= 11; n++) {
            bodies.add(nfBody(n));
        }
        runJob(buildItems(accountId, 11, true), bodies, null);

        Assert.isNull(N8NFileCalloutQueueable.chainedWorkItems, 'All 11 processed in one job');
        Account acc = getAcc(accountId);
        for (Integer slot = 1; slot <= 10; slot++) {
            Assert.areEqual(NF_NAME_PREFIX + slot, nome(acc, slot), 'NF ' + slot + ' in its slot');
        }
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response stays Nota fiscal');
        Assert.isTrue(acc.N8N_Last_File_Status__c.endsWith(N8NFileCalloutQueueable.DETAIL_NF_NOT_STORED_LIMIT),
            'Status ends with the limit detail: ' + acc.N8N_Last_File_Status__c);
        Assert.isFalse(acc.N8N_Last_File_Status__c.contains(NF_NAME_PREFIX + 11), 'No NF 11 value in the status');
        assertNoNfValues(acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testLimit_counterAtTen_nextNfNotStored_slotsUntouched() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ nfBody(1) }, new Map<Id, Integer>{ accountId => 10 });

        Account acc = getAcc(accountId);
        for (Integer slot = 1; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'Nothing written in slot ' + slot);
        }
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response stays Nota fiscal');
        Assert.isTrue(acc.N8N_Last_File_Status__c.endsWith(N8NFileCalloutQueueable.DETAIL_NF_NOT_STORED_LIMIT),
            'Limit detail: ' + acc.N8N_Last_File_Status__c);
        Assert.areEqual('OK - NF; not stored: limit of 10', N8NFileCalloutQueueable.DETAIL_NF_NOT_STORED_LIMIT,
            'Constant text');
        Assert.areEqual(10, N8NFileCalloutQueueable.MAX_NF_SLOTS, 'Ten slots');
        assertNoNfValues(acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testLimit_counterKeepsGrowingPastLimit_forChainedJobs() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 1;
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 2, true), new List<String>{ nfBody(1), nfBody(2) },
            new Map<Id, Integer>{ accountId => 10 });

        Assert.areEqual(11, N8NFileCalloutQueueable.chainedNfSlotsUsed.get(accountId),
            'The counter passes the limit so later NFs are also recognized as over it');
    }

    @isTest
    static void testLimit_nonNfOverLimit_keepsItsOwnDetail() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ naoBody() }, new Map<Id, Integer>{ accountId => 10 });

        Account acc = getAcc(accountId);
        Assert.areEqual('não', acc.N8N_Response__c, 'A non-NF result is not affected by the limit');
        Assert.isFalse(acc.N8N_Last_File_Status__c.contains(N8NFileCalloutQueueable.DETAIL_NF_NOT_STORED_LIMIT),
            'No limit detail for a non-NF result');
    }

    // ================================================================ 4. partial NF in a slot

    @isTest
    static void testPartialNf_chainedJobSlot2_keepsNullFieldsAndOtherSlots() {
        Id accountId = getAccountId();
        // Chained job (counter key present): no clearing, so a null value keeps what is there.
        presetSlots(accountId, new List<Integer>{ 2, 3 });

        Map<String, Object> partial = nfNulls();
        partial.put('cpf_cnpj', NF_CNPJ_PREFIX + 9);
        partial.put('nome_razao_social', NF_NAME_PREFIX + 9);
        runOnDemand(accountId, new List<String>{ openAiReply(docReply('nota_fiscal', partial, null)) },
            new Map<Id, Integer>{ accountId => 1 });

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_CNPJ_PREFIX + 9, cnpj(acc, 2), 'Read value written in slot 2');
        Assert.areEqual(NF_NAME_PREFIX + 9, nome(acc, 2), 'Read value written in slot 2');
        Assert.areEqual('OLD MUN 2', acc.get(slotField('Municipio', 2)), 'Null value does not clear the field');
        Assert.areEqual('OLD CNPJ 3', cnpj(acc, 3), 'Unused slot 3 untouched');
        Assert.areEqual('OLD NOME 3', nome(acc, 3), 'Unused slot 3 untouched');
        Assert.areEqual('OLD MUN 3', acc.get(slotField('Municipio', 3)), 'Unused slot 3 untouched');
        Assert.isTrue(slotIsEmpty(acc, 1), 'Slot 1 untouched');
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response');
        Assert.isTrue(acc.N8N_Last_File_Status__c.contains('OK - NF 2/11'),
            'Partial detail lists the count: ' + acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testSlot10_isWritten() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ nfBody(7) }, new Map<Id, Integer>{ accountId => 9 });

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 7, nome(acc, 10), 'Slot 10 is the last valid slot');
        Assert.areEqual(NF_CNPJ_PREFIX + 7, cnpj(acc, 10), 'Slot 10 cnpj');
        Assert.isTrue(slotIsEmpty(acc, 9), 'Slot 9 untouched');
    }

    // ================================================================ 5. enqueue / enqueueOnDemand

    @isTest
    static void testEnqueue_doesNotMarkOnDemand() {
        resetState();
        N8NFileCalloutQueueable.simulateEnqueueFailure = true; // no real job; the flag is what matters
        N8NFileCalloutQueueable.WorkItem item = new N8NFileCalloutQueueable.WorkItem(
            N8NFileCalloutQueueable.SourceType.NOTE, null, getAccountId());

        Id jobId = N8NFileCalloutQueueable.enqueue(new List<N8NFileCalloutQueueable.WorkItem>{ item });

        Assert.isNull(jobId, 'Simulated failure: nothing enqueued, never throws');
        Assert.areEqual(false, item.onDemand, 'enqueue (triggers) never marks onDemand');
    }

    @isTest
    static void testEnqueue_openAiPath_notEnqueuedAndNotMarked() {
        useOpenAi();
        N8NFileCalloutQueueable.WorkItem item = new N8NFileCalloutQueueable.WorkItem(
            N8NFileCalloutQueueable.SourceType.NOTE, null, getAccountId());

        Assert.isNull(N8NFileCalloutQueueable.enqueue(new List<N8NFileCalloutQueueable.WorkItem>{ item }),
            'OpenAI path: automatic sending is off');
        Assert.areEqual(false, item.onDemand, 'Not marked');
        Assert.isNull(N8NFileCalloutQueueable.enqueue(null), 'Null list');
        Assert.isNull(N8NFileCalloutQueueable.enqueue(new List<N8NFileCalloutQueueable.WorkItem>()), 'Empty list');
    }

    @isTest
    static void testEnqueueOnDemand_marksEveryItem_ignoringNullEntries() {
        resetState();
        N8NFileCalloutQueueable.simulateEnqueueFailure = true;
        Id accountId = getAccountId();
        N8NFileCalloutQueueable.WorkItem first = new N8NFileCalloutQueueable.WorkItem(
            N8NFileCalloutQueueable.SourceType.NOTE, null, accountId);
        N8NFileCalloutQueueable.WorkItem second = new N8NFileCalloutQueueable.WorkItem(
            N8NFileCalloutQueueable.SourceType.NOTE, null, accountId);

        Id jobId = N8NFileCalloutQueueable.enqueueOnDemand(
            new List<N8NFileCalloutQueueable.WorkItem>{ first, null, second });

        Assert.isNull(jobId, 'Simulated failure: nothing enqueued, never throws');
        Assert.areEqual(true, first.onDemand, 'First item marked');
        Assert.areEqual(true, second.onDemand, 'Second item marked');
    }

    @isTest
    static void testEnqueueOnDemand_nullAndEmpty_returnNull() {
        resetState();
        Assert.isNull(N8NFileCalloutQueueable.enqueueOnDemand(null), 'Null list');
        Assert.isNull(N8NFileCalloutQueueable.enqueueOnDemand(new List<N8NFileCalloutQueueable.WorkItem>()),
            'Empty list');
    }

    @isTest
    static void testEnqueueOnDemand_realEnqueue_returnsJobId() {
        useOpenAi();
        N8NFileCalloutQueueable.WorkItem item = new N8NFileCalloutQueueable.WorkItem(
            N8NFileCalloutQueueable.SourceType.NOTE, null, getAccountId());

        Id jobId = N8NFileCalloutQueueable.enqueueOnDemand(new List<N8NFileCalloutQueueable.WorkItem>{ item });

        Assert.isNotNull(jobId, 'The job is enqueued whatever the path');
        Assert.areEqual(true, item.onDemand, 'Item marked');
    }

    // ================================================================ 6. null map

    @isTest
    static void testNullSlotMap_newClickStartsAtSlot1() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ nfBody(1), nfBody(2) }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'Null map = new click, slot 1');
        Assert.areEqual(NF_NAME_PREFIX + 2, nome(acc, 2), 'Then slot 2');
    }

    @isTest
    static void testNullWorkItems_withSlotMap_doesNothing() {
        useOpenAi();
        Test.startTest();
        new N8NFileCalloutQueueable(null, new Map<Id, Integer>()).execute(null);
        Test.stopTest();
        Assert.isNull(N8NFileCalloutQueueable.chainedWorkItems, 'Nothing chained');
    }

    // ================================================================ 7. LGPD

    @isTest
    static void testPrivacy_slotStatuses_neverContainNfValues() {
        Id accountId = getAccountId();
        runOnDemand(accountId, new List<String>{ nfBody(1), nfBody(2) }, null);
        assertNoNfValues(getAcc(accountId).N8N_Last_File_Status__c);
    }

    // ================================================================ 8. trigger items keep the last-wins rule

    @isTest
    static void testTriggerItems_lastNfWins_inSlot1_otherSlotsUntouched() {
        useOpenAi();
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 3, false), new List<String>{ nfBody(1), nfBody(2), nfBody(3) }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 3, nome(acc, 1), 'The last NF wins in slot 1');
        for (Integer slot = 2; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'Trigger items never use slot ' + slot);
        }
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response');
    }

    @isTest
    static void testTriggerItems_mappedCounterIgnored_slot1Written() {
        useOpenAi();
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 1, false), new List<String>{ nfBody(1) },
            new Map<Id, Integer>{ accountId => 10 });

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'Non-onDemand item ignores the counter and the limit');
    }

    // ================================================================ 9. slot clearing per click

    @isTest
    static void testClearing_secondClickWithFewerNfs_clearsOldSlots() {
        Id accountId = getAccountId();
        // Click 1 left 3 NFs (slots 1..3).
        presetSlots(accountId, new List<Integer>{ 1, 2, 3 });
        // Click 2 (new click: null counter) reads ONE partial NF: only cpf_cnpj and nome.
        Map<String, Object> partial = nfNulls();
        partial.put('cpf_cnpj', NF_CNPJ_PREFIX + 7);
        partial.put('nome_razao_social', NF_NAME_PREFIX + 7);
        runOnDemand(accountId, new List<String>{ openAiReply(docReply('nota_fiscal', partial, null)) }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_CNPJ_PREFIX + 7, cnpj(acc, 1), 'New NF in slot 1');
        Assert.areEqual(NF_NAME_PREFIX + 7, nome(acc, 1), 'New NF in slot 1');
        Assert.isNull(acc.get(slotField('Municipio', 1)),
            'Reused slot 1 does not mix the old Municipio with the new NF');
        for (Integer slot = 2; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'Slot ' + slot + ' of the previous click is cleared');
        }
        Assert.areEqual('Nota fiscal', acc.N8N_Response__c, 'Response');
        assertNoNfValues(acc.N8N_Last_File_Status__c);
    }

    @isTest
    static void testClearing_clickWithoutNf_clearsAllSlots() {
        Id accountId = getAccountId();
        presetSlots(accountId, new List<Integer>{ 1, 2 });
        // Rule: a click with button items but no NF (RG / 'não') means "no NF" -> slots cleared.
        runOnDemand(accountId, new List<String>{ rgBody(), naoBody() }, null);

        Account acc = getAcc(accountId);
        for (Integer slot = 1; slot <= 10; slot++) {
            Assert.isTrue(slotIsEmpty(acc, slot), 'Slot ' + slot + ' cleared by a click without NF');
        }
        Assert.areEqual('não', acc.N8N_Response__c, 'Response follows the last outcome');
    }

    @isTest
    static void testClearing_firstJob_marksAccountWithZero_whenNoNfYet() {
        useOpenAi();
        N8NFileCalloutQueueable.maxItemsPerJob = 1;
        Id accountId = getAccountId();
        presetSlots(accountId, new List<Integer>{ 1 });
        runJob(buildItems(accountId, 2, true), new List<String>{ naoBody(), nfBody(1) }, null);

        Assert.isTrue(N8NFileCalloutQueueable.chainedNfSlotsUsed.containsKey(accountId),
            'The key travels to the chained job (already cleared)');
        Assert.areEqual(0, N8NFileCalloutQueueable.chainedNfSlotsUsed.get(accountId), 'No slot consumed yet');
        Assert.isTrue(slotIsEmpty(getAcc(accountId), 1), 'First job of the click cleared slot 1');
    }

    @isTest
    static void testClearing_chainedJob_doesNotClearAgain() {
        Id accountId = getAccountId();
        // Slots 1..2 were written by the previous job of the SAME click (counter = 2).
        presetSlots(accountId, new List<Integer>{ 1, 2 });
        runOnDemand(accountId, new List<String>{ nfBody(3) }, new Map<Id, Integer>{ accountId => 2 });

        Account acc = getAcc(accountId);
        assertSlotKeepsPreset(acc, 1);
        assertSlotKeepsPreset(acc, 2);
        Assert.areEqual(NF_NAME_PREFIX + 3, nome(acc, 3), 'The chained job continues in slot 3');
    }

    @isTest
    static void testClearing_chainedJobWithZeroCounter_withoutNf_doesNotClear() {
        Id accountId = getAccountId();
        // Key present with 0: the first job of the click already cleared (and wrote no NF).
        presetSlots(accountId, new List<Integer>{ 1 });
        runOnDemand(accountId, new List<String>{ naoBody() }, new Map<Id, Integer>{ accountId => 0 });

        assertSlotKeepsPreset(getAcc(accountId), 1);
    }

    @isTest
    static void testClearing_triggerItems_neverClear() {
        useOpenAi();
        Id accountId = getAccountId();
        presetSlots(accountId, new List<Integer>{ 2, 3 });
        runJob(buildItems(accountId, 1, false), new List<String>{ nfBody(1) }, null);

        Account acc = getAcc(accountId);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(acc, 1), 'Trigger NF in slot 1');
        assertSlotKeepsPreset(acc, 2);
        assertSlotKeepsPreset(acc, 3);
    }

    @isTest
    static void testClearing_triggerItemWithoutNf_keepsSlot1() {
        useOpenAi();
        Id accountId = getAccountId();
        presetSlots(accountId, new List<Integer>{ 1 });
        runJob(buildItems(accountId, 1, false), new List<String>{ naoBody() }, null);

        assertSlotKeepsPreset(getAcc(accountId), 1);
    }

    @isTest
    static void testClearing_onlyAccountsOfTheClick() {
        useOpenAi();
        Account other = new Account(Name = 'NF Slots Not Clicked');
        insert other;
        presetSlots(other.Id, new List<Integer>{ 1 });
        Id accountId = getAccountId();
        runJob(buildItems(accountId, 1, true), new List<String>{ nfBody(1) }, null);

        assertSlotKeepsPreset(getAcc(other.Id), 1);
        Assert.areEqual(NF_NAME_PREFIX + 1, nome(getAcc(accountId), 1), 'Clicked Account written');
    }

    // ================================================================ 10. guarded dynamic put

    /**
     * The job itself cannot be made to hit a missing field (NF_FIELD_BASE_NAMES is a private
     * constant and all 110 fields exist), so the guard used by applyToSlot and clearNfSlots is
     * tested directly: a missing field is skipped without an exception and the record stays usable.
     */
    @isTest
    static void testPutNfField_missingField_isSkippedWithoutException() {
        Id accountId = getAccountId();
        Account target = new Account(Id = accountId);

        Test.startTest();
        Boolean missing = N8NFileCalloutQueueable.putNfField(target, 'Campo_Inexistente_NF_99__c', 'X');
        Boolean valid = N8NFileCalloutQueueable.putNfField(target, slotField('CPF_CNPJ', 2), NF_CNPJ_PREFIX + 5);
        Boolean nullTarget = N8NFileCalloutQueueable.putNfField(null, slotField('CPF_CNPJ', 2), 'X');
        Boolean blankName = N8NFileCalloutQueueable.putNfField(target, ' ', 'X');
        update target;
        Test.stopTest();

        Assert.isFalse(missing, 'Missing field is skipped (no exception)');
        Assert.isTrue(valid, 'Existing field is set');
        Assert.isFalse(nullTarget, 'Null target is ignored');
        Assert.isFalse(blankName, 'Blank field name is ignored');
        Assert.areEqual(NF_CNPJ_PREFIX + 5, cnpj(getAcc(accountId), 2), 'The other fields are still saved');
    }
}
