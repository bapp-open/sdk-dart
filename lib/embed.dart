/// Embed token verification and signed flow webhooks.
///
/// [verifyEmbedToken] checks a `bapp-embed+jwt` page token (ES256) against the
/// JWKS published at `{issuer}/.well-known/jwks.json`; the keys are never taken
/// from the token itself. [signFlowWebhook] and [sendFlowWebhook] sign and send
/// a flow webhook with an HMAC-SHA256 shared secret.
///
/// ```dart
/// import 'package:bapp_api_client/embed.dart';
///
/// final claims = await verifyEmbedToken(
///   token,
///   audience: 'https://exemplu.ro',
///   tenants: ['42'],
///   issuer: 'https://exemplu.ro/api', // the API address of the platform that signed it
/// );
/// print('${claims.tenant} ${claims.sub} ${claims.data}');
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:http/http.dart' as http;
import 'package:pointycastle/api.dart' show PublicKeyParameter;
import 'package:pointycastle/digests/sha256.dart' show SHA256Digest;
import 'package:pointycastle/ecc/api.dart' show ECPublicKey, ECSignature;
import 'package:pointycastle/ecc/curves/secp256r1.dart' show ECCurve_secp256r1;
import 'package:pointycastle/signers/ecdsa_signer.dart' show ECDSASigner;

/// Accepts a token of any tenant when passed as `tenants`.
const anyTenant = <String>['*'];

/// The issuer used when none is given: the platform's API address.
const defaultIssuer = 'https://panel.bapp.ro/api';

const _embedTokenTyp = 'bapp-embed+jwt';
const _jwksPath = '/.well-known/jwks.json';
const _jwksTtlSeconds = 300;
const _jwksRefetchSeconds = 60;
const _httpTimeout = Duration(seconds: 10);
const _retryStatuses = {429, 500, 502, 503, 504};

final _segment = RegExp(r'^[A-Za-z0-9_-]+$');
final _signatureSegment = RegExp(r'^[A-Za-z0-9_-]*$');

/// A token was refused; [code] is one of the shared error codes
/// (`malformed`, `unsupported_alg`, `bad_typ`, `unknown_kid`, `bad_signature`,
/// `expired`, `not_yet_valid`, `bad_issuer`, `bad_audience`, `bad_tenant`,
/// `replayed`, `jwks_unavailable`).
class EmbedVerifyException implements Exception {
  final String code;

  const EmbedVerifyException(this.code);

  @override
  String toString() => 'EmbedVerifyException: $code';
}

/// The claims of a verified embed token.
class EmbedClaims {
  final String tenant;
  final String? sub;
  final String? email;
  final bool emailVerified;
  final Map<String, dynamic>? data;
  final String jti;
  final int exp;

  const EmbedClaims({
    required this.tenant,
    required this.sub,
    required this.email,
    required this.emailVerified,
    required this.data,
    required this.jti,
    required this.exp,
  });
}

/// Returns the JWKS document found at [url].
typedef JwksFetcher = Future<Map<String, dynamic>> Function(Uri url);

class _JwksEntry {
  final double fetchedAt;
  final Map<String, dynamic> document;

  _JwksEntry(this.fetchedAt, this.document);
}

/// Per-issuer JWKS cache: entries live 300 s; an unknown `kid` refetches at most
/// once every 60 s. Calls on one cache run one after the other.
///
/// [fetch] returns the JWKS document; the default is an HTTP GET with a 10 s
/// timeout.
class JwksCache {
  JwksCache({JwksFetcher? fetch}) : _fetch = fetch ?? _defaultFetch;

  final JwksFetcher _fetch;
  final Map<String, _JwksEntry> _entries = {};
  Future<void> _tail = Future<void>.value();

