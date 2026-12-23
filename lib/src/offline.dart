import 'dart:async';
import 'dart:io';

import 'client.dart';
import 'signals.dart';

/// Represents a single queued offline RPC mutation.
class DjongQueuedMutation {
  /// Unique identifier for this queued mutation.
  final String id;

  /// RPC action name to invoke when flushing.
  final String action;

  /// Optional JSON-serializable input payload.
  final Map<String, dynamic>? input;

  /// Timestamp when the mutation was enqueued.
  final DateTime createdAt;

  /// Number of failed flush attempts so far.
  final int attempts;

  /// Creates a [DjongQueuedMutation] record for offline RPC persistence.
  const DjongQueuedMutation({
    required this.id,
    required this.action,
    this.input,
    required this.createdAt,
    this.attempts = 0,
  });

  /// Returns a copy with updated attempt count.
  DjongQueuedMutation copyWith({int? attempts}) {
    return DjongQueuedMutation(
      id: id,
      action: action,
      input: input,
      createdAt: createdAt,
      attempts: attempts ?? this.attempts,
    );
  }

  /// Serializes this mutation into a JSON-compatible map.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'action': action,
      'input': input,
      'createdAt': createdAt.toUtc().toIso8601String(),
      'attempts': attempts,
    };
  }

  /// Deserializes a mutation from a JSON map.
  factory DjongQueuedMutation.fromJson(Map<String, dynamic> json) {
    final rawInput = json['input'];
    return DjongQueuedMutation(
      id: json['id'].toString(),
      action: json['action'].toString(),
      input: rawInput is Map<String, dynamic>
          ? Map<String, dynamic>.from(rawInput)
          : null,
      createdAt: DateTime.parse(json['createdAt'].toString()),
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Persistence interface for [DjongOfflineQueue].
abstract class DjongQueueStorage {
  /// Loads all queued mutations in FIFO order.
  Future<List<DjongQueuedMutation>> load();

  /// Persists the complete ordered list of queued mutations.
  Future<void> save(List<DjongQueuedMutation> items);

  /// Removes all queued mutations from storage.
  Future<void> clear();
}

/// In-memory implementation of [DjongQueueStorage].
class MemoryQueueStorage implements DjongQueueStorage {
  List<DjongQueuedMutation> _items = <DjongQueuedMutation>[];

  /// Loads a copy of all queued mutations currently stored in memory.
  @override
  Future<List<DjongQueuedMutation>> load() async {
    return List<DjongQueuedMutation>.from(_items);
  }

  /// Replaces the in-memory queue with a copy of [items].
  @override
  Future<void> save(List<DjongQueuedMutation> items) async {
    _items = List<DjongQueuedMutation>.from(items);
  }

  /// Clears all queued mutations from memory.
  @override
  Future<void> clear() async {
    _items = <DjongQueuedMutation>[];
  }
}

/// Summary returned by [DjongOfflineQueue.flush].
class DjongFlushResult {
  /// Number of mutations flushed successfully.
  final int succeeded;

  /// Number of mutations dropped due to non-retryable errors or max attempts.
  final int dropped;

  /// Number of mutations still remaining in the queue.
  final int remaining;

  /// Last error encountered during flushing, if any.
  final Object? lastError;

  /// Creates a [DjongFlushResult] summarizing the outcome of a queue flush.
  const DjongFlushResult({
    required this.succeeded,
    required this.dropped,
    required this.remaining,
    this.lastError,
  });
}

/// Offline-first FIFO RPC mutation queue that flushes sequentially when online.
class DjongOfflineQueue {
  /// Client used to execute queued RPC actions.
  final DjongClient client;

  /// Storage backend used to persist queued mutations.
  final DjongQueueStorage storage;

  /// Maximum failed attempts before a mutation is dropped.
  final int maxAttempts;

  /// Optional callback invoked when a mutation is dropped permanently.
  final void Function(DjongQueuedMutation item, Object error)? onDrop;

  /// Optional predicate to classify transient/offline errors.
  final bool Function(Object error)? isTransientError;

  /// Reactive count of pending mutations.
  final DjongSignal<int> pendingCount = DjongSignal<int>(0);

  /// Reactive indicator of whether a flush is currently in progress.
  final DjongSignal<bool> isFlushing = DjongSignal<bool>(false);

  int _sequence = 0;

  /// Creates a [DjongOfflineQueue] backed by [storage] (defaults to [MemoryQueueStorage]).
  DjongOfflineQueue(
    this.client, {
    DjongQueueStorage? storage,
    this.maxAttempts = 5,
    this.onDrop,
    this.isTransientError,
  }) : storage = storage ?? MemoryQueueStorage();

  /// Loads initial pending count from [storage].
  Future<void> initialize() async {
    final items = await storage.load();
    pendingCount.value = items.length;
  }

  /// Appends an RPC mutation to the tail of the FIFO queue.
  Future<DjongQueuedMutation> enqueue(
    String action, [
    Map<String, dynamic>? input,
  ]) async {
    final now = DateTime.now().toUtc();
    _sequence += 1;
    final mutation = DjongQueuedMutation(
      id: '${now.microsecondsSinceEpoch}-$_sequence',
      action: action,
      input: input == null ? null : Map<String, dynamic>.from(input),
      createdAt: now,
    );

    final items = await storage.load();
    items.add(mutation);
    await storage.save(items);
    pendingCount.value = items.length;
    return mutation;
  }

  /// Returns a snapshot of currently queued mutations in FIFO order.
  Future<List<DjongQueuedMutation>> pending() {
    return storage.load();
  }

  /// Flushes queued mutations sequentially in strict FIFO order.
  ///
  /// Stops immediately when a transient/network error occurs so later mutations
  /// do not overtake earlier ones.
  Future<DjongFlushResult> flush() async {
    if (isFlushing.value) {
      final current = await storage.load();
      return DjongFlushResult(
        succeeded: 0,
        dropped: 0,
        remaining: current.length,
      );
    }

    isFlushing.value = true;
    var succeeded = 0;
    var dropped = 0;
    Object? lastError;

    try {
      final items = await storage.load();
      while (items.isNotEmpty) {
        final current = items.first;
        try {
          await client.call<dynamic>(current.action, current.input);
          items.removeAt(0);
          succeeded += 1;
          await storage.save(items);
          pendingCount.value = items.length;
        } catch (error) {
          lastError = error;
          final nextAttempts = current.attempts + 1;
          final transient = _checkTransient(error);

          if (!transient || nextAttempts >= maxAttempts) {
            items.removeAt(0);
            dropped += 1;
            await storage.save(items);
            pendingCount.value = items.length;
            onDrop?.call(current.copyWith(attempts: nextAttempts), error);
            continue;
          }

          items[0] = current.copyWith(attempts: nextAttempts);
          await storage.save(items);
          pendingCount.value = items.length;
          // Preserve strict FIFO ordering by halting flush on transient error.
          break;
        }
      }

      return DjongFlushResult(
        succeeded: succeeded,
        dropped: dropped,
        remaining: items.length,
        lastError: lastError,
      );
    } finally {
      isFlushing.value = false;
    }
  }

  /// Clears all queued mutations from [storage].
  Future<void> clear() async {
    await storage.clear();
    pendingCount.value = 0;
  }

  /// Disposes internal reactive signals.
  void dispose() {
    pendingCount.dispose();
    isFlushing.dispose();
  }

  /// Determines whether [error] is a transient failure that should pause flushing rather than drop the mutation.
  bool _checkTransient(Object error) {
    if (isTransientError != null) {
      return isTransientError!(error);
    }
    if (error is SocketException ||
        error is TimeoutException ||
        error is HttpException) {
      return true;
    }
    if (error is DjongException) {
      if (error.code == 'NETWORK_ERROR' ||
          error.code == 'TIMEOUT' ||
          error.code == 'HTTP_ERROR') {
        return true;
      }
      final status = error.statusCode;
      if (status != null) {
        return status == HttpStatus.tooManyRequests ||
            (status >= 500 && status < 600);
      }
    }
    return false;
  }
}
