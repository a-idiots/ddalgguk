import 'dart:async';

import 'package:ddalgguk/core/providers/pro_provider.dart';
import 'package:ddalgguk/core/services/entitlement_service.dart';
import 'package:ddalgguk/core/services/iap_service.dart';
import 'package:ddalgguk/shared/widgets/pro_plan_popup.dart';
import 'package:fake_async/fake_async.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeStore extends InAppPurchasePlatform {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  final boughtProductIds = <String>[];
  int buyCalls = 0;
  int restoreCalls = 0;
  int completedPurchases = 0;
  bool startsPurchase = true;
  bool queryFails = false;
  PlatformException? purchaseError;

  /// 스토어가 돌려줄 상품. 조회 응답 순서는 보장되지 않으므로, 여러 개를 파는
  /// 테스트는 일부러 화면 순서와 다르게 넣어 둔다.
  List<String> catalog = [kProLifetimeProductId];

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => updates.stream;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ProductDetailsResponse> queryProductDetails(
    Set<String> identifiers,
  ) async {
    if (queryFails) {
      throw PlatformException(code: 'query_failed');
    }
    return ProductDetailsResponse(
      productDetails: [
        for (final id in catalog)
          ProductDetails(
            id: id,
            title: 'PRO',
            description: 'Lifetime',
            price: '₩19,900',
            rawPrice: 19900,
            currencyCode: 'KRW',
          ),
      ],
      notFoundIDs: [],
    );
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    buyCalls++;
    boughtProductIds.add(purchaseParam.productDetails.id);
    final error = purchaseError;
    if (error != null) {
      throw error;
    }
    return startsPurchase;
  }

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    restoreCalls++;
  }

  @override
  Future<void> completePurchase(PurchaseDetails purchase) async {
    completedPurchases++;
  }

  void send(PurchaseStatus status, {String productId = kProLifetimeProductId}) {
    updates.add([
      PurchaseDetails(
        productID: productId,
        verificationData: PurchaseVerificationData(
          localVerificationData: '',
          serverVerificationData: 'test-purchase-token',
          source: 'google_play',
        ),
        transactionDate: null,
        status: status,
      )..pendingCompletePurchase = status == PurchaseStatus.purchased,
    ]);
  }
}

class FakeEntitlementService extends EntitlementService {
  int verifications = 0;

