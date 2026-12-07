import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Brand variant selector for the SeSe logo.
enum SeSeLogoVariant {
  /// Ride/driver app: canonical thick gold arc + "SeSe".
  ride,

  /// Hub staff app: canonical thick gold arc + "SeSe" + "HUB" wordmark beneath.
  hub,
}

/// Native vector-rendered SeSe Brand Logo locked to the canonical master SVG
/// geometry (`viewBox="0 0 1024 1024"`, open-top thick arc `stroke-width="76"`,
/// rounded caps, `#FFC107 -> #FF9800 -> #E65100` gradient).
class SeSeLogo extends StatelessWidget {
  final double size;
  final BoxFit fit;
  final SeSeLogoVariant variant;

  const SeSeLogo({
    super.key,
    this.size = 200,
    this.fit = BoxFit.contain,
    this.variant = SeSeLogoVariant.ride,
  });

  /// Canonical raw SVG string for the SeSe brand mark.
  static const String rawSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="100%" height="100%">
  <defs>
    <linearGradient id="seseGoldArc" gradientUnits="userSpaceOnUse" x1="101" y1="101" x2="923" y2="923">
      <stop offset="0%" stop-color="#FFC107" />
      <stop offset="50%" stop-color="#FF9800" />
      <stop offset="100%" stop-color="#E65100" />
    </linearGradient>
  </defs>
  <path d="M 344,179.7 A 372.5,372.5 0 1,0 680,179.7"
        fill="none"
        stroke="url(#seseGoldArc)"
        stroke-width="76"
        stroke-linecap="round" />
  <text x="512" y="556"
        font-family="Arial, Helvetica, sans-serif"
        font-weight="900"
        font-size="168"
        fill="url(#seseGoldArc)"
        text-anchor="middle">SeSe</text>
</svg>
''';

  /// Hub variant: canonical thick outer ring + "SeSe" + "HUB" wordmark beneath.
  static const String rawSvgHub = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="100%" height="100%">
  <defs>
    <linearGradient id="seseGoldArc" gradientUnits="userSpaceOnUse" x1="101" y1="101" x2="923" y2="923">
      <stop offset="0%" stop-color="#FFC107" />
      <stop offset="50%" stop-color="#FF9800" />
      <stop offset="100%" stop-color="#E65100" />
    </linearGradient>
  </defs>
  <path d="M 344,179.7 A 372.5,372.5 0 1,0 680,179.7"
        fill="none"
        stroke="url(#seseGoldArc)"
        stroke-width="76"
        stroke-linecap="round" />
  <text x="512" y="510"
        font-family="Arial, Helvetica, sans-serif"
        font-weight="900"
        font-size="168"
        fill="url(#seseGoldArc)"
        text-anchor="middle">SeSe</text>
  <text x="512" y="660"
        font-family="Arial, Helvetica, sans-serif"
        font-weight="900"
        font-size="88"
        letter-spacing="14"
        fill="url(#seseGoldArc)"
        text-anchor="middle">HUB</text>
</svg>
''';

  String get _asset => variant == SeSeLogoVariant.hub
      ? 'packages/sese_core/assets/sese_logo_hub.svg'
      : 'packages/sese_core/assets/sese_logo.svg';

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      _asset,
      width: size,
      height: size,
      fit: fit,
      placeholderBuilder: (_) => SvgPicture.string(
        variant == SeSeLogoVariant.hub ? rawSvgHub : rawSvg,
        width: size,
        height: size,
        fit: fit,
      ),
    );
  }
}
