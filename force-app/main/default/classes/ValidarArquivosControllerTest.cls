/**
 * @description Tests for ValidarArquivosController (botao "Validar Arquivos"). Files, Attachments and
 *              Notes are inserted with the OpenAI path selected (LeituraArquivoConfig.caminhoParaTeste)
 *              so the triggers do not enqueue jobs on insert; the path is then chosen for the click.
 *              Callouts are always mocked. ALL DATA IS FICTITIOUS.
 * @author Unit Testing Agent
 */
@isTest
private class ValidarArquivosControllerTest {

    private static final String ACCOUNT_NAME = 'Validar Test Account';

    @TestSetup
    static void setupTestData() {
        insert new Account(Name = ACCOUNT_NAME);
    }

    // ---------------------------------------------------------------- helpers

    /** Replies a valid CNH-like JSON (e_cnh false) to every callout and records the request bodies in order. */
    private class RecordingMock implements HttpCalloutMock {
        List<String> bodies = new List<String>();
        List<String> endpoints = new List<String>();

        public HttpResponse respond(HttpRequest request) {
            bodies.add(request.getBody());
            endpoints.add(request.getEndpoint());
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setHeader('Content-Type', 'application/json');
            res.setBody('{"response":"não"}');
            return res;
        }
    }

    private static Id getAccountId() {
        return [SELECT Id FROM Account WHERE Name = :ACCOUNT_NAME LIMIT 1].Id;
    }

    private static Account getAccount() {
        return [SELECT Id, N8N_Response__c, N8N_Last_File_Status__c FROM Account WHERE Id = :getAccountId()];
    }

    private static void useOpenAi() {
        LeituraArquivoConfig.caminhoParaTeste = LeituraArquivoConfig.Caminho.OPENAI;
    }

    private static void insertFile(String title, String pathOnClient) {
        insert new ContentVersion(
            Title = title,
            PathOnClient = pathOnClient,
            VersionData = Blob.valueOf('pdf-bytes'),
            FirstPublishLocationId = getAccountId()
        );
    }

    private static Id insertAttachment(String name, String content) {
        Attachment att = new Attachment(Name = name, Body = Blob.valueOf(content), ParentId = getAccountId());
        insert att;
        return att.Id;
    }

    private static Id insertNote(String title) {
        Note noteRecord = new Note(Title = title, Body = 'texto', ParentId = getAccountId());
        insert noteRecord;
        return noteRecord.Id;
    }

    private static void assertAuraError(Id accountId, String expectedMessage, String description) {
        Boolean thrown = false;
        try {
            ValidarArquivosController.validarArquivos(accountId);
        } catch (AuraHandledException e) {
            thrown = true;
            Assert.areEqual(expectedMessage, e.getMessage(), description + ' (message)');
        }
        Assert.isTrue(thrown, description + ' (AuraHandledException expected)');
    }

    // ---------------------------------------------------------------- invalid input

    @isTest
    static void testValidarArquivos_nullId_throws() {
        assertAuraError(null, ValidarArquivosController.MSG_CONTA_INVALIDA, 'Null Id');
    }

    @isTest
    static void testValidarArquivos_nonAccountId_throws() {
        assertAuraError(Id.valueOf('003000000000001'), ValidarArquivosController.MSG_CONTA_INVALIDA, 'Contact Id');
    }

    @isTest
    static void testValidarArquivos_accountNotFound_throws() {
        assertAuraError(Id.valueOf('001000000000001'), ValidarArquivosController.MSG_CONTA_SEM_ACESSO, 'Unknown Account');
    }

    // ---------------------------------------------------------------- no files

