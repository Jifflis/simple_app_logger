enum LogDeliveryState {
  ready,
  delivering,
  rateLimited,
  dailyLimitReached,
  authenticationRequired,
  invalidEvent,
  offline,
}

class LogDeliveryStatus {
  const LogDeliveryStatus({
    required this.state,
    required this.queuedLogs,
    this.nextRetryAt,
  });

  final LogDeliveryState state;
  final int queuedLogs;
  final DateTime? nextRetryAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LogDeliveryStatus &&
          state == other.state &&
          queuedLogs == other.queuedLogs &&
          nextRetryAt == other.nextRetryAt;

  @override
  int get hashCode => Object.hash(state, queuedLogs, nextRetryAt);

  @override
  String toString() =>
      'LogDeliveryStatus(state: $state, queuedLogs: $queuedLogs, '
      'nextRetryAt: $nextRetryAt)';
}
