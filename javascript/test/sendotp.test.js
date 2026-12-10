'use strict';

const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const Module = require('node:module');
const { CompactEncrypt } = require('jose');
const { ClientAssertionCredential, ManagedIdentityCredential } = require('@azure/identity');
const { SecretClient } = require('@azure/keyvault-secrets');
const fixtures = require('../../tests/fixtures/contract.json');
const providers = require('../src/functions/providers');
const { RiskContext } = require('../src/functions/delivery');
const jwe = require('../src/functions/jwe');
const {
    CredentialTokenService,
    credentialTokenService,
} = require('../src/functions/credentials');

const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
let handler;
let startHook;
let stopHook;
const originalLoad = Module._load;
const registration = mock.method(Module, '_load', function (name, ...args) {
    if (name === './providers') {
        return { selectProvider: (...args) => providers.selectProvider(...args) };
    }
    if (name === './jwe') {
        return { decryptDeliveryContext: (...args) => jwe.decryptDeliveryContext(...args) };
    }
    if (name === '@azure/functions') {
        return {
            app: {
                hook: {
                    appStart: (callback) => { startHook = callback; },
                    appTerminate: (callback) => { stopHook = callback; },
                },
                http: (_name, options) => { handler = options.handler; },
            },
        };
    }
    return originalLoad.call(this, name, ...args);
});
try {
    require('../src/functions/SendOtp');
} finally {
    registration.mock.restore();
}

const envKeys = [
    'EPP_ENCRYPTION_KEY_ID', 'AZURE_CLIENT_ID', 'EPP_PROVIDER_NAME',
    'EPP_PROVIDER_ENDPOINT', 'EPP_PROVIDER_CHANNEL', 'EPP_PROVIDER_TIMEOUT_MS',
    'EPP_PROVIDER_SMS_ENDPOINT', 'EPP_PROVIDER_VOICE_ENDPOINT',
    'EPP_PROVIDER_AUTH_MODE', 'EPP_PROVIDER_TENANT_ID', 'EPP_PROVIDER_SCOPE',
    'EPP_OUTBOUND_CLIENT_ID', 'EPP_OUTBOUND_MI_CLIENT_ID', 'KEY_VAULT_URL',
    'EPP_DECRYPTION_KEY_PEM', 'EPP_DECRYPTION_KEY_PEM_NEXT', 'EPP_ENCRYPTION_KEY_ID_NEXT',
    'INFOBIP_VOICE_SENDER_ID',
    'EPP_KEY_VAULT_CACHE_ENABLED', 'EPP_ACCESS_TOKEN_CACHE_ENABLED',
];
const baseDelivery = {
    nonce: 'PRIVATE-NONCE',
    phoneNumber: '+15551234567',
    message: '  PRIVATE-MESSAGE 918273.\n',
    locale: 'fr-FR',
    riskContext: { value: 'PRIVATE-RISK' },
};
let savedEnv;
let service;
let fetchMock;
let getSecret;
let getToken;
let records;

beforeEach(() => {
    savedEnv = Object.fromEntries(envKeys.map((key) => [key, process.env[key]]));
    for (const key of envKeys) delete process.env[key];
    Object.assign(process.env, {
        EPP_DECRYPTION_KEY_PEM: privateKey.export({ type: 'pkcs8', format: 'pem' }),
        KEY_VAULT_URL: 'https://unit-test.vault.azure.net',
        EPP_PROVIDER_NAME: 'soprano',
        EPP_PROVIDER_SMS_ENDPOINT: 'https://provider.example/epp/messages',
        EPP_PROVIDER_VOICE_ENDPOINT: 'https://provider.example/epp/messages',
        INFOBIP_VOICE_SENDER_ID: '41793026700',
        EPP_PROVIDER_AUTH_MODE: 'oauth',
        EPP_PROVIDER_TENANT_ID: '11111111-1111-1111-1111-111111111111',
        EPP_PROVIDER_SCOPE: 'api://provider/.default',
        EPP_OUTBOUND_CLIENT_ID: '22222222-2222-2222-2222-222222222222',
        EPP_OUTBOUND_MI_CLIENT_ID: '33333333-3333-3333-3333-333333333333',
    });
    service = new CredentialTokenService();
    mock.method(credentialTokenService, 'getCredentials',
        (...args) => service.getCredentials(...args));
    mock.method(credentialTokenService, 'close', () => service.close());
    mock.method(ManagedIdentityCredential.prototype, 'getToken', async () => ({
        token: 'PRIVATE-ASSERTION',
        expiresOnTimestamp: Date.now() + 3600000,
    }));
    getToken = mock.method(ClientAssertionCredential.prototype, 'getToken', async function () {
        assert.equal(await this.getAssertion(), 'PRIVATE-ASSERTION');
        return { token: 'PRIVATE-OAUTH-TOKEN', expiresOnTimestamp: Date.now() + 3600000 };
    });
    getSecret = mock.method(SecretClient.prototype, 'getSecret',
        async () => ({ value: 'PRIVATE-API-KEY' }));
    fetchMock = mock.method(global, 'fetch', async () => ({
        ok: true,
        status: 201,
        text: async () => JSON.stringify({
            status: 'ENROUTE',
            id: 'provider-reference-id',
            description: 'PRIVATE-STATUS',
        }),
    }));
});

afterEach(() => {
    service.close();
    mock.restoreAll();
    for (const [key, value] of Object.entries(savedEnv)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
    }
});

async function envelope(overrides = {}, delivery = baseDelivery, protectedHeader = {}) {
    const encryptedDeliveryContext = await new CompactEncrypt(Buffer.from(JSON.stringify(delivery)))
        .setProtectedHeader({
            alg: 'RSA-OAEP-256',
            enc: 'A256GCM',
            kid: 'PRIVATE-KID',
            ...protectedHeader,
        })
        .encrypt(publicKey);
    return {
        type: 'microsoft.mfa.otpDeliver.v1',
        channel: 1,
        mode: 1,
        ttlSeconds: 60,
        correlationId: 'correlation-id',
        encryptedDeliveryContext,
        ...overrides,
    };
}

