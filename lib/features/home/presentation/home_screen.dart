import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import 'package:flutter_svg/flutter_svg.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/btc_format.dart';
import '../../../models/dca_entry.dart';
import '../../../models/fee_estimate.dart';
import '../../../models/network_route.dart';
import '../../../models/price_data.dart';
import '../../../providers/alerts_provider.dart';
import '../../../providers/dca_provider.dart';
import '../../../providers/fee_alerts_provider.dart';
import '../../../providers/fee_provider.dart';
import '../../../providers/home_refresh_provider.dart';
import '../../../providers/fee_settings_provider.dart';
import '../../../providers/health_check_provider.dart';
import '../../../providers/network_settings_provider.dart';
import '../../../services/review_prompt_service.dart';
import '../../../providers/portfolio_provider.dart';
import '../../../providers/price_provider.dart';
import '../../../providers/purchase_provider.dart';
import '../../../providers/sats_mode_provider.dart';
import '../../../providers/route_status_provider.dart';
import '../../../providers/wallets_provider.dart';
import '../../../services/embedded_tor_service.dart';
import '../../../services/fee_service.dart';
import '../../../services/price_service.dart';
import '../../../widgets/alerts_sheet.dart';
import '../../../widgets/net_worth_card.dart';
import '../../../widgets/price_chart.dart';
import '../../../widgets/route_status_pill.dart';
import '../../../services/network/route_gate.dart';
import 'home_wallet_card.dart';

/// One-shot per process, like `_splashShown` in app.dart: the rating prompt
/// bookkeeping runs once per cold start, not on every rebuild.
bool _reviewPromptScheduled = false;

