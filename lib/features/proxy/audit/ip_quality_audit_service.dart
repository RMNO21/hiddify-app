import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/features/proxy/gemini/gemini_priority_service.dart';

class IpAuditServiceResult {
  const IpAuditServiceResult({
    required this.name,
    required this.accessible,
    this.statusCode,
    this.latencyMs,
    this.note = '',
  });

  final String name;
  final bool accessible;
  final int? statusCode;
  final int? latencyMs;
  final String note;
}

class IpAuditDeduction {
  const IpAuditDeduction({required this.reasonFa, required this.reasonEn, required this.points});

  final String reasonFa;
  final String reasonEn;
  final int points;
}

class IpQualityReport {
  const IpQualityReport({
    required this.score,
    required this.ipv4,
    required this.ipv6,
    required this.ipv6Leaked,
    required this.country,
    required this.countryCode,
    required this.city,
    required this.isp,
    required this.asn,
    required this.isHosting,
    required this.isProxy,
    required this.isMobile,
    required this.riskScore,
    required this.subnetDevices,
    required this.cfColo,
    required this.geminiStatus,
    this.geminiGoogleRegion,
    this.geminiReason = '',
    required this.services,
    required this.deductions,
  });

  final int score;
  final String ipv4;
  final String? ipv6;
  final bool ipv6Leaked;
  final String country;
  final String countryCode;
  final String city;
  final String isp;
  final String asn;
  final bool isHosting;
  final bool isProxy;
  final bool isMobile;
  final int riskScore;
  final int subnetDevices;
  final String cfColo;
  final GeminiProxyStatus geminiStatus;
  final String? geminiGoogleRegion;
  final String geminiReason;
  final List<IpAuditServiceResult> services;
  final List<IpAuditDeduction> deductions;

  String label(bool isFa) {
    if (score >= 90) return isFa ? 'عالی (تمیز و در حد خانگی)' : 'Excellent (Clean Residential-grade)';
    if (score >= 75) return isFa ? 'خوب (مناسب برای اکثر سرویس‌ها)' : 'Good (Reliable for most services)';
    if (score >= 55) return isFa ? 'متوسط (دیتاسنتری / محدودیت نسبی)' : 'Average (Datacenter / Partial blocks)';
    if (score >= 35) return isFa ? 'ضعیف (بلاک یا ریسک بالا)' : 'Poor (High blocks or risk)';
    return isFa ? 'خیلی ضعیف / ناامن (نشت یا بلاک شدید)' : 'Very Poor (Leak or severe blocks)';
  }

  String ipTypeLabel(bool isFa) {
    if (isHosting) return isFa ? 'دیتاسنتری (سرور)' : 'Datacenter / Hosting';
    if (isMobile) return isFa ? 'موبایل' : 'Mobile';
    return isFa ? 'خانگی / ISP عادی' : 'Residential / ISP';
  }
}

class IpQualityAuditService {
  static const _services = <(String, String, Set<int>)>[
    ('Google', 'https://www.google.com', {200, 301, 302}),
    ('ChatGPT', 'https://chatgpt.com', {200, 301, 302, 307, 308}),
    ('OpenAI API', 'https://api.openai.com/v1/models', {200, 401}),
    ('Claude', 'https://claude.ai', {200, 301, 302, 307, 308}),
    ('YouTube', 'https://www.youtube.com', {200, 301, 302}),
    ('GitHub', 'https://github.com', {200, 301, 302}),
    ('Reddit', 'https://www.reddit.com', {200, 301, 302}),
    ('Netflix', 'https://www.netflix.com', {200, 301, 302, 307}),
  ];