  @override
  Future<VerificationResult> verifyPurchase({
    required String platform,
    required String productId,
    required String verificationData,
  }) async {
    verifications++;
    return const VerificationResult(
      VerificationStatus.verified,
      entitlement: Entitlement(isPro: true, activeKind: 'lifetime'),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  late FakeStore store;
  late FakeEntitlementService entitlements;
  late ProviderContainer container;

  setUpAll(() async {
    await Firebase.initializeApp();
    // Initialize the facade without registering a native store implementation.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final initialStore = FakeStore();
    InAppPurchasePlatform.instance = initialStore;
    await InAppPurchase.instance.isAvailable();
    await initialStore.updates.close();
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    store = FakeStore();
    InAppPurchasePlatform.instance = store;
    entitlements = FakeEntitlementService();
    container = ProviderContainer(
      overrides: [
        entitlementProvider.overrideWith((ref) => Stream.value(null)),
        entitlementServiceProvider.overrideWithValue(entitlements),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    entitlements.dispose();
    await store.updates.close();
    debugDefaultTargetPlatformOverride = null;
  });

  test('watchdog notifies the UI and releases the purchase lock', () {
    fakeAsync((async) {
      final service = container.read(iapServiceProvider);
      final events = <IapEvent>[];
      service.events.listen(events.add);
      service.buy(kProLifetimeProductId);
      async.elapse(Duration.zero);
      expect(store.buyCalls, 1);
      async.elapse(const Duration(minutes: 3));
      expect(events.single.type, IapEventType.timedOut);
      expect(events.single.productId, kProLifetimeProductId);
      expect(entitlements.verifications, 0);
      service.buy(kProLifetimeProductId);
      async.elapse(Duration.zero);
      expect(store.buyCalls, 2);
    });
  });

  test(
    'pending prevents duplicate requests only within the watchdog window',
    () {
      fakeAsync((async) {
        final service = container.read(iapServiceProvider);
        final events = <IapEvent>[];
        service.events.listen(events.add);
        service.buy(kProLifetimeProductId);
        async.elapse(Duration.zero);
        store.send(PurchaseStatus.pending);
        async.elapse(Duration.zero);
        expect(events.single.type, IapEventType.pending);
        service.buy(kProLifetimeProductId);
        async.elapse(Duration.zero);
        expect(store.buyCalls, 1);
        async.elapse(const Duration(minutes: 3));
        expect(events.last.type, IapEventType.timedOut);
        service.buy(kProLifetimeProductId);
        async.elapse(Duration.zero);
        expect(store.buyCalls, 2);
      });
    },
  );

  test('a purchase arriving after timeout is still verified and completed', () {
    fakeAsync((async) {
      final service = container.read(iapServiceProvider);
      final events = <IapEvent>[];
      service.events.listen(events.add);
      service.buy(kProLifetimeProductId);
      async.elapse(Duration.zero);
      async.elapse(const Duration(minutes: 3));
      store.send(PurchaseStatus.purchased);
      async.elapse(Duration.zero);
      expect(entitlements.verifications, 1);
      expect(store.completedPurchases, 1);
      expect(events.map((e) => e.type), [
        IapEventType.timedOut,
        IapEventType.succeeded,
      ]);
    });
  });

  test('cancellation exceptions emit a cancellation event', () async {
    store.purchaseError = PlatformException(
      code: 'storekit2_purchase_cancelled',
    );
    final service = container.read(iapServiceProvider);
    final event = service.events.first;
    expect(await service.buy(kProLifetimeProductId), isNull);
    expect((await event).type, IapEventType.canceled);
  });

  test('a store refusing to start returns an error immediately', () async {
    store.startsPurchase = false;
    final service = container.read(iapServiceProvider);
    expect(await service.buy(kProLifetimeProductId), isNotNull);
    expect(await service.buy(kProLifetimeProductId), isNotNull);
    expect(store.buyCalls, 2);
  });

  test('product lookup exceptions return an error to release the UI', () async {
    store.queryFails = true;
    final service = container.read(iapServiceProvider);
    expect(await service.buy(kProLifetimeProductId), isNotNull);
    expect(store.buyCalls, 0);
  });

  testWidgets('the paywall orders plans itself and can buy the monthly one', (
    tester,
  ) async {
    // 스토어가 돌려주는 순서를 믿지 않는다는 것이 이 테스트의 요점이라, 화면에
    // 그려져야 할 순서와 반대로 넣는다.
    store.catalog = [
      kProMonthlyProductId,
      kProAnnualProductId,
      kProLifetimeProductId,
    ];
    tester.view.physicalSize = const Size(480, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showProPlanPopup(context, 0),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final titles = tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data)
        .where((data) => data == '일회성 결제' || data == '연간 결제' || data == '월간 결제')
        .toList();
    expect(titles, ['일회성 결제', '연간 결제', '월간 결제']);

    // 일회성이 기본 선택이므로 구독 안내 문구는 아직 없다.
    expect(find.textContaining('자동으로 갱신됩니다'), findsNothing);
    expect(find.widgetWithText(ElevatedButton, '딸꾹PRO 시작하기'), findsOneWidget);

    await tester.tap(find.text('월간 결제'));
    await tester.pumpAndSettle();
    expect(find.textContaining('자동으로 갱신됩니다'), findsOneWidget);

    await tester.tap(find.widgetWithText(ElevatedButton, '딸꾹PRO 구독하기'));
    await tester.pump();
    expect(store.boughtProductIds, [kProMonthlyProductId]);

    // 결제를 끝맺어 감시 타이머를 거둔다.
    store.send(PurchaseStatus.canceled, productId: kProMonthlyProductId);
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  });

  for (final pending in [true, false]) {
    testWidgets(
      'paywall unlocks and accepts a late purchase (pending: $pending)',
      (tester) async {
        tester.view.physicalSize = const Size(480, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => showProPlanPopup(context, 0),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ElevatedButton, '딸꾹PRO 시작하기'));
        await tester.pump();
        expect(
          tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed,
          isNull,
        );
        if (pending) {
          store.send(PurchaseStatus.pending);
          await tester.pump();
        } else {
          await tester.pump(const Duration(minutes: 3));
        }
        await tester.pump();
        expect(
          tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed,
          isNotNull,
        );
        expect(
          tester
              .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.close))
              .onPressed,
          isNotNull,
        );
        await tester.tap(find.text('구매 복원'));
        await tester.pump();
        expect(store.restoreCalls, 1);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        store.send(PurchaseStatus.purchased);
        await tester.pumpAndSettle();
        expect(entitlements.verifications, 1);
        expect(container.read(proProvider).valueOrNull, isTrue);
        expect(find.byType(ProPlanPopup), findsNothing);
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }
}
