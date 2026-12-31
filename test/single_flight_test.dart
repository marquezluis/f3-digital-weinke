// test/single_flight_test.dart
// SingleFlight backs the F3 Nation token refresh: concurrent callers must
// share one refresh, or the auth server sees a reused refresh token and
// revokes the whole session.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:f3_nation_app/utils/single_flight.dart';

void main() {
  test('concurrent callers share one run of the task', () async {
    final flight = SingleFlight<String>();
    final gate = Completer<String>();
    var calls = 0;

    Future<String> task() {
      calls++;
      return gate.future;
    }

    final a = flight.run(task);
    final b = flight.run(task);
    final c = flight.run(task);
    expect(calls, 1);
    expect(flight.isRunning, isTrue);

    gate.complete('token-2');
    expect(await Future.wait([a, b, c]), ['token-2', 'token-2', 'token-2']);
    expect(calls, 1);
  });

  test('a call after the task finishes starts a new run', () async {
    final flight = SingleFlight<int>();
    var calls = 0;

    expect(await flight.run(() async => ++calls), 1);
    expect(flight.isRunning, isFalse);
    expect(await flight.run(() async => ++calls), 2);
  });

  test('a failed run reaches every waiter and frees the slot', () async {
    final flight = SingleFlight<int>();
    final gate = Completer<int>();

    final a = flight.run(() => gate.future);
    final b = flight.run(() => gate.future);
    gate.completeError(StateError('refresh failed'));

    await expectLater(a, throwsStateError);
    await expectLater(b, throwsStateError);
    expect(flight.isRunning, isFalse);
    expect(await flight.run(() async => 7), 7);
  });

  test('a task that throws synchronously still frees the slot', () async {
    final flight = SingleFlight<int>();

    await expectLater(
      flight.run(() => throw StateError('boom')),
      throwsStateError,
    );
    expect(flight.isRunning, isFalse);
  });
}
