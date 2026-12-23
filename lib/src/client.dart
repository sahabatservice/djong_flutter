import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Exception thrown when a Djong HTTP or RPC request fails.
class DjongException implements Exception {
  /// Human-readable error message.
  final String message;

  /// HTTP status code if available.
  final int? statusCode;

  /// Application-level error code if returned by the server.
  final String? code;

  /// Optional additional error details from the server or transport layer.
  final Object? details;

  /// Creates a [DjongException] with the given [message] and optional error metadata.
  const DjongException(
    this.message, {
    this.statusCode,
    this.code,
    this.details,
  });

  static final RegExp _bearerTokenPattern = RegExp(
    r'Bearer\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );

  /// Returns a formatted string representation of this exception with Bearer tokens redacted.
  @override
  String toString() {
    final safeMessage = message.replaceAll(
      _bearerTokenPattern,
      'Bearer [REDACTED]',
    );
    final buffer = StringBuffer('DjongException(');
    if (statusCode != null) {
      buffer.write('statusCode: $statusCode, ');
    }
    if (code != null) {
      buffer.write('code: $code, ');
    }
    buffer.write('message: $safeMessage)');
    return buffer.toString();
  }
}

/// Configuration for [DjongClient].
class DjongConfig {
  /// Base URL of the Djong server (for example `https://api.example.com`).
  final String baseUrl;

  /// Per-request timeout applied to connection and response reading.
  final Duration timeout;

  /// Maximum number of retry attempts for transient failures.
  final int maxRetries;

  /// Base delay for exponential backoff between retry attempts.
  final Duration initialRetryDelay;

  /// Default HTTP headers sent with every request.
  final Map<String, String> defaultHeaders;

  /// Optional hook called when a request receives HTTP 401 Unauthorized.
  ///
  /// Return a fresh Bearer token to update the client and retry the request once,
  /// or return `null` to propagate the unauthorized error.
  final Future<String?> Function()? onUnauthorized;

  /// Creates a [DjongConfig] targeting [baseUrl] with optional timeout, retry, header, and auth hooks.
  const DjongConfig({
    required this.baseUrl,
    this.timeout = const Duration(seconds: 15),
    this.maxRetries = 2,
    this.initialRetryDelay = const Duration(milliseconds: 250),
    this.defaultHeaders = const <String, String>{},
    this.onUnauthorized,
  });
}

/// Zero-dependency HTTP and Zero-API RPC client for Djong servers.
class DjongClient {
  /// Client configuration.
  final DjongConfig config;

  final HttpClient _httpClient;
  final bool _ownsHttpClient;
  String? _token;
  Future<String?>? _refreshInFlight;

  /// Validates that an HTTP header [name] and [value] contain no CR, LF, or NUL bytes.
  static void validateHeader(String name, String value) {
    if (name.isEmpty ||
        name.contains('\r') ||
        name.contains('\n') ||
        name.contains('\u0000')) {
      throw ArgumentError.value(name, 'name', 'Invalid HTTP header name');
    }
    if (value.contains('\r') ||
        value.contains('\n') ||
        value.contains('\u0000')) {
      throw ArgumentError.value(
        '[REDACTED]',
        'value',
        'HTTP header "$name" contains forbidden control characters',
      );
    }
  }

  /// Creates a [DjongClient].
  ///
  /// An optional [httpClient] may be supplied for custom TLS or proxy settings.
  DjongClient(
    this.config, {
    HttpClient? httpClient,
    String? initialToken,
  })  : _httpClient = httpClient ?? HttpClient(),
        _ownsHttpClient = httpClient == null {
    _httpClient.connectionTimeout = config.timeout;
    if (initialToken != null && initialToken.isNotEmpty) {
      setToken(initialToken);
    }
  }

  /// Current Bearer JWT token, if set.
  String? get token => _token;

  /// Sets or clears the Bearer JWT token after validating against CRLF/NUL injection.
  void setToken(String? token) {
    if (token == null || token.isEmpty) {
      _token = null;
      return;
    }
    validateHeader(HttpHeaders.authorizationHeader, 'Bearer $token');
    _token = token;
  }

  /// Clears the Bearer JWT token.
  void clearToken() {
    _token = null;
  }

