import 'dart:async';

import 'package:dio/dio.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/model/proxy_entity.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

enum GeminiProxyStatus { unknown, checking, supported, blocked }

class GeminiCacheEntry {
  const GeminiCacheEntry({required this.status, required this.checkedAt});

  final GeminiProxyStatus status;
  final DateTime checkedAt;

  bool get isFresh => DateTime.now().difference(checkedAt) < const Duration(minutes: 20);
}

class GeminiPriorityState {
  const GeminiPriorityState({
    this.isChecking = false,
    this.testedCount = 0,
    this.totalCount = 0,
    this.activeTag,
    this.activeStatus = GeminiProxyStatus.unknown,
    this.noSupportedFound = false,
    this.cache = const {},
  });

  final bool isChecking;
  final int testedCount;
  final int totalCount;
  final String? activeTag;
  final GeminiProxyStatus activeStatus;
  final bool noSupportedFound;
  final Map<String, GeminiCacheEntry> cache;

  GeminiProxyStatus statusFor(String tag) {
    final entry = cache[tag];
    if (entry == null || !entry.isFresh) return GeminiProxyStatus.unknown;
    return entry.status;
  }

  GeminiPriorityState copyWith({
    bool? isChecking,
    int? testedCount,
    int? totalCount,
    String? activeTag,
    bool clearActiveTag = false,
    GeminiProxyStatus? activeStatus,
    bool? noSupportedFound,
    Map<String, GeminiCacheEntry>? cache,
  }) {
    return GeminiPriorityState(
      isChecking: isChecking ?? this.isChecking,
      testedCount: testedCount ?? this.testedCount,
      totalCount: totalCount ?? this.totalCount,
      activeTag: clearActiveTag ? null : (activeTag ?? this.activeTag),
      activeStatus: activeStatus ?? this.activeStatus,
      noSupportedFound: noSupportedFound ?? this.noSupportedFound,
      cache: cache ?? this.cache,
    );
  }
}

final geminiPriorityProvider = NotifierProvider<GeminiPriorityNotifier, GeminiPriorityState>(
  GeminiPriorityNotifier.new,
);

class GeminiPriorityNotifier extends Notifier<GeminiPriorityState> with AppLogger {
  static const _maxConnectCandidates = 15;
  static const _maxScanCandidates = 30;
  static const _switchSettleDelay = Duration(milliseconds: 180);

  CancelToken? _cancelToken;
  int _epoch = 0;

  @override
  GeminiPriorityState build() {
    ref.listen<AsyncValue<ConnectionStatus>>(connectionNotifierProvider, (previous, next) {
      final wasConnected = previous?.valueOrNull is Connected;
      final isConnected = next.valueOrNull is Connected;
      final isDisconnected = next.valueOrNull is Disconnected;

      if (!wasConnected && isConnected) {
        if (ref.read(Preferences.geminiPriority)) {
          unawaited(ensureBestGeminiProxy());
        }
      } else if (isDisconnected) {
        _cancelOngoing();
        state = state.copyWith(
          isChecking: false,
          testedCount: 0,
          totalCount: 0,
          clearActiveTag: true,
          activeStatus: GeminiProxyStatus.unknown,
          noSupportedFound: false,
        );
      }
    });

    ref.listen<bool>(Preferences.geminiPriority, (previous, enabled) {
      if (!enabled) {
        _cancelOngoing();
        state = state.copyWith(
          isChecking: false,
          testedCount: 0,
          totalCount: 0,
          activeStatus: GeminiProxyStatus.unknown,
          noSupportedFound: false,
        );
      } else if (ref.read(connectionNotifierProvider).valueOrNull is Connected) {
        unawaited(ensureBestGeminiProxy());
      }
    });

    // Re-check Gemini when the active subscription/profile updates while connected.
    ref.listen(activeProfileProvider.select((p) => p.valueOrNull?.lastUpdate), (previous, next) {
      if (previous == null || next == null || previous == next) return;
      if (!ref.read(Preferences.geminiPriority)) return;
      if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
      state = state.copyWith(cache: const {});
      unawaited(ensureBestGeminiProxy());
    });

    // Re-check Gemini if the core's auto-selector (e.g. `lowest`) switches to an untested/blocked node.
    ref.listen(
      mainOutboundsNotifierProvider.select((v) => v.valueOrNull?.items.firstOrNull?.selected),
      (previous, next) {
        if (next == null || next.isEmpty || next == previous) return;
        if (state.isChecking || !ref.read(Preferences.geminiPriority)) return;
        if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
        if (next == state.activeTag) return;
        if (state.statusFor(next) == GeminiProxyStatus.supported) {
          state = state.copyWith(activeTag: next, activeStatus: GeminiProxyStatus.supported, noSupportedFound: false);
          return;
        }
        unawaited(ensureBestGeminiProxy());
      },
    );

    ref.onDispose(_cancelOngoing);

    // If the app starts up already connected (e.g. after PC restart / auto-start),
    // trigger the Gemini check immediately without requiring a manual tap.
    if (ref.read(Preferences.geminiPriority) && ref.read(connectionNotifierProvider).valueOrNull is Connected) {
      Future.microtask(ensureBestGeminiProxy);
    }

    return const GeminiPriorityState();
  }

