import WebKit

/// The passkey page script (docs/passkey-relay.md). WebKit refuses WebAuthn in an app without Apple's browser
/// passkey entitlement, so `navigator.credentials.create` and `get` for publicKey requests go to Kite
/// (`kitePasskey` handler), which runs the real request in the helper Chrome at the same origin and hands back the
/// credential. Runs at document start in every frame, in the page's world (the override has to be where the page
/// calls it), so it captures everything it uses before any page script runs. Kite trusts nothing this script
/// sends: it takes the origin from WebKit and checks every request itself (PasskeyRelay).
enum PasskeyScript {
    static let handlerName = "kitePasskey"

    static let source = whenCredentialsExist(relay)

    /// Chromium runs document-start page scripts while it creates the document's script context, before it adds the
    /// secure-context interfaces (`CredentialsContainer`, `navigator.credentials`): there `body` waits for the first
    /// DOM change, which comes before any page script can run (the parser checks microtasks first). WebKit has
    /// them at document start, so `body` runs at once.
    private static func whenCredentialsExist(_ body: String) -> String {
        """
        (() => {
          'use strict';
          const run = () => {
        \(body)
          };
          if (window.CredentialsContainer || !window.isSecureContext || typeof MutationObserver !== 'function') return run();
          let done = false;
          const once = () => { if (done) return; done = true; observer.disconnect(); run(); };
          const observer = new MutationObserver(once);
          observer.observe(document, { childList: true, subtree: true });
          document.addEventListener('readystatechange', once, { once: true });
        })();
        """
    }

