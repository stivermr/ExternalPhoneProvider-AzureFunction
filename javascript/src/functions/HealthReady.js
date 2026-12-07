// <copyright file="HealthReady.js" company="Microsoft Corporation">
// Copyright (c) Microsoft Corporation. All rights reserved.
// </copyright>

'use strict';

const { app } = require('@azure/functions');
const { readConfig } = require('./config');
const { verifyDecryptionKey } = require('./jwe');

async function healthReadyHandler(request) {
    let ready = false;
    try {
        const config = readConfig();
        verifyDecryptionKey(config.decryptionKeyPem);
        ready = true;
    } catch {
        ready = false;
    }

    const status = ready ? 200 : 503;
    const headers = { 'Cache-Control': 'no-store' };
    if (String(request?.method || '').toUpperCase() === 'HEAD') {
        return { status, headers };
    }
    return {
        status,
        headers,
        jsonBody: { status: ready ? 'ready' : 'unavailable' },
    };
}

app.http('HealthReady', {
    route: 'health/ready',
    methods: ['GET', 'HEAD'],
    authLevel: 'anonymous',
    handler: healthReadyHandler,
});