async function invoke(body, headers = {}) {
    records = [];
    const capture = (value) => records.push(JSON.parse(value));
    const result = await handler({
        headers: { get: (name) => headers[name.toLowerCase()] ?? null },
        text: async () => typeof body === 'string' ? body : JSON.stringify(body),
    }, {
        invocationId: 'function-invocation-id',
        log: capture,
        warn: capture,
        error: capture,
    });
    assert.equal(records.at(-1).eventName, 'request_completed');
    assert.equal(records.at(-1).httpStatus, result.status);
    assert.equal(records.filter((event) => event.eventName === 'request_completed').length, 1);
    assert.equal(records.filter((event) => event.eventName === 'response_prepared').length, 1);
    assert.ok(records.every((event) => event.functionRequestId
        && event.functionInvocationId === 'function-invocation-id'));
    assert.doesNotMatch(JSON.stringify(records), /PRIVATE|FORGED|918273|15551234567/);
    return result;
}

function failure(result, status, error = 'provider_delivery_failed') {
    assert.equal(result.status, status);
    assert.equal(result.jsonBody.error, error);
    assert.equal(result.jsonBody.nonce, undefined);
}

function event(name) {
    return records.find((record) => record.eventName === name);
}

for (const channel of ['sms', 'voice']) {
    for (const [name, fields] of [
        ['present', { otp: '001234' }], ['omitted', {}], ['null', { otp: null }],
    ]) {
        test(`${channel}: ${name} OTP survives decryption and live delivery without evaluation I/O`, async () => {
            const provider = providers.selectProvider('soprano');
            const createRequest = mock.fn((input) => provider.createRequest(input));
            const selectProvider = mock.method(providers, 'selectProvider',
                () => ({ ...provider, createRequest }));
            const context = {
                ...baseDelivery,
                message: baseDelivery.message.replace('918273', '001234'),
                ...fields,
            };
            const body = await envelope({ channel }, context);
            const expected = {
                nonce: context.nonce, correlationId: body.correlationId, providerStatus: 'accepted',
            };
            const evaluated = await invoke({ ...body, mode: 2 });
            assert.equal(evaluated.status, 200);
            assert.deepEqual(evaluated.jsonBody, expected);
            assert.deepEqual([
                selectProvider.mock.callCount(), getSecret.mock.callCount(),
                getToken.mock.callCount(), fetchMock.mock.callCount(),
            ], [0, 0, 0, 0]);
            assert.doesNotMatch(JSON.stringify(records), /001234|"otp"/);

            const result = await invoke(body);
            assert.equal(result.status, 200);
            assert.deepEqual(result.jsonBody, expected);
            assert.equal(createRequest.mock.callCount(), 1);
            const delivery = createRequest.mock.calls[0].arguments[0].delivery;
            assert.equal(delivery.otp, fields.otp);
            assert.equal(delivery.message, context.message);
            assert.equal(delivery.channel, channel);
            assert.equal(fetchMock.mock.callCount(), 1);
            assert.doesNotMatch(JSON.stringify(records), /001234|"otp"/);
        });
    }
}

test('non-string OTP values fail before provider work', async () => {
    for (const otp of [123456, true, [], {}]) {
        const result = await invoke(await envelope({ mode: 2 }, { ...baseDelivery, otp }));
        failure(result, 400, 'bad_request');
        assert.equal(result.jsonBody.reason, 'incomplete delivery context');
        assert.equal(event('request_failed').failureStage, 'delivery_context_validation');
    }
    assert.deepEqual([
        getSecret.mock.callCount(), getToken.mock.callCount(), fetchMock.mock.callCount(),
    ], [0, 0, 0]);
});

for (const channel of ['sms', 'voice']) {
    for (const { name, overrides } of fixtures.riskContexts) {
        test(`${channel}: ${name} risk context reaches the adapter but not its wire request`, async () => {
            const provider = providers.selectProvider('soprano');
            const createRequest = mock.fn((input) => provider.createRequest(input));
            mock.method(providers, 'selectProvider', () => ({ ...provider, createRequest }));
            const context = { ...baseDelivery, riskContext: undefined, ...overrides };
            const body = await envelope({ channel }, context);
            const expected = {
                nonce: context.nonce, correlationId: body.correlationId, providerStatus: 'accepted',
            };

            const evaluated = await invoke({ ...body, mode: 2 });
            assert.equal(evaluated.status, 200);
            assert.deepEqual(evaluated.jsonBody, expected);
            assert.deepEqual([
                createRequest.mock.callCount(), getSecret.mock.callCount(),
                getToken.mock.callCount(), fetchMock.mock.callCount(),
            ], [0, 0, 0, 0]);
            assert.doesNotMatch(JSON.stringify(records), /riskContext/);

            const result = await invoke(body);
            assert.equal(result.status, 200);
            assert.deepEqual(result.jsonBody, expected);
            assert.equal(createRequest.mock.callCount(), 1);
            const input = createRequest.mock.calls[0].arguments[0];
            const risk = input.delivery.riskContext;
            assert.deepEqual(risk?.toJSON() ?? risk, overrides.riskContext);
            if (risk != null) assert.ok(risk instanceof RiskContext);
            assert.equal(input.delivery.message, context.message);
            assert.equal(input.delivery.channel, channel);
            const withoutRisk = provider.createRequest({
                ...input, delivery: { ...input.delivery, riskContext: undefined },
            });
            assert.equal(fetchMock.mock.callCount(), 1);
            assert.equal(fetchMock.mock.calls[0].arguments[1].body, withoutRisk.body);
            assert.doesNotMatch(JSON.stringify(records), /riskContext/);
        });
    }
}