  void _cancelOngoing() {
    _epoch++;
    _cancelToken?.cancel();
    _cancelToken = null;
  }

  Future<OutboundGroup?> _fetchGroup() async {
    try {
      final repo = ref.read(proxyRepositoryProvider);
      final either = await repo.watchProxies().first.timeout(const Duration(seconds: 4));
      return either.fold((_) => null, (group) => group);
    } catch (e) {
      loggy.warning("gemini priority: failed to fetch proxies group", e);
      return null;
    }
  }

  int _effectiveDelay(OutboundInfo info) {
    if (info.urlTestDelay > 0 && info.urlTestDelay < 65000) return info.urlTestDelay;
    if (info.urlTestDelay == 0 && info.sortDelay > 0 && info.sortDelay < 65000) return info.sortDelay;
    return 0;
  }

  List<OutboundInfo> _rankedCandidates(OutboundGroup group, {required int limit}) {
    final items = group.items
        .where((e) => !e.isGroup && e.tag != lowestGroupTag && e.tag != balanceGroupTag)
        .toList();

    final alive = items.where((e) => _effectiveDelay(e) > 0).toList()
      ..sort((a, b) => _effectiveDelay(a).compareTo(_effectiveDelay(b)));

    final pool = alive.isNotEmpty ? alive : items;
    final supported = <OutboundInfo>[];
    final untested = <OutboundInfo>[];
    final blocked = <OutboundInfo>[];

    for (final item in pool) {
      switch (state.statusFor(item.tag)) {
        case GeminiProxyStatus.supported:
          supported.add(item);
        case GeminiProxyStatus.blocked:
          blocked.add(item);
        case GeminiProxyStatus.unknown:
        case GeminiProxyStatus.checking:
          untested.add(item);
      }
    }

    return [...supported, ...untested, ...blocked].take(limit).toList();
  }

