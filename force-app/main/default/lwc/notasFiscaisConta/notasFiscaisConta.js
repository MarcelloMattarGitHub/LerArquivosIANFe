import { LightningElement, api, wire } from 'lwc';
import { getRecord, notifyRecordUpdateAvailable, updateRecord } from 'lightning/uiRecordApi';
import { getObjectInfo } from 'lightning/uiObjectInfoApi';
import LightningConfirm from 'lightning/confirm';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import ACCOUNT_OBJECT from '@salesforce/schema/Account';

/** Número máximo de slots de Nota Fiscal na Account (slot 1 + <Campo>_2__c .. <Campo>_10__c). */
const MAX_SLOTS = 10;

/** Campo de Rich Text (exibido com lightning-formatted-rich-text). */
const CAMPO_RICH_TEXT = 'Discriminacao_Servicos';

/**
 * Os 11 campos de uma Nota Fiscal: nome base da API e label padrão (usado quando o
 * getObjectInfo ainda não respondeu ou o usuário não vê o campo do slot 1).
 * Slot 1 = '<base>__c'; slot n >= 2 = '<base>_<n>__c'.
 */
const CAMPOS_NF = [
    { base: 'CPF_CNPJ', label: 'CPF/CNPJ' },
    { base: 'Nome_Razao_Social', label: 'Nome/Razão Social' },
    { base: 'Endereco', label: 'Endereço' },
    { base: 'Municipio', label: 'Município' },
    { base: 'Inscricao_Municipal', label: 'Inscrição Municipal' },
    { base: 'Identificador_Nacional', label: 'Identificador Nacional' },
    { base: CAMPO_RICH_TEXT, label: 'Discriminação de serviços' },
    { base: 'Valor_Total_Servico', label: 'Valor total de serviço' },
    { base: 'Aliquota', label: 'Alíquota' },
    { base: 'Valor_ISS', label: 'Valor do ISS' },
    { base: 'Codigo_Servico', label: 'Código do Serviço' }
];

/**
 * Nome da API do campo base no slot informado.
 * @param {string} base Nome base (ex.: 'CPF_CNPJ')
 * @param {number} slot Número do slot (1..10)
 * @returns {string} Ex.: 'CPF_CNPJ__c' (slot 1) ou 'CPF_CNPJ_2__c'
 */
function nomeCampo(base, slot) {
    return slot === 1 ? `${base}__c` : `${base}_${slot}__c`;
}

/** Os 110 nomes de API dos campos de NF (11 x 10 slots), sem prefixo de objeto. */
const CAMPOS_NF_API = [];
for (let slot = 1; slot <= MAX_SLOTS; slot++) {
    CAMPOS_NF.forEach((campo) => {
        CAMPOS_NF_API.push(nomeCampo(campo.base, slot));
    });
}

/** Os 110 campos no formato 'Account.<Campo>' (optionalFields do getRecord). */
const CAMPOS_CONSULTA = CAMPOS_NF_API.map((apiName) => `Account.${apiName}`);

/** Tipos de erro de permissão retornados por tipoErroPermissao(). */
const TIPO_ERRO_PERMISSAO = Object.freeze({
    /** Falta de FLS de edição em algum campo de NF. */
    CAMPO: 'CAMPO',
    /** Falta de acesso de edição ao registro (sharing/somente leitura) ou ao objeto. */
    REGISTRO: 'REGISTRO'
});

/** Códigos da UI API que indicam falta de FLS de edição em campos. */
const CODIGOS_ERRO_CAMPO = Object.freeze(['INVALID_FIELD', 'INVALID_FIELD_FOR_INSERT_UPDATE']);

/** Códigos da UI API que indicam falta de acesso de edição ao registro (sharing/somente leitura). */
const CODIGOS_ERRO_REGISTRO = Object.freeze([
    'INSUFFICIENT_ACCESS',
    'INSUFFICIENT_ACCESS_OR_READONLY',
    'INSUFFICIENT_ACCESS_ON_CROSS_REFERENCE_ENTITY'
]);

