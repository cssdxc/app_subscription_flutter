import 'package:flutter_inapp_purchase/flutter_inapp_purchase.dart';

import 'app_store_introductory_offer.dart';
import 'subscription_price.dart';

/// 统一识别 Apple 首次优惠及其条款，促销优惠保持独立。
extension AppStoreOfferProduct on ProductSubscriptionIOS {
  AppStoreIntroductoryOffer? resolveIntroductoryOffer({
    AppStoreIntroductoryOfferEligibility? eligibility,
    AppStoreIntroductoryOfferEligibility? freeTrialEligibility,
  }) {
    final offers = (subscriptionOffers ?? const <SubscriptionOffer>[])
        .where((offer) => offer.type == DiscountOfferType.Introductory)
        .toList();
    final offer = offers.length == 1 ? offers.single : null;
    final mode = switch (offer?.paymentMode) {
      PaymentMode.FreeTrial => AppStoreIntroductoryOfferMode.freeTrial,
      PaymentMode.PayAsYouGo => AppStoreIntroductoryOfferMode.payAsYouGo,
      PaymentMode.PayUpFront => AppStoreIntroductoryOfferMode.payUpFront,
      _ => switch (introductoryPricePaymentModeIOS) {
        PaymentModeIOS.FreeTrial => AppStoreIntroductoryOfferMode.freeTrial,
        PaymentModeIOS.PayAsYouGo => AppStoreIntroductoryOfferMode.payAsYouGo,
        PaymentModeIOS.PayUpFront => AppStoreIntroductoryOfferMode.payUpFront,
        PaymentModeIOS.Empty => AppStoreIntroductoryOfferMode.unknown,
      },
    };
    if (offers.isEmpty && mode == AppStoreIntroductoryOfferMode.unknown) {
      return null;
    }

    final rawPeriod = offer?.period;
    final period =
        rawPeriod == null ||
            rawPeriod.unit == SubscriptionPeriodUnit.Unknown ||
            rawPeriod.value <= 0
        ? null
        : rawPeriod;
    final rawCount = offer?.periodCount ?? offer?.numberOfPeriodsIOS;
    final periodCount = rawCount != null && rawCount > 0 ? rawCount : null;
    final total = period != null && periodCount != null
        ? SubscriptionPeriod(
            unit: period.unit,
            value: period.value * periodCount,
          )
        // OpenIAP 的旧字段包含归一化后的总时长。
        : appStorePeriod(
            introductoryPriceSubscriptionPeriodIOS,
            introductoryPriceNumberOfPeriodsIOS,
          );
    final amount =
        offer?.price ?? double.tryParse(introductoryPriceAsAmountIOS ?? '');
    final displayPrice = offer?.displayPrice ?? introductoryPriceIOS;
    return AppStoreIntroductoryOffer(
      mode: mode,
      eligibility:
          eligibility ??
          (mode == AppStoreIntroductoryOfferMode.freeTrial
              ? freeTrialEligibility
              : null) ??
          AppStoreIntroductoryOfferEligibility.unknown,
      period: period,
      periodCount: periodCount,
      totalPeriod: total,
      price:
          amount != null &&
              amount.isFinite &&
              (mode == AppStoreIntroductoryOfferMode.freeTrial
                  ? amount == 0
                  : amount > 0) &&
              currency.trim().isNotEmpty &&
              displayPrice != null &&
              displayPrice.trim().isNotEmpty
          ? SubscriptionPrice(
              amount: amount,
              currencyCode: currency,
              displayPrice: displayPrice,
              period: mode == AppStoreIntroductoryOfferMode.payUpFront
                  ? total
                  : period,
            )
          : null,
    );
  }
}

SubscriptionPeriod? appStorePeriod(SubscriptionPeriodIOS? unit, String? value) {
  final count = int.tryParse(value ?? '');
  if (count == null || count <= 0) return null;
  final periodUnit = switch (unit) {
    SubscriptionPeriodIOS.Day => SubscriptionPeriodUnit.Day,
    SubscriptionPeriodIOS.Week => SubscriptionPeriodUnit.Week,
    SubscriptionPeriodIOS.Month => SubscriptionPeriodUnit.Month,
    SubscriptionPeriodIOS.Year => SubscriptionPeriodUnit.Year,
    _ => SubscriptionPeriodUnit.Unknown,
  };
  return periodUnit == SubscriptionPeriodUnit.Unknown
      ? null
      : SubscriptionPeriod(unit: periodUnit, value: count);
}
