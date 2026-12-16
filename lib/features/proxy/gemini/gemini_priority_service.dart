import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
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
  static const _switchSettleDelay = Duration(milliseconds: 220);

  static const _unsupportedCountries = <String>{
    'IR',
    'RU',
    'BY',
    'CN',
    'HK',
    'MO',
    'KP',
    'SY',
    'CU',
    'VE',
    'AF',
    'MM',
    'SD',
    'SS',
    'YE',
    'LY',
  };

  CancelToken? _cancelToken;
  int _epoch = 0;

  @override
  GeminiPriorityState build() {
    ref.listen<AsyncValue<ConnectionStatus>>(connectionNotifierProvider, (previous, next) {
      final wasConnected = previous?.valueOrNull is Connected;
      final isConnected = next.valueOrNull is Connected;
      final isDisconnected = next.valueOrNull is Disconnected;

      if (!wasConnected && isConnected) {
        if (ref.read(Preferences.geminiPriority) && ref.read(Preferences.geminiAutoMode)) {
          unawaited(_runAfterDelay(const Duration(milliseconds: 600), ensureBestGeminiProxy));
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
        unawaited(ref.read(Preferences.geminiAutoMode.notifier).update(false));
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

    // Re-check Gemini when the active subscription updates while connected in Gemini Auto Mode.
    ref.listen(activeProfileProvider.select((p) => p.valueOrNull?.lastUpdate), (previous, next) {
      if (previous == null || next == null || previous == next) return;
      if (!ref.read(Preferences.geminiPriority) || !ref.read(Preferences.geminiAutoMode)) return;
      if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
      state = state.copyWith(cache: const {});
      unawaited(_runAfterDelay(const Duration(milliseconds: 800), ensureBestGeminiProxy));
    });

    ref.onDispose(_cancelOngoing);

    // If the app starts up already connected in Gemini Auto Mode (e.g. after PC restart),
    // trigger the Gemini check immediately without requiring manual intervention.
    if (ref.read(Preferences.geminiPriority) &&
        ref.read(Preferences.geminiAutoMode) &&
        ref.read(connectionNotifierProvider).valueOrNull is Connected) {
      Future.microtask(() => _runAfterDelay(const Duration(milliseconds: 600), ensureBestGeminiProxy));
    }

    return const GeminiPriorityState();
  }

  Future<void> _runAfterDelay(Duration delay, Future<void> Function() action) async {
    final startEpoch = _epoch;
    await Future<void>.delayed(delay);
    if (startEpoch != _epoch) return;
    if (ref.read(connectionNotifierProvider).valueOrNull is! Connected) return;
    await action();
  }

  void _cancelOngoing() {
    _epoch++;
    _cancelToken?.cancel();
    _cancelToken = null;
  }

  bool get _isConnected => ref.read(connectionNotifierProvider).valueOrNull is Connected;

  /// Activates the dedicated Gemini auto-selector mode (alongside lowest/balance)
  /// and connects to the fastest Gemini-compatible proxy.
  Future<void> selectGeminiMode() async {
    if (!ref.read(Preferences.geminiPriority)) {
      await ref.read(Preferences.geminiPriority.notifier).update(true);
    }
    await ref.read(Preferences.geminiAutoMode.notifier).update(true);
    if (_isConnected) {
      await ensureBestGeminiProxy();
    }
  }

  /// Disables the dedicated Gemini auto-selector mode without turning off Gemini badges/sorting,
  /// allowing the user to manually stay on `lowest`, `balance`, or any specific proxy.
  Future<void> disableGeminiAutoMode() async {
    _cancelOngoing();
    if (ref.read(Preferences.geminiAutoMode)) {
      await ref.read(Preferences.geminiAutoMode.notifier).update(false);
    }
    state = state.copyWith(
      isChecking: false,
      testedCount: 0,
      totalCount: 0,
      clearActiveTag: true,
      activeStatus: GeminiProxyStatus.unknown,
      noSupportedFound: false,
    );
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

  Future<bool> _ensureAndroidProxyReady(DioHttpClient client, int epoch) async {
    if (!Platform.isAndroid) return true;
    if (await client.isLocalProxyReady()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (epoch != _epoch || !_isConnected) return false;
    if (await client.isLocalProxyReady()) return true;

    loggy.warning("gemini priority: Android local mixed port is unavailable; skipping direct probe to avoid IP leak");
    state = state.copyWith(isChecking: false, noSupportedFound: false, activeStatus: GeminiProxyStatus.unknown);
    ref
        .read(inAppNotificationControllerProvider)
        .showInfoToast("Enable Mixed Port in Settings > Inbound to test Gemini on Android.");
    return false;
  }

  /// Finds and selects the fastest proxy that unblocks Google Gemini.
  /// Falls back to the fastest alive proxy if none support Gemini, without disconnecting.
  Future<void> ensureBestGeminiProxy() async {
    if (!ref.read(Preferences.geminiPriority) || !ref.read(Preferences.geminiAutoMode)) return;
    if (!_isConnected) return;

    _cancelOngoing();
    final epoch = _epoch;
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;

    final client = ref.read(httpClientProvider);
    if (!await _ensureAndroidProxyReady(client, epoch)) return;

    var group = await _fetchGroup();
    if (epoch != _epoch || group == null || !_isConnected) return;

    final repo = ref.read(proxyRepositoryProvider);
    final hasAnyAlive = group.items.any(
      (e) => !e.isGroup && e.tag != lowestGroupTag && e.tag != balanceGroupTag && _effectiveDelay(e) > 0,
    );
    if (!hasAnyAlive) {
      state = state.copyWith(isChecking: true, testedCount: 0, totalCount: 0, noSupportedFound: false);
      await repo.urlTest(group.tag).run();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (epoch != _epoch || !_isConnected) return;
      group = await _fetchGroup();
      if (epoch != _epoch || group == null || !_isConnected) return;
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
      if (group.selected != cachedWinner.tag && _isConnected) {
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

    String? foundTag;

    for (var i = 0; i < candidates.length; i++) {
      if (epoch != _epoch || cancelToken.isCancelled || !_isConnected) return;
      final candidate = candidates[i];
      state = state.copyWith(testedCount: i + 1, activeTag: candidate.tag);

      final selected = await repo.selectProxy(group.tag, candidate.tag).map((_) => true).getOrElse((_) => false).run();
      if (!selected) continue;
      await Future<void>.delayed(_switchSettleDelay);
      if (epoch != _epoch || cancelToken.isCancelled || !_isConnected) return;

      final result = await probeGemini(client, cancelToken);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final updatedCache = Map<String, GeminiCacheEntry>.from(state.cache)
        ..[candidate.tag] = GeminiCacheEntry(status: result, checkedAt: DateTime.now());
      state = state.copyWith(cache: updatedCache);

      if (result == GeminiProxyStatus.supported) {
        foundTag = candidate.tag;
        break;
      }
    }

    if (epoch != _epoch || !_isConnected) return;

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
    if (!_isConnected) return;
    _cancelOngoing();
    final epoch = _epoch;
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;

    final client = ref.read(httpClientProvider);
    if (!await _ensureAndroidProxyReady(client, epoch)) return;

    final group = await _fetchGroup();
    if (epoch != _epoch || group == null || !_isConnected) return;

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
    String? bestGeminiTag;

    for (var i = 0; i < candidates.length; i++) {
      if (epoch != _epoch || cancelToken.isCancelled || !_isConnected) return;
      final candidate = candidates[i];
      state = state.copyWith(testedCount: i + 1, activeTag: candidate.tag);

      final selected = await repo.selectProxy(group.tag, candidate.tag).map((_) => true).getOrElse((_) => false).run();
      if (!selected) continue;
      await Future<void>.delayed(_switchSettleDelay);
      if (epoch != _epoch || cancelToken.isCancelled || !_isConnected) return;

      final result = await probeGemini(client, cancelToken);
      if (epoch != _epoch || cancelToken.isCancelled) return;

      final updatedCache = Map<String, GeminiCacheEntry>.from(state.cache)
        ..[candidate.tag] = GeminiCacheEntry(status: result, checkedAt: DateTime.now());
      state = state.copyWith(cache: updatedCache);

      if (result == GeminiProxyStatus.supported && bestGeminiTag == null) {
        bestGeminiTag = candidate.tag;
      }
    }

    if (epoch != _epoch || !_isConnected) return;

    final targetTag = ref.read(Preferences.geminiAutoMode) ? (bestGeminiTag ?? originalSelected) : originalSelected;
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

  /// Multi-signal lightweight Gemini probe (<1KB total):
  /// 1. Gemini API geo check (`API_KEY_INVALID` vs location unsupported)
  /// 2. AI Studio region redirect check (`403`/`available_regions`)
  /// 3. Gemini Web App RPC (`batchexecute` `maGuAc` -> `wrb.fr`)
  /// 4. GeoIP country cross-check (`cloudflare cdn-cgi/trace` + `ip-api.com`)
  static Future<GeminiProxyStatus> probeGemini(DioHttpClient client, CancelToken cancelToken) async {
    try {
      final results = await Future.wait([
        // Signal 1: Gemini Developer API region check (~400B)
        client.probeUrl(
          "https://generativelanguage.googleapis.com/v1beta/models?key=AIzaSyDummyKeyForRegionCheck1234567890",
          cancelToken: cancelToken,
          timeout: const Duration(seconds: 5),
        ),
        // Signal 2: Google AI Studio region redirect check (0B)
        client.probeUrl(
          "https://aistudio.google.com/",
          cancelToken: cancelToken,
          timeout: const Duration(seconds: 5),
          followRedirects: false,
        ),
        // Signal 3: Gemini Web App RPC check (~100B)
        client.probePostUrl(
          "https://gemini.google.com/_/BardChatUi/data/batchexecute",
          data: "f.req=%5B%5B%5B%22maGuAc%22%2C%22%5B0%5D%22%2Cnull%2C%22generic%22%5D%5D%5D",
          cancelToken: cancelToken,
          timeout: const Duration(seconds: 5),
          headers: const {"Content-Type": "application/x-www-form-urlencoded;charset=utf-8"},
        ),
        // Signal 4a: Cloudflare trace country
        client
            .probeUrl(
              "https://www.cloudflare.com/cdn-cgi/trace",
              cancelToken: cancelToken,
              timeout: const Duration(seconds: 4),
            )
            .catchError((_) => Response<String>(requestOptions: RequestOptions())),
        // Signal 4b: ip-api country
        client
            .probeUrl(
              "http://ip-api.com/json/?fields=status,countryCode,proxy,hosting,query",
              cancelToken: cancelToken,
              timeout: const Duration(seconds: 4),
            )
            .catchError((_) => Response<String>(requestOptions: RequestOptions())),
      ]);

      final apiResp = results[0];
      final studioResp = results[1];
      final rpcResp = results[2];
      final cfResp = results[3];
      final ipApiResp = results[4];

      // Check Signal 1: Gemini API
      final apiCode = apiResp.statusCode ?? 0;
      final apiBody = (apiResp.data ?? "").toLowerCase();
      if (apiCode == 403 ||
          apiCode == 451 ||
          apiBody.contains("user location is not supported") ||
          apiBody.contains("location is not supported") ||
          (!apiBody.contains("api_key_invalid") && !apiBody.contains("api key not valid"))) {
        return GeminiProxyStatus.blocked;
      }

      // Check Signal 2: AI Studio
      final studioCode = studioResp.statusCode ?? 0;
      final studioLoc = (studioResp.headers.value("location") ?? "").toLowerCase();
      if (studioCode == 403 ||
          studioCode == 451 ||
          studioCode == 0 ||
          studioLoc.contains("available_regions") ||
          studioLoc.contains("unsupported")) {
        return GeminiProxyStatus.blocked;
      }

      // Check Signal 3: Gemini Web App RPC
      final rpcCode = rpcResp.statusCode ?? 0;
      final rpcBody = (rpcResp.data ?? "").toLowerCase();
      if (rpcCode != 200 || !rpcBody.contains("wrb.fr") || rpcBody.contains("unsupported")) {
        return GeminiProxyStatus.blocked;
      }

      // Check Signal 4: GeoIP country consistency against unsupported/sanctioned countries
      final cfLoc = _extractTraceField(cfResp.data ?? "", "loc").toUpperCase();
      if (cfLoc.isNotEmpty && _unsupportedCountries.contains(cfLoc)) {
        return GeminiProxyStatus.blocked;
      }

      final ipApiBody = ipApiResp.data ?? "";
      if (ipApiBody.isNotEmpty) {
        try {
          final parsed = jsonDecode(ipApiBody);
          if (parsed is Map<String, dynamic>) {
            final cc = (parsed["countryCode"] as String? ?? "").toUpperCase();
            if (cc.isNotEmpty && _unsupportedCountries.contains(cc)) {
              return GeminiProxyStatus.blocked;
            }
          }
        } catch (_) {}
      }

      return GeminiProxyStatus.supported;
    } on DioException catch (_) {
      return GeminiProxyStatus.blocked;
    } catch (_) {
      return GeminiProxyStatus.blocked;
    }
  }

  static String _extractTraceField(String raw, String key) {
    for (final line in raw.split('\n')) {
      final idx = line.indexOf('=');
      if (idx > 0 && line.substring(0, idx).trim() == key) {
        return line.substring(idx + 1).trim();
      }
    }
    return "";
  }
}