  /// Returns the JWK for [kid] from `{issuer}/.well-known/jwks.json`.
  Future<Map<String, dynamic>> keyFor(String issuer, String kid, DateTime now) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return previous.then((_) => _keyFor(issuer, kid, _seconds(now))).whenComplete(done.complete);
  }

  Future<Map<String, dynamic>> _keyFor(String issuer, String kid, double now) async {
    final url = _withoutTrailingSlash(issuer) + _jwksPath;
    var entry = _entries[url];
    if (entry == null || now - entry.fetchedAt >= _jwksTtlSeconds) {
      entry = await _load(url, now);
    }
    var key = _findKey(entry.document, kid);
    if (key == null && now - entry.fetchedAt >= _jwksRefetchSeconds) {
      key = _findKey((await _load(url, now)).document, kid);
    }
    if (key == null) throw const EmbedVerifyException('unknown_kid');
    return key;
  }

  Future<_JwksEntry> _load(String url, double now) async {
    Map<String, dynamic> document;
    try {
      document = await _fetch(Uri.parse(url));
    } catch (_) {
      throw const EmbedVerifyException('jwks_unavailable');
    }
    if (document['keys'] is! List) throw const EmbedVerifyException('jwks_unavailable');
    return _entries[url] = _JwksEntry(now, document);
  }
}

final JwksCache _defaultCache = JwksCache();

Future<Map<String, dynamic>> _defaultFetch(Uri url) async {
  final client = http.Client();
  try {
    final response = await client.get(url).timeout(_httpTimeout);
    if (response.statusCode != 200) {
      throw http.ClientException('JWKS answered HTTP ${response.statusCode}', url);
    }
    final document = jsonDecode(utf8.decode(response.bodyBytes));
    if (document is! Map<String, dynamic>) throw const FormatException('JWKS is not an object');
    return document;
  } finally {
    client.close();
  }
}

double _seconds(DateTime time) => time.microsecondsSinceEpoch / 1000000;

String _withoutTrailingSlash(String value) {
  var end = value.length;
  while (end > 0 && value.codeUnitAt(end - 1) == 0x2f) {
    end--;
  }
  return value.substring(0, end);
}

Uint8List _b64urlDecode(String value) => base64Url.decode(base64Url.normalize(value));

BigInt _unsigned(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

bool _usableKey(Object? jwk, String kid) {
  if (jwk is! Map<String, dynamic> || jwk['kid'] != kid) return false;
  if (jwk['kty'] != 'EC' || jwk['crv'] != 'P-256') return false;
  if (jwk.containsKey('alg') && jwk['alg'] != 'ES256') return false;
  if (jwk.containsKey('use') && jwk['use'] != 'sig') return false;
  for (final coordinate in const ['x', 'y']) {
    final value = jwk[coordinate];
    if (value is! String || !_segment.hasMatch(value)) return false;
    try {
      if (_b64urlDecode(value).length != 32) return false;
    } on FormatException {
      return false;
    }
  }
  return true;
}

Map<String, dynamic>? _findKey(Map<String, dynamic> jwks, String kid) {
  final keys = jwks['keys'];
  if (keys is! List) return null;
  for (final jwk in keys) {
    if (_usableKey(jwk, kid)) return jwk as Map<String, dynamic>;
  }
  return null;
}

final _p256 = ECCurve_secp256r1();
final _p256P = BigInt.parse('ffffffff00000001000000000000000000000000ffffffffffffffffffffffff', radix: 16);
final _p256B = BigInt.parse('5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b', radix: 16);

bool _onP256(BigInt x, BigInt y) {
  if (x >= _p256P || y >= _p256P) return false;
  final right = (x * x * x - BigInt.from(3) * x + _p256B) % _p256P;
  return (y * y) % _p256P == right;
}

bool _verifyEs256(Map<String, dynamic> jwk, Uint8List signature, Uint8List signingInput) {
  try {
    final x = _unsigned(_b64urlDecode(jwk['x'] as String));
    final y = _unsigned(_b64urlDecode(jwk['y'] as String));
    if (!_onP256(x, y)) return false;
    final key = ECPublicKey(_p256.curve.createPoint(x, y), _p256);
    final signer = ECDSASigner(SHA256Digest())..init(false, PublicKeyParameter<ECPublicKey>(key));
    final r = _unsigned(signature.sublist(0, 32));
    final s = _unsigned(signature.sublist(32));
    return signer.verifySignature(signingInput, ECSignature(r, s));
  } catch (_) {
    return false;
  }
}

Map<String, dynamic> _decodeObject(String segment) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(_b64urlDecode(segment)));
  } on FormatException {
    throw const EmbedVerifyException('malformed');
  } on StackOverflowError {
    throw const EmbedVerifyException('malformed');
  }
  if (decoded is! Map<String, dynamic>) throw const EmbedVerifyException('malformed');
  return decoded;
}

bool _isFiniteNumber(Object? value) => value is num && value.isFinite;