class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final portfolio = ref.watch(portfolioProvider);

    if (!_reviewPromptScheduled) {
      _reviewPromptScheduled = true;
      final hasHoldings = portfolio.hasAmount;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ReviewPromptService.onHomeShown(hasHoldings: hasHoldings);
      });
    }
    final priceAsync = ref.watch(priceProvider);
    final selectedDays = ref.watch(selectedTimeframeDaysProvider);
    final dcaEntries = ref.watch(dcaProvider);

    // Timeframe-aware % change: for non-1D frames, compute open→close from
    // chart data. BTC % change is currency-independent, so one fetch covers all
    // currency cards. Falls back to null (cards use 24h from priceData).
    final primaryCurrency = portfolio.primaryCurrency;
    double? timeframeChange;
    if (selectedDays != 1) {
      final chartData = ref
          .watch(chartDataProvider((primaryCurrency, selectedDays)))
          .valueOrNull;
      if (chartData != null && chartData.length >= 2) {
        final first = chartData.first.$2;
        final last = chartData.last.$2;
        if (first > 0) timeframeChange = (last - first) / first * 100;
      }
    }

    final alerts = ref.watch(alertsProvider);
    final feeAlerts = ref.watch(feeAlertsProvider);
    final activeAlertCount = alerts.where((a) => !a.fired).length +
        feeAlerts.where((a) => !a.fired).length;
    final showWalletCard = ref.watch(showHomeWalletCardProvider);

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leadingWidth: 120,
        leading: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 0, 10),
          child: SvgPicture.asset(
            Theme.of(context).brightness == Brightness.dark
                ? 'assets/images/logo_text.svg'
                : 'assets/images/logo_text_light.svg',
            fit: BoxFit.contain,
            alignment: Alignment.centerLeft,
          ),
        ),
        // The connection pill, at the end of the room between the logo and
        // the bell. Not a heading, so no header semantics.
        title: const Align(
          alignment: AlignmentDirectional.centerEnd,
          child: RouteStatusPill(),
        ),
        titleSpacing: 4,
        excludeHeaderSemantics: true,
        actions: [
          Stack(
            alignment: Alignment.center,
            children: [
              IconButton(
                icon: Icon(
                  activeAlertCount > 0
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_none_outlined,
                ),
                tooltip: 'Price alerts',
                onPressed: () => showAlertsSheet(context),
              ),
              if (activeAlertCount > 0)
                Positioned(
                  top: 10,
                  right: 10,
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: const BoxDecoration(
                      color: AppColors.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
      body: RefreshIndicator(
        color: AppColors.primary,
        backgroundColor: Theme.of(context).colorScheme.surface,
        // Shared with the Tor ready transition (routeStatusProvider).
        onRefresh: () => ref.read(homeRefreshProvider).refreshAll(),
        child: priceAsync.when(
          loading: () => _buildBody(
            context: context,
            ref: ref,
            portfolio: portfolio,
            selectedDays: selectedDays,
            showWalletCard: showWalletCard,
            priceWidget: _LoadingCards(count: portfolio.selectedCurrencies.length),
            chartWidget: _ChartSection(
              portfolio: portfolio,
              selectedDays: selectedDays,
            ),
          ),
          error: (error, _) => _buildBody(
            context: context,
            ref: ref,
            portfolio: portfolio,
            selectedDays: selectedDays,
            showWalletCard: showWalletCard,
            priceWidget: _ErrorCard(
              error: error,
              onRetry: () => ref.read(priceProvider.notifier).refresh(),
            ),
            chartWidget: const SizedBox.shrink(),
          ),
          data: (priceData) {
            final currencies = portfolio.selectedCurrencies;
            return CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                if (portfolio.hasAmount)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(13, 8, 16, 16),
                    sliver: SliverToBoxAdapter(
                      child: _BtcAmountRow(portfolio: portfolio),
                    ),
                  ),
                if (!portfolio.hasAmount)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                    sliver: SliverToBoxAdapter(
                      child: _NoAmountPrompt(
                        priceData: priceData,
                        selectedDays: selectedDays,
                        timeframeChange: timeframeChange,
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: SliverReorderableList(
                      itemCount: currencies.length,
                      onReorderItem: (oldIndex, newIndex) {
                        final list = [...currencies];
                        list.insert(newIndex, list.removeAt(oldIndex));
                        ref.read(portfolioProvider.notifier).setCurrencies(list);
                      },
                      itemBuilder: (context, index) {
                        final c = currencies[index];
                        final matchingEntries = dcaEntries
                            .where((e) => e.currency.toLowerCase() == c.toLowerCase())
                            .toList();
                        final dcaStats = matchingEntries.isNotEmpty
                            ? DcaStats.fromEntries(
                                matchingEntries,
                                viewCurrency: c,
                                currentPrices: priceData.prices,
                              )
                            : null;
                        // For 1D use the 24h value from the price API;
                        // for other frames use the chart-computed change.
                        final cardChange = selectedDays == 1
                            ? priceData.changeFor(c)
                            : timeframeChange;
                        return ReorderableDelayedDragStartListener(
                          key: ValueKey(c),
                          index: index,
                          child: Dismissible(
                            key: ValueKey('dismiss_$c'),
                            direction: DismissDirection.endToStart,
                            background: Container(
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.only(right: 24),
                              decoration: BoxDecoration(
                                color: AppColors.negative,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(Icons.delete_outline,
                                  color: Colors.white, size: 24),
                            ),
                            confirmDismiss: (_) async {
                              if (currencies.length <= 1) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                        'Keep at least one display currency'),
                                  ),
                                );
                                return false;
                              }
                              return true;
                            },
                            onDismissed: (_) {
                              final updated = currencies
                                  .where((cur) => cur != c)
                                  .toList();
                              ref
                                  .read(portfolioProvider.notifier)
                                  .setCurrencies(updated);
                            },
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: NetWorthCard(
                                currencyCode: c,
                                portfolio: portfolio,
                                priceData: priceData,
                                dcaStats: dcaStats,
                                timeframeChange: cardChange,
                                timeframeDays: selectedDays,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                // Directly below the net-worth card (ruling R-B4c). Each
                // net-worth card already ends in a 12 px gap.
                if (showWalletCard)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                        16, portfolio.hasAmount ? 4 : 16, 16, 0),
                    sliver: const SliverToBoxAdapter(child: HomeWalletCard()),
                  ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              'PRICE CHART',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                reverse: true,
                                child: Row(
                                  children: AppConstants.chartTimeframes.map((tf) {
                                    return Padding(
                                      padding: const EdgeInsets.only(left: 4),
                                      child: TimeframeButton(
                                        label: tf.label,
                                        isSelected: selectedDays == tf.days,
                                        onTap: () => ref
                                            .read(selectedTimeframeDaysProvider.notifier)
                                            .state = tf.days,
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        _ChartSection(
                          portfolio: portfolio,
                          selectedDays: selectedDays,
                        ),
                        const SizedBox(height: 16),
                        _LastUpdatedRow(
                          fetchedAt: priceData.fetchedAt,
                          isStale: priceData.isStale,
                        ),
                      ],
                    ),
                  ),
                ),
                const SliverToBoxAdapter(
                  child: _FeeSectionSliver(),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 32)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildBody({
    required BuildContext context,
    required WidgetRef ref,
    required portfolio,
    required int selectedDays,
    required bool showWalletCard,
    required Widget priceWidget,
    required Widget chartWidget,
  }) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        // BTC holding row — only shown once a balance is set
        if (portfolio.hasAmount) ...[
          _BtcAmountRow(portfolio: portfolio),
          const SizedBox(height: 20),
        ],

        // Net worth cards
        if (!portfolio.hasAmount) _NoAmountPrompt() else priceWidget,
        if (showWalletCard) ...[
          const SizedBox(height: 16),
          const HomeWalletCard(),
        ],
        const SizedBox(height: 24),

        // Chart section header
        Row(
          children: [
            Text(
              'PRICE CHART',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(width: 8),
            // Timeframe selector — scrollable so 6 buttons don't overflow
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true, // keep rightmost buttons visible by default
                child: Row(
                  children: AppConstants.chartTimeframes.map((tf) {
                    return Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: TimeframeButton(
                        label: tf.label,
                        isSelected: selectedDays == tf.days,
                        onTap: () => ref
                            .read(selectedTimeframeDaysProvider.notifier)
                            .state = tf.days,
                      ),
                    );
                  }).toList(),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        chartWidget,
      ],
    );
  }
}

/// The BTC holding row. Built only once a balance is set: both callers
/// check `portfolio.hasAmount` first (the set-up prompt takes its place
/// otherwise).
class _BtcAmountRow extends ConsumerWidget {
  final dynamic portfolio;

  const _BtcAmountRow({required this.portfolio});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final satsMode = ref.watch(satsModeProvider);
    final hasWallets = ref.watch(walletsProvider.select((w) => w.isNotEmpty));
    final isScanning =
        ref.watch(walletsProvider.select((w) => w.any((e) => e.isScanning)));
    final btcStr = formatBtcAmount(portfolio.btcAmount, satsMode: satsMode);

    // Only rebuild when health check transitions to Done — not on every progress tick.
    final healthResult = ref.watch(
      portfolioHealthCheckProvider
          .select((s) => s is HealthCheckDone ? s.result : null),
    );

    return Row(
      children: [
        GestureDetector(
          onTap: () => ref.read(satsModeProvider.notifier).toggle(),
          behavior: HitTestBehavior.opaque,
          child: BtcUnitIcon(satsMode: satsMode, color: AppColors.primary, size: 22),
        ),
        const SizedBox(width: 8),
        // The amount takes the free space and keeps its natural width, so
        // it isn't cut short to make room for nothing, and the health chip
        // stays at the end.
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: InkWell(
              // The Wallets tab for everyone (ruling R-B4b): a Pro user's
              // wallets, or the pitch for letting Bag read the balance for a
              // free user. The unit icon keeps its own tap target for the
              // BTC/sats toggle.
              onTap: () => context.go('/wallets'),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        btcStr,
                        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                              color: Theme.of(context).colorScheme.onSurface,
                              fontWeight: FontWeight.w500,
                            ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (hasWallets) ...[
                      const SizedBox(width: 6),
                      Tooltip(
                        message: isScanning
                            ? 'Scanning wallet…'
                            : 'Balance from your connected holdings',
                        child: isScanning
                            ? const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: AppColors.primary,
                                ),
                              )
                            : const Icon(
                                Icons.account_balance_wallet_outlined,
                                size: 14,
                                color: AppColors.primary,
                              ),
                      ),
                    ],
                    const SizedBox(width: 2),
                    Icon(
                      Icons.chevron_right,
                      size: 16,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (healthResult != null) ...[
          const SizedBox(width: 8),
          // At most about a third of the screen: at large text on a narrow
          // phone the chip shrinks instead of pushing the row past the edge.
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.35,
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: _HealthChip(result: healthResult),
            ),
          ),
        ],
      ],
    );
  }
}

class _NoAmountPrompt extends ConsumerWidget {
  final PriceData? priceData;
  final int selectedDays;
  final double? timeframeChange;

  const _NoAmountPrompt({
    this.priceData,
    this.selectedDays = 1,
    this.timeframeChange,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final portfolio = ref.watch(portfolioProvider);
    final currency = portfolio.primaryCurrency;
    final price = priceData?.priceFor(currency);
    final fmt = NumberFormat.simpleCurrency(name: currency.toUpperCase());

    // Mirror how NetWorthCard works: 1D uses the 24h value from the API;
    // any other timeframe uses the chart-computed open→close change.
    final displayChange = selectedDays == 1
        ? priceData?.changeFor(currency)
        : timeframeChange;
    final tfLabel = AppConstants.chartTimeframes
        .firstWhere((t) => t.days == selectedDays,
            orElse: () => (label: '1D', days: 1))
        .label;

    return GestureDetector(
      onTap: () => context.go('/settings'),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.primary.withValues(alpha: 0.4)),
        ),
        child: Column(
          children: [
            if (price != null) ...[
              Text(
                fmt.format(price),
                style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              if (displayChange != null) ...[
                const SizedBox(height: 4),
                Text(
                  '${displayChange >= 0 ? '+' : ''}${displayChange.toStringAsFixed(2)}% · $tfLabel',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: displayChange >= 0
                            ? AppColors.positive
                            : AppColors.negative,
                        fontWeight: FontWeight.w500,
                      ),
                ),
              ],
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 12),
            ],
            const Icon(Icons.currency_bitcoin, color: AppColors.primary, size: 28),
            const SizedBox(height: 8),
            Text(
              'Set up your portfolio',
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    color: AppColors.primary,
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 4),
            Text(
              'Tap to enter your BTC balance',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppColors.primary.withValues(alpha: 0.75),
                  ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _ChartSection extends ConsumerWidget {
  final dynamic portfolio;
  final int selectedDays;

  const _ChartSection({
    required this.portfolio,
    required this.selectedDays,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currency = portfolio.primaryCurrency;

    final chartAsync = ref.watch(chartDataProvider((currency, selectedDays)));

    return chartAsync.when(
      loading: () => const SizedBox(
        height: 180,
        child: Center(
          child: CircularProgressIndicator(
            color: AppColors.primary,
            strokeWidth: 2,
          ),
        ),
      ),
      error: (_, __) => SizedBox(
        height: 180,
        child: Center(
          child: Text(
            'Chart unavailable',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ),
      data: (data) => PriceChart(
        data: data,
        currencyCode: currency,
        days: selectedDays,
      ),
    );
  }
}

class _LoadingCards extends StatelessWidget {
  final int count;

  const _LoadingCards({required this.count});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: List.generate(
        count.clamp(1, 3),
        (i) => Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Container(
            height: 110,
            width: double.infinity,
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.outline),
            ),
            child: const Center(
              child: CircularProgressIndicator(
                color: AppColors.primary,
                strokeWidth: 2,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// What the home screen says when the selected private route is down. The
/// built-in Tor's copy is chosen by the embedded client's state; a proxy
/// gets its own, since retrying Tor would send a proxy user to the wrong
/// place. [DirectRoute] has none: nothing is ever blocked on it.
class _RouteBlockedCopy {
  final String rowText;

  /// The row's action (it re-checks the route).
  final String rowButton;
  final String title;
  final String body;

  /// The error card's action, or null for none.
  final String? button;

  /// Still on its way rather than down: the row shows [rowText] alone (no
  /// time, no action, not in the error colour) and neither offers a retry.
  final bool connecting;

  const _RouteBlockedCopy({
    required this.rowText,
    this.rowButton = 'Re-check',
    required this.title,
    required this.body,
    required this.button,
    this.connecting = false,
  });

  // Built-in Tor (ruling R3): `starting` reads as connecting, whatever the
  // status says; `failed` (and `off`, which can't last on TorRoute) as a
  // failure the user can retry.
  static const _embeddedTorStarting = _RouteBlockedCopy(
    rowText: 'Connecting to Tor…',
    title: 'Connecting to Tor…',
    body: 'Prices will appear once Tor has connected.', // ruling R9
    button: null,
    connecting: true,
  );

  static const _embeddedTorFailed = _RouteBlockedCopy(
    rowText: "Tor couldn't connect — prices paused since",
    rowButton: 'Retry',
    title: "Tor couldn't connect",
    body: 'Check your internet connection, then retry.',
    button: 'Retry Tor',
  );

  static const _proxy = _RouteBlockedCopy(
    rowText: 'Proxy unreachable — prices paused since',
    title: 'Proxy unreachable',
    body: 'Check your proxy is running, then re-check.',
    button: 'Re-check proxy',
  );

  static const _misconfigured = _RouteBlockedCopy(
    rowText: 'Proxy settings unreadable — prices paused since',
    title: 'Proxy settings unreadable',
    body: 'Re-enter your proxy in Wallets → Network.',
    button: 'Re-check proxy',
  );

  /// Null when [route] can't be blocked — or, on Tor, while the embedded
  /// client is ready.
  static _RouteBlockedCopy? of(NetworkRoute route) => switch (route) {
        TorRoute() => switch (EmbeddedTorService.state) {
            EmbeddedTorState.starting => _embeddedTorStarting,
            EmbeddedTorState.failed || EmbeddedTorState.off =>
              _embeddedTorFailed,
            EmbeddedTorState.ready => null,
          },
        ProxyRoute() => _proxy,
        MisconfiguredProxyRoute() => _misconfigured,
        DirectRoute() => null,
      };
}

/// Re-probes the selected route and, if it is back, pulls prices immediately
/// rather than leaving the user to wait out the 5-minute refresh timer —
/// they tapped because they just started their proxy.
///
/// Tor: `recheck()` restarts a failed embedded client and returns at once
/// with "checking", so nothing is refreshed here; the refresh comes from
/// `routeStatusProvider` on the transition to ready — exactly one.
///
/// Callers must check `mounted` after awaiting.
Future<void> _recheckRouteAndRefresh(WidgetRef ref) async {
  await ref.read(routeStatusProvider.notifier).recheck();
  // Awaits the probe rather than reading the state: a proxy whose settings
  // became readable on re-check changes the route, and the provider is
  // still re-probing it when recheck() returns.
  RouteStatus? status;
  try {
    status = await ref.read(routeStatusProvider.future);
  } catch (_) {
    status = null;
  }
  if (status == RouteStatus.available) {
    await ref.read(priceProvider.notifier).refresh(force: true);
  }
}

class _ErrorCard extends ConsumerStatefulWidget {
  final Object? error;
  final VoidCallback onRetry;

  const _ErrorCard({required this.error, required this.onRetry});

  @override
  ConsumerState<_ErrorCard> createState() => _ErrorCardState();
}

class _ErrorCardState extends ConsumerState<_ErrorCard> {
  bool _rechecking = false;

  Future<void> _recheck() async {
    setState(() => _rechecking = true);
    try {
      await _recheckRouteAndRefresh(ref);
    } finally {
      if (mounted) setState(() => _rechecking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // Reached only when there was no cached price to fall back on, so when the
    // route gate threw it is the entire reason this screen is empty. Saying
    // "unable to fetch price" here would point the user at their connection
    // when the app deliberately declined to make the request.
    final routeError = widget.error is RouteUnavailableException;
    final route = ref.watch(networkSettingsProvider.select((s) => s.route));
    // Tor: the copy follows the embedded client's state, and the status
    // (derived from it) is what rebuilds this card when it changes.
    if (routeError && route is TorRoute) ref.watch(routeStatusProvider);
    final blockedCopy = routeError ? _RouteBlockedCopy.of(route) : null;
    final routeBlocked = blockedCopy != null;
    final connecting = blockedCopy?.connecting ?? false;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outline),
      ),
      child: Column(
        children: [
          Icon(
            routeBlocked ? Icons.router_outlined : Icons.wifi_off_outlined,
            color: routeBlocked && !connecting
                ? AppColors.negative
                : Theme.of(context).textTheme.bodySmall!.color!,
            size: 28,
          ),
          const SizedBox(height: 12),
          Text(
            blockedCopy?.title ?? 'Unable to fetch price',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          const SizedBox(height: 4),
          Text(
            blockedCopy?.body ?? 'Pull down to retry',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          // Connecting has no button: nothing to retry yet, and prices load
          // on their own once Tor is ready.
          if (blockedCopy == null)
            TextButton(
              onPressed: widget.onRetry,
              child: const Text('Retry'),
            )
          else if (blockedCopy.button case final button?)
            TextButton(
              onPressed: _rechecking ? null : _recheck,
              child: Text(_rechecking ? 'Checking…' : button),
            ),
        ],
      ),
    );
  }
}

class _LastUpdatedRow extends ConsumerStatefulWidget {
  final DateTime fetchedAt;
  final bool isStale;

  const _LastUpdatedRow({required this.fetchedAt, required this.isStale});

  @override
  ConsumerState<_LastUpdatedRow> createState() => _LastUpdatedRowState();
}

/// When the prices on screen were fetched, for the "last updated" and
/// "paused since" row: the time, with the date first once it isn't today's
/// (`11 Dec, 20:18`). The hour alone made prices days old read as today's.
@visibleForTesting
String homeFetchTime(DateTime at, {DateTime? now}) {
  final today = now ?? DateTime.now();
  final time = DateFormat('HH:mm').format(at);
  final sameDay =
      at.year == today.year && at.month == today.month && at.day == today.day;
  return sameDay ? time : '${DateFormat('d MMM').format(at)}, $time';
}

class _LastUpdatedRowState extends ConsumerState<_LastUpdatedRow> {
  bool _rechecking = false;

  Future<void> _recheck() async {
    setState(() => _rechecking = true);
    try {
      await _recheckRouteAndRefresh(ref);
    } finally {
      if (mounted) setState(() => _rechecking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final formatted = homeFetchTime(widget.fetchedAt);
    final smallText = Theme.of(context).textTheme.bodySmall;

    // A private route dropping (Tor or the proxy) freezes every price path
    // at once, and the cascade answers with cached data rather than an error
    // — by design, so no clearnet request escapes. The cost is that a frozen
    // price is indistinguishable from a current one, so name the cause here
    // instead of showing a bare "stale". Only watch the probe on a private
    // route: on Direct the dependency (and its network probe) is never
    // registered.
    //
    // Tor (ruling R3): the copy follows the embedded client's state, so the
    // status (derived from it) is watched even while Tor is ready — it is
    // what rebuilds this row — and the row also shows while it is "checking"
    // (Tor still connecting).
    final route = ref.watch(networkSettingsProvider.select((s) => s.route));
    final status =
        route.isPrivate ? ref.watch(routeStatusProvider).valueOrNull : null;
    final blockedCopy = _RouteBlockedCopy.of(route);
    final routeDown = blockedCopy != null &&
        (status == RouteStatus.unavailable ||
            (route is TorRoute && status == RouteStatus.checking));

    if (routeDown && blockedCopy.connecting) {
      return Row(
        children: [
          Icon(Icons.router_outlined, size: 12, color: smallText!.color!),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              blockedCopy.rowText,
              style: smallText,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    }

    if (routeDown) {
      return Row(
        children: [
          Icon(Icons.router_outlined, size: 12, color: AppColors.negative),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '${blockedCopy.rowText} $formatted',
              style: smallText?.copyWith(color: AppColors.negative),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 6),
          if (_rechecking)
            const SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(strokeWidth: 1.5),
            )
          else
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _recheck,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  blockedCopy.rowButton,
                  style: smallText?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      );
    }

    return Row(
      children: [
        Icon(
          widget.isStale
              ? Icons.warning_amber_outlined
              : Icons.check_circle_outline,
          size: 12,
          color: widget.isStale ? AppColors.negative : smallText!.color!,
        ),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            widget.isStale
                ? 'Stale data — last updated $formatted'
                : 'Updated $formatted',
            style: smallText,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

// ── Portfolio health chip (inline with BTC holdings row) ─────────────────────

class _HealthChip extends StatelessWidget {
  final dynamic result;

  const _HealthChip({required this.result});

  @override
  Widget build(BuildContext context) {
    final score = result.score.score as int;
    final scoreColor = AppColors.scoreColor(score);

    return GestureDetector(
      onTap: () => context.go('/wallets/health-check'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: scoreColor.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: scoreColor.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.health_and_safety_outlined, size: 13, color: scoreColor),
            const SizedBox(width: 5),
            Text(
              '$score ${AppColors.scoreLetter(score)}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scoreColor,
                    fontWeight: FontWeight.w700,
                    fontSize: 11,
                  ),
            ),
            const SizedBox(width: 4),
            Text(
              'Health',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scoreColor.withValues(alpha: 0.8),
                    fontSize: 11,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Network fee section ───────────────────────────────────────────────────────

// Standard P2WPKH transaction size used for fiat cost estimates (1-in 2-out).
// Same reference size used by mempool.space.
const _standardTxVBytes = 140;

/// Returns the estimated fiat cost of a standard transaction at [rate] sat/vB
/// given a current [btcPrice] in fiat.
double _fiatCostForRate(double rate, double btcPrice) =>
    rate * _standardTxVBytes / 1e8 * btcPrice;

class _FeeSectionSliver extends ConsumerWidget {
  const _FeeSectionSliver();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final proUnlocked = ref.watch(proUnlockedProvider);
    final feeSettings = ref.watch(feeSettingsProvider);

    if (!proUnlocked || !feeSettings.showOnHome) return const SizedBox.shrink();

    final feeAsync = ref.watch(feeProvider);

    // Grab BTC price in the primary display currency for cost estimates.
    final portfolio = ref.watch(portfolioProvider);
    final primaryCurrency = portfolio.primaryCurrency;
    final btcPrice =
        ref.watch(priceProvider).valueOrNull?.priceFor(primaryCurrency);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('NETWORK FEES',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          feeAsync.when(
            loading: () => const _FeeLoadingRow(),
            error: (_, __) => const _FeeErrorRow(),
            data: (estimate) {
              if (estimate == null) return const _FeeErrorRow();
              return feeSettings.compact
                  ? _FeeCompactRow(
                      estimate: estimate,
                      btcPrice: btcPrice,
                      currency: primaryCurrency,
                    )
                  : _FeeNormalRow(
                      estimate: estimate,
                      btcPrice: btcPrice,
                      currency: primaryCurrency,
                    );
            },
          ),
        ],
      ),
    );
  }
}

class _FeeCompactRow extends StatelessWidget {
  final FeeEstimate estimate;
  final double? btcPrice;
  final String currency;

  const _FeeCompactRow({
    required this.estimate,
    required this.btcPrice,
    required this.currency,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final allSame = estimate.fast == estimate.standard &&
        estimate.standard == estimate.slow;

    // Fiat cost based on the fast rate (best-case, shown as approximate).
    String? costStr;
    if (btcPrice != null) {
      final cost = _fiatCostForRate(estimate.fast, btcPrice!);
      final fmt = NumberFormat.simpleCurrency(name: currency.toUpperCase());
      costStr = '~${fmt.format(cost)}';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outline),
      ),
      child: Row(
        children: [
          const Icon(Icons.bolt, color: AppColors.primary, size: 16),
          const SizedBox(width: 8),
          if (allSame) ...[
            Text(
              'Low congestion',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(width: 6),
            Text('·',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.outline)),
            const SizedBox(width: 6),
            Text(
              '${formatFeeRate(estimate.fast)} sat/vB',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ] else ...[
            Text(
              formatFeeRate(estimate.slow),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text('·',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.outline)),
            ),
            Text(
              formatFeeRate(estimate.standard),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text('·',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.outline)),
            ),
            Text(
              formatFeeRate(estimate.fast),
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 6),
            Text('sat/vB',
                style: Theme.of(context).textTheme.bodySmall),
          ],
          const Spacer(),
          if (costStr != null)
            Text(costStr, style: Theme.of(context).textTheme.bodySmall)
          else if (!allSame)
            Text('slow · normal · fast',
                style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _FeeNormalRow extends StatelessWidget {
  final FeeEstimate estimate;
  final double? btcPrice;
  final String currency;

  const _FeeNormalRow({
    required this.estimate,
    required this.btcPrice,
    required this.currency,
  });

  String? _cost(double rate) {
    if (btcPrice == null) return null;
    final cost = _fiatCostForRate(rate, btcPrice!);
    final fmt = NumberFormat.simpleCurrency(name: currency.toUpperCase());
    return '~${fmt.format(cost)}';
  }

  @override
  Widget build(BuildContext context) {
    final allSame = estimate.fast == estimate.standard &&
        estimate.standard == estimate.slow;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (allSame)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Icon(Icons.check_circle_outline,
                    size: 13,
                    color: Theme.of(context).textTheme.bodySmall!.color!),
                const SizedBox(width: 4),
                Text(
                  'Low congestion — all tiers at minimum fee',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        Row(
          children: [
            Expanded(
              child: _FeeTile(
                label: 'Slow',
                rate: estimate.slow,
                time: '~1 hour',
                fiatCost: _cost(estimate.slow),
                highlight: false,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _FeeTile(
                label: 'Normal',
                rate: estimate.standard,
                time: '~30 min',
                fiatCost: _cost(estimate.standard),
                highlight: false,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _FeeTile(
                label: 'Fast',
                rate: estimate.fast,
                time: '~10 min',
                fiatCost: _cost(estimate.fast),
                highlight: true,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _FeeTile extends StatelessWidget {
  final String label;
  final double rate;
  final String time;
  final String? fiatCost;
  final bool highlight;

  const _FeeTile({
    required this.label,
    required this.rate,
    required this.time,
    required this.highlight,
    this.fiatCost,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = highlight ? AppColors.primary : cs.onSurface;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      decoration: BoxDecoration(
        color: highlight
            ? AppColors.primary.withValues(alpha: 0.06)
            : cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: highlight
              ? AppColors.primary.withValues(alpha: 0.3)
              : cs.outline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                formatFeeRate(rate),
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: color,
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(width: 3),
              Text(
                'sat/vB',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant, fontSize: 10),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            time,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurfaceVariant, fontSize: 10),
          ),
          if (fiatCost != null) ...[
            const SizedBox(height: 2),
            Text(
              fiatCost!,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                  ),
            ),
          ],
        ],
      ),
    );
  }
}

class _FeeLoadingRow extends StatelessWidget {
  const _FeeLoadingRow();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      height: 48,
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outline),
      ),
      child: const Center(
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
              strokeWidth: 2, color: AppColors.primary),
        ),
      ),
    );
  }
}

class _FeeErrorRow extends StatelessWidget {
  const _FeeErrorRow();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outline),
      ),
      child: Row(
        children: [
          Icon(Icons.wifi_off_outlined, size: 14, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Text(
            'Fee data unavailable',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

