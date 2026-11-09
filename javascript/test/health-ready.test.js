'use strict';

const { test, mock } = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const Module = require('node:module');

let options;
const originalLoad = Module._load;
const registration = mock.method(Module, '_load', function (name, ...args) {
    if (name === '@azure/functions') {
        return { app: { http: (_name, value) => { options = value; } } };
    }
    return originalLoad.call(this, name, ...args);
});
try {
    require('../src/functions/HealthReady');
} finally {
    registration.mock.restore();
}

test('readiness supports GET and HEAD and reports key health without a response body', async () => {
    const pem = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 })
        .privateKey.export({ type: 'pkcs8', format: 'pem' });
    const previous = process.env.EPP_DECRYPTION_KEY_PEM;
    try {
        assert.deepEqual(options.methods, ['GET', 'HEAD']);
        assert.equal(options.route, 'health/ready');
        process.env.EPP_DECRYPTION_KEY_PEM = pem;
        const ready = await options.handler();
        assert.equal(ready.status, 200);
        assert.deepEqual(ready.headers, { 'Cache-Control': 'no-store' });
        assert.equal('body' in ready, false);

        process.env.EPP_DECRYPTION_KEY_PEM = 'not a private key';
        const notReady = await options.handler();
        assert.equal(notReady.status, 503);
        assert.deepEqual(notReady.headers, { 'Cache-Control': 'no-store' });

        process.env.EPP_DECRYPTION_KEY_PEM = crypto.generateKeyPairSync('ec', {
            namedCurve: 'prime256v1',
        }).privateKey.export({ type: 'pkcs8', format: 'pem' });
        assert.equal((await options.handler()).status, 503);

        delete process.env.EPP_DECRYPTION_KEY_PEM;
        assert.equal((await options.handler()).status, 503);
    } finally {
        if (previous === undefined) delete process.env.EPP_DECRYPTION_KEY_PEM;
        else process.env.EPP_DECRYPTION_KEY_PEM = previous;
    }
});