/// Verifies a `bapp-embed+jwt` token and returns its claims.
///
/// * [audience]: the origin of the external page (`aud`).
/// * [tenants]: the tenant ids accepted, or [anyTenant]. An empty list accepts none.
/// * [issuer]: the API address of the platform that signed the token; the keys
///   come only from `{issuer}/.well-known/jwks.json`.
/// * [jwks]: a JWKS document to use instead of fetching one (no network).
/// * [cache]: the JWKS cache (default: one shared per isolate).
/// * [now]: the current time (default: `DateTime.now()`).
/// * [leeway]: clock tolerance for `exp` / `nbf`.
/// * [onJti]: `onJti(jti, exp)`; `false` refuses the token as `replayed`.
///
/// Throws [EmbedVerifyException] with the reason in `code`.
Future<EmbedClaims> verifyEmbedToken(
  String token, {
  required String audience,
  required List<String> tenants,
  String issuer = defaultIssuer,
  Map<String, dynamic>? jwks,
  JwksCache? cache,
  DateTime? now,
  Duration leeway = const Duration(seconds: 60),
  bool Function(String jti, int exp)? onJti,
}) async {
  final nowTime = now ?? DateTime.now();
  final nowSeconds = _seconds(nowTime);
  final leewaySeconds = leeway.inMicroseconds / 1000000;
  final expectedIssuer = _withoutTrailingSlash(issuer);

  // Token format.
  final parts = token.split('.');
  if (parts.length != 3) throw const EmbedVerifyException('malformed');
  final headerB64 = parts[0];
  final payloadB64 = parts[1];
  final signatureB64 = parts[2];
  if (!_segment.hasMatch(headerB64) ||
      !_segment.hasMatch(payloadB64) ||
      !_signatureSegment.hasMatch(signatureB64)) {
    throw const EmbedVerifyException('malformed');
  }
  final header = _decodeObject(headerB64);
  final payload = _decodeObject(payloadB64);
  final Uint8List signature;
  try {
    signature = _b64urlDecode(signatureB64);
  } on FormatException {
    throw const EmbedVerifyException('malformed');
  }
  final signingInput = Uint8List.fromList(ascii.encode('$headerB64.$payloadB64'));

  // Algorithm and type.
  if (header['alg'] != 'ES256') throw const EmbedVerifyException('unsupported_alg');
  if (header['typ'] != _embedTokenTyp) throw const EmbedVerifyException('bad_typ');
  // Key headers: jku, x5u, jwk, x5c are never read; the key is looked up by kid only.
  final kid = header['kid'];
  if (kid is! String) throw const EmbedVerifyException('unknown_kid');
  // Signature length.
  if (signature.length != 64) throw const EmbedVerifyException('bad_signature');
  // Key lookup by kid.
  final Map<String, dynamic> jwk;
  if (jwks != null) {
    final found = _findKey(jwks, kid);
    if (found == null) throw const EmbedVerifyException('unknown_kid');
    jwk = found;
  } else {
    jwk = await (cache ?? _defaultCache).keyFor(expectedIssuer, kid, nowTime);
  }
  // Signature.
  if (!_verifyEs256(jwk, signature, signingInput)) throw const EmbedVerifyException('bad_signature');
  // Issuer.
  final iss = payload['iss'];
  if (iss is! String || iss != expectedIssuer) throw const EmbedVerifyException('bad_issuer');
  // Audience.
  final aud = payload['aud'];
  if (aud is! String || aud != _withoutTrailingSlash(audience)) {
    throw const EmbedVerifyException('bad_audience');
  }
  // Expiry and not-before.
  final exp = payload['exp'];
  if (!_isFiniteNumber(exp)) throw const EmbedVerifyException('malformed');
  if (nowSeconds > (exp as num) + leewaySeconds) throw const EmbedVerifyException('expired');
  final nbf = payload['nbf'];
  if (nbf != null) {
    if (!_isFiniteNumber(nbf)) throw const EmbedVerifyException('malformed');
    if (nowSeconds < (nbf as num) - leewaySeconds) throw const EmbedVerifyException('not_yet_valid');
  }
  // Tenant.
  final tenant = payload['tenant'];
  if (tenant is! String) throw const EmbedVerifyException('malformed');
  if (!tenants.contains('*') && !tenants.contains(tenant)) {
    throw const EmbedVerifyException('bad_tenant');
  }
  // Claims.
  final jti = payload['jti'];
  if (jti is! String) throw const EmbedVerifyException('malformed');
  final sub = payload['sub'];
  final email = payload['email'];
  if ((sub != null && sub is! String) || (email != null && email is! String)) {
    throw const EmbedVerifyException('malformed');
  }
  final emailVerified = payload['email_verified'] ?? false;
  if (emailVerified is! bool) throw const EmbedVerifyException('malformed');
  final data = payload['data'];
  if (data != null && data is! Map<String, dynamic>) throw const EmbedVerifyException('malformed');
  final expSeconds = exp.toInt();
  // Replay hook.
  if (onJti != null && !onJti(jti, expSeconds)) throw const EmbedVerifyException('replayed');
  return EmbedClaims(
    tenant: tenant,
    sub: sub as String?,
    email: email as String?,
    emailVerified: emailVerified,
    data: data as Map<String, dynamic>?,
    jti: jti,
    exp: expSeconds,
  );
}

