import 'dart:async';

import 'package:djong_flutter/djong_flutter.dart';
import 'package:flutter/material.dart';

void main() {
  runApp(const DjongExampleApp());
}

class DjongExampleApp extends StatefulWidget {
  const DjongExampleApp({super.key});

  @override
  State<DjongExampleApp> createState() => _DjongExampleAppState();
}

class _DjongExampleAppState extends State<DjongExampleApp> {
  late final DjongClient _client;
  late final DjongLiveStream _live;
  final DjongSignal<int> _counter = DjongSignal<int>(0);
  final DjongSignal<String> _lastEvent = DjongSignal<String>('None');
  StreamSubscription<DjongLiveEvent>? _liveSub;

  @override
  void initState() {
    super.initState();
    _client = DjongClient(
      const DjongConfig(baseUrl: 'http://localhost:3000'),
    );
    _live = DjongLiveStream(_client);
    _liveSub = _live.events.listen((event) {
      _lastEvent.value = '${event.event}: ${event.data}';
    });
  }

  Future<void> _incrementViaRpc() async {
    try {
      final next = await _client.call<int>(
        'counter.increment',
        <String, dynamic>{'current': _counter.value},
      );
      _counter.value = next;
    } on DjongException {
      // Fallback local increment when demo server is not running.
      _counter.update((value) => value + 1);
    }
  }

  @override
  void dispose() {
    _liveSub?.cancel();
    _live.dispose();
    _counter.dispose();
    _lastEvent.dispose();
    _client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'djong_flutter Example',
      home: Scaffold(
        appBar: AppBar(title: const Text('djong_flutter Example')),
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DjongBuilder<int>(
                signal: _counter,
                builder: (context, value, _) {
                  return Text(
                    'Counter: $value',
                    style: Theme.of(context).textTheme.headlineMedium,
                  );
                },
              ),
              const SizedBox(height: 16),
              DjongBuilder<String>(
                signal: _lastEvent,
                builder: (context, eventText, _) {
                  return Text('Last SSE event: $eventText');
                },
              ),
              const SizedBox(height: 24),
              ElevatedButton(
                onPressed: _incrementViaRpc,
                child: const Text('Call RPC: counter.increment'),
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: _live.connect,
                child: const Text('Connect Live Stream'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
