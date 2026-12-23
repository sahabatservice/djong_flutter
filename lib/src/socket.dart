import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'client.dart';

/// Connection lifecycle state for [DjongSocket].
enum DjongSocketState {
  disconnected,
  connecting,
  connected,
  reconnecting,
  closed,
}

/// Native `dart:io` WebSocket wrapper with heartbeat ping, JSON helpers, and exponential-backoff reconnect.
class DjongSocket {
  /// Target WebSocket URI (`ws://` or `wss://`).
  final Uri url;

  /// Optional headers sent during the WebSocket upgrade handshake.
  final Map<String, dynamic>? headers;

  /// Optional subprotocols requested during the WebSocket handshake.
  final Iterable<String>? protocols;

  /// Interval for protocol-level ping and optional application heartbeat messages.
  final Duration heartbeatInterval;

  /// Application-level heartbeat payload sent as JSON on each [heartbeatInterval].
  ///
  /// Set to `null` to disable application-level JSON heartbeats while keeping
  /// protocol-level WebSocket ping frames active.
  final Map<String, dynamic>? heartbeatPayload;

  /// Initial delay before attempting reconnection.
  final Duration initialReconnectDelay;

  /// Maximum backoff delay between reconnection attempts.
  final Duration maxReconnectDelay;

  /// Whether to reconnect automatically when disconnected unexpectedly.
  final bool autoReconnect;

  final StreamController<dynamic> _messagesController =
      StreamController<dynamic>.broadcast();
  final StreamController<Map<String, dynamic>> _jsonMessagesController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<DjongSocketState> _stateController =
      StreamController<DjongSocketState>.broadcast();

  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;

  DjongSocketState _state = DjongSocketState.disconnected;
  int _reconnectAttempts = 0;
  bool _manualDisconnect = false;
  bool _disposed = false;

  /// Creates a [DjongSocket] targeting [url] with optional heartbeat and reconnect settings.
  DjongSocket(
    this.url, {
    this.headers,
    this.protocols,
    this.heartbeatInterval = const Duration(seconds: 30),
    this.heartbeatPayload = const <String, dynamic>{'type': 'ping'},
    this.initialReconnectDelay = const Duration(milliseconds: 500),
    this.maxReconnectDelay = const Duration(seconds: 30),
    this.autoReconnect = true,
  });

  /// Creates a [DjongSocket] derived from a [DjongClient] base URL and Bearer token.
  factory DjongSocket.fromClient(
    DjongClient client, {
    String path = '/__djong/ws',
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic>? headers,
    Iterable<String>? protocols,
    Duration heartbeatInterval = const Duration(seconds: 30),
    Map<String, dynamic>? heartbeatPayload = const <String, dynamic>{
      'type': 'ping',
    },
    Duration initialReconnectDelay = const Duration(milliseconds: 500),
    Duration maxReconnectDelay = const Duration(seconds: 30),
    bool autoReconnect = true,
  }) {
    final httpUri = client.resolveUri(path, queryParameters);
    final wsScheme = httpUri.scheme == 'https' ? 'wss' : 'ws';
    final wsUri = httpUri.replace(scheme: wsScheme);

    final mergedHeaders = <String, dynamic>{
      ...client.config.defaultHeaders,
      if (client.token != null)
        HttpHeaders.authorizationHeader: 'Bearer ${client.token}',
      if (headers != null) ...headers,
    };
    for (final entry in mergedHeaders.entries) {
      DjongClient.validateHeader(entry.key, entry.value.toString());
    }

    return DjongSocket(
      wsUri,
      headers: mergedHeaders.isEmpty ? null : mergedHeaders,
      protocols: protocols,
      heartbeatInterval: heartbeatInterval,
      heartbeatPayload: heartbeatPayload,
      initialReconnectDelay: initialReconnectDelay,
      maxReconnectDelay: maxReconnectDelay,
      autoReconnect: autoReconnect,
    );
  }

  /// Broadcast stream of raw incoming WebSocket frames.
  Stream<dynamic> get messages => _messagesController.stream;

  /// Broadcast stream of incoming JSON object messages.
  Stream<Map<String, dynamic>> get jsonMessages =>
      _jsonMessagesController.stream;

  /// Broadcast stream of connection state transitions.
  Stream<DjongSocketState> get states => _stateController.stream;

  /// Current connection state.
  DjongSocketState get state => _state;

  /// True when the socket is open and connected.
  bool get isConnected =>
      _state == DjongSocketState.connected &&
      _socket != null &&
      _socket!.readyState == WebSocket.open;

  /// Establishes the WebSocket connection.
  Future<void> connect() async {
    if (_disposed) {
      throw StateError('DjongSocket has been disposed.');
    }
    if (_state == DjongSocketState.connecting ||
        _state == DjongSocketState.connected) {
      return;
    }

    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _openConnection(isReconnect: false);
  }