String _newIdempotencyKey() {
  final random = Random.secure();
  return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// Returns the headers that sign [body] for a flow webhook.
///
/// The signature is `sha256=` + hex HMAC-SHA256(secret, "{timestamp}.{key}." + body).
/// Without [idempotencyKey] a random 32-character hex key is used; send the same
/// key again when retrying the same event.
Map<String, String> signFlowWebhook(String secret, List<int> body, {int? timestamp, String? idempotencyKey}) {
  final ts = timestamp ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final key = idempotencyKey ?? _newIdempotencyKey();
  final message = <int>[...utf8.encode('$ts.$key.'), ...body];
  final digest = Hmac(sha256, utf8.encode(secret)).convert(message);
  return {
    'X-Bapp-Timestamp': '$ts',
    'X-Bapp-Idempotency-Key': key,
    'X-Bapp-Signature': 'sha256=$digest',
  };
}

/// The answer to a flow webhook: the HTTP status, the decoded JSON body (or
/// null) and the idempotency key that was sent.
class WebhookResult {
  final int status;
  final Object? body;
  final String idempotencyKey;

  const WebhookResult({required this.status, required this.body, required this.idempotencyKey});
}

Object? _decodeJson(Uint8List bytes) {
  if (bytes.isEmpty) return null;
  try {
    return jsonDecode(utf8.decode(bytes));
  } on FormatException {
    return null;
  }
}

/// POSTs [body] (sent byte for byte as signed) to a flow webhook [url].
///
/// Retries transport errors and HTTP 429/500/502/503/504 up to [maxRetries]
/// times (waiting `backoff * 2^attempt`), with a fresh timestamp and the same
/// idempotency key. Any other status, a redirect included, is returned at once:
/// redirects are not followed. No client credentials and no URL user info are
/// sent: the signature is the only authentication. Without [httpClient] a new
/// client is used and closed.
Future<WebhookResult> sendFlowWebhook(
  String url,
  String secret,
  List<int> body, {
  String? idempotencyKey,
  int maxRetries = 3,
  Duration backoff = const Duration(milliseconds: 500),
  http.Client? httpClient,
}) async {
  final bytes = Uint8List.fromList(body);
  final key = idempotencyKey ?? _newIdempotencyKey();
  var uri = Uri.parse(url);
  if (uri.userInfo.isNotEmpty) uri = uri.replace(userInfo: '');
  final client = httpClient ?? http.Client();
  try {
    for (var attempt = 0;; attempt++) {
      final request = http.Request('POST', uri)
        ..followRedirects = false
        ..headers.addAll(signFlowWebhook(secret, bytes, idempotencyKey: key))
        ..headers['Content-Type'] = 'application/json'
        ..bodyBytes = bytes;
      try {
        final streamed = await client.send(request).timeout(_httpTimeout);
        final response = await http.Response.fromStream(streamed).timeout(_httpTimeout);
        if (!_retryStatuses.contains(response.statusCode) || attempt >= maxRetries) {
          return WebhookResult(
            status: response.statusCode,
            body: _decodeJson(response.bodyBytes),
            idempotencyKey: key,
          );
        }
      } on Exception {
        if (attempt >= maxRetries) rethrow;
      }
      await Future<void>.delayed(backoff * (1 << (attempt < 30 ? attempt : 30)));
    }
  } finally {
    if (httpClient == null) client.close();
  }
}