  /// Resolves a relative [path] and optional [queryParameters] against [DjongConfig.baseUrl].
  Uri resolveUri(String path, [Map<String, dynamic>? queryParameters]) {
    final base = Uri.parse(config.baseUrl);
    final normalizedBasePath = base.path.endsWith('/')
        ? base.path.substring(0, base.path.length - 1)
        : base.path;
    final normalizedPath = path.startsWith('/') ? path : '/$path';

    final mergedQuery = <String, String>{
      ...base.queryParameters,
    };
    if (queryParameters != null) {
      for (final entry in queryParameters.entries) {
        if (entry.value != null) {
          mergedQuery[entry.key] = entry.value.toString();
        }
      }
    }

    return base.replace(
      path: '$normalizedBasePath$normalizedPath',
      queryParameters: mergedQuery.isEmpty ? null : mergedQuery,
    );
  }

  /// Invokes a Djong Zero-API RPC action via `POST /__djong/rpc/<action>`.
  Future<T> call<T>(
    String action, [
    Map<String, dynamic>? input,
    Map<String, String>? headers,
  ]) async {
    if (action.isEmpty ||
        action.contains('\r') ||
        action.contains('\n') ||
        action.contains('\u0000')) {
      throw ArgumentError.value(action, 'action', 'Invalid RPC action name');
    }
    final encodedAction = Uri.encodeComponent(action);
    final result = await request(
      'POST',
      '/__djong/rpc/$encodedAction',
      body: input ?? const <String, dynamic>{},
      headers: headers,
    );

    if (result is Map<String, dynamic>) {
      if (result['error'] != null) {
        throw DjongException(
          result['error'].toString(),
          code: result['code']?.toString(),
          details: result['details'],
        );
      }
      if (result.containsKey('data') &&
          (result.length == 1 ||
              (result.length == 2 && result.containsKey('ok')))) {
        return result['data'] as T;
      }
    }

    return result as T;
  }

  /// Sends an HTTP GET request to [path].
  Future<dynamic> get(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
  }) {
    return request(
      'GET',
      path,
      queryParameters: queryParameters,
      headers: headers,
    );
  }

  /// Sends an HTTP POST request to [path].
  Future<dynamic> post(
    String path, {
    Object? body,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
  }) {
    return request(
      'POST',
      path,
      body: body,
      queryParameters: queryParameters,
      headers: headers,
    );
  }

