//
//  PluginWebAPIBootstrap.swift
//  PluginRunner
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginWebAPIBootstrap

/// JavaScript polyfills for core Web APIs wired to native Swift bridges in `PluginJSExecutionSession`.
enum PluginWebAPIBootstrap {
    // MARK: Internal

    static var script: String {
        coreWebAPIScript + "\n" + hostNamespaceScript
    }

    // MARK: Private

    private static let coreWebAPIScript = #"""
    (function (global) {
        'use strict';

        // MARK: console
        global.console = {
            log: function () { __hostLog('log', Array.prototype.slice.call(arguments).map(String).join(' ')); },
            info: function () { __hostLog('info', Array.prototype.slice.call(arguments).map(String).join(' ')); },
            warn: function () { __hostLog('warn', Array.prototype.slice.call(arguments).map(String).join(' ')); },
            error: function () { __hostLog('error', Array.prototype.slice.call(arguments).map(String).join(' ')); },
        };

        // MARK: Base64 (atob / btoa)
        global.btoa = function (input) {
            const str = String(input);
            const result = __nativeBtoa(str);
            if (result === null || result === undefined) {
                throw new Error('InvalidCharacterError: String contains characters outside Latin1 range.');
            }
            return result;
        };

        global.atob = function (input) {
            const str = String(input);
            const result = __nativeAtob(str);
            if (result === null || result === undefined) {
                throw new Error('InvalidCharacterError: The string to be decoded is not correctly encoded.');
            }
            return result;
        };

        // MARK: TextEncoder / TextDecoder
        class TextEncoder {
            constructor() {
                this.encoding = 'utf-8';
            }
            encode(input = '') {
                const bytes = __nativeUTF8Encode(String(input));
                return new Uint8Array(bytes);
            }
        }

        class TextDecoder {
            constructor(label = 'utf-8') {
                const normalized = String(label).toLowerCase();
                if (normalized !== 'utf-8' && normalized !== 'utf8') {
                    throw new RangeError('Only utf-8 encoding is supported.');
                }
                this.encoding = 'utf-8';
            }
            decode(input) {
                if (input === undefined || input === null) {
                    return '';
                }
                let view;
                if (input instanceof ArrayBuffer) {
                    view = new Uint8Array(input);
                } else if (ArrayBuffer.isView(input)) {
                    view = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
                } else {
                    throw new TypeError('TextDecoder.decode requires an ArrayBuffer or TypedArray.');
                }
                return __nativeUTF8Decode(Array.from(view));
            }
        }
        global.TextEncoder = TextEncoder;
        global.TextDecoder = TextDecoder;

        // MARK: URLSearchParams & URL
        function encodeFormComponent(str) {
            return encodeURIComponent(String(str)).replace(/%20/g, '+');
        }
        function decodeFormComponent(str) {
            return decodeURIComponent(String(str).replace(/\+/g, ' '));
        }

        class URLSearchParams {
            constructor(init) {
                this._entries = [];
                this._onChange = null;
                if (typeof init === 'string') {
                    const query = init.startsWith('?') ? init.slice(1) : init;
                    if (query.length > 0) {
                        for (const pair of query.split('&')) {
                            if (!pair) continue;
                            const eq = pair.indexOf('=');
                            if (eq === -1) {
                                this._entries.push([decodeFormComponent(pair), '']);
                            } else {
                                this._entries.push([
                                    decodeFormComponent(pair.slice(0, eq)),
                                    decodeFormComponent(pair.slice(eq + 1)),
                                ]);
                            }
                        }
                    }
                } else if (init instanceof URLSearchParams) {
                    for (const [k, v] of init.entries()) {
                        this._entries.push([k, v]);
                    }
                } else if (Array.isArray(init)) {
                    for (const item of init) {
                        this._entries.push([String(item[0]), String(item[1])]);
                    }
                } else if (init && typeof init === 'object') {
                    for (const key of Object.keys(init)) {
                        this._entries.push([String(key), String(init[key])]);
                    }
                }
            }
            _notify() {
                if (typeof this._onChange === 'function') this._onChange();
            }
            append(name, value) {
                this._entries.push([String(name), String(value)]);
                this._notify();
            }
            delete(name) {
                const key = String(name);
                this._entries = this._entries.filter(([k]) => k !== key);
                this._notify();
            }
            get(name) {
                const key = String(name);
                const found = this._entries.find(([k]) => k === key);
                return found ? found[1] : null;
            }
            getAll(name) {
                const key = String(name);
                return this._entries.filter(([k]) => k === key).map(([, v]) => v);
            }
            has(name) {
                const key = String(name);
                return this._entries.some(([k]) => k === key);
            }
            set(name, value) {
                const key = String(name);
                const val = String(value);
                let replaced = false;
                const next = [];
                for (const entry of this._entries) {
                    if (entry[0] === key) {
                        if (!replaced) {
                            next.push([key, val]);
                            replaced = true;
                        }
                    } else {
                        next.push(entry);
                    }
                }
                if (!replaced) next.push([key, val]);
                this._entries = next;
                this._notify();
            }
            forEach(callback, thisArg) {
                for (const [k, v] of this._entries) {
                    callback.call(thisArg, v, k, this);
                }
            }
            keys() { return this._entries.map(([k]) => k)[Symbol.iterator](); }
            values() { return this._entries.map(([, v]) => v)[Symbol.iterator](); }
            entries() { return this._entries.map(([k, v]) => [k, v])[Symbol.iterator](); }
            [Symbol.iterator]() { return this.entries(); }
            toString() {
                return this._entries.map(([k, v]) => encodeFormComponent(k) + '=' + encodeFormComponent(v)).join('&');
            }
        }

        class URL {
            constructor(input, base) {
                const parsed = __nativeParseURL(String(input), base === undefined ? null : String(base));
                if (!parsed) {
                    throw new TypeError('Invalid URL: ' + input);
                }
                this.protocol = parsed.protocol;
                this.hostname = parsed.hostname;
                this.port = parsed.port;
                this.pathname = parsed.pathname;
                this.hash = parsed.hash;
                this._search = parsed.search;
                this.searchParams = new URLSearchParams(this._search);
                this.searchParams._onChange = () => {
                    const serialized = this.searchParams.toString();
                    this._search = serialized ? '?' + serialized : '';
                };
            }
            get host() {
                return this.port ? this.hostname + ':' + this.port : this.hostname;
            }
            get origin() {
                return this.protocol + '//' + this.host;
            }
            get search() {
                return this._search;
            }
            set search(value) {
                const s = String(value);
                this._search = s ? (s.startsWith('?') ? s : '?' + s) : '';
                this.searchParams = new URLSearchParams(this._search);
                this.searchParams._onChange = () => {
                    const serialized = this.searchParams.toString();
                    this._search = serialized ? '?' + serialized : '';
                };
            }
            get href() {
                return this.protocol + '//' + this.host + this.pathname + this._search + this.hash;
            }
            toString() {
                return this.href;
            }
            toJSON() {
                return this.href;
            }
        }
        global.URLSearchParams = URLSearchParams;
        global.URL = URL;

        // MARK: Timers (setTimeout / clearTimeout)
        let _nextTimerId = 1;
        const _timerCallbacks = new Map();
        global.setTimeout = function (callback, delay) {
            const id = _nextTimerId++;
            const args = Array.prototype.slice.call(arguments, 2);
            const ms = Math.max(0, Number(delay) || 0);
            _timerCallbacks.set(id, function () {
                _timerCallbacks.delete(id);
                callback.apply(undefined, args);
            });
            __nativeSetTimeout(id, ms);
            return id;
        };
        global.clearTimeout = function (id) {
            const numId = Number(id);
            if (_timerCallbacks.delete(numId)) {
                __nativeClearTimeout(numId);
            }
        };
        global.__dispatchTimer = function (id) {
            const cb = _timerCallbacks.get(id);
            if (cb) cb();
        };

        // MARK: AbortController / AbortSignal
        class AbortSignal {
            constructor() {
                this.aborted = false;
                this.reason = undefined;
                this._listeners = [];
            }
            addEventListener(type, listener) {
                if (type === 'abort' && typeof listener === 'function') {
                    this._listeners.push(listener);
                }
            }
            removeEventListener(type, listener) {
                if (type === 'abort') {
                    this._listeners = this._listeners.filter((fn) => fn !== listener);
                }
            }
            throwIfAborted() {
                if (this.aborted) throw this.reason;
            }
            _abort(reason) {
                if (this.aborted) return;
                this.aborted = true;
                this.reason = reason !== undefined
                    ? reason
                    : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
                const listeners = this._listeners.slice();
                for (const fn of listeners) {
                    try { fn({ type: 'abort', target: this }); } catch (_) {}
                }
            }
        }

        class AbortController {
            constructor() {
                this.signal = new AbortSignal();
            }
            abort(reason) {
                this.signal._abort(reason);
            }
        }
        global.AbortSignal = AbortSignal;
        global.AbortController = AbortController;

        // MARK: Headers / Response / fetch
        class Headers {
            constructor(init) {
                this._map = new Map();
                if (init instanceof Headers) {
                    init.forEach((v, k) => this.set(k, v));
                } else if (init && typeof init === 'object') {
                    for (const key of Object.keys(init)) {
                        this.set(key, init[key]);
                    }
                }
            }
            set(name, value) { this._map.set(String(name).toLowerCase(), String(value)); }
            get(name) {
                const key = String(name).toLowerCase();
                return this._map.has(key) ? this._map.get(key) : null;
            }
            has(name) { return this._map.has(String(name).toLowerCase()); }
            delete(name) { this._map.delete(String(name).toLowerCase()); }
            forEach(callback, thisArg) {
                this._map.forEach((v, k) => callback.call(thisArg, v, k, this));
            }
            entries() { return this._map.entries(); }
            toPlainObject() {
                const obj = {};
                this._map.forEach((v, k) => { obj[k] = v; });
                return obj;
            }
        }
        global.Headers = Headers;

        class Response {
            constructor(payload) {
                this.status = payload.status;
                this.statusText = payload.statusText || '';
                this.ok = payload.status >= 200 && payload.status < 300;
                this.url = payload.url || '';
                this.headers = new Headers(payload.headers || {});
                this._bodyBase64 = payload.bodyBase64 || '';
            }
            arrayBuffer() {
                const bytes = __nativeBase64ToBytes(this._bodyBase64);
                return Promise.resolve(new Uint8Array(bytes).buffer);
            }
            text() {
                const bytes = __nativeBase64ToBytes(this._bodyBase64);
                return Promise.resolve(__nativeUTF8Decode(bytes));
            }
            json() {
                return this.text().then((txt) => JSON.parse(txt));
            }
        }
        global.Response = Response;

        let _nextFetchId = 1;
        const _pendingFetches = new Map();
        global.__resolveFetch = function (id, payload) {
            const entry = _pendingFetches.get(id);
            if (!entry) return;
            _pendingFetches.delete(id);
            entry.cleanup();
            entry.resolve(new Response(payload));
        };
        global.__rejectFetch = function (id, message) {
            const entry = _pendingFetches.get(id);
            if (!entry) return;
            _pendingFetches.delete(id);
            entry.cleanup();
            entry.reject(new Error(message));
        };

        global.fetch = function (input, init = {}) {
            const url = input instanceof URL ? input.href : String(input);
            const method = init.method ? String(init.method).toUpperCase() : 'GET';
            const headersObj = new Headers(init.headers || {}).toPlainObject();
            const signal = init.signal;
            if (signal && signal.aborted) {
                return Promise.reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
            }

            let bodyBase64 = null;
            if (init.body !== undefined && init.body !== null) {
                if (typeof init.body === 'string') {
                    const bytes = __nativeUTF8Encode(init.body);
                    bodyBase64 = __nativeBytesToBase64(bytes);
                } else if (init.body instanceof URLSearchParams) {
                    const bytes = __nativeUTF8Encode(init.body.toString());
                    bodyBase64 = __nativeBytesToBase64(bytes);
                } else if (init.body instanceof ArrayBuffer) {
                    bodyBase64 = __nativeBytesToBase64(Array.from(new Uint8Array(init.body)));
                } else if (ArrayBuffer.isView(init.body)) {
                    const view = new Uint8Array(init.body.buffer, init.body.byteOffset, init.body.byteLength);
                    bodyBase64 = __nativeBytesToBase64(Array.from(view));
                } else {
                    const bytes = __nativeUTF8Encode(String(init.body));
                    bodyBase64 = __nativeBytesToBase64(bytes);
                }
            }

            const fetchId = 'fetch-' + (_nextFetchId++);
            return new Promise((resolve, reject) => {
                const onAbort = () => {
                    const entry = _pendingFetches.get(fetchId);
                    if (!entry) return;
                    _pendingFetches.delete(fetchId);
                    entry.cleanup();
                    __nativeCancelFetch(fetchId);
                    reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
                };
                const cleanup = () => {
                    if (signal) signal.removeEventListener('abort', onAbort);
                };
                _pendingFetches.set(fetchId, { resolve, reject, cleanup });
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

                __nativeFetch(fetchId, {
                    url,
                    method,
                    headers: headersObj,
                    bodyBase64,
                    timeoutSeconds,
                    credentialID: typeof init.credentialID === 'string' ? init.credentialID : null,
                    auth,
                });
            });
        };
    })(globalThis);
    """#
}