for (const mode of [1, 2]) {
    test(`mode ${mode}: invalid common risk fields fail before provider work`, async () => {
        for (const riskContext of fixtures.invalidRiskContextFields) {
            failure(await invoke(await envelope({ mode }, { ...baseDelivery, riskContext })),
                400, 'decryption_failed');
        }
        assert.deepEqual([
            getSecret.mock.callCount(), getToken.mock.callCount(), fetchMock.mock.callCount(),
        ], [0, 0, 0]);
    });

    test(`mode ${mode}: non-object risk context fails before provider work`, async () => {
        for (const riskContext of fixtures.invalidRiskContexts) {
            const result = await invoke(await envelope({ mode }, { ...baseDelivery, riskContext }));
            failure(result, 400, 'bad_request');
            assert.equal(result.jsonBody.reason, 'incomplete delivery context');
            assert.equal(event('request_failed').failureStage, 'delivery_context_validation');
            assert.doesNotMatch(JSON.stringify(result.jsonBody), /PRIVATE-RISK/);
        }
        assert.deepEqual([
            getSecret.mock.callCount(), getToken.mock.callCount(), fetchMock.mock.callCount(),
        ], [0, 0, 0]);
    });
}

for (const [provider, mode] of [['custom', 'apiKey'], ['telesign', 'oauth'], ['soprano', 'oauth'], ['infobip', 'oauth']]) {
    test(`${provider} ${mode}: only live requests acquire credentials and obsolete cache settings are ignored`, async () => {
        const apiKey = mode === 'apiKey';
        process.env.EPP_PROVIDER_NAME = provider;
        process.env.EPP_PROVIDER_AUTH_MODE = apiKey ? 'apiKey' : 'oauth';
        process.env.EPP_KEY_VAULT_CACHE_ENABLED = 'PRIVATE-OBSOLETE';
        process.env.EPP_ACCESS_TOKEN_CACHE_ENABLED = 'PRIVATE-OBSOLETE';
        if (apiKey) {
            const adapter = providers.selectProvider('soprano');
            mock.method(providers, 'selectProvider', () => ({
                ...adapter,
                name: 'custom',
                authenticationMode: 'apiKey',
                credentialSpec: { mode: 'apiKey', keyVaultSecretName: 'custom-api-key' },
                createRequest: (input) => adapter.createRequest({
                    ...input, credential: { accessToken: input.credential.secret },
                }),
            }));
        }
        if (provider === 'telesign') fetchMock.mock.mockImplementation(async () => ({
            ok: true, status: 200, text: async () => JSON.stringify({ status: { code: 3001 } }),
        }));
        if (provider === 'infobip') fetchMock.mock.mockImplementation(async () => ({
            ok: true, status: 200,
            text: async () => JSON.stringify({ messages: [{ status: { groupName: 'PENDING' } }] }),
        }));
        assert.equal(startHook, undefined);
        const evaluated = await invoke(await envelope({ mode: 2 }));
        assert.equal(evaluated.status, 200);
        assert.equal(evaluated.jsonBody.nonce, baseDelivery.nonce);
        assert.deepEqual([getSecret.mock.callCount(), getToken.mock.callCount(), fetchMock.mock.callCount()], [0, 0, 0]);
        for (let i = 0; i < 2; i++) assert.equal((await invoke(await envelope())).status, 200);
        assert.equal(getSecret.mock.callCount(), apiKey ? 2 : 0);
        assert.equal(getToken.mock.callCount(), apiKey ? 0 : 2);
    });
}

test('Telesign OAuth skips startup acquisition and both live channels use only the acquired token', async () => {
    process.env.EPP_PROVIDER_NAME = 'telesign';
    process.env.EPP_PROVIDER_TENANT_ID = '44444444-4444-4444-4444-444444444444';
    fetchMock.mock.mockImplementation(async () => ({
        ok: true, status: 200, text: async () => JSON.stringify({ status: { code: 3001 } }),
    }));
    assert.equal(startHook, undefined);
    assert.equal(getToken.mock.callCount(), 0);
    assert.equal(fetchMock.mock.callCount(), 0);
    assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
    for (const channel of [1, 2]) {
        const result = await invoke(await envelope({ channel, tenantId: 'FORGED-TENANT' },
            { ...baseDelivery, providerJwt: 'FORGED-TOKEN' }), { authorization: 'Bearer FORGED-CALLER' });
        assert.equal(result.status, 200);
        assert.equal(result.jsonBody.nonce, baseDelivery.nonce);
        const request = fetchMock.mock.calls.at(-1).arguments[1];
        assert.equal(request.headers.Authorization, 'Bearer PRIVATE-OAUTH-TOKEN');
        assert.doesNotMatch(request.body, /FORGED/);
        assert.equal(event('provider_selected').providerAuthMode, 'oauth');
        assert.equal(event('provider_credential_resolution_started').providerTenantId,
            process.env.EPP_PROVIDER_TENANT_ID);
    }
    assert.equal(getToken.mock.callCount(), 2);
    assert.equal(getSecret.mock.callCount(), 0);
});

test('Telesign OAuth acquisition failure stops before provider HTTP', async () => {
    process.env.EPP_PROVIDER_NAME = 'telesign';
    getToken.mock.mockImplementation(async () => { throw new Error('AADSTS500011: PRIVATE-TOKEN-FAILURE'); });
    failure(await invoke(await envelope()), 502);
    assert.equal(event('provider_credential_resolution_failed').aadstsCode, 'AADSTS500011');
    assert.equal(event('request_failed').failureReason, 'credential_unavailable');
    assert.equal(getToken.mock.callCount(), 1);
    assert.equal(getSecret.mock.callCount(), 0);
    assert.equal(fetchMock.mock.callCount(), 0);
    assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
});

