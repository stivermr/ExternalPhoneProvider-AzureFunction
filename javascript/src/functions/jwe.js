'use strict';

const crypto = require('node:crypto');
const { compactDecrypt } = require('jose');
const { DeliveryContext } = require('./delivery');

const MAX_JWE_LENGTH = 16384;
const MAX_CACHED_KEYS = 4;
const keyCache = new Map();

function assertWellFormedJwe(value) {
    if (typeof value !== 'string' || value.length === 0) throw new Error('malformed JWE');
    if (value.length > MAX_JWE_LENGTH) throw new Error('delivery context exceeds size limit');
    const segments = value.split('.');
    if (segments.length !== 5 || segments.some((segment) => segment.length === 0)) {
        throw new Error('malformed JWE: expected five non-empty segments');
    }
}

function normalizePem(value) {
    const text = String(value || '');
    return text.includes('-----BEGIN') ? text : Buffer.from(text, 'base64').toString('utf8');
}

function loadPrivateKey(pem) {
    if (!pem) throw new Error('private key unavailable (EPP_DECRYPTION_KEY_PEM is not set)');
    const cached = keyCache.get(pem);
    if (cached) return cached;
    const key = crypto.createPrivateKey(normalizePem(pem));
    if (key.type !== 'private' || key.asymmetricKeyType !== 'rsa') {
        throw new Error('private key unavailable (RSA private key is required)');
    }
    if (keyCache.size >= MAX_CACHED_KEYS) keyCache.clear();
    keyCache.set(pem, key);
    return key;
}

// Accepts one PEM string or an array of { pem, keyId } entries (current and staged keys).
function toKeyList(decryptionKeys) {
    if (Array.isArray(decryptionKeys)) {
        return decryptionKeys.filter((entry) => entry && entry.pem)
            .map((entry) => ({ pem: entry.pem, keyId: entry.keyId || '' }));
    }
    return decryptionKeys ? [{ pem: decryptionKeys, keyId: '' }] : [];
}

function verifyDecryptionKey(decryptionKeys) {
    const keys = toKeyList(decryptionKeys);
    if (keys.length === 0) loadPrivateKey('');
    for (const entry of keys) loadPrivateKey(entry.pem);
}

function readProtectedHeader(compactJwe) {
    const protectedBytes = Buffer.from(compactJwe.split('.')[0], 'base64url');
    return JSON.parse(protectedBytes.toString('utf8'));
}

async function decryptWithKeys(compactJwe, keys, kid) {
    if (keys.length === 0) loadPrivateKey('');
    // Try the key whose ID matches the JWE kid first; fall back to the others during a rollover.
    const ordered = [...keys].sort((a, b) => Number(b.keyId === kid) - Number(a.keyId === kid));
    let lastError;
    for (const entry of ordered) {
        try {
            return await compactDecrypt(compactJwe, loadPrivateKey(entry.pem), {
                keyManagementAlgorithms: ['RSA-OAEP-256'],
                contentEncryptionAlgorithms: ['A256GCM'],
            });
        } catch (error) {
            lastError = error;
        }
    }
    throw lastError;
}

async function decryptDeliveryContext(compactJwe, decryptionKeys) {
    assertWellFormedJwe(compactJwe);
    const protectedHeader = readProtectedHeader(compactJwe);
    const kid = typeof protectedHeader.kid === 'string' ? protectedHeader.kid : null;
    const { plaintext } = await decryptWithKeys(compactJwe, toKeyList(decryptionKeys), kid);
    const payload = JSON.parse(Buffer.from(plaintext).toString('utf8'));
    return Object.freeze({
        keyId: kid,
        delivery: DeliveryContext.fromPayload(payload),
    });
}

module.exports = {
    MAX_JWE_LENGTH,
    assertWellFormedJwe,
    decryptDeliveryContext,
    verifyDecryptionKey,
};