/** Mensagem exibida quando o usuário não pode editar algum campo de NF (FLS). */
const MSG_SEM_PERMISSAO_CAMPO =
    'Você não tem permissão para editar todos os campos de Nota Fiscal. ' +
    'Peça o permission set Nota_Fiscal_Data_Access ao administrador.';

/** Mensagem exibida quando o usuário não pode editar o registro (sharing/somente leitura). */
const MSG_SEM_ACESSO_REGISTRO =
    'Você não tem permissão para editar esta conta. ' +
    'Verifique seu acesso ao registro com o administrador (compartilhamento ou registro somente leitura).';

/**
 * Exibe as Notas Fiscais lidas pelo botão "Validar Arquivos" e gravadas nos slots da Account
 * (slot 1 = campos atuais; slots 2..10 = <Campo>_<n>__c). Cada slot com pelo menos um campo
 * preenchido vira uma seção "Nota Fiscal <n>"; slots vazios não aparecem.
 * Dados via Lightning Data Service (getRecord com optionalFields: campos sem FLS são ignorados).
 * O botão "Apagar" limpa (null) os 110 campos de NF de uma vez via updateRecord (tudo ou nada);
 * nenhum outro campo da Account é alterado.
 */
export default class NotasFiscaisConta extends LightningElement {
    /** Id da Account (página de registro). */
    @api recordId;

    /** Registro retornado pelo getRecord. */
    record;

    /** Mensagem de erro amigável (sem valores de NF). */
    errorMessage;

    /** Labels dos campos do slot 1 vindos do getObjectInfo (apiName -> label). */
    labelsByField = {};

    /** Indica que o primeiro carregamento ainda não terminou. */
    isLoading = true;

    /** Indica que uma atualização manual está em andamento. */
    isRefreshing = false;

    /** Indica que a exclusão das notas está em andamento. */
    isDeleting = false;

    /** O usuário pode editar Account (objectInfo.updateable). False até o getObjectInfo responder. */
    canEditAccount = false;

    /** Seções exibidas (slots preenchidos, em ordem). Recalculadas quando os dados mudam. */
    notas = [];

    /** Seções abertas no accordion (todas, definidas quando os dados mudam). */
    activeSections = [];

    @wire(getObjectInfo, { objectApiName: ACCOUNT_OBJECT })
    wiredObjectInfo({ data }) {
        if (!data) {
            return;
        }
        this.canEditAccount = data.updateable === true;
        const labels = {};
        CAMPOS_NF.forEach((campo) => {
            const info = data.fields[nomeCampo(campo.base, 1)];
            if (info && info.label) {
                labels[campo.base] = info.label;
            }
        });
        this.labelsByField = labels;
        this.notas = this.buildNotas();
    }

    @wire(getRecord, { recordId: '$recordId', optionalFields: CAMPOS_CONSULTA })
    wiredRecord({ data, error }) {
        if (data) {
            this.record = data;
            this.errorMessage = undefined;
            this.isLoading = false;
            this.notas = this.buildNotas();
            this.activeSections = this.notas.map((nota) => nota.key);
        } else if (error) {
            this.record = undefined;
            this.errorMessage = this.reduceError(error);
            this.isLoading = false;
            this.notas = [];
            this.activeSections = [];
        }
    }

    /**
     * Seções a exibir: um item por slot preenchido, em ordem crescente.
     * @returns {Array<{key: string, numero: number, titulo: string, campos: Array}>}
     */
    buildNotas() {
        if (!this.record) {
            return [];
        }
        const notas = [];
        for (let slot = 1; slot <= MAX_SLOTS; slot++) {
            const campos = CAMPOS_NF.map((campo) => {
                const apiName = nomeCampo(campo.base, slot);
                const valor = this.record.fields[apiName] ? this.record.fields[apiName].value : null;
                return {
                    key: `${slot}-${campo.base}`,
                    label: this.labelsByField[campo.base] || campo.label,
                    valor,
                    isRichText: campo.base === CAMPO_RICH_TEXT,
                    temValor: this.isPreenchido(valor)
                };
            });
            if (campos.some((campo) => campo.temValor)) {
                notas.push({
                    key: `nf-${slot}`,
                    numero: slot,
                    titulo: `Nota Fiscal ${slot}`,
                    campos
                });
            }
        }
        return notas;
    }

