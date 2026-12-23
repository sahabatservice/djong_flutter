# djong_flutter

[![pub.dev](https://img.shields.io/pub/v/djong_flutter?style=flat-square&color=0175C2)](https://pub.dev/packages/djong_flutter)

[English](README.md)

Klien Flutter dan Dart tanpa dependensi eksternal untuk aplikasi full-stack Djong. Dibangun sepenuhnya menggunakan `dart:io`, `dart:convert`, `dart:async`, `dart:math`, serta pustaka bawaan Flutter (`foundation` dan `widgets`).

## Fitur

- **Tanpa Dependensi Eksternal**: Hanya bergantung pada Flutter SDK (`sdk: flutter`).
- **Klien Zero-API RPC (`DjongClient`)**: Memanggil `POST /__djong/rpc/<action>`, mendukung HTTP `get`/`post`, token Bearer JWT, hook pembaruan token `onUnauthorized`, batas waktu (timeout), dan percobaan ulang dengan exponential backoff.
- **Sinyal Reaktif (`DjongSignal`, `DjongComputed`, `DjongAsyncState`, `DjongBuilder`)**: Primitif state reaktif ringan berbasis `ChangeNotifier` dan `ValueListenable`.
- **Stream Langsung SSE Native (`DjongLiveStream`)**: Klien Server-Sent Events untuk `/__djong/live` dengan resume `Last-Event-ID` dan rekoneksi otomatis.
- **Wrapper WebSocket Native (`DjongSocket`)**: Klien WebSocket `dart:io` dengan heartbeat ping, helper JSON, dan rekoneksi otomatis exponential backoff.
- **Antrean Mutasi Offline (`DjongOfflineQueue`)**: Antrean mutasi RPC berbasis FIFO ketat dengan antarmuka penyimpanan `DjongQueueStorage` (`MemoryQueueStorage` tersedia bawaan).
- **Manajemen Autentikasi (`DjongAuth`)**: Login, registrasi, logout, verifikasi 2FA TOTP, dan state sesi reaktif.

## Instalasi

Instal dari [pub.dev](https://pub.dev/packages/djong_flutter):

```bash
flutter pub add djong_flutter
```

Atau tambahkan `djong_flutter` ke dalam `pubspec.yaml`:

```yaml
dependencies:
  djong_flutter: ^0.1.0
```

## Penggunaan Singkat

### 1. Klien dan Zero-API RPC

```dart
import 'package:djong_flutter/djong_flutter.dart';

final client = DjongClient(
  DjongConfig(
    baseUrl: 'https://api.example.com',
    timeout: const Duration(seconds: 15),
    maxRetries: 2,
    onUnauthorized: () async {
      return await refreshAccessToken();
    },
  ),
);

final result = await client.call<Map<String, dynamic>>(
  'orders.create',
  {'itemId': 'sku-100', 'quantity': 2},
);
```

### 2. Sinyal Reaktif dan `DjongBuilder`

```dart
final count = DjongSignal<int>(0);
final doubled = DjongComputed<int>([count], () => count.value * 2);

DjongBuilder<int>(
  signal: doubled,
  builder: (context, value, _) => Text('Hasil: $value'),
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
  print('Pesan diterima: $message');
});
await socket.connect();
socket.sendJson({'type': 'subscribe', 'channel': 'orders'});
```

### 5. Antrean Offline (`DjongOfflineQueue`)

```dart
final queue = DjongOfflineQueue(client);
await queue.enqueue('notes.save', {'id': 'n1', 'text': 'Draf'});

// Kirim ulang berurutan (FIFO) saat koneksi kembali tersedia.
final report = await queue.flush();
print('Berhasil: ${report.succeeded}, tersisa: ${report.remaining}');
```

### 6. Autentikasi (`DjongAuth`)

```dart
final auth = DjongAuth(client);
final res = await auth.login(email: 'dev@example.com', password: 'secret');

if (res['requiresTotp'] == true) {
  await auth.verifyTotp(
    code: '123456',
    challengeToken: res['challengeToken'] as String,
  );
}

print('Terautentikasi: ${auth.isAuthenticated}');
```

## Lisensi

Lisensi MIT. Lihat [LICENSE](LICENSE) untuk detail lengkap.