  /// Finds and selects the fastest proxy that unblocks Google Gemini.
  /// Falls back to the fastest alive proxy if none support Gemini, without disconnecting.
  Future<void> ensureBestGeminiProxy() async {
    if (!ref.read(Preferences.geminiPriority)) return;
    _cancelOngoing();
    final epoch = _epoch;
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;

    var group = await _fetchGroup();
    if (epoch != _epoch || group == null) return;

    final repo = ref.read(proxyRepositoryProvider);
    final hasAnyAlive = group.items.any(
      (e) => !e.isGroup && e.tag != lowestGroupTag && e.tag != balanceGroupTag && _effectiveDelay(e) > 0,
    );
    if (!hasAnyAlive) {
      state = state.copyWith(isChecking: true, testedCount: 0, totalCount: 0, noSupportedFound: false);
      await repo.urlTest(group.tag).run();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (epoch != _epoch) return;
      group = await _fetchGroup();
      if (epoch != _epoch || group == null) return;
    }

    final candidates = _rankedCandidates(group, limit: _maxConnectCandidates);
    if (candidates.isEmpty) {
      state = state.copyWith(isChecking: false, noSupportedFound: true, activeStatus: GeminiProxyStatus.blocked);
      return;
    }

    final bestAliveTag = candidates.first.tag;

    // Fast path: if a fresh cached supported proxy is already at the top, select it immediately.
    final cachedWinner = candidates.where((c) => state.statusFor(c.tag) == GeminiProxyStatus.supported).firstOrNull;
    if (cachedWinner != null) {
      if (group.selected != cachedWinner.tag) {
        await repo.selectProxy(group.tag, cachedWinner.tag).run();
      }
      if (epoch != _epoch) return;
      state = state.copyWith(
        isChecking: false,
        activeTag: cachedWinner.tag,
        activeStatus: GeminiProxyStatus.supported,
        noSupportedFound: false,
      );
      return;
    }

    state = state.copyWith(
      isChecking: true,
      testedCount: 0,
      totalCount: candidates.length,
      noSupportedFound: false,
      activeStatus: GeminiProxyStatus.checking,
    );

    final client = ref.read(httpClientProvider);
    String? foundTag;

    for (var i = 0; i < candidates.length; i++) {
      if (epoch != _epoch || cancelToken.isCancelled) return;
      final candidate = candidates[i];
      state = state.copyWith(testedCount: i + 1, activeTag: candidate.tag);

      final selected = await repo.selectProxy(group.tag, candidate.tag).map((_) => true).getOrElse((_) => false).run();
      if (!selected) continue;
      await Future<void>.delayed(_switchSettleDelay);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final result = await _probeCandidate(client, candidate.tag, cancelToken);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final updatedCache = Map<String, GeminiCacheEntry>.from(state.cache)
        ..[candidate.tag] = GeminiCacheEntry(status: result, checkedAt: DateTime.now());
      state = state.copyWith(cache: updatedCache);

      if (result == GeminiProxyStatus.supported) {
        foundTag = candidate.tag;
        break;
      }
    }

    if (epoch != _epoch) return;

    if (foundTag != null) {
      state = state.copyWith(
        isChecking: false,
        activeTag: foundTag,
        activeStatus: GeminiProxyStatus.supported,
        noSupportedFound: false,
      );
    } else {
      // Fallback to fastest alive proxy so normal censorship bypass still works seamlessly.
      await repo.selectProxy(group.tag, bestAliveTag).run();
      if (epoch != _epoch) return;
      state = state.copyWith(
        isChecking: false,
        activeTag: bestAliveTag,
        activeStatus: GeminiProxyStatus.blocked,
        noSupportedFound: true,
      );
      ref
          .read(inAppNotificationControllerProvider)
          .showInfoToast("No Gemini-compatible proxy found; connected using best available proxy.");
    }
  }

  /// Scans all alive proxies in the active group so the proxy list displays Gemini badges
  /// and prioritizes Gemini-capable nodes at the top.
  Future<void> scanAllAliveProxies() async {
    _cancelOngoing();
    final epoch = _epoch;
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;

    final group = await _fetchGroup();
    if (epoch != _epoch || group == null) return;

    final candidates = _rankedCandidates(group, limit: _maxScanCandidates);
    if (candidates.isEmpty) return;

    final originalSelected = group.selected;
    state = state.copyWith(
      isChecking: true,
      testedCount: 0,
      totalCount: candidates.length,
      noSupportedFound: false,
    );

    final repo = ref.read(proxyRepositoryProvider);
    final client = ref.read(httpClientProvider);
    String? bestGeminiTag;

    for (var i = 0; i < candidates.length; i++) {
      if (epoch != _epoch || cancelToken.isCancelled) return;
      final candidate = candidates[i];
      state = state.copyWith(testedCount: i + 1, activeTag: candidate.tag);

      final selected = await repo.selectProxy(group.tag, candidate.tag).map((_) => true).getOrElse((_) => false).run();
      if (!selected) continue;
      await Future<void>.delayed(_switchSettleDelay);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final result = await _probeCandidate(client, candidate.tag, cancelToken);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final updatedCache = Map<String, GeminiCacheEntry>.from(state.cache)
        ..[candidate.tag] = GeminiCacheEntry(status: result, checkedAt: DateTime.now());
      state = state.copyWith(cache: updatedCache);

      if (result == GeminiProxyStatus.supported && bestGeminiTag == null) {
        bestGeminiTag = candidate.tag;
      }
    }

    if (epoch != _epoch) return;

    final targetTag = bestGeminiTag ?? originalSelected;
    if (targetTag.isNotEmpty) {
      await repo.selectProxy(group.tag, targetTag).run();
    }

    state = state.copyWith(
      isChecking: false,
      activeTag: targetTag.isEmpty ? null : targetTag,
      activeStatus: bestGeminiTag != null ? GeminiProxyStatus.supported : GeminiProxyStatus.blocked,
      noSupportedFound: bestGeminiTag == null,
    );
  }

