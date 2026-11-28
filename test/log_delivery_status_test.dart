import 'package:flutter_test/flutter_test.dart';
import 'package:simple_app_logger/simple_app_logger.dart';

void main() {
  test('initial public delivery status is ready and payload-free', () {
    expect(
      SimpleAppLogger.deliveryStatus,
      const LogDeliveryStatus(state: LogDeliveryState.ready, queuedLogs: 0),
    );
  });

  test('status value equality includes queue count and next retry time', () {
    final retryAt = DateTime.utc(2026, 11, 29);
    final first = LogDeliveryStatus(
      state: LogDeliveryState.dailyLimitReached,
      queuedLogs: 12,
      nextRetryAt: retryAt,
    );
    final same = LogDeliveryStatus(
      state: LogDeliveryState.dailyLimitReached,
      queuedLogs: 12,
      nextRetryAt: retryAt,
    );

    expect(first, same);
    expect(first.hashCode, same.hashCode);
    expect(
      first,
      isNot(
        LogDeliveryStatus(
          state: LogDeliveryState.dailyLimitReached,
          queuedLogs: 13,
          nextRetryAt: retryAt,
        ),
      ),
    );
  });
}
