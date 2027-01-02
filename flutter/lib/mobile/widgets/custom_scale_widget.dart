import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/custom_scale_base.dart';

class MobileCustomScaleControls extends StatefulWidget {
  final FFI ffi;
  final ValueChanged<int>? onChanged;
  const MobileCustomScaleControls({super.key, required this.ffi, this.onChanged});

  @override
  State<MobileCustomScaleControls> createState() => _MobileCustomScaleControlsState();
}

class _MobileCustomScaleControlsState extends CustomScaleControls<MobileCustomScaleControls> {
  @override
  FFI get ffi => widget.ffi;

  @override
  ValueChanged<int>? get onScaleChanged => widget.onChanged;

  int _effectiveDisplayPercent(BuildContext context) {
    final stored = scaleValue;
    if (!isIOS) return stored;
    final image = ffi.imageModel.image;
    if (image == null) return stored;
    final minScale = ffi.imageModel.minScale;
    if (!minScale.isFinite || minScale <= 0) return stored;
    final mediaDpr = MediaQuery.of(context).devicePixelRatio;
    final modelDpr = ffi.canvasModel.devicePixelRatio;
    final dpr = mediaDpr.isFinite && mediaDpr > 0 ? mediaDpr : modelDpr;
    final safeDpr = dpr.isFinite && dpr > 0 ? dpr : 1.0;
    final requested =
        kIgnoreDpi ? (stored / 100.0) / safeDpr : stored / 100.0;
    if (requested >= minScale - 1e-9) return stored;
    final effective = minScale * (kIgnoreDpi ? safeDpr : 1.0) * 100.0;
    if (!effective.isFinite) return stored;
    return effective.round().clamp(
          CustomScaleControls.minPercent,
          CustomScaleControls.maxPercent,
        ).toInt();
  }

  @override
  Widget build(BuildContext context) {
    // Smaller button size for mobile
    const smallBtnConstraints = BoxConstraints(minWidth: 32, minHeight: 32);
    final displayPercent = _effectiveDisplayPercent(context);

    final sliderControl = Slider(
      value: scalePos,
      min: 0.0,
      max: 1.0,
      divisions: (CustomScaleControls.maxPercent - CustomScaleControls.minPercent).round(),
      label: '$displayPercent%',
      onChanged: onSliderChanged,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${translate("Scale custom")}: $displayPercent%',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              IconButton(
                iconSize: 20,
                padding: const EdgeInsets.all(4),
                constraints: smallBtnConstraints,
                icon: const Icon(Icons.remove),
                tooltip: translate('Decrease'),
                onPressed: () => nudgeScale(-1),
              ),
              Expanded(child: sliderControl),
              IconButton(
                iconSize: 20,
                padding: const EdgeInsets.all(4),
                constraints: smallBtnConstraints,
                icon: const Icon(Icons.add),
                tooltip: translate('Increase'),
                onPressed: () => nudgeScale(1),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