  /// Sends raw text or binary [data] over the active WebSocket.
  void send(Object data) {
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) {
      throw StateError('Cannot send data while DjongSocket is not connected.');
    }
    socket.add(data);
  }

  /// Encodes [payload] as JSON and sends it over the active WebSocket.
  void sendJson(Map<String, dynamic> payload) {
    send(jsonEncode(payload));
  }

  /// Closes the WebSocket connection without disposing stream controllers.
  Future<void> disconnect([int? code, String? reason]) async {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeTransport(code, reason);
    if (!_disposed) {
      _setState(DjongSocketState.disconnected);
    }
  }

  /// Permanently closes the socket and releases all resources.
  Future<void> dispose([int? code, String? reason]) async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeTransport(code, reason);
    _setState(DjongSocketState.closed);
    await _messagesController.close();
    await _jsonMessagesController.close();
    await _stateController.close();
  }

  /// Connects the underlying [WebSocket], starts heartbeats, and begins listening for incoming frames.
  Future<void> _openConnection({required bool isReconnect}) async {
    if (_disposed || _manualDisconnect) {
      return;
    }

    _setState(
      isReconnect ? DjongSocketState.reconnecting : DjongSocketState.connecting,
    );

    try {
      final socket = await WebSocket.connect(
        url.toString(),
        headers: headers,
        protocols: protocols,
      );
      socket.pingInterval = heartbeatInterval;
      _socket = socket;
      _reconnectAttempts = 0;
      _setState(DjongSocketState.connected);
      _startHeartbeat();

      _subscription = socket.listen(
        _handleMessage,
        onError: (Object error) {
          if (!_messagesController.isClosed) {
            _messagesController.addError(error);
          }
        },
        onDone: () {
          unawaited(_handleDisconnect());
        },
        cancelOnError: false,
      );
    } catch (error) {
      await _closeTransport();
      if (_disposed || _manualDisconnect) {
        return;
      }
      if (autoReconnect) {
        _scheduleReconnect();
      } else {
        _setState(DjongSocketState.disconnected);
        if (!_messagesController.isClosed) {
          _messagesController.addError(error);
        }
      }
    }
  }

  /// Emits incoming frame [data] to [messages] and, when valid JSON object text, to [jsonMessages].
  void _handleMessage(dynamic data) {
    if (!_messagesController.isClosed) {
      _messagesController.add(data);
    }
    if (data is String && !_jsonMessagesController.isClosed) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map<String, dynamic>) {
          _jsonMessagesController.add(decoded);
        }
      } on FormatException {
        // Non-JSON text frame; ignore in jsonMessages stream.
      }
    }
  }

  /// Cleans up the closed transport and triggers auto-reconnect when enabled.
  Future<void> _handleDisconnect() async {
    await _closeTransport();
    if (_disposed || _manualDisconnect) {
      return;
    }
    if (autoReconnect) {
      _scheduleReconnect();
    } else {
      _setState(DjongSocketState.disconnected);
    }
  }

  /// Starts the periodic application-level JSON heartbeat timer if [heartbeatPayload] is configured.
  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    final payload = heartbeatPayload;
    if (payload == null) {
      return;
    }
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (isConnected) {
        try {
          sendJson(payload);
        } catch (_) {
          // Disconnect handler will manage recovery.
        }
      }
    });
  }

  /// Schedules a reconnect attempt using exponential backoff bounded by [maxReconnectDelay].
  void _scheduleReconnect() {
    if (_disposed || _manualDisconnect) {
      return;
    }
    _setState(DjongSocketState.reconnecting);
    final baseMs = initialReconnectDelay.inMilliseconds;
    final multiplier = math.pow(2, math.min(_reconnectAttempts, 10)).toInt();
    final delayMs =
        math.min(baseMs * multiplier, maxReconnectDelay.inMilliseconds);
    _reconnectAttempts += 1;

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      unawaited(_openConnection(isReconnect: true));
    });
  }

  /// Stops heartbeats, cancels the socket subscription, and closes the underlying [WebSocket].
  Future<void> _closeTransport([int? code, String? reason]) async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;

    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      await sub.cancel();
    }

    final socket = _socket;
    _socket = null;
    if (socket != null && socket.readyState != WebSocket.closed) {
      try {
        await socket.close(code, reason);
      } catch (_) {
        // Ignore close errors on already-broken sockets.
      }
    }
  }

  /// Transitions the socket state to [next] and emits it to [states] listeners.
  void _setState(DjongSocketState next) {
    if (_state == next) {
      return;
    }
    _state = next;
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
  }
}
