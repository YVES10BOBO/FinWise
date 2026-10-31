import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import '../l10n/l10n_helpers.dart';
import '../services/ad_consent_service.dart';
import '../theme/app_theme.dart';

/// One clearly labelled banner in its own strip just above the bottom nav
/// bar, shown only on the tabs that ask for it ([visible]).
///
/// It sits in the Scaffold's bottom slot, so the page ends above it and the
/// floating buttons rise over it — it never covers app content. With no ad
/// (no consent, offline, nothing to fill) the strip takes no space at all.
class BottomBannerAd extends StatelessWidget {
  final bool visible;

  const BottomBannerAd({super.key, required this.visible});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: AdConsentService.adsAllowed,
      builder: (context, allowed, _) {
        if (!allowed ||
            kIsWeb ||
            defaultTargetPlatform != TargetPlatform.android) {
          return const SizedBox.shrink();
        }
        return _LoadedBottomBannerAd(visible: visible);
      },
    );
  }
}

class _LoadedBottomBannerAd extends StatefulWidget {
  final bool visible;

  const _LoadedBottomBannerAd({required this.visible});

  @override
  State<_LoadedBottomBannerAd> createState() => _LoadedBottomBannerAdState();
}

class _LoadedBottomBannerAdState extends State<_LoadedBottomBannerAd> {
  static const _testBannerId = 'ca-app-pub-3940256099942544/6300978111';
  static const _releaseBannerId = String.fromEnvironment(
    'ADMOB_BANNER_ID',
    defaultValue: 'ca-app-pub-4250217374753571/4648083132',
  );

  /// How long a hidden banner is kept before it's thrown away. Long enough
  /// that hopping between Home and History doesn't reload it every time,
  /// short enough that it can't sit unseen and keep refreshing.
  static const _keepWhileHidden = Duration(seconds: 5);

  BannerAd? _banner;
  bool _loaded = false;
  bool _loading = false;
  Timer? _disposeTimer;

  /// After a failed load (often just "no ad to show"), wait before asking
  /// again instead of re-requesting on every rebuild.
  DateTime? _retryAfter;

  @override
  void didUpdateWidget(covariant _LoadedBottomBannerAd oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible) {
      _disposeTimer?.cancel();
      _disposeTimer = null;
    } else if (oldWidget.visible) {
      _disposeTimer?.cancel();
      _disposeTimer = Timer(_keepWhileHidden, _releaseBanner);
    }
  }

  void _releaseBanner() {
    if (!mounted) return;
    final old = _banner;
    setState(() {
      _banner = null;
      _loaded = false;
      _loading = false;
    });
    // Dispose only after its AdWidget has left the tree.
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final canRetry =
            _retryAfter == null || DateTime.now().isAfter(_retryAfter!);
        if (widget.visible && !_loading && _banner == null && canRetry) {
          _loading = true;
          _loadBanner((constraints.maxWidth - 24).truncate());
        }

        final banner = _banner;
        if (!_loaded || banner == null) return const SizedBox.shrink();

        // Hidden on tabs without ads, but kept briefly so switching back is
        // instant. Offstage takes no space, so those tabs get the full page.
        return Offstage(
          offstage: !widget.visible,
          child: Padding(
            // The bottom gap keeps the ad clear of the nav bar so it isn't
            // tapped by mistake when reaching for a tab.
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    context.l10n.adLabel,
                    style: const TextStyle(
                      fontSize: 10,
                      color: AppTheme.textLight,
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                SizedBox(
                  width: banner.size.width.toDouble(),
                  height: banner.size.height.toDouble(),
                  child: AdWidget(ad: banner),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _loadBanner(int width) async {
    final unitId = kDebugMode ? _testBannerId : _releaseBannerId;
    if (unitId.isEmpty || width <= 0) return;

    try {
      // The standard anchored size (about 50–60 px tall on phones). The
      // newer "large" size can be much taller and would squeeze the page.
      final size =
          await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
        width,
      );
      if (!mounted || size == null) {
        _loading = false;
        return;
      }

      final banner = BannerAd(
        adUnitId: unitId,
        size: size,
        request: const AdRequest(),
        listener: BannerAdListener(onAdLoaded: (ad) {
          if (!mounted || !identical(_banner, ad)) {
            ad.dispose();
            return;
          }
          setState(() => _loaded = true);
        }, onAdFailedToLoad: (ad, error) {
          debugPrint('Bottom banner failed to load: $error');
          ad.dispose();
          if (identical(_banner, ad)) _banner = null;
          _loading = false;
          _retryAfter = DateTime.now().add(const Duration(minutes: 1));
        }),
      );
      _banner = banner;
      await banner.load();
    } catch (error) {
      debugPrint('Bottom banner setup failed: $error');
      _banner?.dispose();
      _banner = null;
      _loading = false;
      _retryAfter = DateTime.now().add(const Duration(minutes: 1));
    }
  }

  @override
  void dispose() {
    _disposeTimer?.cancel();
    _banner?.dispose();
    super.dispose();
  }
}