test('a credential failure is request-correlated and the next live request can recover immediately', async () => {
    getToken.mock.mockImplementationOnce(async () => { throw new Error('PRIVATE-SDK-FAILURE'); });
    assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
    failure(await invoke(await envelope()), 502);
    assert.equal(event('request_failed').failureStage, 'provider_credentials');
    assert.equal(event('request_failed').failureReason, 'credential_unavailable');
    assert.equal(fetchMock.mock.callCount(), 0);
    assert.equal((await invoke(await envelope())).status, 200);
    assert.equal(getToken.mock.callCount(), 2);
    assert.equal(fetchMock.mock.callCount(), 1);
});

for (const [code, expected] of [
    ['70025', 'AADSTS70025'], ['70021', 'AADSTS70021'], ['700016', 'AADSTS700016'],
    ['500011', 'AADSTS500011'], ['501051', 'AADSTS501051'], ['700213', 'AADSTS700213'],
    ['999999', 'AADSTS999999'], ['700211', 'AADSTS700211'],
    ['500011suffix', null], ['not-a-code', null], ['', null],
]) {
    test(`AADSTS${code} changes only internal correlated logs, not the public credential-failure response`, async () => {
        getToken.mock.mockImplementation(async function () {
            await this.getAssertion();
            throw new Error(`AADSTS${code}: PRIVATE-ASSERTION PRIVATE-TOKEN PRIVATE-RESPONSE`);
        });
        const response = await invoke(await envelope(), { 'x-ms-client-request-id': 'ms-request-id' });
        const diagnostic = event('provider_credential_resolution_failed');
        assert.deepEqual(response.jsonBody, {
            error: 'provider_delivery_failed', correlationId: 'correlation-id',
            requestId: diagnostic.functionRequestId,
        });
        assert.equal(response.status, 502);
        assert.equal(diagnostic.aadstsCode, expected);
        assert.doesNotMatch(JSON.stringify(records) + JSON.stringify(response.jsonBody), /PRIVATE/);
        assert.equal(diagnostic['x-ms-client-request-id'], 'ms-request-id');
        assert.equal(diagnostic['x-ms-correlation-id'], 'correlation-id');
        assert.equal(records.filter((entry) => entry.eventName === 'provider_credential_resolution_failed').length, 1);
        assert.equal(event('request_failed').failureReason, 'credential_unavailable');
        assert.equal(fetchMock.mock.callCount(), 0);
        assert.equal(event('provider_request_started'), undefined);
        assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
        assert.equal(event('provider_credential_resolution_failed'), undefined);
    });
}

test('startup does not warm credentials and shutdown closes pending acquisition', async () => {
    assert.equal(startHook, undefined);
    assert.equal(getToken.mock.callCount(), 0);
    assert.equal(getSecret.mock.callCount(), 0);
    assert.equal(fetchMock.mock.callCount(), 0);
    await invoke(await envelope());
    assert.equal(getToken.mock.callCount(), 1);
    assert.equal(fetchMock.mock.callCount(), 1);
    stopHook();
    failure(await invoke(await envelope()), 502);
    assert.equal(event('request_failed').failureReason, 'credential_unavailable');
});

test('startup without a provider and evaluation perform no provider I/O', async () => {
    delete process.env.EPP_PROVIDER_NAME;
    assert.equal(startHook, undefined);
    const result = await invoke(await envelope({ mode: 'evaluation' }));
    assert.equal(result.status, 200);
    assert.equal(result.jsonBody.nonce, baseDelivery.nonce);
    assert.deepEqual([getToken.mock.callCount(), getSecret.mock.callCount(), fetchMock.mock.callCount()],
        [0, 0, 0]);
    assert.equal(event('evaluation_completed').eventName, 'evaluation_completed');
});

for (const field of ['channel', 'mode']) {
    for (const value of [
        'constructor', '__proto__', 'CONSTRUCTOR', '__PROTO__',
        'toString', 'valueOf', 'hasOwnProperty', 'unsupported',
    ]) {
        test(`${field}: unsupported enum ${value} fails before decryption and provider work`, async () => {
            const decrypt = mock.method(jwe, 'decryptDeliveryContext');
            const selectProvider = mock.method(providers, 'selectProvider');
            const result = await invoke(await envelope({ [field]: value }));
            assert.deepEqual({
                status: result.status,
                nonce: result.jsonBody.nonce,
                decryptionCalls: decrypt.mock.callCount(),
                providerSelections: selectProvider.mock.callCount(),
                credentialCalls: credentialTokenService.getCredentials.mock.callCount(),
                providerCalls: fetchMock.mock.callCount(),
            }, {
                status: 400,
                nonce: undefined,
                decryptionCalls: 0,
                providerSelections: 0,
                credentialCalls: 0,
                providerCalls: 0,
            });
            failure(result, 400, 'bad_request');
            assert.equal(result.jsonBody.reason, `unsupported ${field}`);
            assert.equal(event('request_failed').failureStage, 'request_validation');
            assert.equal(event('envelope_validated'), undefined);
            assert.deepEqual([getToken.mock.callCount(), getSecret.mock.callCount()], [0, 0]);
        });
    }
}

