import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

enum IosKeyboardTab { inputMethod, shortcuts, computer }

class IosKeyboardLayout {
  const IosKeyboardLayout({
    required this.panelContentHeight,
    required this.panelBottomPadding,
    required this.canvasExtraBottomPadding,
    required this.safeViewport,
  });

  final double panelContentHeight;
  final double panelBottomPadding;
  final double canvasExtraBottomPadding;
  final Size safeViewport;
}

IosKeyboardLayout computeIosKeyboardLayout({
  required Size windowSize,
  required double viewPaddingTop,
  required double viewPaddingBottom,
  required double viewInsetBottom,
  required IosKeyboardTab? tab,
  double headerHeight = 40.0,
  double? scaffoldBodyHeight,
  double? consumedBottom,
  double viewPaddingLeft = 0.0,
  double viewPaddingRight = 0.0,
}) {
  final width = windowSize.width.isFinite ? math.max(0.0, windowSize.width) : 0.0;
  final height =
      windowSize.height.isFinite ? math.max(0.0, windowSize.height) : 0.0;
  final top = viewPaddingTop.isFinite ? math.max(0.0, viewPaddingTop) : 0.0;
  final bottom =
      viewPaddingBottom.isFinite ? math.max(0.0, viewPaddingBottom) : 0.0;
  final inset =
      viewInsetBottom.isFinite ? math.max(0.0, viewInsetBottom) : 0.0;
  final left =
      viewPaddingLeft.isFinite ? math.max(0.0, viewPaddingLeft) : 0.0;
  final right =
      viewPaddingRight.isFinite ? math.max(0.0, viewPaddingRight) : 0.0;
  final header =
      headerHeight.isFinite ? math.max(0.0, headerHeight) : 0.0;
  final safeBottom = math.max(bottom, inset).clamp(0.0, height).toDouble();
  final consumed = consumedBottom != null
      ? (consumedBottom.isFinite ? math.max(0.0, consumedBottom) : 0.0)
      : (scaffoldBodyHeight != null && scaffoldBodyHeight.isFinite
          ? math.max(0.0, height - scaffoldBodyHeight)
          : 0.0);
  final extraBottom = math.max(0.0, safeBottom - consumed);
  final available = math.max(0.0, height - safeBottom);
  var contentHeight = 0.0;
  if (tab == IosKeyboardTab.inputMethod) {
    contentHeight = math.min(header, available);
  } else if (tab == IosKeyboardTab.shortcuts ||
      tab == IosKeyboardTab.computer) {
    final portrait = height >= width;
    double preferred;
    if (portrait) {
      final availableHeight = math.max(0.0, height - bottom);
      final maxHeight = math.max(header, availableHeight - 72.0);
      final minimumHeight = math.min(240.0, maxHeight);
      final preferredHeight =
          math.min(availableHeight * 0.40, 320.0);
      preferred = preferredHeight.clamp(minimumHeight, maxHeight).toDouble();
    } else {
      final budget = height - top - bottom - 150.0;
      preferred = math.max(header, math.min(180.0, budget));
    }
    contentHeight =
        math.min(available, math.max(header, preferred + bottom - safeBottom));
  }
  return IosKeyboardLayout(
    panelContentHeight: contentHeight,
    panelBottomPadding: safeBottom,
    canvasExtraBottomPadding: extraBottom,
    safeViewport: Size(
      math.max(0.0, width - left - right),
      math.max(0.0, height - top - bottom),
    ),
  );
}

Size iosLogicalDisplaySize({
  required double bitmapWidth,
  required double bitmapHeight,
  required double linuxDisplayScale,
}) {
  final scale = linuxDisplayScale.isFinite && linuxDisplayScale > 0
      ? linuxDisplayScale
      : 1.0;
  return Size(bitmapWidth / scale, bitmapHeight / scale);
}

