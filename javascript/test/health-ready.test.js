'use strict';

const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const Module = require('node:module');
const tls = require('node:tls');

const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
const ecKeys = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });

let registeredName;
let registeredOptions;
const originalLoad = Module._load;
const registration = mock.method(Module, '_load', function (name, ...args) {
    if (name === '@azure/functions') {
        return {
            app: {
                http: (functionName, options) => {
                    registeredName = functionName;
                    registeredOptions = options;
                },
            },
        };
    }
    return originalLoad.call(this, name, ...args);
});
try {
    require('../src/functions/HealthReady');
} finally {
    registration.mock.restore();
}

const envKeys = [
    'EPP_DECRYPTION_KEY_PEM',
    'EPP_DECRYPTION_KEY_PEM_NEXT',
    'EPP_PROVIDER_NAME',
    'EPP_PROVIDER_SMS_ENDPOINT',
    'EPP_PROVIDER_VOICE_ENDPOINT',
    'EPP_PROVIDER_AUTH_MODE',
    'KEY_VAULT_URL',
];

let savedEnv;
let fetchMock;

beforeEach(() => {
    savedEnv = Object.fromEntries(envKeys.map((key) => [key, process.env[key]]));
    for (const key of envKeys) delete process.env[key];
    fetchMock = mock.method(global, 'fetch', async () => {
        throw new Error('Unexpected outbound HTTP call during readiness probe');
    });
});

afterEach(() => {
    mock.restoreAll();
    for (const [key, value] of Object.entries(savedEnv)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
    }
});

test('HealthReady registers anonymous GET and HEAD on health/ready', () => {
    assert.equal(registeredName, 'HealthReady');
    assert.equal(registeredOptions.route, 'health/ready');
    assert.deepEqual(registeredOptions.methods, ['GET', 'HEAD']);
    assert.equal(registeredOptions.authLevel, 'anonymous');
});

test('GET and HEAD return 200 with no-store and no side effects when RSA key is usable', async () => {
    const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });
    const certificate = tls.rootCertificates[0];
    const variants = [
        pem,
        Buffer.from(pem).toString('base64'),
        `${certificate}\n${pem}`,
        Buffer.from(`${certificate}\n${pem}`).toString('base64'),
    ];

    for (const value of variants) {
        process.env.EPP_DECRYPTION_KEY_PEM = value;

        const getResult = await registeredOptions.handler({ method: 'GET' });
        assert.equal(getResult.status, 200);
        assert.equal(getResult.headers['Cache-Control'], 'no-store');
        assert.deepEqual(getResult.jsonBody, { status: 'ready' });
        assert.doesNotMatch(JSON.stringify(getResult), /BEGIN|PRIVATE|EPP_|KEY_VAULT/);

        const headResult = await registeredOptions.handler({ method: 'HEAD' });
        assert.equal(headResult.status, 200);
        assert.equal(headResult.headers['Cache-Control'], 'no-store');
        assert.equal(headResult.body, undefined);
        assert.equal(headResult.jsonBody, undefined);
    }
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('GET and HEAD return generic 503 when decryption key is missing or unusable', async () => {
    const invalidValues = [
        undefined,
        '',
        '   ',
        'not-a-pem-or-valid-key',
        publicKey.export({ type: 'spki', format: 'pem' }),
        ecKeys.privateKey.export({ type: 'pkcs8', format: 'pem' }),
    ];

    for (const value of invalidValues) {
        if (value === undefined) delete process.env.EPP_DECRYPTION_KEY_PEM;
        else process.env.EPP_DECRYPTION_KEY_PEM = value;

        const getResult = await registeredOptions.handler({ method: 'GET' });
        assert.equal(getResult.status, 503);
        assert.equal(getResult.headers['Cache-Control'], 'no-store');
        assert.deepEqual(getResult.jsonBody, { status: 'unavailable' });

        const headResult = await registeredOptions.handler({ method: 'HEAD' });
        assert.equal(headResult.status, 503);
        assert.equal(headResult.headers['Cache-Control'], 'no-store');
        assert.equal(headResult.body, undefined);
        assert.equal(headResult.jsonBody, undefined);
    }
    assert.equal(fetchMock.mock.callCount(), 0);
});

test('readiness requires every configured key, including a staged NEXT key, to be usable', async () => {
    const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });

    delete process.env.EPP_DECRYPTION_KEY_PEM;
    process.env.EPP_DECRYPTION_KEY_PEM_NEXT = pem;
    assert.equal((await registeredOptions.handler({ method: 'HEAD' })).status, 200);

    process.env.EPP_DECRYPTION_KEY_PEM = pem;
    assert.equal((await registeredOptions.handler({ method: 'HEAD' })).status, 200);

    process.env.EPP_DECRYPTION_KEY_PEM_NEXT = 'not-a-pem-or-valid-key';
    assert.equal((await registeredOptions.handler({ method: 'HEAD' })).status, 503);
    assert.equal(fetchMock.mock.callCount(), 0);
});