  static Future<IpQualityReport> runAudit(DioHttpClient client, {CancelToken? cancelToken}) async {
    final token = cancelToken ?? CancelToken();

    if (Platform.isAndroid && !await client.isLocalProxyReady()) {
      throw StateError(
        "Local proxy port is closed. Enable 'Local Proxy in VPN' & 'Mixed Port' in Settings > Inbound and reconnect VPN.",
      );
    }

    final futureIpv4 = _safeGet(client, 'https://api.ipify.org', token);
    final futureIpv6 = _safeGet(client, 'https://api64.ipify.org', token, timeout: 4);
    final futureIpInfo = _safeGetJson(client, 'https://ipinfo.io/json', token, timeout: 6);
    final futureIpApi = _safeGetJson(
      client,
      'http://ip-api.com/json/?fields=status,country,countryCode,regionName,city,isp,org,as,reverse,mobile,proxy,hosting,query',
      token,
      timeout: 6,
    );
    final futureCf = _safeGet(client, 'https://www.cloudflare.com/cdn-cgi/trace', token);
    final futureGemini = GeminiPriorityNotifier.probeGeminiDetailed(client, token);
    final futureServices = Future.wait(_services.map((svc) => _checkService(client, svc, token)));

    final ipv4Body = (await futureIpv4)?.trim() ?? '';
    final ipv6Body = (await futureIpv6)?.trim() ?? '';
    final ipinfo = await futureIpInfo;
    final ipapi = await futureIpApi;
    final cfRaw = (await futureCf) ?? '';
    final cf = _parseTrace(cfRaw);

    final ipv4 = ipv4Body.isNotEmpty
        ? ipv4Body
        : '${ipapi['query'] ?? ipinfo['ip'] ?? cf['ip'] ?? ''}';
    final ipv6 = ipv6Body.contains(':') ? ipv6Body : null;

    final egressCountry = '${ipapi['countryCode'] ?? ipinfo['country'] ?? cf['loc'] ?? ''}'.toUpperCase();

    Map<String, dynamic> proxyCheckRaw = {};
    if (ipv4.isNotEmpty) {
      proxyCheckRaw = await _safeGetJson(
        client,
        'https://proxycheck.io/v2/$ipv4?vpn=1&asn=1&risk=1',
        token,
        timeout: 6,
      );
    }

    final pcIpRaw = proxyCheckRaw[ipv4];
    final pcIp = pcIpRaw is Map<String, dynamic> ? pcIpRaw : const <String, dynamic>{};

    var ipv6Leaked = false;
    if (ipv6 != null) {
      final v6Meta = await _safeGetJson(client, 'http://ip-api.com/json/$ipv6?fields=countryCode,isp', token, timeout: 4);
      final v6Country = '${v6Meta['countryCode'] ?? ''}'.toUpperCase();
      if (v6Country.isNotEmpty && egressCountry.isNotEmpty && v6Country != egressCountry) {
        ipv6Leaked = true;
      }
    }

    final geminiResult = await futureGemini;
    final geminiStatus = geminiResult.status;
    final serviceResults = await futureServices;

    final isHosting =
        ipapi['hosting'] == true || '${pcIp['type'] ?? ''}'.toLowerCase() == 'hosting';
    final isProxy =
        ipapi['proxy'] == true || '${pcIp['proxy'] ?? ''}'.toLowerCase() == 'yes';
    final isMobile = ipapi['mobile'] == true;
    final riskScore = int.tryParse('${pcIp['risk'] ?? 0}') ?? 0;
    final devicesMap = pcIp['devices'];
    final subnetDevices = devicesMap is Map ? (int.tryParse('${devicesMap['subnet'] ?? 0}') ?? 0) : 0;

    var score = 100;
    final deductions = <IpAuditDeduction>[];

    void deduct(String fa, String en, int pts) {
      if (pts <= 0) return;
      deductions.add(IpAuditDeduction(reasonFa: fa, reasonEn: en, points: pts));
      score -= pts;
    }

    if (ipv6Leaked) {
      deduct('نشت IPv6 (کشور IPv6 با IPv4 متفاوت است)', 'IPv6 leak (country differs from IPv4)', 30);
    }
    if (isProxy) {
      deduct('شناسایی مستقیم به عنوان Proxy/VPN عمومی', 'Detected as public Proxy/VPN', 20);
    }
    if (isHosting) {
      deduct('آی‌پی دیتاسنتری (Hosting) است نه خانگی', 'Datacenter/Hosting IP instead of residential', 18);
    }
    if (riskScore >= 66) {
      deduct('امتیاز ریسک بالا در ProxyCheck ($riskScore)', 'High ProxyCheck risk score ($riskScore)', 10);
    } else if (riskScore >= 30) {
      deduct('امتیاز ریسک متوسط در ProxyCheck ($riskScore)', 'Medium ProxyCheck risk score ($riskScore)', 3);
    }
    if (subnetDevices > 100) {
      deduct('ترافیک اشتراکی سنگین در ساب‌نت ($subnetDevices دستگاه)', 'Heavy shared subnet ($subnetDevices devices)', 6);
    } else if (subnetDevices > 20) {
      deduct('ترافیک اشتراکی متوسط در ساب‌نت ($subnetDevices دستگاه)', 'Moderate shared subnet ($subnetDevices devices)', 3);
    }
    if (geminiStatus != GeminiProxyStatus.supported) {
      deduct('عدم دسترسی یا تحریم در Google Gemini', 'Google Gemini blocked or unsupported', 10);
    }

    final blockedServices = serviceResults.where((s) => !s.accessible).toList();
    if (blockedServices.isNotEmpty) {
      final svcPenalty = (blockedServices.length * 5).clamp(0, 25);
      final names = blockedServices.map((s) => s.name).join(', ');
      deduct('محدودیت یا مسدودی در سرویس‌ها ($names)', 'Blocked/restricted services ($names)', svcPenalty);
    }

    final finalScore = score.clamp(1, 100);

    return IpQualityReport(
      score: finalScore,
      ipv4: ipv4.isEmpty ? 'Unknown' : ipv4,
      ipv6: ipv6,
      ipv6Leaked: ipv6Leaked,
      country: '${ipapi['country'] ?? pcIp['country'] ?? egressCountry}',
      countryCode: egressCountry,
      city: '${ipinfo['city'] ?? ipapi['city'] ?? pcIp['city'] ?? ''}',
      isp: '${ipapi['isp'] ?? pcIp['provider'] ?? ipinfo['org'] ?? ''}',
      asn: '${ipapi['as'] ?? ipinfo['org'] ?? ''}',
      isHosting: isHosting,
      isProxy: isProxy,
      isMobile: isMobile,
      riskScore: riskScore,
      subnetDevices: subnetDevices,
      cfColo: cf['colo'] ?? '-',
      geminiStatus: geminiStatus,
      geminiGoogleRegion: geminiResult.googleRegion,
      geminiReason: geminiResult.reason,
      services: serviceResults,
      deductions: deductions,
    );
  }