for (const [channelName, channels] of [
    ['sms', [1, 'sms', 'SMS', 'sMs']],
    ['voice', [2, 'voice', 'VOICE', 'VoIcE']],
]) {
    for (const [evaluation, modes] of [
        [false, [1, 'live', 'LIVE', 'LiVe']],
        [true, [2, 'evaluation', 'EVALUATION', 'EvAlUaTiOn']],
    ]) {
        test(`enum variants preserve ${channelName} ${evaluation ? 'evaluation' : 'live'} behavior`, async () => {
            const selectProvider = mock.method(providers, 'selectProvider');
            process.env.EPP_PROVIDER_SMS_ENDPOINT = 'https://sms.provider.example/send';
            process.env.EPP_PROVIDER_VOICE_ENDPOINT = 'https://voice.provider.example/send';
            let sends = 0;
            for (const channel of channels) {
                for (const mode of modes) {
                    const body = await envelope({ channel, mode });
                    const result = await invoke(body);
                    assert.deepEqual(result, {
                        status: 200,
                        jsonBody: {
                            nonce: baseDelivery.nonce,
                            correlationId: body.correlationId,
                            providerStatus: 'accepted',
                        },
                    });
                    if (!evaluation) {
                        sends++;
                        const [url, init] = fetchMock.mock.calls.at(-1).arguments;
                        assert.equal(url, channelName === 'voice'
                            ? process.env.EPP_PROVIDER_VOICE_ENDPOINT : process.env.EPP_PROVIDER_SMS_ENDPOINT);
                        assert.deepEqual(JSON.parse(init.body).messageTypes, [channelName]);
                    }
                    assert.deepEqual([
                        selectProvider.mock.callCount(), credentialTokenService.getCredentials.mock.callCount(),
                        getToken.mock.callCount(), getSecret.mock.callCount(), fetchMock.mock.callCount(),
                    ], [sends, sends, sends, 0, sends]);
                    assert.equal(event('evaluation_completed') !== undefined, evaluation);
                }
            }
        });
    }
}

test('shared invalid requests preserve exact reasons and never perform provider I/O', async () => {
    const valid = {
        type: 'microsoft.mfa.otpDeliver.v1',
        channel: 1,
        mode: 1,
        encryptedDeliveryContext: 'unused',
    };
    for (const fixture of fixtures.badRequests) {
        const result = await invoke(fixture.rawBody ?? { ...valid, ...fixture.overrides });
        failure(result, 400, 'bad_request');
        assert.equal(result.jsonBody.reason, fixture.reason, fixture.name);
        assert.equal(event('request_failed').failureStage, 'request_validation');
    }
    for (const changes of fixtures.incompleteContexts) {
        const result = await invoke(await envelope({ mode: 2 }, { ...baseDelivery, ...changes }));
        failure(result, 400, 'bad_request');
        assert.equal(result.jsonBody.reason, 'incomplete delivery context');
        assert.equal(event('request_failed').failureStage, 'delivery_context_validation');
    }
    assert.deepEqual([getToken.mock.callCount(), getSecret.mock.callCount(), fetchMock.mock.callCount()],
        [0, 0, 0]);
});

test('JWE algorithm policy, size/shape and bad tags fail before provider I/O', async () => {
    for (const fixture of fixtures.jwe) {
        const result = await invoke(await envelope({ mode: 2 }, baseDelivery, fixture));
        if (fixture.accepted) assert.equal(result.status, 200);
        else failure(result, 400, 'decryption_failed');
    }
    const body = await envelope({ mode: 2 });
    const parts = body.encryptedDeliveryContext.split('.');
    parts[4] = `${parts[4][0] === 'A' ? 'B' : 'A'}${parts[4].slice(1)}`;
    for (const encryptedDeliveryContext of [
        parts.join('.'),
        parts.slice(0, 4).join('.'),
        'a'.repeat(16385),
    ]) {
        failure(await invoke({ ...body, encryptedDeliveryContext }), 400, 'decryption_failed');
    }
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('JWE authenticates original protected bytes and caches PEM-compatible keys', async () => {
    const header = '{ "kid" : "test-key", "enc" : "A256GCM", "alg" : "RSA-OAEP-256" }';
    const encodedHeader = Buffer.from(header).toString('base64url');
    const contentKey = crypto.randomBytes(32);
    const iv = crypto.randomBytes(12);
    const cipher = crypto.createCipheriv('aes-256-gcm', contentKey, iv);
    cipher.setAAD(Buffer.from(encodedHeader, 'ascii'));
    const ciphertext = Buffer.concat([
        cipher.update(JSON.stringify(baseDelivery), 'utf8'),
        cipher.final(),
    ]);
    const wrappedKey = crypto.publicEncrypt({
        key: publicKey,
        oaepHash: 'sha256',
        padding: crypto.constants.RSA_PKCS1_OAEP_PADDING,
    }, contentKey);
    const segments = [encodedHeader, ...[wrappedKey, iv, ciphertext, cipher.getAuthTag()]
        .map((value) => value.toString('base64url'))];
    const body = await envelope({ mode: 2, encryptedDeliveryContext: segments.join('.') });
    assert.equal((await invoke(body)).status, 200);
    segments[0] = Buffer.from(JSON.stringify(JSON.parse(header))).toString('base64url');
    failure(await invoke({ ...body, encryptedDeliveryContext: segments.join('.') }),
        400, 'decryption_failed');

    const certificate = require('node:tls').rootCertificates[0];
    const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });
    for (const bundle of [`${certificate}\n${pem}`, `${pem}\n${certificate}`]) {
        for (const value of [bundle, Buffer.from(bundle).toString('base64')]) {
            process.env.EPP_DECRYPTION_KEY_PEM = value;
            assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
        }
    }
});

