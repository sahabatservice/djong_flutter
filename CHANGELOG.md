# Changelog

## 0.1.1

- Added complete Dartdoc comments across all public classes, constructors, getters, and methods.
- Hardened HTTP, SSE, and WebSocket header validation to reject CR/LF/NUL injection (`DjongClient.validateHeader`).
- Hardened RPC action name validation and Bearer token redaction in `DjongException.toString()`.
- Updated `example/main.dart` to use `package:flutter/widgets.dart` for zero deprecation warnings on Flutter 3.47+.

## 0.1.0

- Initial release of `djong_flutter` with zero external runtime dependencies.
- Added `DjongClient`, `DjongConfig`, and `DjongException` for Zero-API RPC (`POST /__djong/rpc/<action>`), HTTP `get`/`post`, Bearer JWT auth with `onUnauthorized` refresh hook, timeouts, and exponential backoff retries.
- Added `DjongSignal`, `DjongComputed`, `DjongAsyncState`, and `DjongBuilder` reactive primitives built on Flutter's `ChangeNotifier` and `ValueListenable`.
- Added `DjongLiveStream` native Server-Sent Events (SSE) client for `/__djong/live` with `Last-Event-ID` resume and auto-reconnect.
- Added `DjongSocket` native `dart:io` WebSocket wrapper with heartbeat ping, JSON helpers, and exponential-backoff auto-reconnect.
- Added `DjongOfflineQueue`, `DjongQueueStorage`, and `MemoryQueueStorage` for strict FIFO offline-first RPC mutation queuing.
- Added `DjongAuth` for login, registration, logout, TOTP 2FA verification, and reactive session state.
