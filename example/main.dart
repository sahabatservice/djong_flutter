import 'dart:async';

import 'package:djong_flutter/djong_flutter.dart';
import 'package:flutter/widgets.dart';

/// Entry point for the minimal djong_flutter example application.
void main() {
  runApp(const DjongExampleApp());
}

/// Minimal Flutter example demonstrating [DjongClient], [DjongSignal],
/// [DjongBuilder], and [DjongLiveStream] using only `package:flutter/widgets.dart`.
class DjongExampleApp extends StatefulWidget {
  /// Creates the example application widget.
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
    return WidgetsApp(
      title: 'djong_flutter Example',
      color: const Color(0xFF0F172A),
      builder: (context, _) {
        return ColoredBox(
          color: const Color(0xFF0F172A),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                DjongBuilder<int>(
                  signal: _counter,
                  builder: (context, value, _) {
                    return Text(
                      'Counter: $value',
                      textDirection: TextDirection.ltr,
                      style: const TextStyle(
                        fontSize: 28,
                        color: Color(0xFFF8FAFC),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
                DjongBuilder<String>(
                  signal: _lastEvent,
                  builder: (context, eventText, _) {
                    return Text(
                      'Last SSE event: $eventText',
                      textDirection: TextDirection.ltr,
                      style: const TextStyle(
                        fontSize: 16,
                        color: Color(0xFF94A3B8),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 24),
                GestureDetector(
                  onTap: _incrementViaRpc,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    color: const Color(0xFF0284C7),
                    child: const Text(
                      'Call RPC: counter.increment',
                      textDirection: TextDirection.ltr,
                      style: TextStyle(color: Color(0xFFFFFFFF)),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                GestureDetector(
                  onTap: _live.connect,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    color: const Color(0xFF1E293B),
                    child: const Text(
                      'Connect Live Stream',
                      textDirection: TextDirection.ltr,
                      style: TextStyle(color: Color(0xFFE2E8F0)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
