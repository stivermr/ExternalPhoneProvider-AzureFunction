'use strict';

const { app } = require('@azure/functions');
const { readConfig } = require('./config');
const { isDecryptionKeyUsable } = require('./jwe');

app.http('HealthReady', {
    route: 'health/ready',
    methods: ['GET', 'HEAD'],
    authLevel: 'anonymous',
    handler: async () => ({
        status: isDecryptionKeyUsable(readConfig().decryptionKeyPem) ? 200 : 503,
        headers: { 'Cache-Control': 'no-store' },
    }),
});
