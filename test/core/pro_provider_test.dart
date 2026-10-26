import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:ddalgguk/core/providers/pro_provider.dart';
import 'package:ddalgguk/core/services/entitlement_service.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  setUpAll(() async => Firebase.initializeApp());

  ProviderContainer containerFor(
    Stream<Entitlement?> entitlements, {
    DateTime Function()? now,
  }) {
    final container = ProviderContainer(
      overrides: [
        entitlementProvider.overrideWith((ref) => entitlements),
        if (now != null) proProvider.overrideWith(() => ProNotifier(now: now)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(proProvider, (_, __) {});
    return container;
  }

  test('stored manual override cannot overrule a server denial', () async {
    SharedPreferences.setMockInitialValues({'pro_override': true});
    final container = containerFor(Stream.value(Entitlement.none));
    await container.read(entitlementProvider.future);
    expect(await container.read(proProvider.future), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('pro_override'), isFalse);
  });

  test(
    'stored manual override alone cannot grant access without a server document',
    () async {
      SharedPreferences.setMockInitialValues({'pro_override': true});
      final container = containerFor(Stream.value(null));
      await container.read(entitlementProvider.future);
      expect(await container.read(proProvider.future), isFalse);
    },
  );

  test('removing an override preserves a verified lifetime cache', () async {
    SharedPreferences.setMockInitialValues({
      'pro_override': true,
      'pro_cache': jsonEncode(
        const Entitlement(
          isPro: true,
          activeKind: 'lifetime',
          activeProductId: 'lifetime_v1',
        ).toJson(),
      ),
    });
    final container = containerFor(Stream.value(null));
    await container.read(entitlementProvider.future);
    expect(await container.read(proProvider.future), isTrue);
  });

  final start = DateTime(2026, 10, 26);
  final subscription = Entitlement(
    isPro: true,
    activeKind: 'subscription',
    expiresAt: start.add(const Duration(minutes: 1)),
  );

  for (final fromCache in [false, true]) {
    test('expires without another snapshot (offline cache: $fromCache)', () {
      SharedPreferences.setMockInitialValues({
        if (fromCache) 'pro_cache': jsonEncode(subscription.toJson()),
      });
      fakeAsync((async) {
        final container = containerFor(
          Stream.value(fromCache ? null : subscription),
          now: async.getClock(start).now,
        );
        async.elapse(Duration.zero);
        expect(container.read(proProvider).valueOrNull, isTrue);
        async.elapse(const Duration(minutes: 1));
        expect(container.read(proProvider).valueOrNull, isFalse);
      });
    });
  }

  test('a verified renewal replaces the previous expiry timer', () {
    SharedPreferences.setMockInitialValues({});
    fakeAsync((async) {
      final container = containerFor(
        Stream.value(subscription),
        now: async.getClock(start).now,
      );
      async.elapse(Duration.zero);
      container
          .read(proProvider.notifier)
          .applyVerifiedEntitlement(
            Entitlement(
              isPro: true,
              activeKind: 'subscription',
              expiresAt: start.add(const Duration(minutes: 2)),
            ),
          );
      async.elapse(Duration.zero);
      async.elapse(const Duration(minutes: 1));
      expect(container.read(proProvider).valueOrNull, isTrue);
      async.elapse(const Duration(minutes: 1));
      expect(container.read(proProvider).valueOrNull, isFalse);
    });
  });

  test('a lifetime purchase cancels the previous subscription timer', () {
    SharedPreferences.setMockInitialValues({});
    fakeAsync((async) {
      final container = containerFor(
        Stream.value(subscription),
        now: async.getClock(start).now,
      );
      async.elapse(Duration.zero);
      container
          .read(proProvider.notifier)
          .applyVerifiedEntitlement(
            const Entitlement(isPro: true, activeKind: 'lifetime'),
          );
      async.elapse(Duration.zero);
      async.elapse(const Duration(days: 365));
      expect(container.read(proProvider).valueOrNull, isTrue);
      expect(async.nonPeriodicTimerCount, 0);
    });
  });

  test('resume rechecks expiry even before a suspended timer fires', () async {
    SharedPreferences.setMockInitialValues({});
    var now = start;
    final container = containerFor(Stream.value(subscription), now: () => now);
    await container.read(entitlementProvider.future);
    expect(await container.read(proProvider.future), isTrue);
    now = start.add(const Duration(minutes: 2));
    container.read(proProvider.notifier).refreshExpiry();
    expect(container.read(proProvider).valueOrNull, isFalse);
  });

  test('disposing the provider cancels its expiry timer', () {
    SharedPreferences.setMockInitialValues({});
    fakeAsync((async) {
      final container = containerFor(
        Stream.value(subscription),
        now: async.getClock(start).now,
      );
      async.elapse(Duration.zero);
      expect(async.nonPeriodicTimerCount, 1);
      container.dispose();
      expect(async.nonPeriodicTimerCount, 0);
      async.elapse(const Duration(minutes: 2));
    });
  });

  test('an unfinished cache load cannot schedule a timer after disposal', () {
    SharedPreferences.setMockInitialValues({
      'pro_cache': jsonEncode(subscription.toJson()),
    });
    fakeAsync((async) {
      final container = containerFor(
        const Stream.empty(),
        now: async.getClock(start).now,
      );
      container.dispose();
      async.elapse(Duration.zero);
      expect(async.nonPeriodicTimerCount, 0);
      async.elapse(const Duration(minutes: 2));
    });
  });
}
