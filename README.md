# djong_flutter

[![pub.dev](https://img.shields.io/pub/v/djong_flutter?style=flat-square&color=0175C2)](https://pub.dev/packages/djong_flutter)

[Bahasa Indonesia](README.id.md)

Zero-dependency Flutter and Dart client for Djong full-stack applications. Built exclusively on `dart:io`, `dart:convert`, `dart:async`, `dart:math`, and Flutter's built-in `foundation` and `widgets` libraries.

## Features

- **Zero External Dependencies**: Only depends on the Flutter SDK (`sdk: flutter`).
- **Zero-API RPC Client (`DjongClient`)**: Invokes `POST /__djong/rpc/<action>`, supports standard `get`/`post` requests, Bearer JWT tokens, `onUnauthorized` token refresh hook, timeouts, and exponential backoff retries.
- **Reactive Signals (`DjongSignal`, `DjongComputed`, `DjongAsyncState`, `DjongBuilder`)**: Lightweight reactive state primitives built on `ChangeNotifier` and `ValueListenable`.
- **Native SSE Live Stream (`DjongLiveStream`)**: Server-Sent Events client for `/__djong/live` with `Last-Event-ID` resume and exponential-backoff auto-reconnect.
- **Native WebSocket Wrapper (`DjongSocket`)**: `dart:io` WebSocket client with protocol/JSON heartbeats, typed JSON message streams, and auto-reconnect.
- **Offline-First RPC Queue (`DjongOfflineQueue`)**: Strict FIFO mutation queue with pluggable `DjongQueueStorage` (`MemoryQueueStorage` included).
- **Authentication Helper (`DjongAuth`)**: Login, registration, logout, TOTP 2FA verification, and reactive session state.

## Installation

Install from [pub.dev](https://pub.dev/packages/djong_flutter):

```bash
flutter pub add djong_flutter
```

Or add `djong_flutter` to your `pubspec.yaml`:

```yaml
dependencies:
  djong_flutter: ^0.1.0
```

## Quick Start

### 1. Client and Zero-API RPC

```dart
import 'package:djong_flutter/djong_flutter.dart';

final client = DjongClient(
  DjongConfig(
    baseUrl: 'https://api.example.com',
    timeout: const Duration(seconds: 15),
    maxRetries: 2,
    onUnauthorized: () async {
      // Return a refreshed Bearer token or null.
      return await refreshAccessToken();
    },
  ),
);

final result = await client.call<Map<String, dynamic>>(
  'orders.create',
  {'itemId': 'sku-100', 'quantity': 2},
);
```

### 2. Reactive Signals and `DjongBuilder`

```dart
final count = DjongSignal<int>(0);
final doubled = DjongComputed<int>([count], () => count.value * 2);

DjongBuilder<int>(
  signal: doubled,
  builder: (context, value, _) => Text('Doubled: $value'),
);
```

### 3. Server-Sent Events (`DjongLiveStream`)

```dart
final live = DjongLiveStream(client, path: '/__djong/live');
live.events.listen((event) {
  print('Event ${event.event} (id=${event.id}): ${event.data}');
});
await live.connect();
```

### 4. WebSocket (`DjongSocket`)

```dart
final socket = DjongSocket.fromClient(client, path: '/__djong/ws');
socket.jsonMessages.listen((message) {
  print('Received: $message');
});
await socket.connect();
socket.sendJson({'type': 'subscribe', 'channel': 'orders'});
```

### 5. Offline Mutation Queue (`DjongOfflineQueue`)

```dart
final queue = DjongOfflineQueue(client);
await queue.enqueue('notes.save', {'id': 'n1', 'text': 'Draft'});

// Flush sequentially in FIFO order once connectivity is restored.
final report = await queue.flush();
print('Flushed: ${report.succeeded}, remaining: ${report.remaining}');
```

### 6. Authentication (`DjongAuth`)

```dart
final auth = DjongAuth(client);
final res = await auth.login(email: 'dev@example.com', password: 'secret');

if (res['requiresTotp'] == true) {
  await auth.verifyTotp(
    code: '123456',
    challengeToken: res['challengeToken'] as String,
  );
}

print('Authenticated: ${auth.isAuthenticated}');
```

## License

MIT License. See [LICENSE](LICENSE) for details.
