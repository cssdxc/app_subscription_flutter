import 'dart:async';
import 'dart:convert';

import 'package:app_subscription_core/app_subscription_core.dart';
import 'package:app_subscription_core/src/ios_subscription_helper.dart';
import 'package:app_subscription_core/src/subscription_operation_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inapp_purchase/flutter_inapp_purchase.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform/platform.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('flutter_inapp');
const _applePlan = SubscriptionPlan(appStoreProductId: 'monthly');

ProductSubscriptionIOS _appleProduct({
  String id = 'monthly',
  String group = 'group',
  PaymentModeIOS paymentMode = PaymentModeIOS.FreeTrial,
  List<SubscriptionOffer>? offers,
  double price = 12,
  SubscriptionPeriodIOS? billingUnit,
}) => ProductSubscriptionIOS(
  id: id,
  currency: 'USD',
  description: '',
  title: '',
  displayNameIOS: '',
  displayPrice: '\$${price.toStringAsFixed(2)}',
  price: price,
  introductoryPricePaymentModeIOS: paymentMode,
  subscriptionPeriodUnitIOS: billingUnit,
  subscriptionPeriodNumberIOS: billingUnit == null ? null : '1',
  subscriptionOffers: offers,
  subscriptionGroupIdIOS: group,
  isFamilyShareableIOS: false,
  jsonRepresentationIOS: '{}',
  typeIOS: ProductTypeIOS.AutoRenewableSubscription,
);

Future<void> _emit(String method, Map<String, dynamic> data) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall(method, jsonEncode(data)),
        ),
        null,
      );
}