    private static let relay = #"""
(() => {
  'use strict';
  const handlers = window.webkit && window.webkit.messageHandlers;
  const handler = handlers && handlers.kitePasskey;
  if (!handler || !window.isSecureContext || !window.CredentialsContainer) return;
  const postMessage = handler.postMessage;
  const post = message => Reflect.apply(postMessage, handler, [message]);
  const { defineProperty, create, keys, freeze } = Object;
  const { isArray } = Array;
  const { isView } = ArrayBuffer;
  const { stringify, parse } = JSON;
  const fromCharCode = String.fromCharCode;
  const charCodeAt = String.prototype.charCodeAt;
  const replace = String.prototype.replace;
  const _Promise = Promise, _ArrayBuffer = ArrayBuffer, _Uint8Array = Uint8Array, _DOMException = DOMException;
  const _TypeError = TypeError, _btoa = btoa, _atob = atob;
  const addListener = EventTarget.prototype.addEventListener;
  const removeListener = EventTarget.prototype.removeEventListener;
  const signalAborted = Object.getOwnPropertyDescriptor(AbortSignal.prototype, 'aborted').get;
  const signalReason = Object.getOwnPropertyDescriptor(AbortSignal.prototype, 'reason');
  const reasonOf = signal => signalReason ? Reflect.apply(signalReason.get, signal, []) : undefined;
  const container = CredentialsContainer.prototype;
  const nativeCreate = container.create, nativeGet = container.get;
  const PKC = window.PublicKeyCredential;
  const Attestation = window.AuthenticatorAttestationResponse, Assertion = window.AuthenticatorAssertionResponse;

  const objectToString = Object.prototype.toString;
  const isArrayBuffer = value => value instanceof _ArrayBuffer || Reflect.apply(objectToString, value, []) === '[object ArrayBuffer]';
  const bytes = value => isArrayBuffer(value) ? new _Uint8Array(value)
    : new _Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  const encode = value => {
    const view = bytes(value);
    let text = '';
    for (let i = 0; i < view.length; i++) text += fromCharCode(view[i]);
    const base = Reflect.apply(replace, Reflect.apply(replace, _btoa(text), [/\+/g, '-']), [/\//g, '_']);
    return Reflect.apply(replace, base, [/=+$/, '']);
  };
  const decode = text => {
    if (typeof text !== 'string') return null;
    let base = Reflect.apply(replace, Reflect.apply(replace, text, [/-/g, '+']), [/_/g, '/']);
    while (base.length % 4) base += '=';
    const binary = _atob(base);
    const out = new _Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = Reflect.apply(charCodeAt, binary, [i]);
    return out.buffer;
  };
  // The JSON form of the options: every buffer becomes base64url, as PublicKeyCredential's parse*FromJSON expects.
  const toJSONForm = (value, depth) => {
    if (depth > 12) throw new _TypeError('Options are nested too deeply');
    if (value === null || typeof value !== 'object') return typeof value === 'function' ? undefined : value;
    if (isArrayBuffer(value) || isView(value)) return encode(value);
    if (isArray(value)) { const out = []; for (let i = 0; i < value.length; i++) out.push(toJSONForm(value[i], depth + 1)); return out; }
    const out = {};
    for (const key of keys(value)) { const v = toJSONForm(value[key], depth + 1); if (v !== undefined) out[key] = v; }
    return out;
  };

  const fail = (name, message) => new _DOMException(message || 'The operation either timed out or was not allowed.', name);
  const errorFor = name => name === 'TypeError' ? new _TypeError('The options are not valid.')
    : name === 'AbortError' ? fail('AbortError', 'The operation was aborted.')
    : name === 'InvalidStateError' ? fail('InvalidStateError', 'The authenticator already holds a credential for this account.')
    : name === 'NotSupportedError' ? fail('NotSupportedError', 'The requested algorithms are not supported.')
    : name === 'SecurityError' ? fail('SecurityError', 'The relying party ID is not valid for this origin.')
    : name === 'ConstraintError' ? fail('ConstraintError', 'The authenticator cannot meet the requested constraints.')
    : fail('NotAllowedError');

  const define = (target, values) => {
    for (const key of keys(values)) defineProperty(target, key, { value: values[key], enumerable: true, configurable: true });
    return target;
  };
  const method = (name, fn) => { defineProperty(fn, 'name', { value: name }); return fn; };
  const extensionResults = results => {
    const out = results && typeof results === 'object' ? parse(stringify(results)) : {};
    const prf = out.prf && out.prf.results;
    if (prf) { if (prf.first) prf.first = decode(prf.first); if (prf.second) prf.second = decode(prf.second); }
    if (out.largeBlob && typeof out.largeBlob.blob === 'string') out.largeBlob.blob = decode(out.largeBlob.blob);
    return out;
  };

  // A PublicKeyCredential-shaped result: own data properties over the real prototypes, so instanceof holds and the
  // prototype's accessors (which need WebKit's internal slots) are never reached.
  const credential = (kind, json) => {
    const r = json.response || {};
    let response;
    if (kind === 'create') {
      const transports = isArray(r.transports) ? r.transports.slice() : [];
      response = define(create(Attestation ? Attestation.prototype : Object.prototype), {
        clientDataJSON: decode(r.clientDataJSON),
        attestationObject: decode(r.attestationObject),
        getTransports: method('getTransports', () => transports.slice()),
        getPublicKey: method('getPublicKey', () => typeof r.publicKey === 'string' ? decode(r.publicKey) : null),
        getPublicKeyAlgorithm: method('getPublicKeyAlgorithm', () => typeof r.publicKeyAlgorithm === 'number' ? r.publicKeyAlgorithm : -7),
        getAuthenticatorData: method('getAuthenticatorData', () => decode(r.authenticatorData)),
      });
    } else {
      response = define(create(Assertion ? Assertion.prototype : Object.prototype), {
        clientDataJSON: decode(r.clientDataJSON),
        authenticatorData: decode(r.authenticatorData),
        signature: decode(r.signature),
        userHandle: typeof r.userHandle === 'string' ? decode(r.userHandle) : null,
      });
    }
    const snapshot = stringify(json);
    return define(create(PKC ? PKC.prototype : Object.prototype), {
      id: json.id,
      rawId: decode(json.rawId),
      type: 'public-key',
      response,
      authenticatorAttachment: typeof json.authenticatorAttachment === 'string' ? json.authenticatorAttachment : null,
      getClientExtensionResults: method('getClientExtensionResults', () => extensionResults(json.clientExtensionResults)),
      toJSON: method('toJSON', () => parse(snapshot)),
    });
  };

  // Asks Kite to load this site's document in the helper ahead of a request: once per document for a question
  // about what the browser can do (Kite then uses only a helper already running), and once more for a sign that
  // the page will use passkeys (a passkey field, a passkey autofill request), which may start one. Kite decides;
  // a frame of another origin, a private tab or plain http gets nothing.
  let asked = false;
  let askedStrong = false;
  const prepare = (reason, strong) => {
    if (askedStrong || (asked && !strong)) return;
    asked = true;
    if (strong) askedStrong = true;
    try { post({ op: 'prepare', reason }); } catch (_) {}
  };
  // A field marked for passkey autofill (autocomplete="... webauthn") that gets focus.
  const getAttribute = Element.prototype.getAttribute;
  Reflect.apply(addListener, document, ['focusin', event => {
    const field = event.target;
    if (askedStrong || !field || field.localName !== 'input') return;
    const autocomplete = Reflect.apply(getAttribute, field, ['autocomplete']);
    if (typeof autocomplete === 'string' && /\bwebauthn\b/i.test(autocomplete)) prepare('autofill field', true);
  }, true]);
  // Kite prepares a site where a passkey was used before as soon as its page starts.
  if (window.top === window) { try { post({ op: 'visit' }); } catch (_) {} }

  const relay = (kind, options) => new _Promise((resolve, reject) => {
    const signal = options.signal;
    if (signal && Reflect.apply(signalAborted, signal, [])) return reject(reasonOf(signal) || fail('AbortError', 'The operation was aborted.'));
    // Conditional (autofill) requests are not offered: isConditionalMediationAvailable says false, and one asked
    // for anyway waits harmlessly until its signal aborts, as a browser does while no passkey is picked. A page
    // that asks has a passkey sign-in, so its document is prepared.
    if (options.mediation === 'conditional') {
      prepare('autofill request', true);
      if (kind === 'create') return reject(fail('NotAllowedError'));
      if (signal) Reflect.apply(addListener, signal, ['abort', () => reject(reasonOf(signal) || fail('AbortError', 'The operation was aborted.'))]);
      return;
    }
    let message;
    try {
      message = { op: kind, options: stringify(toJSONForm(options.publicKey, 0)),
                  mediation: typeof options.mediation === 'string' ? options.mediation : '' };
    } catch (error) { return reject(error instanceof _TypeError ? error : new _TypeError('The options are not valid.')); }
    let onAbort;
    if (signal) {
      onAbort = () => { post({ op: 'cancel' }); };
      Reflect.apply(addListener, signal, ['abort', onAbort]);
    }
    post(message).then(answer => {
      if (signal) Reflect.apply(removeListener, signal, ['abort', onAbort]);
      if (answer && typeof answer.credential === 'string') {
        try { return resolve(credential(kind, parse(answer.credential))); } catch (_) { return reject(fail('NotAllowedError')); }
      }
      const name = answer && typeof answer.error === 'string' ? answer.error : 'NotAllowedError';
      if (name === 'AbortError' && signal && Reflect.apply(signalAborted, signal, [])) return reject(reasonOf(signal) || errorFor(name));
      reject(errorFor(name));
    }, () => reject(fail('NotAllowedError')));
  });

  const replaceMethod = (target, name, fn) => {
    defineProperty(fn, 'name', { value: name });
    defineProperty(target, name, { value: fn, writable: true, enumerable: true, configurable: true });
  };
  replaceMethod(container, 'create', function create(options) {
    if (options && typeof options === 'object' && options.publicKey) return relay('create', options);
    return Reflect.apply(nativeCreate, this, arguments);
  });
  replaceMethod(container, 'get', function get(options) {
    if (options && typeof options === 'object' && options.publicKey) return relay('get', options);
    return Reflect.apply(nativeGet, this, arguments);
  });

  // Answered here, the same on every page, so a page learns nothing about how Kite runs the request. A page that
  // asks may use passkeys soon, so Kite may prepare the site's document (no call, nothing shown).
  if (PKC) {
    replaceMethod(PKC, 'isUserVerifyingPlatformAuthenticatorAvailable', function isUserVerifyingPlatformAuthenticatorAvailable() { prepare('platform check'); return _Promise.resolve(true); });
    replaceMethod(PKC, 'isConditionalMediationAvailable', function isConditionalMediationAvailable() { prepare('autofill check'); return _Promise.resolve(false); });
    replaceMethod(PKC, 'getClientCapabilities', function getClientCapabilities() {
      prepare('capabilities');
      return _Promise.resolve(freeze({
        conditionalCreate: false, conditionalGet: false, hybridTransport: true, passkeyPlatformAuthenticator: true,
        userVerifyingPlatformAuthenticator: true, relatedOrigins: false, signalAllAcceptedCredentials: false,
        signalCurrentUserDetails: false, signalUnknownCredential: false,
      }));
    });
  }
})();
"""#

    /// Chromium tabs while the relay is off: publicKey requests fail at once with NotAllowedError, as WebKit fails
    /// them without the entitlement, and the page is told there is no platform authenticator. Without it Chromium's
    /// own WebAuthn would run, whose dialog belongs to the hidden engine window: nobody would see it, and the request
    /// would hang until the site's timeout. Other credential requests (passwords, federated) go on to the engine.
    static let refusingSource = whenCredentialsExist(refusing)

    private static let refusing = #"""
(() => {
  'use strict';
  if (!window.isSecureContext || !window.CredentialsContainer) return;
  const { defineProperty, freeze } = Object;
  const _Promise = Promise, _DOMException = DOMException;
  const addListener = EventTarget.prototype.addEventListener;
  const signalAborted = Object.getOwnPropertyDescriptor(AbortSignal.prototype, 'aborted').get;
  const container = CredentialsContainer.prototype;
  const nativeCreate = container.create, nativeGet = container.get;
  const notAllowed = () => new _DOMException('The operation either timed out or was not allowed.', 'NotAllowedError');
  const aborted = () => new _DOMException('The operation was aborted.', 'AbortError');
  const refuse = options => new _Promise((resolve, reject) => {
    const signal = options.signal;
    if (signal && Reflect.apply(signalAborted, signal, [])) return reject(aborted());
    // A passkey autofill request waits, as a browser does while no passkey is picked, until its signal aborts.
    if (options.mediation === 'conditional') {
      if (signal) Reflect.apply(addListener, signal, ['abort', () => reject(aborted())]);
      return;
    }
    reject(notAllowed());
  });
  const replaceMethod = (target, name, fn) => {
    defineProperty(fn, 'name', { value: name });
    defineProperty(target, name, { value: fn, writable: true, enumerable: true, configurable: true });
  };
  replaceMethod(container, 'create', function create(options) {
    if (options && typeof options === 'object' && options.publicKey) return refuse(options);
    return Reflect.apply(nativeCreate, this, arguments);
  });
  replaceMethod(container, 'get', function get(options) {
    if (options && typeof options === 'object' && options.publicKey) return refuse(options);
    return Reflect.apply(nativeGet, this, arguments);
  });
  const PKC = window.PublicKeyCredential;
  if (PKC) {
    replaceMethod(PKC, 'isUserVerifyingPlatformAuthenticatorAvailable', function isUserVerifyingPlatformAuthenticatorAvailable() { return _Promise.resolve(false); });
    replaceMethod(PKC, 'isConditionalMediationAvailable', function isConditionalMediationAvailable() { return _Promise.resolve(false); });
    replaceMethod(PKC, 'getClientCapabilities', function getClientCapabilities() {
      return _Promise.resolve(freeze({
        conditionalCreate: false, conditionalGet: false, hybridTransport: false, passkeyPlatformAuthenticator: false,
        userVerifyingPlatformAuthenticator: false, relatedOrigins: false, signalAllAcceptedCredentials: false,
        signalCurrentUserDetails: false, signalUnknownCredential: false,
      }));
    });
  }
})();
"""#
}
