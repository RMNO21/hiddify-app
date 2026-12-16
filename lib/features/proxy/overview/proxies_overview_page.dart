import 'dart:math';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/core/widget/adaptive_icon.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/proxy/audit/ip_quality_audit_dialog.dart';
import 'package:hiddify/features/proxy/gemini/gemini_priority_service.dart';
import 'package:hiddify/features/proxy/keep_top/keep_top_widgets.dart';
import 'package:hiddify/features/proxy/model/proxy_entity.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/proxy/widget/proxy_tile.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class ProxiesOverviewPage extends HookConsumerWidget with PresLogger {
  const ProxiesOverviewPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;

    final proxies = ref.watch(proxiesOverviewNotifierProvider);
    final sortBy = ref.watch(proxiesSortNotifierProvider);
    // the proxies keep top left at rest, under the list: shown at first, then folded or not as the user left them
    final showResting = ref.watch(Preferences.showSleepingProxies);

    // final selectActiveProxyMutation = useMutation(
    //   initialOnFailure: (error) => CustomToast.error(t.presentShortError(error)).show(context),
    // );

    return Scaffold(
      appBar: AppBar(
        title: Text(t.pages.proxies.title),
        actions: [
          if (proxies.valueOrNull != null)
            Builder(
              builder: (context) {
                final isFa = Localizations.localeOf(context).languageCode == 'fa';
                return IconButton(
                  tooltip: isFa ? 'تست کیفیت آی‌پی' : 'Test IP Quality',
                  onPressed: () => showIpQualityAuditDialog(context, ref),
                  icon: const Icon(Icons.verified_user_rounded),
                );
              },
            ),
          if (ref.watch(Preferences.geminiPriority) && proxies.valueOrNull != null)
            Builder(
              builder: (context) {
                final gemini = ref.watch(geminiPriorityProvider);
                final isFa = Localizations.localeOf(context).languageCode == 'fa';
                return IconButton(
                  tooltip: isFa ? 'بررسی جمنای برای کانفیگ‌ها' : 'Scan proxies for Gemini',
                  onPressed: gemini.isChecking
                      ? null
                      : () => ref.read(geminiPriorityProvider.notifier).scanAllAliveProxies(),
                  icon: gemini.isChecking
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_awesome_rounded),
                );
              },
            ),
          const KeepTopAction(),
          PopupMenuButton<ProxiesSort>(
            initialValue: sortBy,
            onSelected: ref.read(proxiesSortNotifierProvider.notifier).update,
            icon: const Icon(FluentIcons.arrow_sort_24_regular),
            tooltip: t.pages.proxies.sort,
            itemBuilder: (context) {
              return [...ProxiesSort.values.map((e) => PopupMenuItem(value: e, child: Text(e.present(t))))];
            },
          ),
          // "Signal style" (off by default) shows pings as the signal instead of numbers
          PopupMenuButton<bool>(
            onSelected: (_) => ref.read(proxyPingStyleNotifierProvider.notifier).toggle(),
            icon: Icon(AdaptiveIcon(context).more),
            tooltip: MaterialLocalizations.of(context).showMenuTooltip,
            itemBuilder: (context) => [
              // a null value would close the menu as cancelled
              PopupMenuItem(
                value: true,
                child: Row(
                  children: [
                    Checkbox(
                      value: ref.read(proxyPingStyleNotifierProvider) == ProxyPingStyle.signal,
                      // a tap on the box itself does what a tap on the item does
                      onChanged: (_) => Navigator.pop(context, true),
                    ),
                    const Gap(8),
                    Text(t.pages.proxies.signalStyle),
                  ],
                ),
              ),
            ],
          ),
          const Gap(8),
        ],
      ),
      floatingActionButton: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // the speed of the proxies listed: what it tests and the data it takes show first, and
          // it starts from there
          if (proxies.valueOrNull case final group?)
            FloatingActionButton.small(
              heroTag: 'upload-test',
              onPressed: () async {
                final count = group.items.where((e) => !e.isGroup && !e.resting).length;
                if (await ref.read(dialogNotifierProvider.notifier).showSpeedTest(count: count)) {
                  await ref.read(proxiesOverviewNotifierProvider.notifier).speedTestAll();
                }
              },
              tooltip: t.pages.proxies.speedTest.title,
              child: const Icon(Icons.speed_rounded, size: 26),
            ),
          const Gap(12),
          FloatingActionButton(
            onPressed: () async => await ref.read(proxiesOverviewNotifierProvider.notifier).urlTest("select"),
            tooltip: t.pages.proxies.testDelay,
            child: const Icon(FluentIcons.flash_24_filled),
          ),
        ],
      ),
      body: proxies.when(
        data: (group) => group != null
            ? LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  // columns wide enough for a proxy's name: two on a usual window, more only when wider
                  final crossAxisCount = PlatformUtils.isMobile && width < 600 ? 1 : max(1, (width / 420).floor());
                  // the proxies in use, then, folded, the ones keep top left at rest
                  final inUse = group.items.where((e) => !e.resting).toList();
                  final resting = group.items.where((e) => e.resting).toList();
                  final listed = inUse.where((e) => e.tag != lowestGroupTag && e.tag != balanceGroupTag).length;
                  final geminiEnabled = ref.watch(Preferences.geminiPriority);
                  final geminiAutoMode = geminiEnabled && ref.watch(Preferences.geminiAutoMode);
                  final geminiState = geminiEnabled ? ref.watch(geminiPriorityProvider) : null;

                  Widget grid(List<OutboundInfo> items) => SliverGrid.builder(
                    itemCount: items.length,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: crossAxisCount,
                      mainAxisExtent: 72,
                    ),
                    itemBuilder: (context, index) {
                      final proxy = items[index];
                      final isSelected =
                          geminiAutoMode && (proxy.tag == lowestGroupTag || proxy.tag == balanceGroupTag)
                          ? false
                          : group.selected == proxy.tag;
                      return ProxyTile(
                        proxy,
                        // a row keeps its own proxy when the list re-sorts, so a pop plays only on arrival
                        key: ValueKey(proxy.tag),
                        selected: isSelected,
                        // a pick goes through hundreds of proxies, a row or two change every second:
                        // their values change in place, nothing pops or loops
                        quiet: group.keepTopPicking,
                        // selecting one at rest loads it and tests it
                        onTap: () async {
                          await ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, proxy.tag);
                        },
                      );
                    },
                  );
                  // a big profile: how many of its proxies run, and what changes it
                  final keepTop = SliverToBoxAdapter(
                    child: KeepTopFooter(listed: listed, picking: group.keepTopPicking, proxies: group.items),
                  );
                  return CustomScrollView(
                    slivers: [
                      if (geminiEnabled && geminiState != null)
                        SliverToBoxAdapter(
                          child: _GeminiModeTile(
                            selected: geminiAutoMode,
                            state: geminiState,
                            onTap: () => ref.read(geminiPriorityProvider.notifier).selectGeminiMode(),
                          ),
                        ),
                      // under the proxies that run; over the ones still being tested, none of which
                      // is kept yet
                      if (group.keepTopPicking) ...[
                        keepTop,
                        const SliverPadding(padding: EdgeInsets.only(top: 12)),
                        grid(inUse),
                      ] else ...[
                        grid(inUse),
                        keepTop,
                      ],
                      if (resting.isNotEmpty) ...[
                        SliverToBoxAdapter(
                          child: RestingProxiesHeader(
                            count: resting.length,
                            shown: showResting,
                            onToggle: () => ref.read(Preferences.showSleepingProxies.notifier).update(!showResting),
                          ),
                        ),
                        if (showResting) grid(resting),
                      ],
                      // room for the buttons over the list's end
                      const SliverPadding(padding: EdgeInsets.only(bottom: 140)),
                    ],
                  );
                },
              )
            : Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    ref.watch(serviceRunningProvider) ? t.pages.proxies.empty : t.pages.proxies.connectToSeeProxies,
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
        error: (error, stackTrace) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(t.pages.proxies.loadFailed, textAlign: TextAlign.center),
                const Gap(12),
                TextButton(
                  onPressed: () => ref.invalidate(proxiesOverviewNotifierProvider),
                  child: Text(t.connection.tapToRetry),
                ),
              ],
            ),
          ),
        ),
        loading: () => const Center(child: CircularProgressIndicator()),
      ),
    );
  }
}