Future<SubscriptionCoordinator> _create({
  List<SubscriptionPlan> plans = const [_applePlan],
  bool android = false,
  SubscriptionActionObserver? observer,
  ActiveSubscriptionQuery? query,
}) async {
  SharedPreferences.setMockInitialValues({});
  final coordinator = SubscriptionCoordinator(
    sharedPreferences: await SharedPreferences.getInstance(),
    iap: FlutterInappPurchase(
      platform: FakePlatform(
        operatingSystem: android ? Platform.android : Platform.iOS,
      ),
    ),
    config: SubscriptionCoordinatorConfig(
      plans: plans,
      googlePlayLicenseKeyAndroid: 'unused-in-pending-tests',
      actionObserver: observer,
      logger: (_) => throw StateError('日志失败'),
      activeSubscriptionQuery: query ?? (_) async => [],
      subscriptionStatusQueryIOS: (_) async => [],
    ),
  );
  addTearDown(coordinator.dispose);
  return coordinator;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(FlutterInappPurchase.resetSharedStateForTesting);
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  for (final method in [
    'fetchProducts',
    'getActiveSubscriptions',
    'getAvailableItems',
  ]) {
    for (final disconnected in [false, true]) {
      test('$method ${disconnected ? '连接中断后重连' : '超时不关闭连接'}', () async {
        SharedPreferences.setMockInitialValues({});
        var connections = 0;
        var disconnections = 0;
        var failQuery = false;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, (call) async {
              switch (call.method) {
                case 'initConnection':
                  connections++;
                  return true;
                case 'endConnection':
                  disconnections++;
                  return true;
                case 'fetchProducts':
                case 'getActiveSubscriptions':
                case 'getAvailableItems':
                  if (failQuery && call.method == method) {
                    throw PlatformException(
                      code: disconnected
                          ? ErrorCode.ServiceDisconnected.value
                          : ErrorCode.ServiceTimeout.value,
                    );
                  }
                  return [];
              }
              return null;
            });
        final coordinator = SubscriptionCoordinator(
          iap: FlutterInappPurchase(
            platform: FakePlatform(
              operatingSystem: method == 'getAvailableItems'
                  ? Platform.android
                  : Platform.iOS,
            ),
          ),
          config: SubscriptionCoordinatorConfig(
            plans: const [
              SubscriptionPlan(
                appStoreProductId: 'monthly',
                googlePlay: GooglePlayPlan(
                  productId: 'subscription',
                  basePlanId: 'monthly',
                ),
              ),
            ],
            googlePlayLicenseKeyAndroid: 'unused-without-purchases',
            subscriptionStatusQueryIOS: (_) async => [],
          ),
        );
        addTearDown(coordinator.dispose);
        await coordinator.init();
        failQuery = true;
        if (method == 'fetchProducts') {
          expect(await coordinator.loadProducts(force: true), false);
        } else {
          await coordinator.refreshAccessState();
        }
        expect(disconnections, disconnected ? 1 : 0);
        failQuery = false;
        await coordinator.loadProducts(force: true);
        expect(connections, disconnected ? 2 : 1);
      });
    }
  }

  test('缺少商品时购买先查询，查询失败保留商店错误码', () async {
    var failQuery = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
            case 'endConnection':
              return true;
            case 'fetchProducts':
              if (failQuery)
                throw PlatformException(code: ErrorCode.ItemUnavailable.value);
              return [];
            case 'requestPurchase':
              fail('商品查询失败时不应发起购买');
          }
          return null;
        });
    final coordinator = await _create();
    await coordinator.init();
    failQuery = true;
    final result = await coordinator.purchasePlan(_applePlan, source: 'test');
    expect(result.storeErrorCode, ErrorCode.ItemUnavailable);
    expect(result.failureCode, isNull);
    expect(coordinator.activity.value.isLoading, false);
  });

  for (final closing in [false, true]) {
    test(closing ? '关闭失效连接完成后，后续查询才重新连接' : '插件通知连接断开后，下一次查询直接重新连接', () async {
      var connections = 0;
      final closingStarted = Completer<void>();
      final releaseClose = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            switch (call.method) {
              case 'initConnection':
                connections++;
                return true;
              case 'fetchProducts':
                return [];
              case 'endConnection':
                if (closing && !closingStarted.isCompleted) {
                  closingStarted.complete();
                  await releaseClose.future;
                }
                return true;
            }
            return null;
          });
      final coordinator = await _create();
      await coordinator.init();
      await _emit(
        closing ? 'purchase-error' : 'connection-updated',
        closing
            ? {'code': ErrorCode.ServiceDisconnected.value, 'message': '服务断开'}
            : {'connected': false},
      );
      if (closing) await closingStarted.future;
      var completed = false;
      final loading = coordinator.loadProducts(force: true).then((value) {
        completed = true;
        return value;
      });
      if (closing) {
        await Future<void>.delayed(Duration.zero);
        expect(completed, false);
        releaseClose.complete();
      }
      expect(await loading, true);
      expect(connections, 2);
    });
  }

  test('恢复连接失败后不为刷新权益立即重复连接', () async {
    SharedPreferences.setMockInitialValues({});
    var connections = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'initConnection') {
            connections++;
            return false;
          }
          return null;
        });
    final coordinator = SubscriptionCoordinator(
      iap: FlutterInappPurchase(
        platform: FakePlatform(operatingSystem: Platform.iOS),
      ),
      config: const SubscriptionCoordinatorConfig(plans: [_applePlan]),
    );
    addTearDown(coordinator.dispose);
    await coordinator.init();
    connections = 0;
    expect(
      (await coordinator.restore()).failureCode,
      SubscriptionFailureCode.storeUnavailable,
    );
    expect(connections, 1);
  });

  test('初始化和商品加载合并并发请求，套餐快照在资格查询后更新', () async {
    final gate = Completer<void>();
    final fetching = Completer<void>();
    int fetchCalls = 0;
    int queryCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              fetchCalls++;
              fetching.complete();
              await gate.future;
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              return true;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create(
      query: (_) async {
        queryCalls++;
        return [];
      },
    );
    expect(coordinator.plans.value.single.canPurchase, isFalse);
    final first = coordinator.init();
    final second = coordinator.init();
    expect(identical(first, second), isTrue);
    await fetching.future;
    final loadingAgain = coordinator.loadProducts();
    expect(coordinator.activity.value.isLoadingProducts, isTrue);
    expect(coordinator.activity.value.showBlockingLoading, isFalse);
    gate.complete();
    await Future.wait([first, second, loadingAgain]);
    expect(fetchCalls, 1);
    expect(queryCalls, 1);
    expect(coordinator.plans.value.single.displayPrice, r'$12.00');
    expect(
      coordinator.plans.value.single.trialEligibility,
      SubscriptionTrialEligibility.eligible,
    );
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('取消购买会关闭 loading，busy 拒绝不能关闭当前购买的 loading', () async {
    final requested = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              return false;
            case 'requestPurchase':
              requested.complete();
              return null;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create(
      observer: (_) => throw StateError('观察器失败'),
    );
    final buying = coordinator.purchasePlan(_applePlan, source: 'test');
    await requested.future;
    expect(coordinator.activity.value.showBlockingLoading, isTrue);
    final busy = await coordinator.restore();
    expect(busy.failureCode, SubscriptionFailureCode.busy);
    expect(coordinator.activity.value.showBlockingLoading, isTrue);
    await _emit('purchase-error', {'code': 'user-cancelled', 'message': '取消'});
    final result = await buying;
    expect(result.outcome, SubscriptionActionOutcome.cancelled);
    expect(result.storeErrorCode, ErrorCode.UserCancelled);
    expect(result.failed, isFalse);
    expect(coordinator.activity.value.showBlockingLoading, isFalse);
    // 请求返回后的权益查询可独立收尾，不延长购买遮罩。
    await pumpEventQueue();
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('请求异常和释放均完成购买 Future 并关闭 loading', () async {
    bool shouldThrow = true;
    final requested = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              return false;
            case 'requestPurchase':
              if (shouldThrow)
                throw PlatformException(code: 'E_SERVICE_ERROR', message: '失败');
              requested.complete();
              return null;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create();
    final failed = await coordinator.purchasePlan(_applePlan, source: 'failed');
    expect(failed.outcome, SubscriptionActionOutcome.failure);
    expect(coordinator.activity.value.isLoading, isFalse);
    shouldThrow = false;
    final pending = coordinator.purchasePlan(_applePlan, source: 'dispose');
    await requested.future;
    await coordinator.dispose();
    expect((await pending).failureCode, SubscriptionFailureCode.disposed);
    expect(coordinator.activity.value.isLoading, isFalse);
    expect(
      (await coordinator.purchasePlan(_applePlan, source: 'late')).failureCode,
      SubscriptionFailureCode.disposed,
    );
  });

  test('释放时商品查询尚未返回，不再发布套餐或注册后续监听', () async {
    final gate = Completer<void>();
    final fetching = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              fetching.complete();
              await gate.future;
              return [_appleProduct().toJson()];
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create();
    int updates = 0;
    coordinator.plans.addListener(() => updates++);
    final init = coordinator.init();
    await fetching.future;
    await coordinator.dispose();
    gate.complete();
    await init;
    expect(updates, 0);
  });

  test('静默恢复不展示阻断 loading，连接失败不能冒充商店恢复成功', () async {
    final connecting = Completer<void>();
    final gate = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              if (!connecting.isCompleted) connecting.complete();
              await gate.future;
              return false;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create();
    final restoring = coordinator.restore(silent: true);
    await connecting.future;
    expect(coordinator.activity.value.isRestoring, isTrue);
    expect(coordinator.activity.value.showBlockingLoading, isFalse);
    gate.complete();
    final result = await restoring;
    expect(result.failureCode, SubscriptionFailureCode.storeUnavailable);
    expect(result.silent, isTrue);
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('Android 按套餐发送正确的优惠 token，pending 退出 loading 并保留购买对象', () async {
    const plan = SubscriptionPlan(
      googlePlay: GooglePlayPlan(
        productId: 'subscription',
        basePlanId: 'yearly',
        offerId: 'trial',
      ),
    );
    SubscriptionOffer offer(String base, String id) => SubscriptionOffer(
      basePlanIdAndroid: base,
      id: id,
      offerTokenAndroid: 'token-$base-$id',
      displayPrice: '免费',
      price: 0,
      type: DiscountOfferType.Introductory,
    );
    final product = ProductSubscriptionAndroid(
      id: 'subscription',
      currency: 'USD',
      description: '',
      title: '',
      nameAndroid: '',
      displayPrice: '免费',
      subscriptionOffers: [
        offer('monthly', 'trial'),
        offer('yearly', 'trial'),
        offer('yearly', 'yearly'),
      ],
    );
    final requested = Completer<void>();
    Object? payload;
    List<dynamic>? skus;
    var fetchCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              fetchCalls++;
              skus = (call.arguments as Map)['skus'] as List;
              return [product.toJson()];
            case 'getActiveSubscriptions':
            case 'getAvailableItems':
              return [];
            case 'requestPurchase':
              payload = call.arguments;
              requested.complete();
              return null;
            case 'endConnection':
              return true;
          }
          return null;
        });
    const monthly = SubscriptionPlan(
      googlePlay: GooglePlayPlan(
        productId: 'subscription',
        basePlanId: 'monthly',
      ),
    );
    final coordinator = await _create(android: true, plans: [monthly, plan]);
    await coordinator.init();
    final buying = coordinator.purchasePlan(
      plan,
      source: 'yearly',
      options: const SubscriptionPurchaseOptions(
        obfuscatedAccountIdAndroid: 'hashed-account',
      ),
    );
    await requested.future;
    expect(skus, ['subscription']);
    expect(fetchCalls, 1);
    final google = payload as Map;
    expect(
      (google['subscriptionOffers'] as List).single['offerToken'],
      'token-yearly-trial',
    );
    expect(google['obfuscatedAccountId'], 'hashed-account');
    final purchase = PurchaseAndroid(
      id: 'pending',
      productId: 'subscription',
      isAutoRenewing: true,
      purchaseState: PurchaseState.Pending,
      quantity: 1,
      store: IapStore.Google,
      storeId: StoreIds.play,
      transactionDate: 1,
    );
    await _emit('purchase-updated', purchase.toJson());
    final result = await buying;
    expect(result.outcome, SubscriptionActionOutcome.pending);
    expect(result.purchase?.productId, 'subscription');
    expect(coordinator.accessState.value.shouldGrantAccess, isFalse);
    expect(coordinator.activity.value.showBlockingLoading, isFalse);
    await pumpEventQueue();
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('并发操作计数在异常后仍保留其他工作的 loading', () async {
    final tracker = SubscriptionOperationTracker();
    addTearDown(tracker.dispose);
    final firstGate = Completer<void>();
    final secondGate = Completer<void>();
    final first = tracker.track(
      SubscriptionOperation.loadingProducts,
      () => firstGate.future,
    );
    final second = tracker.track(
      SubscriptionOperation.loadingProducts,
      () => secondGate.future,
    );
    firstGate.complete();
    await first;
    expect(tracker.value.isLoadingProducts, isTrue);
    final expectation = expectLater(second, throwsStateError);
    secondGate.completeError(StateError('失败'));
    await expectation;
    expect(tracker.value.isLoading, isFalse);
  });

  test('官方延期付款错误保留枚举且返回 pending', () {
    for (final code in [ErrorCode.DeferredPayment, ErrorCode.Pending]) {
      final result = SubscriptionActionResult.failure(
        type: SubscriptionActionType.purchase,
        storeErrorCode: code,
      );
      expect(result.outcome, SubscriptionActionOutcome.pending);
      expect(result.storeErrorCode, code);
    }
  });

  test('原生购买请求尚未返回时，释放也会完成调用者的 Future', () async {
    final requestGate = Completer<void>();
    final requested = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              return false;
            case 'requestPurchase':
              requested.complete();
              await requestGate.future;
              return null;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create();
    final buying = coordinator.purchasePlan(
      _applePlan,
      source: 'dispose_early',
    );
    await requested.future;
    await coordinator.dispose();
    final result = await buying.timeout(const Duration(seconds: 1));
    expect(result.failureCode, SubscriptionFailureCode.disposed);
    requestGate.completeError(PlatformException(code: 'E_SERVICE_ERROR'));
    await Future<void>.delayed(Duration.zero);
  });

  test('已加载商品购买不重复查询商品或资格，取消不清空试用状态', () async {
    int fetchCalls = 0;
    int eligibilityCalls = 0;
    int purchaseRequests = 0;
    var requested = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
              return true;
            case 'fetchProducts':
              fetchCalls++;
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              eligibilityCalls++;
              return true;
            case 'requestPurchase':
              purchaseRequests++;
              requested.complete();
              return null;
            case 'endConnection':
              return true;
          }
          return null;
        });
    final coordinator = await _create();
    await coordinator.init();
    expect(coordinator.planDetails(_applePlan).hasFreeTrial, isTrue);
    final updates = <SubscriptionTrialEligibility>[];
    coordinator.plans.addListener(() {
      updates.add(coordinator.plans.value.single.trialEligibility);
    });
    for (var i = 0; i < 2; i++) {
      requested = Completer<void>();
      final buying = coordinator.purchasePlan(_applePlan, source: 'test');
      await requested.future;
      expect(coordinator.planDetails(_applePlan).hasFreeTrial, isTrue);
      expect(coordinator.activity.value.isLoadingProducts, isFalse);
      await _emit('purchase-error', {'code': ErrorCode.UserCancelled.value});
      expect((await buying).cancelled, isTrue);
    }
    expect(fetchCalls, 1);
    expect(eligibilityCalls, 1);
    expect(purchaseRequests, 2);
    expect(updates, isEmpty);
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('双套餐购买与商品刷新并行时只发布完整试用资格', () async {
    const yearlyPlan = SubscriptionPlan(appStoreProductId: 'yearly');
    var requested = Completer<void>();
    final querying = Completer<void>();
    final releaseQuery = Completer<void>();
    var refreshing = false;
    var fetchCalls = 0;
    var eligibilityCalls = 0;
    final requestedIds = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
            case 'endConnection':
              return true;
            case 'fetchProducts':
              fetchCalls++;
              return [
                _appleProduct(id: 'yearly', price: 50).toJson(),
                _appleProduct().toJson(),
              ];
            case 'isEligibleForIntroOfferIOS':
              eligibilityCalls++;
              if (refreshing) {
                querying.complete();
                await releaseQuery.future;
                return false;
              }
              return true;
            case 'requestPurchase':
              requested.complete();
              return null;
          }
          return null;
        });
    final coordinator = await _create(plans: [_applePlan, yearlyPlan]);
    await coordinator.init();
    final snapshots = <List<SubscriptionTrialEligibility>>[];
    void capture() => snapshots.add([
      for (final plan in coordinator.plans.value) plan.trialEligibility,
    ]);
    coordinator.plans.addListener(capture);
    coordinator.activity.addListener(capture);

    final buying = coordinator.purchasePlan(_applePlan, source: 'continue');
    await requested.future;
    requestedIds.add(coordinator.activity.value.productId!);
    expect(fetchCalls, 1);
    expect(eligibilityCalls, 1);
    refreshing = true;
    final loading = coordinator.loadProducts(force: true);
    await querying.future;
    expect(coordinator.plans.value.map((plan) => plan.hasFreeTrial), [
      true,
      true,
    ]);
    expect(
      coordinator.planDetails(yearlyPlan).trialEligibility,
      SubscriptionTrialEligibility.eligible,
    );
    releaseQuery.complete();
    expect(await loading, isTrue);
    expect(coordinator.plans.value.map((plan) => plan.hasFreeTrial), [
      false,
      false,
    ]);
    await _emit('purchase-error', {'code': ErrorCode.UserCancelled.value});
    expect((await buying).cancelled, isTrue);

    requested = Completer<void>();
    final retrying = coordinator.purchasePlan(yearlyPlan, source: 'continue');
    await requested.future;
    requestedIds.add(coordinator.activity.value.productId!);
    await _emit('purchase-error', {'code': ErrorCode.UserCancelled.value});
    expect((await retrying).cancelled, isTrue);
    expect(requestedIds, ['monthly', 'yearly']);
    expect(fetchCalls, 2);
    expect(eligibilityCalls, 2);
    expect(snapshots, isNotEmpty);
    for (final snapshot in snapshots) {
      expect(
        snapshot,
        anyOf(
          equals([
            SubscriptionTrialEligibility.eligible,
            SubscriptionTrialEligibility.eligible,
          ]),
          equals([
            SubscriptionTrialEligibility.ineligible,
            SubscriptionTrialEligibility.ineligible,
          ]),
        ),
      );
    }
    expect(coordinator.activity.value.isLoading, isFalse);
  });

  test('购买等待正在进行的商品刷新，刷新失败时不发送购买请求', () async {
    final fetching = Completer<void>();
    final gate = Completer<void>();
    var refreshing = false;
    var fetchCalls = 0;
    var purchaseRequests = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
            case 'endConnection':
              return true;
            case 'fetchProducts':
              fetchCalls++;
              if (refreshing) {
                fetching.complete();
                await gate.future;
                throw PlatformException(code: ErrorCode.NetworkError.value);
              }
              return [_appleProduct().toJson()];
            case 'isEligibleForIntroOfferIOS':
              return true;
            case 'requestPurchase':
              purchaseRequests++;
              return null;
          }
          return null;
        });
    final coordinator = await _create();
    await coordinator.init();
    refreshing = true;
    final loading = coordinator.loadProducts(force: true);
    await fetching.future;
    final checking = coordinator.refreshTrialEligibility();
    final buying = coordinator.purchasePlan(_applePlan, source: 'refreshing');
    await Future<void>.delayed(Duration.zero);
    expect(purchaseRequests, 0);
    gate.complete();
    expect(await loading, isFalse);
    await checking;
    expect((await buying).storeErrorCode, ErrorCode.NetworkError);
    expect(fetchCalls, 2);
    expect(purchaseRequests, 0);
    expect(coordinator.planDetails(_applePlan).hasFreeTrial, isTrue);
  });

  for (final eligibility in [true, false, null]) {
    test('商品刷新完整发布价格和资格：$eligibility', () async {
      final querying = Completer<void>();
      final gate = Completer<void>();
      var refreshing = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            switch (call.method) {
              case 'initConnection':
              case 'endConnection':
                return true;
              case 'fetchProducts':
                return [_appleProduct(price: refreshing ? 24 : 12).toJson()];
              case 'isEligibleForIntroOfferIOS':
                if (!refreshing) return true;
                querying.complete();
                await gate.future;
                if (eligibility == null) {
                  throw PlatformException(code: ErrorCode.ServiceError.value);
                }
                return eligibility;
            }
            return null;
          });
      final coordinator = await _create();
      await coordinator.init();
      final planUpdates = <SubscriptionPlanDetails>[];
      final productUpdates = <SubscriptionPlanDetails>[];
      coordinator.plans.addListener(() {
        planUpdates.add(coordinator.plans.value.single);
      });
      coordinator.products.addListener(() {
        productUpdates.add(coordinator.planDetails(_applePlan));
      });
      refreshing = true;
      final loading = coordinator.loadProducts(force: true);
      await querying.future;
      final checking = coordinator.refreshTrialEligibility();
      expect(coordinator.plans.value.single.hasFreeTrial, isTrue);
      expect(coordinator.planDetails(_applePlan).price?.amount, 12);
      expect(coordinator.products.value.single.price, 12);
      expect(planUpdates, isEmpty);
      expect(productUpdates, isEmpty);
      gate.complete();
      expect(await loading, isTrue);
      await checking;
      final expected = switch (eligibility) {
        true => SubscriptionTrialEligibility.eligible,
        false => SubscriptionTrialEligibility.ineligible,
        null => SubscriptionTrialEligibility.unknown,
      };
      expect(planUpdates, hasLength(1));
      expect(productUpdates, hasLength(1));
      for (final update in [...planUpdates, ...productUpdates]) {
        expect(update.price?.amount, 24);
        expect(update.trialEligibility, expected);
      }
    });
  }

  test('旧资格查询完成后，商品刷新仍按新商品查询资格', () async {
    final oldQuerying = Completer<void>();
    final releaseOldQuery = Completer<void>();
    final fetched = Completer<void>();
    var queryCalls = 0;
    var refreshing = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
            case 'endConnection':
              return true;
            case 'fetchProducts':
              if (refreshing) fetched.complete();
              return [
                _appleProduct(
                  group: refreshing ? 'new-group' : 'group',
                ).toJson(),
              ];
            case 'isEligibleForIntroOfferIOS':
              queryCalls++;
              final group = (call.arguments as Map)['productId'];
              if (queryCalls == 2) {
                oldQuerying.complete();
                await releaseOldQuery.future;
              }
              return group == 'group';
          }
          return null;
        });
    final coordinator = await _create();
    await coordinator.init();
    final oldChecking = coordinator.refreshTrialEligibility();
    await oldQuerying.future;
    refreshing = true;
    final loading = coordinator.loadProducts(force: true);
    await fetched.future;
    releaseOldQuery.complete();
    await oldChecking;
    expect(await loading, isTrue);
    expect(queryCalls, 3);
    expect(
      coordinator.plans.value.single.trialEligibility,
      SubscriptionTrialEligibility.ineligible,
    );
    expect(
      (coordinator.products.value.single as ProductSubscriptionIOS)
          .subscriptionGroupIdIOS,
      'new-group',
    );
  });

  test('Apple 商品解析与资格查询一致识别首次免费试用，排除普通折扣和促销', () async {
    final cases = [
      (product: _appleProduct(id: 'field', group: 'field'), eligible: true),
      (
        product: _appleProduct(
          id: 'intro',
          group: 'intro',
          paymentMode: PaymentModeIOS.Empty,
          offers: [
            const SubscriptionOffer(
              id: 'intro',
              displayPrice: r'$0.00',
              price: 0,
              type: DiscountOfferType.Introductory,
              paymentMode: PaymentMode.FreeTrial,
            ),
          ],
        ),
        eligible: true,
      ),
      (
        product: _appleProduct(
          id: 'discount',
          group: 'discount',
          paymentMode: PaymentModeIOS.PayAsYouGo,
          offers: [
            const SubscriptionOffer(
              id: 'discount',
              displayPrice: r'$1.00',
              price: 1,
              type: DiscountOfferType.Introductory,
              paymentMode: PaymentMode.PayAsYouGo,
            ),
          ],
        ),
        eligible: false,
      ),
      (
        product: _appleProduct(
          id: 'promo',
          group: 'promo',
          paymentMode: PaymentModeIOS.Empty,
          offers: [
            const SubscriptionOffer(
              id: 'promo',
              displayPrice: r'$0.00',
              price: 0,
              type: DiscountOfferType.Promotional,
              paymentMode: PaymentMode.FreeTrial,
            ),
          ],
        ),
        eligible: false,
      ),
    ];
    final queriedGroups = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          expect(call.method, 'isEligibleForIntroOfferIOS');
          queriedGroups.add((call.arguments as Map)['productId'] as String);
          return true;
        });
    final eligibility = await IosSubscriptionHelper.queryTrialEligibility(
      iap: FlutterInappPurchase(
        platform: FakePlatform(operatingSystem: Platform.iOS),
      ),
      products: cases.map((item) => item.product).toList(),
    );
    expect(queriedGroups, ['field', 'intro']);
    for (final item in cases) {
      final expected = item.eligible
          ? SubscriptionTrialEligibility.eligible
          : SubscriptionTrialEligibility.ineligible;
      expect(eligibility[item.product.id], expected);
      final details = const SubscriptionCatalog().resolvePlan(
        SubscriptionPlan(appStoreProductId: item.product.id),
        store: IapStore.Apple,
        products: [item.product],
        appStoreTrialEligibility: SubscriptionTrialEligibility.eligible,
      );
      expect(details.trialEligibility, expected);
      expect(details.hasFreeTrial, item.eligible);
      if (item.product.id == 'discount') {
        expect(
          details.appStoreIntroductoryOffer?.eligibility,
          AppStoreIntroductoryOfferEligibility.unknown,
        );
      }
    }
  });

  test('Apple 逐订阅组查询试用资格，同组去重，失败和缺失组均保留未知', () async {
    final queriedGroups = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          expect(call.method, 'isEligibleForIntroOfferIOS');
          final group = (call.arguments as Map)['productId'] as String;
          queriedGroups.add(group);
          if (group == 'error')
            throw PlatformException(code: 'E_SERVICE_ERROR');
          return group == 'eligible';
        });
    final result = await IosSubscriptionHelper.queryTrialEligibility(
      iap: FlutterInappPurchase(
        platform: FakePlatform(operatingSystem: Platform.iOS),
      ),
      products: [
        _appleProduct(id: 'a', group: 'eligible'),
        _appleProduct(id: 'b', group: 'eligible'),
        _appleProduct(id: 'c', group: 'ineligible'),
        _appleProduct(id: 'd', group: 'error'),
        _appleProduct(id: 'e', group: 'error'),
        _appleProduct(id: 'f', group: ''),
      ],
    );
    expect(queriedGroups, ['eligible', 'ineligible', 'error']);
    expect(result['a'], SubscriptionTrialEligibility.eligible);
    expect(result['b'], SubscriptionTrialEligibility.eligible);
    expect(result['c'], SubscriptionTrialEligibility.ineligible);
    for (final id in ['d', 'e', 'f']) {
      expect(result[id], SubscriptionTrialEligibility.unknown);
    }
  });

  test('Apple 付费首次优惠与同组试用共用查询并随快照刷新', () async {
    const yearly = SubscriptionPlan(appStoreProductId: 'yearly');
    const other = SubscriptionPlan(appStoreProductId: 'other');
    const paidOffer = SubscriptionOffer(
      id: '',
      displayPrice: r'$2.99',
      price: 2.99,
      type: DiscountOfferType.Introductory,
      paymentMode: PaymentMode.PayUpFront,
      period: SubscriptionPeriod(unit: SubscriptionPeriodUnit.Month, value: 1),
      periodCount: 1,
    );
    final queriedGroups = <String>[];
    var eligible = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initConnection':
            case 'endConnection':
              return true;
            case 'fetchProducts':
              return [
                _appleProduct().toJson(),
                for (final (id, group) in [
                  ('yearly', 'group'),
                  ('other', 'paid-only-group'),
                ])
                  _appleProduct(
                    id: id,
                    group: group,
                    paymentMode: PaymentModeIOS.PayUpFront,
                    offers: [paidOffer],
                    price: 59.99,
                    billingUnit: SubscriptionPeriodIOS.Year,
                  ).toJson(),
              ];
            case 'isEligibleForIntroOfferIOS':
              final group = (call.arguments as Map)['productId'] as String;
              queriedGroups.add(group);
              if (!eligible && group == 'paid-only-group') {
                throw PlatformException(code: ErrorCode.ServiceError.value);
              }
              return eligible;
          }
          return null;
        });

    final coordinator = await _create(plans: [_applePlan, yearly, other]);
    await coordinator.init();
    final annual = coordinator.planDetails(yearly);
    expect(queriedGroups, ['group', 'paid-only-group']);
    expect(coordinator.plans.value.first.hasFreeTrial, isTrue);
    expect(annual.hasFreeTrial, isFalse);
    expect(annual.trialPeriod, isNull);
    expect(annual.price?.amount, 59.99);
    expect(annual.billingPeriod?.unit, SubscriptionPeriodUnit.Year);
    expect(annual.billingPeriod?.value, 1);
    expect(annual.appStoreIntroductoryOffer?.price?.displayPrice, r'$2.99');
    expect(annual.appStoreIntroductoryOffer?.totalPeriod?.value, 1);
    expect(
      annual.appStoreIntroductoryOffer?.eligibility,
      AppStoreIntroductoryOfferEligibility.eligible,
    );
    expect(
      coordinator.planDetails(other).appStoreIntroductoryOffer?.eligibility,
      AppStoreIntroductoryOfferEligibility.eligible,
    );

    eligible = false;
    queriedGroups.clear();
    await coordinator.refreshTrialEligibility();
    final [weekly, renewedAnnual, paidOnly] = coordinator.plans.value;
    expect(queriedGroups, ['group', 'paid-only-group']);
    expect(weekly.hasFreeTrial, isFalse);
    expect(
      renewedAnnual.appStoreIntroductoryOffer?.eligibility,
      AppStoreIntroductoryOfferEligibility.ineligible,
    );
    expect(
      paidOnly.appStoreIntroductoryOffer?.eligibility,
      AppStoreIntroductoryOfferEligibility.unknown,
    );
  });
}
