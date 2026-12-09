import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:url_launcher/url_launcher.dart';

import '../util/prefs.dart';
import '../util/uuid_util.dart';

class ReviewClaim {
  const ReviewClaim({
    required this.requestId,
    required this.platform,
    required this.destination,
  });

  static ReviewClaim? fromResponse(Object? response) {
    if (response is! Map || response['eligible'] != true) return null;
    final requestId = response['request_id'];
    final destination = response['destination'];
    if (requestId is! String ||
        !RegExp(
          r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
          caseSensitive: false,
        ).hasMatch(requestId) ||
        destination is! Map ||
        destination['platform'] is! String ||
        destination['value'] is! String ||
        (destination['value'] as String).isEmpty) {
      return null;
    }
    return ReviewClaim(
      requestId: requestId,
      platform: destination['platform'] as String,
      destination: destination['value'] as String,
    );
  }

  final String requestId;
  final String platform;
  final String destination;

  Map<String, Object> toResponse() => {
    'eligible': true,
    'request_id': requestId,
    'destination': {'platform': platform, 'value': destination},
  };
}

class ReviewPrompt {
  ReviewPrompt({
    required this.platform,
    required this.isActive,
    required this.claim,
    required this.recordEvent,
    this.logRateTap,
    this.logDeferred,
    this.storageKey,
    Future<void> Function({String? appStoreId, String? microsoftStoreId})?
    openStoreListing,
  }) : openStoreListing = openStoreListing ?? _openStoreListing;

  final String platform;
  final bool Function() isActive;
  final Future<ReviewClaim?> Function() claim;
  final Future<void> Function(String requestId, Map<String, dynamic> event)
  recordEvent;
  final Future<void> Function()? logRateTap;
  final Future<void> Function()? logDeferred;
  final String? storageKey;
  final Future<void> Function({String? appStoreId, String? microsoftStoreId})
  openStoreListing;

  ReviewClaim? _pending;
  bool _inProgress = false;
  bool _deferred = false;

  static bool supportsPlatform(String platform) =>
      const {'ios', 'macos', 'android', 'windows'}.contains(platform);

  static Future<void> _openStoreListing({
    String? appStoreId,
    String? microsoftStoreId,
  }) async {
    if (microsoftStoreId == null) {
      await InAppReview.instance.openStoreListing(appStoreId: appStoreId);
      return;
    }

    final uri = Uri(
      scheme: 'ms-windows-store',
      host: 'review',
      path: '/',
      queryParameters: {'ProductId': microsoftStoreId},
    );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw StateError('Microsoft Store could not be opened');
    }
  }

  bool _screenIsReady(BuildContext context) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return context.mounted &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        Navigator.maybeOf(context) != null &&
        ModalRoute.isCurrentOf(context) == true &&
        Localizations.of<MaterialLocalizations>(
              context,
              MaterialLocalizations,
            ) !=
            null;
  }

  ReviewClaim? _readPending(String key) {
    try {
      return ReviewClaim.fromResponse(PrefsUtil().getJsonData(key));
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<void> maybePrompt(BuildContext context) async {
    if (_inProgress || _deferred || !isActive() || !_screenIsReady(context)) {
      return;
    }
    _inProgress = true;
    try {
      final key = storageKey;
      final saved = key == null ? null : _readPending(key);
      final request = _pending ?? saved ?? await claim();
      if (request == null || request.platform != platform) return;
      _pending = request;
      if (key != null && saved?.requestId != request.requestId) {
        await PrefsUtil.prefs.setString(key, jsonEncode(request.toResponse()));
      }
      if (!isActive() || !context.mounted || !_screenIsReady(context)) return;
      final rated = await showDialog<bool>(
        context: context,
        useRootNavigator: false,
        barrierDismissible: false,
        builder: (_) => _ReviewDialog(onRate: () => _rate(request)),
      );
      _deferred = rated == false;
      if (_deferred && isActive()) await logDeferred?.call();
    } catch (_) {
      // Optional review prompts must not interrupt the host app.
    } finally {
      _inProgress = false;
    }
  }

  Future<void> _rate(ReviewClaim request) async {
    if (!isActive()) return;
    try {
      await logRateTap?.call();
    } catch (_) {
      // A log storage failure must not interrupt the review flow.
    }
    await _record(request, 'rate_app_tapped');
    if (!isActive()) return;

    try {
      await openStoreListing(
        appStoreId: switch (platform) {
          'ios' || 'macos' => request.destination,
          _ => null,
        },
        microsoftStoreId: platform == 'windows' ? request.destination : null,
      );
    } catch (_) {
      await _record(request, 'store_handoff_failed');
      rethrow;
    }
    _pending = null;
    final key = storageKey;
    if (key != null) await PrefsUtil.prefs.remove(key);
    await _record(request, 'store_handoff_completed');
  }

  Future<void> _record(ReviewClaim request, String type) async {
    if (!isActive()) return;
    try {
      await recordEvent(request.requestId, {
        'event_id': UUIDGenerator.instance.generate(),
        'event_type': type,
        'occurred_at': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (_) {
      // A storage failure must not prevent opening the store.
    }
  }
}

class _ReviewDialog extends StatefulWidget {
  const _ReviewDialog({required this.onRate});

  final Future<void> Function() onRate;

  @override
  State<_ReviewDialog> createState() => _ReviewDialogState();
}

class _ReviewDialogState extends State<_ReviewDialog> {
  bool _opening = false;
  bool _failed = false;

  Future<void> _rate() async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _failed = false;
    });
    try {
      await widget.onRate();
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _opening = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: const Text('Rate this app?'),
      content: Text(
        _failed
            ? 'The store could not be opened. Please try again.'
            : 'Open the store listing to rate this app.',
      ),
      actions: [
        TextButton(
          onPressed: _opening ? null : () => Navigator.of(context).pop(false),
          child: const Text('Remind me later'),
        ),
        FilledButton(
          onPressed: _opening ? null : _rate,
          child: const Text('Rate app'),
        ),
      ],
    ),
  );
}
