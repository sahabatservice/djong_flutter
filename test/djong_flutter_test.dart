import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:djong_flutter/djong_flutter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Signals', () {
    test('DjongSignal notifies only on value change and supports update', () {
      final count = DjongSignal<int>(0);
      var notifications = 0;
      count.addListener(() => notifications += 1);

      count.value = 0;
      expect(notifications, 0);

      count.value = 1;
      expect(count.value, 1);
      expect(notifications, 1);

      count.update((current) => current + 4);
      expect(count.value, 5);
      expect(notifications, 2);

      count.dispose();
    });

    test('DjongComputed recalculates from dependencies and cleans up on dispose',
        () {
      final first = DjongSignal<int>(2);
      final second = DjongSignal<int>(3);
      final sum = DjongComputed<int>(
        [first, second],
        () => first.value + second.value,
      );

      expect(sum.value, 5);

      var notifications = 0;
      sum.addListener(() => notifications += 1);

      first.value = 10;
      expect(sum.value, 13);
      expect(notifications, 1);

      sum.dispose();
      second.value = 20;
      expect(notifications, 1);

      first.dispose();
      second.dispose();
    });

    test('DjongAsyncState pattern matches loading, data, and error', () {
      const loading = DjongAsyncState<String>.loading();
      const ready = DjongAsyncState<String>.data('ok');
      final failed = DjongAsyncState<String>.error(StateError('boom'));

      expect(
        loading.when(
          loading: () => 'loading',
          data: (v) => v,
          error: (e, _) => 'err',
        ),
        'loading',
      );
      expect(
        ready.when(
          loading: () => 'loading',
          data: (v) => v,
          error: (e, _) => 'err',
        ),
        'ok',
      );
      expect(
        failed.when(
          loading: () => 'loading',
          data: (v) => v,
          error: (e, _) => 'err',
        ),
        'err',
      );
    });

    testWidgets('DjongBuilder rebuilds when signal changes', (tester) async {
      final counter = DjongSignal<int>(0);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: DjongBuilder<int>(
            signal: counter,
            builder: (context, value, _) => Text('Count: $value'),
          ),
        ),
      );

      expect(find.text('Count: 0'), findsOneWidget);

      counter.value = 7;
      await tester.pump();
      expect(find.text('Count: 7'), findsOneWidget);

      counter.dispose();
    });
  });

  group('DjongClient', () {
    late HttpServer server;
    late String baseUrl;
    var failAttempts = 0;

    setUp(() async {
      HttpOverrides.global = null;
      failAttempts = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';

      server.listen((HttpRequest req) async {
        final path = req.uri.path;
        final bodyText = await utf8.decoder.bind(req).join();
        final authHeader = req.headers.value(HttpHeaders.authorizationHeader);

        if (path == '/__djong/rpc/math.add') {
          final input = jsonDecode(bodyText) as Map<String, dynamic>;
          final a = (input['a'] as num).toInt();
          final b = (input['b'] as num).toInt();
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'ok': true, 'data': a + b}));
          await req.response.close();
          return;
        }

        if (path == '/__djong/rpc/protected.secret') {
          if (authHeader != 'Bearer fresh-token') {
            req.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'error': 'Unauthorized'}));
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'data': {'secret': 'ok'}}));
          await req.response.close();
          return;
        }

        if (path == '/flaky') {
          failAttempts += 1;
          if (failAttempts < 2) {
            req.response
              ..statusCode = HttpStatus.serviceUnavailable
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'error': 'Temporary outage'}));
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'status': 'recovered'}));
          await req.response.close();
          return;
        }

        req.response
          ..statusCode = HttpStatus.notFound
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'Not Found'}));
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('calls Zero-API RPC endpoint and unwraps data', () async {
      final client = DjongClient(DjongConfig(baseUrl: baseUrl));
      final sum = await client.call<int>('math.add', {'a': 12, 'b': 30});
      expect(sum, 42);
      client.close();
    });

    test('invokes onUnauthorized refresh hook and retries request', () async {
      var refreshCalls = 0;
      final client = DjongClient(
        DjongConfig(
          baseUrl: baseUrl,
          onUnauthorized: () async {
            refreshCalls += 1;
            return 'fresh-token';
          },
        ),
        initialToken: 'expired-token',
      );

      final result = await client.call<Map<String, dynamic>>('protected.secret');
      expect(result['secret'], 'ok');
      expect(refreshCalls, 1);
      expect(client.token, 'fresh-token');
      client.close();
    });

    test('retries transient 5xx failures with exponential backoff', () async {
      final client = DjongClient(
        DjongConfig(
          baseUrl: baseUrl,
          maxRetries: 2,
          initialRetryDelay: const Duration(milliseconds: 10),
        ),
      );

      final res = await client.get('/flaky') as Map<String, dynamic>;
      expect(res['status'], 'recovered');
      expect(failAttempts, 2);
      client.close();
    });
  });

  group('DjongLiveStream', () {
    test('parses SSE lines with multi-line data, event, id, and retry',
        () async {
      final lines = Stream<String>.fromIterable(<String>[
        ': keep-alive comment',
        'id: evt-1',
        'event: order.created',
        'retry: 1500',
        'data: {"id":1}',
        '',
        'id: evt-2',
        'data: line 1',
        'data: line 2',
        '',
      ]);

      final events = await DjongLiveStream.parseLines(lines).toList();
      expect(events, hasLength(2));

      expect(events[0].id, 'evt-1');
      expect(events[0].event, 'order.created');
      expect(events[0].retry, 1500);
      expect(events[0].decodeJson(), {'id': 1});

      expect(events[1].id, 'evt-2');
      expect(events[1].event, 'message');
      expect(events[1].data, 'line 1\nline 2');
    });

    test('connects to live SSE server and resumes with Last-Event-ID',
        () async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final receivedLastIds = <String?>[];
      var connectionCount = 0;

      server.listen((HttpRequest req) async {
        connectionCount += 1;
        receivedLastIds.add(req.headers.value('Last-Event-ID'));
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
        req.response.bufferOutput = false;

        if (connectionCount == 1) {
          req.response.write('id: 101\nevent: tick\ndata: first\n\n');
          await req.response.flush();
          await req.response.close();
        } else {
          req.response.write('id: 102\nevent: tick\ndata: second\n\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await req.response.close();
        }
      });

      final client = DjongClient(
        DjongConfig(baseUrl: 'http://127.0.0.1:${server.port}'),
      );
      final live = DjongLiveStream(
        client,
        reconnectDelay: const Duration(milliseconds: 25),
      );

      final received = <DjongLiveEvent>[];
      final done = Completer<void>();
      final sub = live.events.listen((event) {
        received.add(event);
        if (received.length == 2 && !done.isCompleted) {
          done.complete();
        }
      });

      await live.connect();
      await done.future.timeout(const Duration(seconds: 5));

      expect(received[0].id, '101');
      expect(received[0].data, 'first');
      expect(received[1].id, '102');
      expect(received[1].data, 'second');
      expect(receivedLastIds.first, isNull);
      expect(receivedLastIds[1], '101');
      expect(live.lastEventId, '102');

      await sub.cancel();
      await live.dispose();
      client.close();
      await server.close(force: true);
    });
  });

  group('DjongSocket', () {
    test('connects, sends JSON, and receives JSON messages', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((dynamic data) {
            final map = jsonDecode(data as String) as Map<String, dynamic>;
            ws.add(jsonEncode({'echo': map['hello']}));
          });
        }
      });

      final client = DjongClient(
        DjongConfig(baseUrl: 'http://127.0.0.1:${server.port}'),
      );
      final socket = DjongSocket.fromClient(
        client,
        autoReconnect: false,
        heartbeatPayload: null,
      );

      final replyFuture = socket.jsonMessages.first;
      await socket.connect();
      expect(socket.isConnected, isTrue);

      socket.sendJson({'hello': 'djong'});
      final reply = await replyFuture.timeout(const Duration(seconds: 3));
      expect(reply['echo'], 'djong');

      await socket.dispose();
      client.close();
      await server.close(force: true);
    });
  });

  group('DjongOfflineQueue', () {
    test('flushes queued mutations in FIFO order and halts on transient failure',
        () async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final executed = <String>[];
      var online = false;

      server.listen((HttpRequest req) async {
        final action = req.uri.pathSegments.last;
        final bodyText = await utf8.decoder.bind(req).join();
        final payload = jsonDecode(bodyText) as Map<String, dynamic>;

        if (!online) {
          req.response
            ..statusCode = HttpStatus.serviceUnavailable
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'error': 'Offline'}));
          await req.response.close();
          return;
        }

        executed.add('$action:${payload['seq']}');
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'ok': true}));
        await req.response.close();
      });

      final client = DjongClient(
        DjongConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          maxRetries: 0,
        ),
      );
      final queue = DjongOfflineQueue(client, maxAttempts: 5);

      await queue.enqueue('todo.create', {'seq': 1});
      await queue.enqueue('todo.create', {'seq': 2});
      await queue.enqueue('todo.update', {'seq': 3});
      expect(queue.pendingCount.value, 3);

      // Flush while server returns 503: should preserve FIFO and keep all 3.
      final offlineResult = await queue.flush();
      expect(offlineResult.succeeded, 0);
      expect(offlineResult.remaining, 3);
      expect(executed, isEmpty);

      // Server comes online: should flush all 3 strictly in FIFO order.
      online = true;
      final onlineResult = await queue.flush();
      expect(onlineResult.succeeded, 3);
      expect(onlineResult.dropped, 0);
      expect(onlineResult.remaining, 0);
      expect(queue.pendingCount.value, 0);
      expect(executed, [
        'todo.create:1',
        'todo.create:2',
        'todo.update:3',
      ]);

      queue.dispose();
      client.close();
      await server.close(force: true);
    });
  });

  group('DjongAuth', () {
    test('handles login with TOTP 2FA verification and logout session flow',
        () async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var loggedOutOnServer = false;

      server.listen((HttpRequest req) async {
        final action = req.uri.pathSegments.last;
        final bodyText = await utf8.decoder.bind(req).join();
        final payload = bodyText.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(bodyText) as Map<String, dynamic>;

        if (action == 'auth.login') {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'requiresTotp': true,
              'challengeToken': 'chg-123',
            }));
          await req.response.close();
          return;
        }

        if (action == 'auth.verifyTotp') {
          expect(payload['code'], '123456');
          expect(payload['challengeToken'], 'chg-123');
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'token': 'jwt-abc',
              'user': {'id': 'u1', 'email': 'dev@example.com'},
            }));
          await req.response.close();
          return;
        }

        if (action == 'auth.logout') {
          loggedOutOnServer = true;
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'ok': true}));
          await req.response.close();
          return;
        }

        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final client = DjongClient(
        DjongConfig(baseUrl: 'http://127.0.0.1:${server.port}'),
      );
      final auth = DjongAuth(client);

      final loginRes = await auth.login(
        email: 'dev@example.com',
        password: 'secret',
      );
      expect(loginRes['requiresTotp'], isTrue);
      expect(auth.isAuthenticated, isFalse);
      expect(auth.session.value, isNull);

      await auth.verifyTotp(
        code: '123456',
        challengeToken: loginRes['challengeToken'] as String,
      );
      expect(auth.isAuthenticated, isTrue);
      expect(client.token, 'jwt-abc');
      expect(auth.session.value?['email'], 'dev@example.com');

      await auth.logout();
      expect(loggedOutOnServer, isTrue);
      expect(auth.isAuthenticated, isFalse);
      expect(auth.session.value, isNull);
      expect(client.token, isNull);

      auth.dispose();
      client.close();
      await server.close(force: true);
    });
  });

  group('Client Security Hardening', () {
    test('rejects CRLF/NUL in tokens, headers, and RPC action names', () async {
      final client = DjongClient(
        const DjongConfig(baseUrl: 'http://127.0.0.1:1', maxRetries: 0),
      );

      expect(
        () => client.setToken('tok\r\nX-Injected: 1'),
        throwsArgumentError,
      );
      expect(
        () => DjongClient.validateHeader('X-Test', 'val\r\nEvil: 1'),
        throwsArgumentError,
      );
      expect(
        () => DjongClient.validateHeader('X-Bad\nName', 'val'),
        throwsArgumentError,
      );
      await expectLater(
        client.call<dynamic>(''),
        throwsArgumentError,
      );
      await expectLater(
        client.call<dynamic>('bad\u0000action'),
        throwsArgumentError,
      );

      client.close();
    });

    test('encodes RPC action path traversal segments safely', () {
      final client = DjongClient(
        const DjongConfig(baseUrl: 'http://127.0.0.1:8080'),
      );
      final encoded = Uri.encodeComponent('../admin/delete');
      final uri = client.resolveUri('/__djong/rpc/$encoded');
      expect(uri.path.startsWith('/__djong/rpc/'), isTrue);
      expect(uri.pathSegments, isNot(contains('admin')));
      client.close();
    });

    test('redacts Bearer tokens in DjongException.toString()', () {
      const exc = DjongException(
        'Upstream rejected Bearer eyJhbGciOiJIUzI1NiJ9.secret.sig',
        statusCode: 401,
        code: 'UNAUTHORIZED',
      );
      final text = exc.toString();
      expect(text, contains('Bearer [REDACTED]'));
      expect(text, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
    });
  });
}