({double minScale, double maxScale}) iosScaleLimits({
  required Size baseViewport,
  required Size logicalDisplaySize,
  double? gestureStartScale,
}) {
  final bw = baseViewport.width;
  final bh = baseViewport.height;
  final dw = logicalDisplaySize.width;
  final dh = logicalDisplaySize.height;
  final valid = bw.isFinite &&
      bh.isFinite &&
      dw.isFinite &&
      dh.isFinite &&
      bw > 0 &&
      bh > 0 &&
      dw > 0 &&
      dh > 0;
  final fit0 = valid ? math.min(bw / dw, bh / dh) : 1.0;
  final baseMax = valid ? math.max(1.5, math.max(bw / dw, bh / dh)) : 1.5;
  final minScale = fit0.isFinite && fit0 > 0 ? fit0 : 1.0;
  var maxScale = baseMax.isFinite && baseMax > 0 ? baseMax : 1.5;
  if (gestureStartScale != null &&
      gestureStartScale.isFinite &&
      gestureStartScale > 0) {
    maxScale = math.max(maxScale, gestureStartScale);
  }
  if (maxScale < minScale) maxScale = minScale;
  return (minScale: minScale, maxScale: maxScale);
}

double iosOverscrollGap(double viewportAxis) {
  if (!viewportAxis.isFinite || viewportAxis <= 0) return 0.0;
  return math.min(28.0, 0.10 * viewportAxis);
}

({double min, double max}) iosRestingAxisBounds({
  required double viewportAxis,
  required double scaledAxis,
  required bool isVertical,
  required bool isPortrait,
}) {
  final vp = viewportAxis.isFinite ? viewportAxis : 0.0;
  final scaled = scaledAxis.isFinite ? scaledAxis : 0.0;
  final free = vp - scaled;
  if (free < 0) {
    return (min: free, max: 0.0);
  }
  if (isPortrait && isVertical) {
    return (min: 0.0, max: free);
  }
  final centered = free / 2.0;
  return (min: centered, max: centered);
}

({double min, double max}) iosAxisBounds({
  required double viewportAxis,
  required double scaledAxis,
  required bool isVertical,
  required bool isPortrait,
  required bool allowOverscroll,
}) {
  final resting = iosRestingAxisBounds(
    viewportAxis: viewportAxis,
    scaledAxis: scaledAxis,
    isVertical: isVertical,
    isPortrait: isPortrait,
  );
  final allowsGap = allowOverscroll &&
      ((isPortrait && !isVertical) || (!isPortrait && isVertical));
  if (!allowsGap) return resting;
  final gap = iosOverscrollGap(viewportAxis);
  return (min: resting.min - gap, max: resting.max + gap);
}

Offset clampIosCanvasTranslation({
  required Offset translation,
  required Size viewportSize,
  required Size scaledDisplaySize,
  required bool isPortrait,
  required bool allowOverscroll,
}) {
  final x = iosAxisBounds(
    viewportAxis: viewportSize.width,
    scaledAxis: scaledDisplaySize.width,
    isVertical: false,
    isPortrait: isPortrait,
    allowOverscroll: allowOverscroll,
  );
  final y = iosAxisBounds(
    viewportAxis: viewportSize.height,
    scaledAxis: scaledDisplaySize.height,
    isVertical: true,
    isPortrait: isPortrait,
    allowOverscroll: allowOverscroll,
  );
  final dx = translation.dx.isFinite
      ? translation.dx.clamp(x.min, x.max).toDouble()
      : x.min;
  final dy = translation.dy.isFinite
      ? translation.dy.clamp(y.min, y.max).toDouble()
      : y.min;
  return Offset(dx, dy);
}

bool isPointInIosHalfOpenRect(Offset point, Rect rect) {
  return point.dx >= rect.left &&
      point.dx < rect.right &&
      point.dy >= rect.top &&
      point.dy < rect.bottom;
}

Rect iosDrawnDisplayRect({
  required Offset canvasOffset,
  required double adjustY,
  required Size logicalDisplaySize,
  required double scale,
}) {
  return Rect.fromLTWH(
    canvasOffset.dx,
    canvasOffset.dy + adjustY,
    logicalDisplaySize.width * scale,
    logicalDisplaySize.height * scale,
  );
}