    @isTest
    static void testValidarArquivos_accountWithoutFiles_totalZeroAndNoJob() {
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(0, Limits.getQueueableJobs(), 'Nothing is enqueued');
        Test.stopTest();

        Assert.areEqual(0, resultado.totalEnviado, 'totalEnviado');
        Assert.areEqual(0, resultado.totalIgnorado, 'totalIgnorado');
        Assert.areEqual(ValidarArquivosController.MAX_ITENS, resultado.limite, 'limite');
        Assert.areEqual('N8N', resultado.caminho, 'Default path label in tests');
    }

    // ---------------------------------------------------------------- with items

    @isTest
    static void testValidarArquivos_allSources_openAiPath() {
        useOpenAi();
        insertFile('CNH Ficticia', 'CNH Ficticia.pdf');
        insertAttachment('foto.png', 'img');
        insertNote('Anotacao');
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(1, Limits.getQueueableJobs(), 'One job for all items');
        Test.stopTest();

        Assert.areEqual(2, resultado.totalEnviado, 'PDF File + image Attachment (the Note is skipped)');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'The classic Note is unsupported on the OpenAI path');
        Assert.areEqual(0, resultado.totalIgnorado, 'Nothing ignored');
        Assert.areEqual('OpenAI', resultado.caminho, 'Path label');
        Assert.areEqual(2, mock.bodies.size(), 'PDF and image are sent; the Note is never enqueued (no callout)');
        for (String endpoint : mock.endpoints) {
            Assert.areEqual(N8NFileCalloutQueueable.OPENAI_ENDPOINT, endpoint, 'OpenAI endpoint');
        }
    }

    @isTest
    static void testValidarArquivos_allSources_n8nPath() {
        useOpenAi();
        insertFile('Arquivo', 'Arquivo.pdf');
        insertAttachment('foto.png', 'img');
        insertNote('Anotacao');
        LeituraArquivoConfig.caminhoParaTeste = LeituraArquivoConfig.Caminho.N8N;
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(3, resultado.totalEnviado, 'All items sent');
        Assert.areEqual(0, resultado.totalNaoSuportado, 'N8N never skips by type');
        Assert.areEqual('N8N', resultado.caminho, 'Path label');
        Assert.areEqual(3, mock.bodies.size(), 'N8N receives every type, including Notes');
        for (String endpoint : mock.endpoints) {
            Assert.areEqual(N8NFileCalloutQueueable.NAMED_CREDENTIAL_ENDPOINT, endpoint, 'N8N endpoint');
        }
        Assert.isNotNull(getAccount().N8N_Response__c, 'Result written on the Account');
    }

    @isTest
    static void testValidarArquivos_onlyAttachment_sent() {
        useOpenAi();
        insertAttachment('foto.png', 'img');
        Test.setMock(HttpCalloutMock.class, new RecordingMock());

        Test.startTest();
        ValidarArquivosController.Resultado resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(1, resultado.totalEnviado, 'One attachment');
        Assert.areEqual(0, resultado.totalIgnorado, 'Nothing ignored');
    }

    @isTest
    static void testValidarArquivos_openAi_onlyNote_skippedAndNoJob() {
        useOpenAi();
        insertNote('Anotacao');
        Test.setMock(HttpCalloutMock.class, new RecordingMock());
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(0, Limits.getQueueableJobs(), 'No job when nothing is supported');
        Test.stopTest();

        Assert.areEqual(0, resultado.totalEnviado, 'Notes are not sent on the OpenAI path');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'The Note is counted as unsupported');
        Assert.areEqual(0, resultado.totalIgnorado, 'Nothing ignored');
    }

    @isTest
    static void testValidarArquivos_openAi_onlyUnsupportedTypes_noJob() {
        useOpenAi();
        insertNote('Anotacao');
        insertFile('Texto', 'Texto.txt');
        insertAttachment('planilha.docx', 'doc');
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(0, Limits.getQueueableJobs(), 'No job is enqueued');
        Test.stopTest();

        Assert.areEqual(0, resultado.totalEnviado, 'Nothing is sent');
        Assert.isTrue(resultado.totalNaoSuportado > 0, 'Unsupported items are reported');
        Assert.areEqual(3, resultado.totalNaoSuportado, 'Note + .txt File + .docx Attachment');
        Assert.areEqual(0, resultado.totalIgnorado, 'Unsupported items are not "ignored"');
        Assert.areEqual(0, mock.bodies.size(), 'No callout');
    }

    @isTest
    static void testValidarArquivos_openAi_attachmentWithoutExtension_unsupported() {
        useOpenAi();
        insertAttachment('semextensao', 'x');
        insertAttachment('terminaComPonto.', 'y');
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        ValidarArquivosController.Resultado resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(0, Limits.getQueueableJobs(), 'No job is enqueued');
        Test.stopTest();

        Assert.areEqual(0, resultado.totalEnviado, 'Nothing is sent');
        Assert.areEqual(2, resultado.totalNaoSuportado, 'Blank extension is unsupported');
        Assert.areEqual(0, mock.bodies.size(), 'No callout');
    }

    @isTest
    static void testValidarArquivos_n8nPath_noTypeSkipping() {
        useOpenAi();
        insertFile('Texto', 'Texto.txt');
        insertAttachment('planilha.docx', 'doc');
        insertNote('Anotacao');
        LeituraArquivoConfig.caminhoParaTeste = LeituraArquivoConfig.Caminho.N8N;
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        ValidarArquivosController.Resultado resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(3, resultado.totalEnviado, 'N8N sends every type');
        Assert.areEqual(0, resultado.totalNaoSuportado, 'N8N has no unsupported types');
        Assert.areEqual(0, resultado.totalIgnorado, 'Nothing ignored');
        Assert.areEqual(3, mock.bodies.size(), 'Three callouts');
    }

    // ---------------------------------------------------------------- limit and order

    @isTest
    static void testValidarArquivos_limit_keepsNewestAndSendsOldestFirst() {
        useOpenAi();
        Id oldest = insertAttachment('a.png', 'conteudo-antigo');
        Id middle = insertAttachment('b.png', 'conteudo-meio');
        Id newest = insertAttachment('c.png', 'conteudo-novo');
        Test.setCreatedDate(oldest, Datetime.now().addDays(-3));
        Test.setCreatedDate(middle, Datetime.now().addDays(-2));
        Test.setCreatedDate(newest, Datetime.now().addDays(-1));
        ValidarArquivosController.maxItens = 2;
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(2, resultado.totalEnviado, 'Only maxItens are sent');
        Assert.areEqual(1, resultado.totalIgnorado, 'The oldest is ignored');
        Assert.areEqual(2, resultado.limite, 'Applied limit');
        Assert.areEqual(2, mock.bodies.size(), 'Two callouts');
        Assert.isTrue(mock.bodies[0].contains(EncodingUtil.base64Encode(Blob.valueOf('conteudo-meio'))),
            'The older of the two kept items is sent first');
        Assert.isTrue(mock.bodies[1].contains(EncodingUtil.base64Encode(Blob.valueOf('conteudo-novo'))),
            'The newest is sent last (N8N_Response__c / status follow the last item; each Nota fiscal of the click goes to its own slot)');
        for (String requestBody : mock.bodies) {
            Assert.isFalse(requestBody.contains(EncodingUtil.base64Encode(Blob.valueOf('conteudo-antigo'))),
                'The oldest item is not sent');
        }
    }

    @isTest
    static void testValidarArquivos_sameCreatedDate_deterministicTieBreak() {
        useOpenAi();
        Id first = insertAttachment('a.png', 'um');
        Id second = insertAttachment('b.png', 'dois');
        Datetime sameMoment = Datetime.now().addDays(-1);
        Test.setCreatedDate(first, sameMoment);
        Test.setCreatedDate(second, sameMoment);
        insertNote('Anotacao');
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        ValidarArquivosController.Resultado resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(2, resultado.totalEnviado, 'Both images are sent; the Note is skipped');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'The Note is unsupported');
        Assert.areEqual(2, mock.bodies.size(), 'Two images are sent, the Note is unsupported');
    }

    @isTest
    static void testValidarArquivos_limitOne_allSourcesCountedAndIgnored() {
        useOpenAi();
        insertFile('Arquivo', 'Arquivo.pdf');
        insertAttachment('foto.png', 'img');
        insertNote('Anotacao');
        ValidarArquivosController.maxItens = 1;
        Test.setMock(HttpCalloutMock.class, new RecordingMock());

        Test.startTest();
        ValidarArquivosController.Resultado resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(1, resultado.totalEnviado, 'Only one item is sent');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'The Note is unsupported');
        Assert.areEqual(1, resultado.totalIgnorado, 'The other supported item is reported as ignored (the Note is not)');
        Assert.areEqual(1, resultado.limite, 'Applied limit');
    }

    @isTest
    static void testValidarArquivos_openAi_unsupportedDoNotTakeSlot() {
        useOpenAi();
        Id olderPdf = insertAttachment('antigo.pdf', 'conteudo-pdf');
        Id newerTxt = insertAttachment('novo.txt', 'conteudo-txt');
        Test.setCreatedDate(olderPdf, Datetime.now().addDays(-2));
        Test.setCreatedDate(newerTxt, Datetime.now().addDays(-1));
        ValidarArquivosController.maxItens = 1;
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        Assert.areEqual(1, resultado.totalEnviado, 'The PDF takes the only slot');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'The newer .txt is skipped');
        Assert.areEqual(0, resultado.totalIgnorado, 'Nothing supported is left behind');
        Assert.areEqual(1, mock.bodies.size(), 'One callout');
        Assert.isTrue(mock.bodies[0].contains(EncodingUtil.base64Encode(Blob.valueOf('conteudo-pdf'))),
            'The older PDF is the one sent');
        Assert.areEqual(N8NFileCalloutQueueable.OPENAI_ENDPOINT, mock.endpoints[0], 'OpenAI endpoint');
        ValidarArquivosController.maxItens = ValidarArquivosController.MAX_ITENS;
    }

    @isTest
    static void testValidarArquivos_openAi_scanCapReached_remainderIgnored() {
        useOpenAi();
        Id a1 = insertAttachment('a1.png', 'um');
        Id a2 = insertAttachment('a2.png', 'dois');
        Id a3 = insertAttachment('a3.txt', 'tres');
        Id a4 = insertAttachment('a4.png', 'quatro');
        Test.setCreatedDate(a1, Datetime.now().addDays(-4));
        Test.setCreatedDate(a2, Datetime.now().addDays(-3));
        Test.setCreatedDate(a3, Datetime.now().addDays(-2));
        Test.setCreatedDate(a4, Datetime.now().addDays(-1));
        ValidarArquivosController.maxItens = 2;
        ValidarArquivosController.maxVarreduraOpenAi = 2;
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);
        ValidarArquivosController.Resultado resultado;

        Test.startTest();
        resultado = ValidarArquivosController.validarArquivos(getAccountId());
        Test.stopTest();

        // Scan reads only the 2 newest (a4.png, a3.txt); the 2 older ones are not classified.
        Assert.areEqual(1, resultado.totalEnviado, 'Only a4.png was found supported within the scan');
        Assert.areEqual(1, resultado.totalNaoSuportado, 'a3.txt was classified as unsupported');
        Assert.areEqual(2, resultado.totalIgnorado, 'The two unscanned items go to totalIgnorado');
        Assert.areEqual(1, mock.bodies.size(), 'One callout');
        Assert.isTrue(mock.bodies[0].contains(EncodingUtil.base64Encode(Blob.valueOf('quatro'))),
            'The newest supported attachment is sent');
        ValidarArquivosController.maxItens = ValidarArquivosController.MAX_ITENS;
        ValidarArquivosController.maxVarreduraOpenAi = ValidarArquivosController.MAX_VARREDURA_OPENAI;
    }

    @isTest
    static void testValidarArquivos_openAi_invalidScanCap_fallsBackToDefault() {
        useOpenAi();
        insertAttachment('foto.png', 'img');
        Test.setMock(HttpCalloutMock.class, new RecordingMock());
        ValidarArquivosController.maxVarreduraOpenAi = 0;
        ValidarArquivosController.Resultado zero = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(1, zero.totalEnviado, 'Zero uses the default scan cap');
        ValidarArquivosController.maxVarreduraOpenAi = null;
        ValidarArquivosController.Resultado nulo = ValidarArquivosController.validarArquivos(getAccountId());
        Assert.areEqual(1, nulo.totalEnviado, 'Null uses the default scan cap');
        ValidarArquivosController.maxVarreduraOpenAi = ValidarArquivosController.MAX_VARREDURA_OPENAI;
    }

    @isTest
    static void testValidarArquivos_invalidMaxItens_fallsBackToDefault() {
        ValidarArquivosController.maxItens = 0;
        Assert.areEqual(ValidarArquivosController.MAX_ITENS,
            ValidarArquivosController.validarArquivos(getAccountId()).limite, 'Zero uses the default');
        ValidarArquivosController.maxItens = null;
        Assert.areEqual(ValidarArquivosController.MAX_ITENS,
            ValidarArquivosController.validarArquivos(getAccountId()).limite, 'Null uses the default');
        ValidarArquivosController.maxItens = -5;
        Assert.areEqual(ValidarArquivosController.MAX_ITENS,
            ValidarArquivosController.validarArquivos(getAccountId()).limite, 'Negative uses the default');
    }

    // ---------------------------------------------------------------- enqueue failure

    @isTest
    static void testValidarArquivos_enqueueReturnsNull_throwsAuraHandledException() {
        useOpenAi();
        insertAttachment('foto.png', 'img');
        N8NFileCalloutQueueable.simulateEnqueueFailure = true;

        Test.startTest();
        assertAuraError(getAccountId(), ValidarArquivosController.MSG_FALHA_ENVIO, 'Enqueue failure');
        Test.stopTest();
    }

    // ---------------------------------------------------------------- user without access

    @isTest
    static void testValidarArquivos_userWithoutAccountAccess_throwsAuraHandledException() {
        List<Profile> profiles = [SELECT Id FROM Profile WHERE Name = 'Minimum Access - Salesforce' LIMIT 1];
        if (profiles.isEmpty()) {
            // Profile not available in this org: scenario cannot be built here.
            return;
        }
        Id accountId = getAccountId();
        String uniqueKey = String.valueOf(Crypto.getRandomInteger()).replace('-', 'n');
        User limitedUser = new User(
            Alias = 'vaTest',
            Email = 'validar.arquivos.' + uniqueKey + '@example.com',
            EmailEncodingKey = 'UTF-8',
            LastName = 'Sem Acesso',
            LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US',
            ProfileId = profiles[0].Id,
            TimeZoneSidKey = 'America/Sao_Paulo',
            UserName = 'validar.arquivos.' + uniqueKey + '@example.com.test'
        );
        insert limitedUser;

        System.runAs(limitedUser) {
            Boolean thrown = false;
            try {
                ValidarArquivosController.validarArquivos(accountId);
            } catch (AuraHandledException e) {
                thrown = true;
                Assert.isTrue(
                    e.getMessage() == ValidarArquivosController.MSG_FALHA_CONSULTA
                        || e.getMessage() == ValidarArquivosController.MSG_CONTA_SEM_ACESSO,
                    'A user without access gets a friendly message: ' + e.getMessage());
            }
            Assert.isTrue(thrown, 'AuraHandledException expected for a user without Account access');
        }
    }
}