  /// Sends an HTTP request with retry, timeout, and 401 refresh handling.
  Future<dynamic> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
  }) async {
    final uri = resolveUri(path, queryParameters);
    var authRetried = false;

    for (var attempt = 0; attempt <= config.maxRetries; attempt++) {
      try {
        final response = await _sendOnce(
          method: method,
          uri: uri,
          body: body,
          headers: headers,
        );

        if (response.statusCode == HttpStatus.unauthorized &&
            !authRetried &&
            config.onUnauthorized != null) {
          authRetried = true;
          final refreshed = await _refreshToken();
          if (refreshed != null && refreshed.isNotEmpty) {
            _token = refreshed;
            // Retry immediately without consuming a transient retry slot.
            attempt -= 1;
            continue;
          }
        }

        if (_isRetryableStatus(response.statusCode) &&
            attempt < config.maxRetries) {
          await Future<void>.delayed(_backoffDelay(attempt));
          continue;
        }

        return _decodeResponse(response);
      } on DjongException {
        rethrow;
      } on TimeoutException catch (error) {
        if (attempt >= config.maxRetries) {
          throw DjongException(
            'Request timed out after ${config.timeout.inMilliseconds}ms',
            code: 'TIMEOUT',
            details: error,
          );
        }
        await Future<void>.delayed(_backoffDelay(attempt));
      } on SocketException catch (error) {
        if (attempt >= config.maxRetries) {
          throw DjongException(
            'Network error: ${error.message}',
            code: 'NETWORK_ERROR',
            details: error,
          );
        }
        await Future<void>.delayed(_backoffDelay(attempt));
      } on HttpException catch (error) {
        if (attempt >= config.maxRetries) {
          throw DjongException(
            'HTTP transport error: ${error.message}',
            code: 'HTTP_ERROR',
            details: error,
          );
        }
        await Future<void>.delayed(_backoffDelay(attempt));
      }
    }

    throw const DjongException('Request failed after retries', code: 'RETRY');
  }

  /// Refreshes the Bearer token via [DjongConfig.onUnauthorized], deduplicating concurrent refresh calls.
  Future<String?> _refreshToken() async {
    final existing = _refreshInFlight;
    if (existing != null) {
      return existing;
    }
    final hook = config.onUnauthorized;
    if (hook == null) {
      return null;
    }
    final future = hook();
    _refreshInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
      }
    }
  }

  /// Sends a single HTTP request to [uri] with configured headers, body encoding, and timeout.
  Future<_RawHttpResponse> _sendOnce({
    required String method,
    required Uri uri,
    Object? body,
    Map<String, String>? headers,
  }) async {
    final req = await _httpClient.openUrl(method, uri).timeout(config.timeout);

    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    for (final entry in config.defaultHeaders.entries) {
      validateHeader(entry.key, entry.value);
      req.headers.set(entry.key, entry.value);
    }
    if (_token != null) {
      final authValue = 'Bearer $_token';
      validateHeader(HttpHeaders.authorizationHeader, authValue);
      req.headers.set(HttpHeaders.authorizationHeader, authValue);
    }
    if (headers != null) {
      for (final entry in headers.entries) {
        validateHeader(entry.key, entry.value);
        req.headers.set(entry.key, entry.value);
      }
    }

    if (body != null) {
      if (body is String) {
        req.headers.contentType ??= ContentType.text;
        req.write(body);
      } else if (body is List<int>) {
        req.headers.contentType ??= ContentType.binary;
        req.add(body);
      } else {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
    }

    final res = await req.close().timeout(config.timeout);
    final rawBody = await res.transform(utf8.decoder).join().timeout(
          config.timeout,
        );
    return _RawHttpResponse(
      statusCode: res.statusCode,
      body: rawBody,
      contentType: res.headers.contentType?.mimeType,
    );
  }

  /// Decodes [response] as JSON when applicable and throws [DjongException] for non-2xx status codes.
  dynamic _decodeResponse(_RawHttpResponse response) {
    dynamic parsed;
    if (response.body.isNotEmpty) {
      final trimmed = response.body.trim();
      final looksJson = response.contentType == 'application/json' ||
          trimmed.startsWith('{') ||
          trimmed.startsWith('[');
      if (looksJson) {
        try {
          parsed = jsonDecode(response.body);
        } on FormatException {
          parsed = response.body;
        }
      } else {
        parsed = response.body;
      }
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      String message = 'Request failed with status ${response.statusCode}';
      String? code;
      Object? details;

      if (parsed is Map<String, dynamic>) {
        if (parsed['error'] != null) {
          message = parsed['error'].toString();
        } else if (parsed['message'] != null) {
          message = parsed['message'].toString();
        }
        code = parsed['code']?.toString();
        details = parsed['details'];
      } else if (parsed is String && parsed.isNotEmpty) {
        message = parsed;
      }

      throw DjongException(
        message,
        statusCode: response.statusCode,
        code: code,
        details: details,
      );
    }

    return parsed;
  }

  /// Returns `true` if [statusCode] represents a transient HTTP error eligible for retry.
  bool _isRetryableStatus(int statusCode) {
    return statusCode == HttpStatus.tooManyRequests ||
        (statusCode >= 500 && statusCode < 600);
  }

  /// Computes the exponential backoff delay for retry [attempt].
  Duration _backoffDelay(int attempt) {
    final multiplier = math.pow(2, attempt).toInt();
    return Duration(
      milliseconds: config.initialRetryDelay.inMilliseconds * multiplier,
    );
  }

  /// Closes the underlying [HttpClient] if owned by this instance.
  void close({bool force = false}) {
    if (_ownsHttpClient) {
      _httpClient.close(force: force);
    }
  }
}

/// Internal container for a completed raw HTTP response.
class _RawHttpResponse {
  final int statusCode;
  final String body;
  final String? contentType;

  /// Creates a [_RawHttpResponse] with [statusCode], [body], and optional [contentType].
  const _RawHttpResponse({
    required this.statusCode,
    required this.body,
    this.contentType,
  });
}
