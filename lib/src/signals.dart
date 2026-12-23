import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Reactive state container backed by [ChangeNotifier] and [ValueListenable].
class DjongSignal<T> extends ChangeNotifier implements ValueListenable<T> {
  T _value;

  /// Creates a signal initialized with [initialValue].
  DjongSignal(T initialValue) : _value = initialValue;

  /// The current value held by this signal.
  @override
  T get value => _value;

  /// Updates the value and notifies listeners when it changes.
  set value(T next) {
    if (_value == next) {
      return;
    }
    _value = next;
    notifyListeners();
  }

  /// Updates the value using [updater] based on the current value.
  void update(T Function(T current) updater) {
    value = updater(_value);
  }

  /// Notifies listeners even if the value reference has not changed.
  void forceNotify() {
    notifyListeners();
  }
}

/// Derived reactive value computed from one or more [Listenable] dependencies.
class DjongComputed<T> extends ChangeNotifier implements ValueListenable<T> {
  final List<Listenable> _dependencies;
  final T Function() _compute;
  late T _value;
  bool _disposed = false;

  /// Creates a computed signal that recalculates whenever any item in [dependencies] notifies.
  DjongComputed(List<Listenable> dependencies, T Function() compute)
      : _dependencies = List<Listenable>.unmodifiable(dependencies),
        _compute = compute {
    _value = _compute();
    for (final dependency in _dependencies) {
      dependency.addListener(_recompute);
    }
  }

  /// The latest computed value.
  @override
  T get value => _value;

  /// Recomputes the derived value and notifies listeners if it changed.
  void _recompute() {
    if (_disposed) {
      return;
    }
    final next = _compute();
    if (_value != next) {
      _value = next;
      notifyListeners();
    }
  }

  /// Removes dependency listeners and disposes this computed signal.
  @override
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      for (final dependency in _dependencies) {
        dependency.removeListener(_recompute);
      }
    }
    super.dispose();
  }
}

/// Immutable representation of an asynchronous operation state.
@immutable
class DjongAsyncState<T> {
  /// Whether an asynchronous operation is currently in progress.
  final bool isLoading;

  /// Latest resolved data value, if available.
  final T? data;

  /// Latest error, if the operation failed.
  final Object? error;

  /// Optional stack trace associated with [error].
  final StackTrace? stackTrace;

  /// Creates a loading state, optionally retaining previous [data].
  const DjongAsyncState.loading({this.data})
      : isLoading = true,
        error = null,
        stackTrace = null;

  /// Creates a resolved data state.
  const DjongAsyncState.data(T this.data)
      : isLoading = false,
        error = null,
        stackTrace = null;

  /// Creates an error state, optionally retaining previous [data].
  const DjongAsyncState.error(Object this.error, [this.stackTrace, this.data])
      : isLoading = false;

  /// True when [data] is non-null.
  bool get hasData => data != null;

  /// True when [error] is non-null.
  bool get hasError => error != null;

  /// Pattern-matches across loading, error, and data states.
  R when<R>({
    required R Function() loading,
    required R Function(T data) data,
    required R Function(Object error, StackTrace? stackTrace) error,
  }) {
    if (isLoading) {
      return loading();
    }
    final currentError = this.error;
    if (currentError != null) {
      return error(currentError, stackTrace);
    }
    return data(this.data as T);
  }

  /// Compares this state with [other] by loading flag, [data], and [error].
  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is DjongAsyncState<T> &&
            other.isLoading == isLoading &&
            other.data == data &&
            other.error == error);
  }

  /// Returns a hash code derived from [isLoading], [data], and [error].
  @override
  int get hashCode => Object.hash(isLoading, data, error);
}

/// Flutter widget that rebuilds whenever [signal] emits a new value.
class DjongBuilder<T> extends StatelessWidget {
  /// The [ValueListenable] signal to observe.
  final ValueListenable<T> signal;

  /// Builder invoked with the latest signal value.
  final Widget Function(BuildContext context, T value, Widget? child) builder;

  /// Optional static child subtree passed through to [builder].
  final Widget? child;

  /// Creates a [DjongBuilder] that listens to [signal] and invokes [builder] on updates.
  const DjongBuilder({
    super.key,
    required this.signal,
    required this.builder,
    this.child,
  });

  /// Builds a [ValueListenableBuilder] wired to [signal], [builder], and [child].
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<T>(
      valueListenable: signal,
      builder: builder,
      child: child,
    );
  }
}
