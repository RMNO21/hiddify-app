import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/features/proxy/audit/ip_quality_audit_service.dart';
import 'package:hiddify/features/proxy/gemini/gemini_priority_service.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

Future<void> showIpQualityAuditDialog(BuildContext context, WidgetRef ref) {
  return showDialog<void>(
    context: context,
    builder: (context) => _IpQualityAuditDialog(parentRef: ref),
  );
}

class _IpQualityAuditDialog extends StatefulWidget {
  const _IpQualityAuditDialog({required this.parentRef});

  final WidgetRef parentRef;

  @override
  State<_IpQualityAuditDialog> createState() => _IpQualityAuditDialogState();
}

class _IpQualityAuditDialogState extends State<_IpQualityAuditDialog> {
  CancelToken? _cancelToken;
  Future<IpQualityReport>? _future;

  @override
  void initState() {
    super.initState();
    _startAudit();
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  void _startAudit() {
    _cancelToken?.cancel();
    final token = CancelToken();
    _cancelToken = token;
    setState(() {
      _future = IpQualityAuditService.runAudit(
        widget.parentRef.read(httpClientProvider),
        cancelToken: token,
      );
    });
  }

  Color _scoreColor(BuildContext context, int score) {
    if (score >= 75) return Colors.green;
    if (score >= 55) return Colors.orange;
    return Theme.of(context).colorScheme.error;
  }

  @override
  Widget build(BuildContext context) {
    final isFa = Localizations.localeOf(context).languageCode == 'fa';
    final theme = Theme.of(context);

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.verified_user_rounded),
          const Gap(8),
          Expanded(
            child: Text(
              isFa ? 'بررسی کیفیت آی‌پی (IP Audit)' : 'IP Quality Audit',
              style: theme.textTheme.titleMedium,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: FutureBuilder<IpQualityReport>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(),
                    const Gap(16),
                    Text(
                      isFa
                          ? 'در حال تست کیفیت آی‌پی، نشت IPv6، ریسک و دسترسی سرویس‌ها...'
                          : 'Auditing IP reputation, IPv6 leak, risk score, and service access...',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              );
            }

            if (snapshot.hasError) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.error_outline_rounded, color: theme.colorScheme.error, size: 36),
                  const Gap(12),
                  Text(
                    isFa
                        ? 'خطا در اجرای تست آی‌پی:\n${snapshot.error}'
                        : 'Failed to audit IP:\n${snapshot.error}',
                    textAlign: TextAlign.center,
                  ),
                ],
              );
            }

            final report = snapshot.requireData;
            final color = _scoreColor(context, report.score);
            final geminiOk = report.geminiStatus == GeminiProxyStatus.supported;

            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Score Banner
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: color.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 26,
                          backgroundColor: color,
                          child: Text(
                            '${report.score}',
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
                          ),
                        ),
                        const Gap(12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isFa ? 'امتیاز کیفیت: ${report.score} از 100' : 'Quality Score: ${report.score} / 100',
                                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                              ),
                              const Gap(2),
                              Text(report.label(isFa), style: theme.textTheme.bodySmall),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Gap(12),

                  // Summary Details
                  _InfoRow(label: 'IPv4', value: report.ipv4),
                  _InfoRow(
                    label: isFa ? 'موقعیت' : 'Location',
                    value: '${report.country} (${report.countryCode}) · ${report.city}',
                  ),
                  _InfoRow(label: isFa ? 'نوع آی‌پی' : 'IP Type', value: report.ipTypeLabel(isFa)),
                  _InfoRow(label: 'ISP / ASN', value: '${report.isp} (${report.asn})'),
                  _InfoRow(
                    label: isFa ? 'ریسک / اشتراکی' : 'Risk / Shared',
                    value: '${report.riskScore}/100 · ${report.subnetDevices} ${isFa ? "دستگاه" : "devices"}',
                  ),
                  _InfoRow(
                    label: 'IPv6',
                    value: report.ipv6 == null
                        ? (isFa ? 'غیرفعال (بدون نشت)' : 'Disabled (No leak)')
                        : (report.ipv6Leaked
                              ? (isFa ? 'نشت شناسایی شد!' : 'LEAK DETECTED!')
                              : '${report.ipv6} (OK)'),
                  ),
                  _InfoRow(
                    label: 'Gemini',
                    value: geminiOk
                        ? (isFa
                              ? 'باز و قابل استفاده ✅${report.geminiGoogleRegion != null ? " (${report.geminiGoogleRegion})" : ""}'
                              : 'Supported ✅${report.geminiGoogleRegion != null ? " (${report.geminiGoogleRegion})" : ""}')
                        : (isFa
                              ? 'تحریم / مسدود ❌${report.geminiReason.isNotEmpty ? " (${report.geminiReason})" : ""}'
                              : 'Blocked ❌${report.geminiReason.isNotEmpty ? " (${report.geminiReason})" : ""}'),
                  ),
                  const Gap(12),

                  // Services Chips
                  Text(
                    isFa ? 'وضعیت دسترسی سرویس‌ها:' : 'Service Reachability:',
                    style: theme.textTheme.labelLarge,
                  ),
                  const Gap(6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      Chip(
                        avatar: Icon(
                          geminiOk ? Icons.check_circle_rounded : Icons.cancel_rounded,
                          size: 16,
                          color: geminiOk ? Colors.green : theme.colorScheme.error,
                        ),
                        label: const Text('Gemini', style: TextStyle(fontSize: 12)),
                        visualDensity: VisualDensity.compact,
                      ),
                      for (final svc in report.services)
                        Chip(
                          avatar: Icon(
                            svc.accessible ? Icons.check_circle_rounded : Icons.cancel_rounded,
                            size: 16,
                            color: svc.accessible ? Colors.green : theme.colorScheme.error,
                          ),
                          label: Text(
                            svc.latencyMs != null ? '${svc.name} (${svc.latencyMs}ms)' : svc.name,
                            style: const TextStyle(fontSize: 12),
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                    ],
                  ),

                  if (report.deductions.isNotEmpty) ...[
                    const Gap(12),
                    Text(
                      isFa ? 'دلایل کسر امتیاز:' : 'Score Deductions:',
                      style: theme.textTheme.labelLarge,
                    ),
                    const Gap(4),
                    for (final d in report.deductions)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          '• -${d.points}: ${isFa ? d.reasonFa : d.reasonEn}',
                          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                        ),
                      ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: _startAudit,
          icon: const Icon(Icons.refresh_rounded, size: 18),
          label: Text(isFa ? 'تست مجدد' : 'Retest'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(isFa ? 'بستن' : 'Close'),
        ),
      ],
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 105,
            child: Text(
              '$label:',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: Theme.of(context).textTheme.bodySmall,
              overflow: TextOverflow.ellipsis,
              maxLines: 2,
            ),
          ),
        ],
      ),
    );
  }
}