    /** Há pelo menos uma Nota Fiscal preenchida. */
    get hasNotas() {
        return this.notas.length > 0;
    }

    /** Exibe a mensagem "Nenhuma nota fiscal lida." */
    get showEmpty() {
        return !this.isLoading && !this.errorMessage && !this.hasNotas;
    }

    /** Título do card com a quantidade de notas. */
    get cardTitle() {
        const total = this.notas.length;
        return total > 0 ? `Notas Fiscais (${total})` : 'Notas Fiscais';
    }

    /** Desabilita o botão Atualizar durante uma atualização ou exclusão. */
    get refreshDisabled() {
        return this.isRefreshing || this.isDeleting;
    }

    /**
     * Desabilita o botão Apagar quando não há notas, durante carregamento/atualização/exclusão
     * ou quando o usuário não pode editar Account.
     */
    get apagarDisabled() {
        return !this.hasNotas || this.isLoading || this.isDeleting || this.isRefreshing || !this.canEditAccount;
    }

    /**
     * Pede ao LDS para recarregar o registro (a leitura das NFs é assíncrona: o job grava
     * os campos depois do clique em "Validar Arquivos").
     * @returns {Promise<void>}
     */
    async handleRefresh() {
        if (!this.recordId || this.isRefreshing) {
            return;
        }
        this.isRefreshing = true;
        try {
            await notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
        } catch (error) {
            this.errorMessage = this.reduceError(error);
        } finally {
            this.isRefreshing = false;
        }
    }

    /**
     * Pede confirmação e apaga todas as Notas Fiscais da conta (null nos 110 campos de NF) com
     * uma única chamada updateRecord (tudo ou nada). A tela se atualiza pelo próprio LDS: o
     * @wire(getRecord) reemite e as seções somem. Campos N8N_* e demais campos não são tocados.
     * @returns {Promise<void>}
     */
    async handleApagar() {
        if (this.apagarDisabled || !this.recordId) {
            return;
        }

        const confirmado = await LightningConfirm.open({
            label: 'Apagar notas fiscais',
            theme: 'warning',
            message:
                `Todas as notas fiscais desta conta (${this.notas.length}) serão apagadas. ` +
                'Esta ação não pode ser desfeita. Se houver uma validação de arquivos em ' +
                'andamento, novas notas podem aparecer depois. Deseja continuar?'
        });
        if (!confirmado) {
            return;
        }

        this.isDeleting = true;
        try {
            await updateRecord({ fields: this.buildCamposLimpos() });
            this.showToast('Notas fiscais apagadas.', '', 'success');
        } catch (error) {
            const mensagem = this.mensagemErroApagar(error);
            this.showToast('Não foi possível apagar as notas fiscais.', mensagem, 'error');
        } finally {
            this.isDeleting = false;
        }
    }

    /**
     * Payload do updateRecord: Id da conta + os 110 campos de NF com null.
     * @returns {Object}
     */
    buildCamposLimpos() {
        const fields = { Id: this.recordId };
        CAMPOS_NF_API.forEach((apiName) => {
            fields[apiName] = null;
        });
        return fields;
    }

    /**
     * Mensagem do toast de erro do "Apagar": orientação específica para erro de permissão
     * (FLS de campo ou acesso ao registro) ou o detalhe do erro nos demais casos.
     * @param {*} error Erro do LDS
     * @returns {string}
     */
    mensagemErroApagar(error) {
        const tipo = this.tipoErroPermissao(error);
        if (tipo === TIPO_ERRO_PERMISSAO.CAMPO) {
            return MSG_SEM_PERMISSAO_CAMPO;
        }
        if (tipo === TIPO_ERRO_PERMISSAO.REGISTRO) {
            return MSG_SEM_ACESSO_REGISTRO;
        }
        return this.reduceError(error, 'Erro inesperado ao apagar as notas fiscais.');
    }