test('rollover decrypts with either the current or the staged NEXT key', async () => {
    const current = process.env.EPP_DECRYPTION_KEY_PEM;
    const other = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey
        .export({ type: 'pkcs8', format: 'pem' });

    // New key staged in NEXT while the old key is still current.
    process.env.EPP_DECRYPTION_KEY_PEM = other;
    process.env.EPP_ENCRYPTION_KEY_ID = 'old-kid';
    process.env.EPP_DECRYPTION_KEY_PEM_NEXT = current;
    process.env.EPP_ENCRYPTION_KEY_ID_NEXT = 'PRIVATE-KID';
    assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);
    assert.equal(event('encryption_key_id_mismatch'), undefined);

    // Mislabelled key IDs still decrypt by falling back to the other configured key.
    process.env.EPP_ENCRYPTION_KEY_ID = 'PRIVATE-KID';
    process.env.EPP_ENCRYPTION_KEY_ID_NEXT = 'old-kid';
    assert.equal((await invoke(await envelope({ mode: 2 }))).status, 200);

    // Neither configured key matches the encryption key.
    process.env.EPP_DECRYPTION_KEY_PEM_NEXT = other;
    failure(await invoke(await envelope({ mode: 2 })), 400, 'decryption_failed');
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('evaluation checks advisory key ID but remains provider-independent', async () => {
    delete process.env.EPP_PROVIDER_SMS_ENDPOINT;
    delete process.env.EPP_PROVIDER_VOICE_ENDPOINT;
    delete process.env.KEY_VAULT_URL;
    process.env.EPP_ENCRYPTION_KEY_ID = 'different-kid';
    const result = await invoke(await envelope({ mode: 2 }));
    assert.equal(result.status, 200);
    assert.ok(event('encryption_key_id_mismatch'));
    assert.equal(event('provider_selected'), undefined);
    assert.deepEqual([getToken.mock.callCount(), getSecret.mock.callCount(), fetchMock.mock.callCount()],
        [0, 0, 0]);
});

for (const provider of ['telesign', 'soprano']) {
    for (const legacyChannel of [undefined, 'sms', 'voice', 'invalid']) {
        test(`${provider}: request selects either channel with legacy setting ${legacyChannel}`, async () => {
            process.env.EPP_PROVIDER_NAME = provider;
            process.env.EPP_PROVIDER_AUTH_MODE = 'oauth';
            if (legacyChannel !== undefined) process.env.EPP_PROVIDER_CHANNEL = legacyChannel;
            fetchMock.mock.mockImplementation(async () => ({
                ok: true,
                status: 200,
                text: async () => JSON.stringify({
                    status: provider === 'telesign' ? { code: 3001 } : 'ENROUTE',
                }),
            }));

            for (const [channel, channelName] of [[1, 'sms'], ['SMS', 'sms'], [2, 'voice'], ['VOICE', 'voice']]) {
                const result = await invoke(await envelope({ channel }));
                assert.equal(result.status, 200);
                assert.equal(result.jsonBody.nonce, baseDelivery.nonce);
                const [url, init] = fetchMock.mock.calls.at(-1).arguments;
                assert.equal(url, channelName === 'voice'
                    ? process.env.EPP_PROVIDER_VOICE_ENDPOINT : process.env.EPP_PROVIDER_SMS_ENDPOINT);
                const body = JSON.parse(init.body);
                if (provider === 'telesign') {
                    assert.deepEqual(body.channels, [{ channel: channelName }]);
                } else {
                    assert.deepEqual(body.messageTypes, [channelName]);
                }
            }
            assert.equal(fetchMock.mock.callCount(), 4);
        });
    }
}

for (const [provider, response, smsPath, voicePath] of [
    ['telesign', { status: { code: 3001 } }, '', ''],
    ['soprano', { status: 'ENROUTE' }, '', ''],
    ['infobip', { messages: [{ status: { groupName: 'PENDING' } }] }, '', ''],
]) {
    test(`${provider}: request channel selects distinct configured endpoints`, async () => {
        Object.assign(process.env, {
            EPP_PROVIDER_NAME: provider,
            EPP_PROVIDER_AUTH_MODE: 'oauth',
            EPP_PROVIDER_SMS_ENDPOINT: 'https://sms.provider.example/send',
            EPP_PROVIDER_VOICE_ENDPOINT: 'https://voice.provider.example/send',
        });
        fetchMock.mock.mockImplementation(async () => ({
            ok: true, status: 200, text: async () => JSON.stringify(response),
        }));
        for (const legacyEndpoint of [undefined, 'https://legacy.provider.example']) {
            if (legacyEndpoint === undefined) delete process.env.EPP_PROVIDER_ENDPOINT;
            else process.env.EPP_PROVIDER_ENDPOINT = legacyEndpoint;
            for (const [channel, endpoint, path] of [
                [1, process.env.EPP_PROVIDER_SMS_ENDPOINT, smsPath],
                [2, process.env.EPP_PROVIDER_VOICE_ENDPOINT, voicePath],
            ]) {
                const result = await invoke(await envelope({ channel }));
                assert.equal(result.status, 200);
                assert.equal(result.jsonBody.nonce, baseDelivery.nonce);
                assert.equal(fetchMock.mock.calls.at(-1).arguments[0], endpoint + path);
                if (provider === 'infobip') {
                    assert.equal(fetchMock.mock.calls.at(-1).arguments[1].headers.Authorization,
                        ['Bearer', 'PRIVATE-OAUTH-TOKEN'].join(' '));
                    assert.equal(getSecret.mock.callCount(), 0);
                }
            }
        }
        assert.equal(fetchMock.mock.callCount(), 4);
    });
}

for (const channel of ['sms', 'voice']) {
    test(`${channel}: requires its endpoint without legacy or cross-channel fallback`, async () => {
        const selected = channel === 'sms' ? 'EPP_PROVIDER_SMS_ENDPOINT' : 'EPP_PROVIDER_VOICE_ENDPOINT';
        const other = channel === 'sms' ? 'EPP_PROVIDER_VOICE_ENDPOINT' : 'EPP_PROVIDER_SMS_ENDPOINT';
        process.env.EPP_PROVIDER_ENDPOINT = 'https://legacy.provider.example/send';
        process.env[other] = 'https://other.provider.example/send';
        for (const value of [undefined, '', '   ', 'http://invalid.provider.example']) {
            if (value === undefined) delete process.env[selected];
            else process.env[selected] = value;
            failure(await invoke(await envelope({ channel })), 502);
            assert.equal(event('request_failed').failureReason, 'invalid_provider_endpoint');
            assert.equal((await invoke(await envelope({ channel, mode: 2 }))).status, 200);
        }
        assert.equal(fetchMock.mock.callCount(), 0);

        process.env[selected] = 'https://selected.provider.example/send';
        process.env[other] = 'http://invalid.provider.example';
        assert.equal((await invoke(await envelope({ channel }))).status, 200);
        assert.equal(fetchMock.mock.calls[0].arguments[0], process.env[selected]);
        assert.equal(fetchMock.mock.callCount(), 1);
    });
}

test('live Soprano flow preserves message/correlation and never forwards inbound authorization', async () => {
    const result = await invoke(await envelope(), {
        authorization: 'FORGED-INBOUND-AUTH',
        'x-ms-client-principal': 'FORGED-PRINCIPAL',
        'x-ms-client-request-id': 'client-request-id',
    });
    assert.deepEqual(result, {
        status: 200,
        jsonBody: {
            nonce: baseDelivery.nonce,
            correlationId: 'correlation-id',
            providerStatus: 'accepted',
        },
    });
    const [url, init] = fetchMock.mock.calls[0].arguments;
    assert.equal(url, process.env.EPP_PROVIDER_SMS_ENDPOINT);
    assert.equal(init.redirect, 'manual');
    assert.equal(init.headers.Authorization, 'Bearer PRIVATE-OAUTH-TOKEN');
    assert.notEqual(init.headers.Authorization, 'FORGED-INBOUND-AUTH');
    assert.deepEqual(JSON.parse(init.body), {
        destination: '15551234567',
        messageTypes: ['sms'],
        correlationId: 'correlation-id',
        shutterMode: false,
        text: baseDelivery.message,
    });
    assert.deepEqual(records.map((record) => record.eventName), [
        'request_received',
        'envelope_validated',
        'delivery_context_decrypted',
        'provider_selected',
        'provider_credential_resolution_started',
        'provider_credential_resolved',
        'provider_request_build_started',
        'provider_request_built',
        'provider_request_started',
        'provider_response_received',
        'provider_response_processed',
        'response_prepared',
        'request_completed',
    ]);
    assert.equal(event('provider_response_processed').providerMessageId, 'provider-reference-id');
});

test('Soprano voice derives the first rendered six-digit code', async () => {
    const result = await invoke(await envelope({ channel: 2 }, {
        ...baseDelivery,
        message: 'Before 001234 after 654321.',
    }));
    assert.equal(result.status, 200);
    assert.deepEqual(JSON.parse(fetchMock.mock.calls[0].arguments[1].body).voice.text2voice, {
        beforePasswordText: 'Before ',
        password: '001234',
        afterPasswordText: ' after 654321.',
        language: 'fr-FR',
        gender: 1,
        loop: 2,
    });
});

test('provider selection, configuration, credential and request-build failures are fixed and safe', async () => {
    const cases = [
        ['provider_selection', 'unknown_provider', 400, () => {
            process.env.EPP_PROVIDER_NAME = 'PRIVATE-UNKNOWN';
        }, {}],
        ['provider_configuration', 'authentication_mode_mismatch', 502, () => {
            process.env.EPP_PROVIDER_AUTH_MODE = 'apiKey';
        }, {}],
        ['provider_configuration', 'invalid_provider_endpoint', 502, () => {
            process.env.EPP_PROVIDER_SMS_ENDPOINT = 'http://PRIVATE-ENDPOINT';
        }, {}],
        ['provider_request_build', 'request_build_failed', 502, () => {}, {
            delivery: { ...baseDelivery, message: 'No passcode here.' },
            envelope: { channel: 2 },
        }],
    ];
    for (const [stage, reason, status, configure, options] of cases) {
        configure();
        const result = await invoke(await envelope(options.envelope, options.delivery || baseDelivery));
        failure(result, status);
        assert.deepEqual([event('request_failed').failureStage, event('request_failed').failureReason],
            [stage, reason]);
        Object.assign(process.env, {
            EPP_PROVIDER_NAME: 'soprano',
            EPP_PROVIDER_SMS_ENDPOINT: 'https://provider.example/epp/messages',
            EPP_PROVIDER_AUTH_MODE: 'oauth',
        });
    }
});

test('credential failure emits request_failed without provider HTTP', async () => {
    credentialTokenService.getCredentials.mock.mockImplementation(async () => {
        throw new Error('PRIVATE-CREDENTIAL-FAILURE');
    });
    failure(await invoke(await envelope()), 502);
    assert.deepEqual([
        event('request_failed').failureStage,
        event('request_failed').failureReason,
        fetchMock.mock.callCount(),
    ], ['provider_credentials', 'credential_unavailable', 0]);
});

test('provider network, timeout, invalid JSON, unknown status and HTTP failures classify safely', async () => {
    const cases = [
        [async () => { throw new Error('PRIVATE-NETWORK'); }, 502, 'provider_network_error'],
        [async (_url, { signal }) => ({
            ok: true,
            status: 200,
            text: () => new Promise((_resolve, reject) => {
                signal.addEventListener('abort', () => reject(new Error('PRIVATE-TIMEOUT')), { once: true });
            }),
        }), 504, 'provider_timeout'],
        [async () => ({ ok: true, status: 200, text: async () => '<PRIVATE-HTML>' }),
            502, 'invalid_provider_json'],
        [async () => ({ ok: true, status: 200,
            text: async () => JSON.stringify({ id: 'provider-id', status: 'PRIVATE-STATUS' }) }),
        502, 'unrecognized_provider_status'],
        [async () => ({ ok: false, status: 429,
            text: async () => JSON.stringify({ id: 'provider-id', status: 'ENROUTE' }) }),
        429, 'provider_http_error'],
    ];
    for (const [implementation, status, reason] of cases) {
        process.env.EPP_PROVIDER_TIMEOUT_MS = status === 504 ? '1' : '1500';
        fetchMock.mock.mockImplementation(implementation);
        failure(await invoke(await envelope()), status);
        assert.equal(event('request_failed').failureReason, reason);
        assert.equal(records.at(-1).eventName, 'request_completed');
    }
});

for (const [providerName, payload] of [
    ['telesign', { status: { code: 3072, description: 'PRIVATE-RISK' } }],
    ['soprano', { status: 'BLOCKED', description: 'PRIVATE-RISK' }],
]) {
    test(`${providerName} risk blocks return 422, not authentication failure or success`, async () => {
        process.env.EPP_PROVIDER_NAME = providerName;
        fetchMock.mock.mockImplementation(async () => ({
            ok: true, status: 200, text: async () => JSON.stringify(payload),
        }));
        const result = await invoke(await envelope());
        failure(result, 422, 'provider_blocked');
        assert.equal(result.jsonBody.providerStatus, undefined);
        assert.equal(fetchMock.mock.callCount(), 1);
        assert.equal(event('provider_response_processed').providerOutcome, 'Block');
        assert.equal(event('request_failed').failureReason, 'provider_blocked');
    });
}

for (const status of [401, 403]) {
    test(`provider HTTP ${status} returns upstream failure, not SAS authentication failure`, async () => {
        fetchMock.mock.mockImplementation(async () => ({
            ok: false, status, text: async () => JSON.stringify({ status: 'REJECTED' }),
        }));
        failure(await invoke(await envelope()), 400);
        assert.equal(event('provider_response_processed').providerHttpStatus, status);
        assert.equal(event('request_failed').failureReason, 'provider_http_error');
        assert.equal(fetchMock.mock.callCount(), 1);
    });
}

test('Telesign strict integer status and explicit OTP pacing keep endpoint outcomes stable', async () => {
    process.env.EPP_PROVIDER_NAME = 'telesign';
    process.env.EPP_PROVIDER_AUTH_MODE = 'oauth';
    process.env.EPP_PROVIDER_VOICE_ENDPOINT = 'https://verify.telesign.com/epp/send';
    for (const [code, status] of [[290, 200], ['290', 502], [true, 502]]) {
        fetchMock.mock.mockImplementation(async () => ({
            ok: true,
            status: 200,
            text: async () => JSON.stringify({ reference_id: 'reference-id', status: { code } }),
        }));
        const result = await invoke(await envelope({ channel: 2 }, {
            ...baseDelivery, message: 'Tenant 654321 code 001234.', otp: '001234',
        }));
        assert.equal(result.status, status);
        const sent = JSON.parse(fetchMock.mock.calls.at(-1).arguments[1].body);
        assert.equal(sent.message.text,
            'Tenant 654321 code 0, 0, 1, 2, 3, 4. Tenant 654321 code 0, 0, 1, 2, 3, 4.');
    }
});

test('correlation precedence preserves wire IDs while logs omit unsafe values', async () => {
    const headers = {
        'x-ms-client-request-id': 'client-request-id',
        'x-ms-correlation-id': 'header-correlation-id',
    };
    for (const [value, expected] of [
        ['envelope-correlation-id', 'envelope-correlation-id'],
        ['opaque correlation/value', 'opaque correlation/value'],
        [null, 'header-correlation-id'],
        [{ private: 'PRIVATE' }, 'header-correlation-id'],
    ]) {
        const result = await invoke(await envelope({ mode: 2, correlationId: value }), headers);
        assert.equal(result.jsonBody.correlationId, expected);
        assert.equal(records[0]['x-ms-correlation-id'], 'header-correlation-id');
        assert.equal(records.at(-1)['x-ms-correlation-id'],
            value === 'opaque correlation/value' ? null : expected);
        assert.equal(records.at(-1).omittedIdFields.includes('x-ms-correlation-id'),
            value === 'opaque correlation/value');
    }
    const result = await invoke(await envelope({ mode: 2, correlationId: null }));
    assert.equal(result.jsonBody.correlationId, records.at(-1).functionRequestId);
});

test('fixed logging excludes bodies, secrets, query strings, descriptions and exceptions', async () => {
    process.env.EPP_PROVIDER_SMS_ENDPOINT = 'https://provider.example/api/send?key=PRIVATE-QUERY';
    fetchMock.mock.mockImplementation(async () => ({
        ok: true,
        status: 201,
        text: async () => JSON.stringify({
            id: 'support-id',
            status: 'ENROUTE',
            description: 'PRIVATE-DESCRIPTION',
        }),
    }));
    await invoke(await envelope({
        tenantId: 'PRIVATE-TENANT',
        unknown: { body: 'PRIVATE-BODY' },
    }), { authorization: 'PRIVATE-INBOUND' });
    assert.equal(event('provider_request_built').providerEndpoint,
        'https://provider.example/api/send');
    assert.equal(event('provider_request_started').providerEndpoint,
        'https://provider.example/api/send');
    assert.equal(event('provider_request_started').providerHttpMethod, 'POST');
    assert.deepEqual({
        providerTenantId: event('provider_credential_resolution_started').providerTenantId,
        functionOutboundClientId:
            event('provider_credential_resolution_started').functionOutboundClientId,
        functionOutboundManagedIdentityClientId:
            event('provider_credential_resolution_started').functionOutboundManagedIdentityClientId,
    }, {
        providerTenantId: process.env.EPP_PROVIDER_TENANT_ID,
        functionOutboundClientId: process.env.EPP_OUTBOUND_CLIENT_ID,
        functionOutboundManagedIdentityClientId: process.env.EPP_OUTBOUND_MI_CLIENT_ID,
    });
    assert.equal(event('provider_response_processed').providerMessageId, 'support-id');
    assert.equal(event('request_failed'), undefined);
    assert.doesNotMatch(JSON.stringify(records), /PRIVATE|918273|15551234567/);
});
