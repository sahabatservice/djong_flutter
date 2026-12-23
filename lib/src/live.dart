import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'client.dart';

/// Connection lifecycle state for [DjongLiveStream].
enum DjongLiveConnectionState {
  disconnected,
  connecting,
  connected,
  reconnecting,
  closed,
}

/// A single Server-Sent Event received from a Djong live endpoint.
class DjongLiveEvent {
  /// Event type (`message` when omitted by the server).
  final String event;

  /// Raw UTF-8 payload string.
  final String data;

  /// Optional server-assigned event identifier used for resume via `Last-Event-ID`.
  final String? id;

  /// Optional server-suggested reconnect delay in milliseconds.
  final int? retry;

  /// Creates a [DjongLiveEvent] with the given [data] and optional SSE metadata.
  const DjongLiveEvent({
    this.event = 'message',
    required this.data,
    this.id,
    this.retry,
  });

  /// Decodes [data] as JSON.
  dynamic decodeJson() => jsonDecode(data);

  /// Decodes [data] as JSON and returns `null` if decoding fails.
  dynamic tryDecodeJson() {
    try {
      return jsonDecode(data);
    } on FormatException {
      return null;
    }
  }

  /// Returns a string representation of this Server-Sent Event.
  @override
  String toString() => 'DjongLiveEvent(event: $event, id: $id, data: $data)';
}

/// Native Server-Sent Events (SSE) client for `/__djong/live` with `Last-Event-ID` resume and auto-reconnect.
class DjongLiveStream {
  /// Underlying [DjongClient] used for URL resolution, headers, and auth token.
  final DjongClient client;

  /// Endpoint path (defaults to `/__djong/live`).
  final String path;

  /// Optional query parameters appended to the SSE endpoint URL.
  final Map<String, dynamic>? queryParameters;

  /// Additional request headers sent on each SSE connection.
  final Map<String, String>? headers;

  /// Initial reconnect delay when the stream disconnects unexpectedly.
  final Duration reconnectDelay;

  /// Maximum backoff delay between reconnect attempts.
  final Duration maxReconnectDelay;

  /// Whether to reconnect automatically after unexpected disconnects.
  final bool autoReconnect;

  final StreamController<DjongLiveEvent> _eventsController =
      StreamController<DjongLiveEvent>.broadcast();
  final StreamController<DjongLiveConnectionState> _stateController =
      StreamController<DjongLiveConnectionState>.broadcast();

  HttpClient? _httpClient;
  StreamSubscription<String>? _lineSubscription;
  Timer? _reconnectTimer;

  DjongLiveConnectionState _state = DjongLiveConnectionState.disconnected;
  String? _lastEventId;
  Duration _serverRetryDelay;
  int _reconnectAttempts = 0;
  bool _manualDisconnect = false;
  bool _disposed = false;

  /// Creates a [DjongLiveStream] bound to [client] for consuming Server-Sent Events.
  DjongLiveStream(
    this.client, {
    this.path = '/__djong/live',
    this.queryParameters,
    this.headers,
    this.reconnectDelay = const Duration(seconds: 1),
    this.maxReconnectDelay = const Duration(seconds: 30),
    this.autoReconnect = true,
    String? initialLastEventId,
  })  : _lastEventId = initialLastEventId,
        _serverRetryDelay = reconnectDelay;

  /// Broadcast stream of parsed [DjongLiveEvent] messages.
  Stream<DjongLiveEvent> get events => _eventsController.stream;

  /// Broadcast stream of connection state transitions.
  Stream<DjongLiveConnectionState> get states => _stateController.stream;

  /// Current connection state.
  DjongLiveConnectionState get state => _state;

  /// Most recent event ID received from the server.
  String? get lastEventId => _lastEventId;

  /// Opens the SSE connection.
  Future<void> connect() async {
    if (_disposed) {
      throw StateError('DjongLiveStream has been disposed.');
    }
    if (_state == DjongLiveConnectionState.connecting ||
        _state == DjongLiveConnectionState.connected) {
      return;
    }

    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _openConnection(isReconnect: false);
  }