  Future<GeminiProxyStatus> _probeCandidate(DioHttpClient client, String tag, CancelToken cancelToken) async {
    return probeGemini(client, cancelToken);
  }

  /// Lightweight HTTP probe to determine if the active outbound can access Google Gemini.
  static Future<GeminiProxyStatus> probeGemini(DioHttpClient client, CancelToken cancelToken) async {
    try {
      // Step 1: Server-side Gemini region check using a dummy API key.
      // Google checks IP geo-location BEFORE validating the key:
      // - Supported region -> 400 with reason "API_KEY_INVALID" ("API key not valid").
      // - Unsupported/sanctioned region -> 400/403 with "User location is not supported".
      final apiResp = await client.probeUrl(
        "https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyDummyKeyForRegionCheck1234567890",
        cancelToken: cancelToken,
        timeout: const Duration(seconds: 5),
      );

      final apiCode = apiResp.statusCode ?? 0;
      final apiBody = (apiResp.data ?? "").toLowerCase();
      if (apiCode == 403 ||
          apiCode == 451 ||
          apiBody.contains("user location is not supported") ||
          apiBody.contains("location is not supported") ||
          apiBody.contains("supported in your country") ||
          (!apiBody.contains("api_key_invalid") && !apiBody.contains("api key not valid"))) {
        return GeminiProxyStatus.blocked;
      }

      // Step 2: Authoritative web check on gemini.google.com/app following redirects.
      final webResp = await client.probeUrl(
        "https://gemini.google.com/app",
        cancelToken: cancelToken,
        timeout: const Duration(seconds: 6),
        followRedirects: true,
        maxRedirects: 3,
        headers: const {"Accept-Language": "en-US,en;q=0.9"},
      );

      final webCode = webResp.statusCode ?? 0;
      final finalUrl = webResp.realUri.toString().toLowerCase();
      final webBody = (webResp.data ?? "")
          .toLowerCase()
          .replaceAll("&#39;", "'")
          .replaceAll("&apos;", "'")
          .replaceAll(r"\u0027", "'");
      final cfMitigated = (webResp.headers.value("cf-mitigated") ?? "").toLowerCase();

      if (webCode == 403 ||
          webCode == 451 ||
          cfMitigated.contains("challenge") ||
          finalUrl.contains("unsupported") ||
          finalUrl.contains("policies.google.com") ||
          finalUrl.contains("sorry/index") ||
          webBody.contains("supported in your country") ||
          webBody.contains("available in your country") ||
          webBody.contains("available in your region") ||
          webBody.contains("supported in your region") ||
          webBody.contains("not supported") ||
          webBody.contains("not available") ||
          webBody.contains("stay tuned!")) {
        return GeminiProxyStatus.blocked;
      }

      if (webCode == 200 && webBody.contains("bardchatui") && webBody.contains("servicelogin")) {
        return GeminiProxyStatus.supported;
      }

      return GeminiProxyStatus.blocked;
    } on DioException catch (_) {
      return GeminiProxyStatus.blocked;
    } catch (_) {
      return GeminiProxyStatus.blocked;
    }
  }
}
