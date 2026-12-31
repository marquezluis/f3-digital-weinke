// lib/utils/single_flight.dart
// Runs at most one copy of an async task at a time. A caller that arrives
// while the task is running gets the same Future instead of starting a
// second one.
//
// Used for the F3 Nation token refresh: the auth server rotates refresh
// tokens and treats a second use of the same refresh token as a replay,
// which revokes the whole token family and signs the user out. Two API
// calls that both find the access token expired must share one refresh.

import 'dart:async';

class SingleFlight<T> {
  Future<T>? _inFlight;

  /// True while a task started by [run] has not finished yet.
  bool get isRunning => _inFlight != null;

  /// Starts [task] unless one is already running, in which case the running
  /// task's Future is returned and [task] is not called.
  Future<T> run(Future<T> Function() task) {
    final existing = _inFlight;
    if (existing != null) return existing;

    final future = Future<T>.sync(task);
    _inFlight = future;
    // Clear the slot however the task ends, so the next call after it
    // finishes (or fails) starts a fresh one. whenComplete returns a new
    // Future that carries the same error; ignore it here, the caller gets
    // the error from `future` itself.
    future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    }).ignore();
    return future;
  }
}