    /**
     * Classifica o erro do updateRecord como falta de permissão. Verifica os códigos de erro em
     * body.output.errors / body.output.fieldErrors / body.errorCode e, como fallback, o texto da
     * mensagem. Falta de FLS (INVALID_FIELD*) tem prioridade sobre falta de acesso ao registro
     * (INSUFFICIENT_ACCESS*). Erros de validação (ex.: FIELD_CUSTOM_VALIDATION_EXCEPTION) não são
     * tratados como permissão.
     * @param {*} error Erro do LDS
     * @returns {string|null} TIPO_ERRO_PERMISSAO.CAMPO, TIPO_ERRO_PERMISSAO.REGISTRO ou null
     */
    tipoErroPermissao(error) {
        const body = error && error.body && typeof error.body === 'object' ? error.body : {};
        const output = body.output && typeof body.output === 'object' ? body.output : {};
        const itens = Array.isArray(output.errors) ? [...output.errors] : [];
        if (output.fieldErrors && typeof output.fieldErrors === 'object') {
            Object.values(output.fieldErrors).forEach((lista) => {
                if (Array.isArray(lista)) {
                    itens.push(...lista);
                }
            });
        }
        const codigos = [];
        itens.forEach((item) => {
            if (item && typeof item === 'object' && item.errorCode) {
                codigos.push(item.errorCode);
            }
        });
        if (body.errorCode) {
            codigos.push(body.errorCode);
        }
        if (codigos.some((codigo) => CODIGOS_ERRO_CAMPO.includes(codigo))) {
            return TIPO_ERRO_PERMISSAO.CAMPO;
        }
        if (codigos.some((codigo) => CODIGOS_ERRO_REGISTRO.includes(codigo))) {
            return TIPO_ERRO_PERMISSAO.REGISTRO;
        }
        const texto = String(body.message || (error && error.message) || '').toLowerCase();
        if (texto.includes('invalid_field')) {
            return TIPO_ERRO_PERMISSAO.CAMPO;
        }
        if (texto.includes('insufficient access') || texto.includes('insufficient_access')) {
            return TIPO_ERRO_PERMISSAO.REGISTRO;
        }
        return null;
    }

    /**
     * Dispara um toast.
     * @param {string} title Título
     * @param {string} message Mensagem (nunca contém valores de NF)
     * @param {string} variant success | error | warning | info
     */
    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }

    /**
     * True quando o valor não é nulo nem em branco.
     * @param {*} valor Valor do campo
     * @returns {boolean}
     */
    isPreenchido(valor) {
        if (valor === null || valor === undefined) {
            return false;
        }
        return String(valor).trim().length > 0;
    }

    /**
     * Converte o erro do LDS em uma mensagem amigável. Para erros de gravação, prefere as
     * mensagens detalhadas de body.output.errors (ex.: regra de validação) e
     * body.output.fieldErrors (erros por campo), sem repetir mensagens iguais. Usa apenas o
     * texto "message" da plataforma (nunca os valores enviados), portanto não expõe dados de NF.
     * @param {*} error Erro do wire/LDS
     * @param {string} [fallback] Mensagem usada quando o erro não traz texto
     * @returns {string}
     */
    reduceError(error, fallback = 'Não foi possível carregar as notas fiscais.') {
        const body = error && error.body;
        const output = body && body.output ? body.output : {};
        const itens = Array.isArray(output.errors) ? [...output.errors] : [];
        if (output.fieldErrors && typeof output.fieldErrors === 'object') {
            Object.values(output.fieldErrors).forEach((lista) => {
                if (Array.isArray(lista)) {
                    itens.push(...lista);
                }
            });
        }
        const detalhe = new Set();
        itens.forEach((item) => {
            const msg = item && typeof item.message === 'string' ? item.message.trim() : '';
            if (msg) {
                detalhe.add(msg);
            }
        });
        if (detalhe.size > 0) {
            return [...detalhe].join(' ');
        }
        if (body && typeof body.message === 'string') {
            return body.message;
        }
        if (error && typeof error.message === 'string') {
            return error.message;
        }
        return fallback;
    }
}
