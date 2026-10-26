import 'dart:convert';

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

  ProviderContainer containerFor(Stream<Entitlement?> entitlements) {
    final container = ProviderContainer(
      overrides: [entitlementProvider.overrideWith((ref) => entitlements)],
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
}