  static Future<IpAuditServiceResult> _checkService(
    DioHttpClient client,
    (String, String, Set<int>) item,
    CancelToken cancelToken,
  ) async {
    final (name, url, okCodes) = item;
    final sw = Stopwatch()..start();
    try {
      final resp = await client.probeUrl(
        url,
        cancelToken: cancelToken,
        followRedirects: false,
      );
      sw.stop();
      final code = resp.statusCode;
      final ok = code != null && okCodes.contains(code);
      return IpAuditServiceResult(
        name: name,
        accessible: ok,
        statusCode: code,
        latencyMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      sw.stop();
      return IpAuditServiceResult(
        name: name,
        accessible: false,
        latencyMs: sw.elapsedMilliseconds,
        note: e.toString(),
      );
    }
  }

  static Future<String?> _safeGet(
    DioHttpClient client,
    String url,
    CancelToken cancelToken, {
    int timeout = 5,
  }) async {
    try {
      final resp = await client.probeUrl(
        url,
        cancelToken: cancelToken,
        timeout: Duration(seconds: timeout),
      );
      if ((resp.statusCode ?? 0) >= 500) return null;
      return resp.data;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> _safeGetJson(
    DioHttpClient client,
    String url,
    CancelToken cancelToken, {
    int timeout = 5,
  }) async {
    final raw = await _safeGet(client, url, cancelToken, timeout: timeout);
    if (raw == null || raw.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }

  static Map<String, String> _parseTrace(String raw) {
    final map = <String, String>{};
    for (final line in raw.split('\n')) {
      final idx = line.indexOf('=');
      if (idx > 0) {
        map[line.substring(0, idx).trim()] = line.substring(idx + 1).trim();
      }
    }
    return map;
  }
}
