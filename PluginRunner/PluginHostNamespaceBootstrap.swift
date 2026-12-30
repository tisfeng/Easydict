//
//  PluginHostNamespaceBootstrap.swift
//  PluginRunner
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

extension PluginWebAPIBootstrap {
    static let hostNamespaceScript = #"""
    (function (global) {
        'use strict';

        // MARK: easydict.crypto & host namespace
        let _nextCryptoId = 1;
        const _pendingCrypto = new Map();
        global.__resolveCrypto = function (id, digest) {
            const entry = _pendingCrypto.get(id);
            if (!entry) return;
            _pendingCrypto.delete(id);
            entry.resolve(digest);
        };
        global.__rejectCrypto = function (id, message) {
            const entry = _pendingCrypto.get(id);
            if (!entry) return;
            _pendingCrypto.delete(id);
            entry.reject(new Error(message));
        };

        let _nextSecretId = 1;
        const _pendingSecrets = new Map();
        global.__resolveSecret = function (id, value) {
            const entry = _pendingSecrets.get(id);
            if (!entry) return;
            _pendingSecrets.delete(id);
            entry.resolve(value === null ? undefined : value);
        };
        global.__rejectSecret = function (id, message) {
            const entry = _pendingSecrets.get(id);
            if (!entry) return;
            _pendingSecrets.delete(id);
            entry.reject(new Error(message));
        };

        function normalizeHashInput(input) {
            if (typeof input === 'string') {
                return [{ type: 'text', value: input }];
            }
            if (input && typeof input === 'object' && !Array.isArray(input)) {
                if (typeof input.secretRef === 'string' && input.secretRef.length > 0) {
                    return [{ type: 'secretRef', value: input.secretRef }];
                }
                throw new TypeError('Unsupported crypto input object; expected { secretRef: string }.');
            }
            if (Array.isArray(input)) {
                return input.map((part) => {
                    if (typeof part === 'string') {
                        return { type: 'text', value: part };
                    }
                    const isRef = part && typeof part === 'object' && !Array.isArray(part)
                        && typeof part.secretRef === 'string' && part.secretRef.length > 0;
                    if (isRef) {
                        return { type: 'secretRef', value: part.secretRef };
                    }
                    throw new TypeError('Unsupported crypto input part; expected string or { secretRef: string }.');
                });
            }
            throw new TypeError('Unsupported crypto input; expected string, { secretRef: string }, or array of parts.');
        }

        function normalizeHMACKey(key) {
            if (typeof key === 'string') {
                return { keyUTF8: key, keyCredentialID: null };
            }
            if (key && typeof key === 'object' && !Array.isArray(key) && typeof key.secretRef === 'string' && key.secretRef.length > 0) {
                return { keyUTF8: null, keyCredentialID: key.secretRef };
            }
            throw new TypeError('Unsupported HMAC key; expected string or { secretRef: string }.');
        }

        function invokeCrypto(algorithm, options) {
            const opts = typeof options === 'string' ? { data: options } : (options || {});
            let dataBase64 = '';
            let inputParts = null;
            if (Array.isArray(opts.inputParts)) {
                inputParts = opts.inputParts;
            } else {
                const bytes = __nativeUTF8Encode(String(opts.data ?? ''));
                dataBase64 = __nativeBytesToBase64(bytes);
            }
            const cryptoId = 'crypto-' + (_nextCryptoId++);
            return new Promise((resolve, reject) => {
                _pendingCrypto.set(cryptoId, { resolve, reject });
                __nativeCrypto(cryptoId, {
                    algorithm,
                    dataBase64,
                    inputParts,
                    keyCredentialID: opts.keyCredentialID || null,
                    keyUTF8: opts.key !== undefined ? String(opts.key) : (opts.keyUTF8 ?? null),
                    outputEncoding: opts.encoding || 'hex',
                });
            });
        }

        function formatLogDetails(message, details) {
            if (details === undefined || details === null) return String(message);
            try {
                return String(message) + ' ' + JSON.stringify(details);
            } catch (_) {
                return String(message);
            }
        }

        const _pluginOptions = {};
        const _pluginEnv = {
            appVersion: '0.0.0',
            pluginId: '',
            pluginVersion: '1.0.0',
            apiVersion: 1,
            locale: 'en',
            platform: 'macos',
        };

        global.__configureEasydictHost = function (env, options) {
            if (env && typeof env === 'object') {
                Object.assign(_pluginEnv, env);
            }
            if (options && typeof options === 'object') {
                Object.assign(_pluginOptions, options);
            }
        };

        global.easydict = {
            env: _pluginEnv,
            options: {
                get: (key) => _pluginOptions[String(key)],
                getString: (key) => {
                    const v = _pluginOptions[String(key)];
                    return typeof v === 'string' ? v : undefined;
                },
                getBoolean: (key) => {
                    const v = _pluginOptions[String(key)];
                    return typeof v === 'boolean' ? v : undefined;
                },
                getNumber: (key) => {
                    const v = _pluginOptions[String(key)];
                    return typeof v === 'number' ? v : undefined;
                },
                getSecret: (key) => {
                    const secretId = 'secret-' + (_nextSecretId++);
                    return new Promise((resolve, reject) => {
                        _pendingSecrets.set(secretId, { resolve, reject });
                        __nativeReadSecret(secretId, String(key));
                    });
                },
            },
            log: {
                debug: (msg, details) => __hostLog('debug', formatLogDetails(msg, details)),
                info: (msg, details) => __hostLog('info', formatLogDetails(msg, details)),
                warn: (msg, details) => __hostLog('warn', formatLogDetails(msg, details)),
                error: (msg, details) => __hostLog('error', formatLogDetails(msg, details)),
            },
            crypto: {
                hmacSha256: (key, message, encoding) => {
                    const keyOpts = normalizeHMACKey(key);
                    const inputParts = normalizeHashInput(message);
                    return invokeCrypto('hmac-sha256', {
                        inputParts,
                        ...keyOpts,
                        encoding: encoding || 'hex',
                    });
                },
                sha256: (input, encoding) => {
                    const inputParts = normalizeHashInput(input);
                    return invokeCrypto('sha256', { inputParts, encoding: encoding || 'hex' });
                },
                md5: (input, encoding) => {
                    const inputParts = normalizeHashInput(input);
                    return invokeCrypto('md5', { inputParts, encoding: encoding || 'hex' });
                },
            },
            storage: {
                get: (key) => invokeStorage('get', String(key), null).then((res) => {
                    if (res.jsonValue === undefined || res.jsonValue === null) return undefined;
                    return JSON.parse(res.jsonValue);
                }),
                set: (key, value) => {
                    const serialized = JSON.stringify(value);
                    if (serialized === undefined) {
                        return Promise.reject(new Error('Storage value must be JSON-serializable.'));
                    }
                    return invokeStorage('set', String(key), serialized).then(() => undefined);
                },
                remove: (key) => invokeStorage('remove', String(key), null).then(() => undefined),
                keys: () => invokeStorage('keys', null, null).then((res) => res.keys || []),
                clear: () => invokeStorage('clear', null, null).then(() => undefined),
            },
            http: {
                stream: (input, init = {}) => startHTTPStream(input, init),
            },
            ui: {
                showToast: (message, _style) => invokeCapability('uiShowToast', {
                    message: String(message ?? ''),
                }).then(() => undefined),
                showText: (titleOrOpts, maybeText) => {
                    let payload;
                    if (typeof titleOrOpts === 'string' && typeof maybeText === 'string') {
                        payload = { title: titleOrOpts, text: maybeText };
                    } else if (typeof titleOrOpts === 'string') {
                        payload = { text: titleOrOpts };
                    } else {
                        payload = {
                            title: titleOrOpts && titleOrOpts.title !== undefined ? String(titleOrOpts.title) : undefined,
                            text: String(titleOrOpts?.text ?? ''),
                        };
                    }
                    return invokeCapability('uiShowText', payload).then(() => undefined);
                },
                query: (textOrOpts, maybeOpts) => {
                    let payload;
                    if (typeof textOrOpts === 'string') {
                        payload = {
                            text: textOrOpts,
                            from: maybeOpts && maybeOpts.from !== undefined ? String(maybeOpts.from) : undefined,
                            to: maybeOpts && maybeOpts.to !== undefined ? String(maybeOpts.to) : undefined,
                        };
                    } else {
                        payload = {
                            text: String(textOrOpts?.text ?? ''),
                            from: textOrOpts && textOrOpts.from !== undefined ? String(textOrOpts.from) : undefined,
                            to: textOrOpts && textOrOpts.to !== undefined ? String(textOrOpts.to) : undefined,
                        };
                    }
                    return invokeCapability('uiQuery', payload).then(() => undefined);
                },
            },
            clipboard: {
                writeText: (text) => invokeCapability('clipboardWriteText', { text: String(text ?? '') }).then(() => undefined),
            },
            services: {
                translate: (textOrOpts, maybeOpts) => {
                    let payload;
                    if (typeof textOrOpts === 'string') {
                        const opts = maybeOpts || {};
                        payload = {
                            service: String(opts.serviceId ?? opts.service ?? ''),
                            text: textOrOpts,
                            from: opts.from !== undefined ? String(opts.from) : undefined,
                            to: opts.to !== undefined ? String(opts.to) : undefined,
                        };
                    } else {
                        const opts = textOrOpts || {};
                        payload = {
                            service: String(opts.service ?? opts.serviceId ?? ''),
                            text: String(opts.text ?? ''),
                            from: opts.from !== undefined ? String(opts.from) : undefined,
                            to: opts.to !== undefined ? String(opts.to) : undefined,
                        };
                    }
                    return invokeCapability('servicesTranslate', payload);
                },
                detectLanguage: (text) => invokeCapability('servicesDetectLanguage', {
                    text: String(text ?? ''),
                }).then((res) => res.language),
                speak: (textOrOpts, maybeLanguage) => {
                    const payload = typeof textOrOpts === 'string'
                        ? {
                            text: textOrOpts,
                            language: maybeLanguage !== undefined ? String(maybeLanguage) : undefined,
                        }
                        : {
                            text: String(textOrOpts?.text ?? ''),
                            language: textOrOpts?.language !== undefined ? String(textOrOpts.language) : undefined,
                        };
                    return invokeCapability('servicesSpeak', payload).then(() => undefined);
                },
            },
            vocabulary: {
                add: (opts) => {
                    const o = opts || {};
                    let phoneticVal = o.phonetic;
                    if (phoneticVal === undefined) {
                        if (typeof o.phonetics === 'string' && o.phonetics.length > 0) {
                            phoneticVal = o.phonetics;
                        } else if (Array.isArray(o.phonetics) && o.phonetics.length > 0) {
                            const first = o.phonetics[0];
                            phoneticVal = typeof first === 'string' ? first : (first?.text ?? first?.value);
                        }
                    }
                    const noteVal = o.note !== undefined ? o.note : o.notes;
                    return invokeCapability('vocabularyAdd', {
                        text: String(o.text ?? o.word ?? ''),
                        translation: String(o.translation ?? ''),
                        phonetic: phoneticVal !== undefined ? String(phoneticVal) : undefined,
                        note: noteVal !== undefined ? String(noteVal) : undefined,
                        from: (o.from ?? o.sourceLanguage) !== undefined ? String(o.from ?? o.sourceLanguage) : undefined,
                        to: (o.to ?? o.targetLanguage) !== undefined ? String(o.to ?? o.targetLanguage) : undefined,
                    }).then(() => undefined);
                },
            },
        };

        // MARK: Storage, Capabilities & HTTP Stream Helpers
        let _nextStorageId = 1;
        const _pendingStorage = new Map();
        global.__resolveStorage = function (id, payload) {
            const entry = _pendingStorage.get(id);
            if (!entry) return;
            _pendingStorage.delete(id);
            entry.resolve(payload || {});
        };
        global.__rejectStorage = function (id, message) {
            const entry = _pendingStorage.get(id);
            if (!entry) return;
            _pendingStorage.delete(id);
            entry.reject(new Error(message));
        };
        function invokeStorage(operation, key, jsonValue) {
            const callId = 'storage-' + (_nextStorageId++);
            return new Promise((resolve, reject) => {
                _pendingStorage.set(callId, { resolve, reject });
                __nativeStorage(callId, operation, key, jsonValue);
            });
        }

        let _nextCapabilityId = 1;
        const _pendingCapabilities = new Map();
        global.__resolveCapability = function (id, payloadJSON) {
            const entry = _pendingCapabilities.get(id);
            if (!entry) return;
            _pendingCapabilities.delete(id);
            try {
                entry.resolve(payloadJSON ? JSON.parse(payloadJSON) : {});
            } catch (_) {
                entry.resolve({});
            }
        };
        global.__rejectCapability = function (id, message) {
            const entry = _pendingCapabilities.get(id);
            if (!entry) return;
            _pendingCapabilities.delete(id);
            entry.reject(new Error(message));
        };
        function invokeCapability(kind, payload) {
            const callId = 'cap-' + (_nextCapabilityId++);
            return new Promise((resolve, reject) => {
                _pendingCapabilities.set(callId, { resolve, reject });
                __nativeHostCapability(callId, kind, JSON.stringify(payload || {}));
            });
        }

        let _nextStreamId = 1;
        const _activeStreams = new Map();

        function createStreamState(streamId) {
            return {
                id: streamId,
                chunks: [],
                waiters: [],
                done: false,
                error: null,
                resolveStart: null,
                rejectStart: null,
                cleanup: () => {},
            };
        }

        function createHTTPStreamObject(state, metadata) {
            return {
                status: metadata.status,
                statusText: metadata.statusText || '',
                ok: metadata.status >= 200 && metadata.status < 300,
                url: metadata.url || '',
                headers: new Headers(metadata.headers || {}),
                cancel: () => {
                    state.done = true;
                    state.cleanup();
                    __nativeCancelFetch(state.id);
                    while (state.waiters.length > 0) {
                        const w = state.waiters.shift();
                        w.resolve({ value: undefined, done: true });
                    }
                },
                [Symbol.asyncIterator]() {
                    return {
                        next() {
                            if (state.chunks.length > 0) {
                                return Promise.resolve({ value: state.chunks.shift(), done: false });
                            }
                            if (state.error) {
                                const err = state.error;
                                state.error = null;
                                return Promise.reject(err);
                            }
                            if (state.done) {
                                return Promise.resolve({ value: undefined, done: true });
                            }
                            return new Promise((resolve, reject) => {
                                state.waiters.push({ resolve, reject });
                            });
                        },
                    };
                },
            };
        }

        global.__deliverHTTPStreamChunk = function (id, chunkBase64) {
            const state = _activeStreams.get(id);
            if (!state || state.done) return;
            const bytes = __nativeBase64ToBytes(chunkBase64);
            const text = __nativeUTF8Decode(bytes);
            if (state.waiters.length > 0) {
                const w = state.waiters.shift();
                w.resolve({ value: text, done: false });
            } else {
                state.chunks.push(text);
            }
        };

        global.__resolveHTTPStream = function (id, metadata) {
            const state = _activeStreams.get(id);
            if (!state) return;
            if (metadata && (metadata.status < 200 || metadata.status >= 300)) {
                const detail = metadata.statusText ? ' (' + metadata.statusText + ')' : '';
                global.__rejectHTTPStream(id, 'HTTP stream failed with status ' + metadata.status + detail + '.');
                return;
            }
            if (state.resolveStart) {
                const resolve = state.resolveStart;
                state.resolveStart = null;
                state.rejectStart = null;
                resolve(createHTTPStreamObject(state, metadata));
            }
        };

        global.__rejectHTTPStream = function (id, message) {
            const state = _activeStreams.get(id);
            if (!state) return;
            _activeStreams.delete(id);
            state.done = true;
            state.cleanup();
            const err = new Error(message);
            state.error = err;
            if (state.rejectStart) {
                const reject = state.rejectStart;
                state.resolveStart = null;
                state.rejectStart = null;
                reject(err);
            }
            while (state.waiters.length > 0) {
                const w = state.waiters.shift();
                w.reject(err);
            }
        };

        global.__finishHTTPStream = function (id, errorMessage) {
            const state = _activeStreams.get(id);
            if (!state) return;
            _activeStreams.delete(id);
            state.done = true;
            state.cleanup();
            if (errorMessage !== null && errorMessage !== undefined) {
                const err = new Error(String(errorMessage));
                state.error = err;
                while (state.waiters.length > 0) {
                    const w = state.waiters.shift();
                    w.reject(err);
                }
            } else {
                while (state.waiters.length > 0) {
                    const w = state.waiters.shift();
                    w.resolve({ value: undefined, done: true });
                }
            }
        };

        function startHTTPStream(input, init = {}) {
            const url = input instanceof URL ? input.href : String(input);
            const method = init.method ? String(init.method).toUpperCase() : 'GET';
            const headersObj = new Headers(init.headers || {}).toPlainObject();
            const signal = init.signal;
            const streamId = 'stream-' + (_nextStreamId++);
            const state = createStreamState(streamId);

            if (signal && signal.aborted) {
                const abortErr = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
                state.done = true;
                state.error = abortErr;
                const rejected = Promise.reject(abortErr);
                return {
                    then: (onFulfilled, onRejected) => rejected.then(onFulfilled, onRejected),
                    catch: (onRejected) => rejected.catch(onRejected),
                    cancel: () => {},
                    [Symbol.asyncIterator]() {
                        return { next: () => Promise.reject(abortErr) };
                    },
                };
            }

            let bodyBase64 = null;
            if (init.body !== undefined && init.body !== null) {
                const bodyStr = typeof init.body === 'string' ? init.body : String(init.body);
                bodyBase64 = __nativeBytesToBase64(__nativeUTF8Encode(bodyStr));
            }

            _activeStreams.set(streamId, state);

            const startPromise = new Promise((resolve, reject) => {
                state.resolveStart = resolve;
                state.rejectStart = reject;

                const onAbort = () => {
                    const err = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
                    __nativeCancelFetch(streamId);
                    global.__rejectHTTPStream(streamId, err.message || 'The operation was aborted.');
                };
                state.cleanup = () => {
                    if (signal) signal.removeEventListener('abort', onAbort);
                };
                if (signal) signal.addEventListener('abort', onAbort);

                let timeoutSeconds = null;
                if (typeof init.timeoutSeconds === 'number') {
                    timeoutSeconds = init.timeoutSeconds;
                } else if (typeof init.timeoutMs === 'number') {
                    timeoutSeconds = init.timeoutMs / 1000;
                }

                const auth = init.auth && typeof init.auth === 'object'
                    ? {
                        type: String(init.auth.type || ''),
                        secret: String(init.auth.secret || ''),
                        name: init.auth.name !== undefined ? String(init.auth.name) : null,
                        prefix: init.auth.prefix !== undefined ? String(init.auth.prefix) : null,
                    }
                    : null;

                __nativeStartHTTPStream(streamId, {
                    url,
                    method,
                    headers: headersObj,
                    bodyBase64,
                    timeoutSeconds,
                    credentialID: typeof init.credentialID === 'string' ? init.credentialID : null,
                    auth,
                });
            });

            // Prevent unhandled rejection when caller iterates directly via `for await (...)` without awaiting.
            startPromise.catch(() => {});

            // Return a dual-mode object that works BOTH as `for await (const c of easydict.http.stream(...))`
            // (direct AsyncIterable) AND as `const s = await easydict.http.stream(...); for await (const c of s)`.
            return {
                then: (onFulfilled, onRejected) => startPromise.then(onFulfilled, onRejected),
                catch: (onRejected) => startPromise.catch(onRejected),
                cancel: () => {
                    state.done = true;
                    state.cleanup();
                    __nativeCancelFetch(state.id);
                    while (state.waiters.length > 0) {
                        const w = state.waiters.shift();
                        w.resolve({ value: undefined, done: true });
                    }
                },
                [Symbol.asyncIterator]() {
                    return {
                        next() {
                            if (state.chunks.length > 0) {
                                return Promise.resolve({ value: state.chunks.shift(), done: false });
                            }
                            if (state.error) {
                                const err = state.error;
                                state.error = null;
                                return Promise.reject(err);
                            }
                            if (state.done) {
                                return Promise.resolve({ value: undefined, done: true });
                            }
                            return new Promise((resolve, reject) => {
                                state.waiters.push({ resolve, reject });
                            });
                        },
                    };
                },
            };
        }
    })(globalThis);
    """#
}
