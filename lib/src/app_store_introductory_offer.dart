import 'package:flutter_inapp_purchase/flutter_inapp_purchase.dart';

import 'subscription_price.dart';

/// Apple 对当前账户的订阅组首次优惠资格。
enum AppStoreIntroductoryOfferEligibility { unknown, eligible, ineligible }

/// Apple 首次优惠的计费方式。
enum AppStoreIntroductoryOfferMode {
  freeTrial,
  payAsYouGo,
  payUpFront,
  unknown,
}

/// 商品的首次优惠条款与当前账户资格。
class AppStoreIntroductoryOffer {
  const AppStoreIntroductoryOffer({
    required this.mode,
    required this.eligibility,
    this.price,
    this.period,
    this.periodCount,
    this.totalPeriod,
  });

  final AppStoreIntroductoryOfferMode mode;
  final AppStoreIntroductoryOfferEligibility eligibility;

  /// 每次优惠扣款的价格，预付模式为一次支付的总价。
  final SubscriptionPrice? price;

  /// 单个优惠周期与重复次数，商店缺失字段时保留空值。
  final SubscriptionPeriod? period;
  final int? periodCount;

  /// 优惠覆盖的总时长，保留原时间单位。
  final SubscriptionPeriod? totalPeriod;
}