  /// Closes the active SSE connection without disposing stream controllers.
  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeTransport();
    if (!_disposed) {
      _setState(DjongLiveConnectionState.disconnected);
    }
  }

  /// Permanently closes the stream and releases all resources.
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeTransport();
    _setState(DjongLiveConnectionState.closed);
    await _eventsController.close();
    await _stateController.close();
  }

  /// Parses an SSE line stream into [DjongLiveEvent] objects.
  static Stream<DjongLiveEvent> parseLines(Stream<String> lines) async* {
    String? eventType;
    String? eventId;
    int? retryMs;
    final dataLines = <String>[];

    await for (final rawLine in lines) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;

      if (line.isEmpty) {
        if (dataLines.isNotEmpty || eventType != null || eventId != null) {
          yield DjongLiveEvent(
            event: (eventType == null || eventType.isEmpty)
                ? 'message'
                : eventType,
            data: dataLines.join('\n'),
            id: eventId,
            retry: retryMs,
          );
        }
        eventType = null;
        eventId = null;
        retryMs = null;
        dataLines.clear();
        continue;
      }

      if (line.startsWith(':')) {
        // SSE comment / keep-alive line.
        continue;
      }

      final colonIndex = line.indexOf(':');
      final String field;
      final String value;
      if (colonIndex == -1) {
        field = line;
        value = '';
      } else {
        field = line.substring(0, colonIndex);
        final rawValue = line.substring(colonIndex + 1);
        value = rawValue.startsWith(' ') ? rawValue.substring(1) : rawValue;
      }

      switch (field) {
        case 'event':
          eventType = value;
          break;
        case 'data':
          dataLines.add(value);
          break;
        case 'id':
          if (!value.contains('\u0000')) {
            eventId = value;
          }
          break;
        case 'retry':
          final parsed = int.tryParse(value);
          if (parsed != null && parsed >= 0) {
            retryMs = parsed;
          }
          break;
      }
    }

    if (dataLines.isNotEmpty) {
      yield DjongLiveEvent(
        event:
            (eventType == null || eventType.isEmpty) ? 'message' : eventType,
        data: dataLines.join('\n'),
        id: eventId,
        retry: retryMs,
      );
    }
  }

  /// Opens an HTTP SSE connection and begins streaming parsed events.
  Future<void> _openConnection({required bool isReconnect}) async {
    if (_disposed || _manualDisconnect) {
      return;
    }

    _setState(
      isReconnect
          ? DjongLiveConnectionState.reconnecting
          : DjongLiveConnectionState.connecting,
    );

    final uri = client.resolveUri(path, queryParameters);
    final httpClient = HttpClient()..connectionTimeout = client.config.timeout;
    _httpClient = httpClient;

    try {
      final request = await httpClient.getUrl(uri).timeout(client.config.timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');

      for (final entry in client.config.defaultHeaders.entries) {
        DjongClient.validateHeader(entry.key, entry.value);
        request.headers.set(entry.key, entry.value);
      }
      if (client.token != null) {
        final authValue = 'Bearer ${client.token}';
        DjongClient.validateHeader(HttpHeaders.authorizationHeader, authValue);
        request.headers.set(HttpHeaders.authorizationHeader, authValue);
      }
      if (_lastEventId != null && _lastEventId!.isNotEmpty) {
        DjongClient.validateHeader('Last-Event-ID', _lastEventId!);
        request.headers.set('Last-Event-ID', _lastEventId!);
      }
      if (headers != null) {
        for (final entry in headers!.entries) {
          DjongClient.validateHeader(entry.key, entry.value);
          request.headers.set(entry.key, entry.value);
        }
      }

      final response = await request.close().timeout(client.config.timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        throw DjongException(
          'SSE connection failed with status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }

      _reconnectAttempts = 0;
      _setState(DjongLiveConnectionState.connected);

      final lineController = StreamController<String>();
      _lineSubscription = response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
        lineController.add,
        onError: (Object error, StackTrace stackTrace) {
          if (!lineController.isClosed) {
            lineController.addError(error, stackTrace);
          }
        },
        onDone: () {
          if (!lineController.isClosed) {
            lineController.close();
          }
        },
        cancelOnError: true,
      );

      unawaited(_consumeParsedEvents(parseLines(lineController.stream)));
    } catch (error) {
      await _closeTransport();
      if (_disposed || _manualDisconnect) {
        return;
      }
      if (autoReconnect) {
        _scheduleReconnect();
      } else {
        _setState(DjongLiveConnectionState.disconnected);
        if (!_eventsController.isClosed) {
          _eventsController.addError(error);
        }
      }
    }
  }

  /// Consumes parsed events from [stream], updating resume metadata and scheduling reconnects on termination.
  Future<void> _consumeParsedEvents(Stream<DjongLiveEvent> stream) async {
    try {
      await for (final event in stream) {
        if (event.id != null) {
          _lastEventId = event.id;
        }
        if (event.retry != null) {
          _serverRetryDelay = Duration(milliseconds: event.retry!);
        }
        if (!_eventsController.isClosed) {
          _eventsController.add(event);
        }
      }
    } catch (_) {
      // Transport error handled via reconnect below.
    } finally {
      await _closeTransport();
      if (!_disposed && !_manualDisconnect) {
        if (autoReconnect) {
          _scheduleReconnect();
        } else {
          _setState(DjongLiveConnectionState.disconnected);
        }
      }
    }
  }

  /// Schedules an automatic reconnect attempt using exponential backoff.
  void _scheduleReconnect() {
    if (_disposed || _manualDisconnect) {
      return;
    }
    _setState(DjongLiveConnectionState.reconnecting);
    final baseMs = _serverRetryDelay.inMilliseconds;
    final multiplier = math.pow(2, math.min(_reconnectAttempts, 10)).toInt();
    final delayMs = math.min(baseMs * multiplier, maxReconnectDelay.inMilliseconds);
    _reconnectAttempts += 1;

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      unawaited(_openConnection(isReconnect: true));
    });
  }

  /// Cancels the active line subscription and closes the underlying HTTP client.
  Future<void> _closeTransport() async {
    final sub = _lineSubscription;
    _lineSubscription = null;
    if (sub != null) {
      await sub.cancel();
    }
    final client = _httpClient;
    _httpClient = null;
    client?.close(force: true);
  }

  /// Transitions the connection state to [next] and emits it to [states] listeners.
  void _setState(DjongLiveConnectionState next) {
    if (_state == next) {
      return;
    }
    _state = next;
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
  }
}