class _GeminiModeTile extends StatelessWidget {
  const _GeminiModeTile({
    required this.selected,
    required this.state,
    required this.onTap,
  });

  final bool selected;
  final GeminiPriorityState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isFa = Localizations.localeOf(context).languageCode == 'fa';

    final statusText = state.isChecking
        ? (isFa
              ? 'در حال بررسی جمنای (${state.testedCount}/${state.totalCount})...'
              : 'Checking Gemini (${state.testedCount}/${state.totalCount})...')
        : state.activeTag != null
        ? (state.noSupportedFound
              ? (isFa
                    ? 'اولویت با جمنای (یافت نشد · متصل به ${state.activeTag})'
                    : 'Gemini Priority (fallback · ${state.activeTag})')
              : (isFa ? 'اولویت با جمنای (${state.activeTag})' : 'Gemini Priority (${state.activeTag})'))
        : (isFa
              ? 'اولویت با جمنای (انتخاب خودکار بهترین سرور جمنای)'
              : 'Gemini Priority (auto-select best Gemini proxy)');

    final iconColor = state.isChecking
        ? theme.colorScheme.primary
        : state.noSupportedFound
        ? Colors.orange
        : state.activeStatus == GeminiProxyStatus.supported
        ? Colors.green
        : theme.colorScheme.primary;

    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      elevation: 0,
      color: selected ? theme.colorScheme.primaryContainer.withValues(alpha: 0.55) : theme.colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: selected
            ? BorderSide(color: theme.colorScheme.primary, width: 1.5)
            : BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: ListTile(
        leading: state.isChecking
            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(Icons.auto_awesome_rounded, color: iconColor),
        title: const Text('gemini', style: TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(statusText, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: selected
            ? Icon(Icons.check_circle_rounded, color: theme.colorScheme.primary)
            : const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    );
  }
}
