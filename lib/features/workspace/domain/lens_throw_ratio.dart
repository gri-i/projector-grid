/// Pure parsing and lookup of projector lens throw ratios for both Christie
/// and Panasonic projectors.
library;

import 'projector_node.dart';

final _rangePattern = RegExp(
  r'(?<![0-9.,])([0-9]+(?:[.,][0-9]+)?)(?:\s*:\s*1)?\s*[-–—]\s*([0-9]+(?:[.,][0-9]+)?)\s*:\s*1(?![0-9])',
);

final _fixedPattern = RegExp(
  r'(?<![0-9.,])([0-9]+(?:[.,][0-9]+)?)\s*:\s*1(?![0-9])',
);

final _panasonicLensModelPattern = RegExp(
  r'\b(ET-[A-Z0-9]+)\b',
  caseSensitive: false,
);

/// Parses a zoom (`1.45-2.0:1`, `ILS1 1.45–2.0:1`) or fixed (`0.67:1`,
/// `0.38:1 UST`) throw ratio string into a normalized display form
/// (`1.45–2.0:1` or `0.67:1`). Rejects contrast ratios (`2000:1`) and aspect
/// ratios (`16:9`).
String? parseThrowRatio(String? raw) {
  if (raw == null) return null;
  final text = raw.trim();
  if (text.isEmpty) return null;

  final range = _rangePattern.firstMatch(text);
  if (range != null) {
    final start = range[1]!.replaceAll(',', '.');
    final end = range[2]!.replaceAll(',', '.');
    final lower = double.tryParse(start);
    final upper = double.tryParse(end);
    if (lower != null &&
        upper != null &&
        upper.isFinite &&
        lower >= 0.1 &&
        lower <= 20 &&
        lower < upper &&
        upper <= 25) {
      return '$start–$end:1';
    }
    return null;
  }

  final fixed = _fixedPattern.firstMatch(text);
  if (fixed != null) {
    final valueText = fixed[1]!.replaceAll(',', '.');
    final value = double.tryParse(valueText);
    if (value != null && value.isFinite && value >= 0.1 && value <= 20) {
      return '$valueText:1';
    }
  }

  return null;
}

/// Extracts the lens model name from a Panasonic `QVX:LNES6` response
/// (`LNES6=ET-D75LE20` or `ET-D75LE20`), or null on error/empty.
String? parsePanasonicDetectedLens(String? reply) {
  if (reply == null) return null;
  var value = reply.trim();
  if (value.isEmpty || RegExp(r'^ER(?:R|[0-9]{3})').hasMatch(value)) {
    return null;
  }
  final eq = value.indexOf('=');
  if (eq >= 0) value = value.substring(eq + 1).trim();
  return value.isEmpty ? null : value;
}

/// Whether [projectorModel] is a Panasonic 3-chip DLP family that may report
/// its mounted ET-D75LE lens via `QVX:LNEI1` when `QVX:LNES6` is unsupported.
bool supportsPanasonicLensTypeQuery(String projectorModel) {
  final key = _normalizeProjectorModel(projectorModel);
  return RegExp(
    r'^(?:RQ(?:50|45|35|32|25|22|18)|RZ(?:34|31|24|21|17|14)|RS(?:30|20)|DZ21|DS20)K|^HTQ20',
  ).hasMatch(key);
}

/// Maps a Panasonic `QVX:LNEI1` numeric response (`LNEI1=+00003` or `+00003`)
/// to its `ET-D75LE*` lens model name, or null if unrecognized.
String? panasonicLensCodeName(String? reply) {
  if (reply == null) return null;
  var value = reply.trim();
  final eq = value.indexOf('=');
  if (eq >= 0) value = value.substring(eq + 1).trim();
  final code = int.tryParse(value);
  return switch (code) {
    1 => 'ET-D75LE6',
    2 => 'ET-D75LE10',
    3 => 'ET-D75LE20',
    4 => 'ET-D75LE30',
    5 => 'ET-D75LE40',
    6 => 'ET-D75LE8',
    7 => 'ET-D75LE95',
    8 => 'ET-D75LE90',
    9 => 'ET-D75LE50',
    _ => null,
  };
}

String _normalizeProjectorModel(String model) => model
    .toUpperCase()
    .replaceAll(RegExp(r'[\s-]'), '')
    .replaceFirst(RegExp(r'^PT'), '');

bool _isPanasonicSxga43(String? projectorModel) {
  if (projectorModel == null) return false;
  return _normalizeProjectorModel(projectorModel).startsWith('DS');
}

bool _isPanasonic08Chip(String? projectorModel) {
  if (projectorModel == null) return false;
  final key = _normalizeProjectorModel(projectorModel);
  return RegExp(r'^(?:RQ(?:25|18)|RZ(?:24|17))K').hasMatch(key);
}

/// Standard 16:10 (WUXGA / 0.96" 4K) throw ratios for Panasonic
/// interchangeable lenses.
const Map<String, String> _panasonicThrowRatios = {
  // 3-Chip DLP ET-D75LE series
  'ET-D75LE6': '0.92–1.10:1',
  'ET-D75LE8': '7.34–13.8:1',
  'ET-D75LE10': '1.30–1.67:1',
  'ET-D75LE20': '1.67–2.41:1',
  'ET-D75LE30': '2.40–4.66:1',
  'ET-D75LE40': '4.62–7.38:1',
  'ET-D75LE50': '0.70:1',
  'ET-D75LE90': '0.36:1',
  'ET-D75LE95': '0.36:1',

  // 3-Chip DLP Laser ET-D3LE series
  'ET-D3LEU100': '0.37:1',
  'ET-D3LEW200': '0.65–0.85:1',
  'ET-D3LEW300': '0.77–0.93:1',
  'ET-D3LEW50': '0.69:1',
  'ET-D3LEW60': '0.92–1.10:1',
  'ET-D3LEW10': '1.26–1.72:1',
  'ET-D3LES20': '1.67–2.41:1',
  'ET-D3LET30': '2.40–4.66:1',
  'ET-D3LET40': '4.61–7.41:1',
  'ET-D3LET80': '7.34–13.8:1',

  // 1-Chip DLP ET-DLE series
  'ET-DLE020': '0.28–0.30:1',
  'ET-DLE030': '0.38:1',
  'ET-DLE035': '0.38:1',
  'ET-DLE055': '0.79:1',
  'ET-DLE060': '0.60–0.80:1',
  'ET-DLE085': '0.78–0.98:1',
  'ET-DLE105': '0.98–1.32:1',
  'ET-DLE150': '1.30–1.89:1',
  'ET-DLE170': '1.71–2.41:1',
  'ET-DLE250': '2.27–3.62:1',
  'ET-DLE350': '3.58–5.45:1',
  'ET-DLE450': '5.36–8.58:1',

  // 1-Chip DLP ET-C1 series (PT-REQ / PT-REZ)
  'ET-C1U100': '0.31–0.33:1',
  'ET-C1W300': '0.55–0.69:1',
  'ET-C1W400': '0.68–0.95:1',
  'ET-C1W500': '0.94–1.39:1',
  'ET-C1S600': '1.36–2.10:1',
  'ET-C1T700': '2.07–3.38:1',

  // LCD ET-EL / ET-EM series
  'ET-ELU20': '0.33–0.35:1',
  'ET-ELW22': '0.78–0.94:1',
  'ET-ELW20': '1.21–1.66:1',
  'ET-ELS20': '1.61–2.76:1',
  'ET-ELT20': '2.72–4.48:1',
  'ET-ELT21': '4.44–7.12:1',
  'ET-EMU100': '0.33–0.35:1',
  'ET-EMW200': '0.48–0.55:1',
  'ET-EMW300': '0.55–0.69:1',
  'ET-EMW400': '0.69–0.95:1',
  'ET-EMW500': '0.95–1.36:1',
  'ET-EMS600': '1.35–2.10:1',
  'ET-EMT700': '2.09–3.38:1',
  'ET-EMT800': '3.37–5.45:1',
};

const Map<String, String> _panasonicSxga43Overrides = {
  'ET-D75LE6': '0.99–1.18:1',
  'ET-D75LE8': '7.95–14.9:1',
  'ET-D75LE10': '1.41–1.81:1',
  'ET-D75LE20': '1.80–2.61:1',
  'ET-D75LE30': '2.60–5.05:1',
  'ET-D75LE40': '5.00–7.99:1',
  'ET-D75LE50': '0.75:1',
  'ET-D3LEW50': '0.75:1',
  'ET-D3LEW300': '0.83–1.01:1',
};

const Map<String, String> _panasonic08ChipOverrides = {
  'ET-D3LEU100': '0.44:1',
  'ET-D3LEW200': '0.78–1.02:1',
  'ET-D3LEW300': '0.92–1.12:1',
  'ET-D3LEW50': '0.84:1',
  'ET-D3LEW60': '1.12–1.32:1',
  'ET-D3LEW10': '1.52–2.07:1',
  'ET-D3LES20': '2.00–2.90:1',
  'ET-D3LET30': '2.88–5.61:1',
  'ET-D3LET40': '5.54–8.90:1',
  'ET-D3LET80': '8.83–16.6:1',
  'ET-D75LE50': '0.84:1',
};

/// Resolves a Panasonic lens name (e.g. `ET-D75LE20`, `ET-D3LEW200`) or direct
/// throw-ratio string to its throw ratio, adjusting for 4:3 SXGA+ (`PT-DS*`)
/// and 0.8" (`PT-RQ25K`/`RQ18K`/`RZ24K`/`RZ17K`) bodies where applicable.
String? panasonicLensThrowRatio(String? lensModel, {String? projectorModel}) {
  if (lensModel == null) return null;
  final trimmed = lensModel.trim();
  if (trimmed.isEmpty) return null;

  final direct = parseThrowRatio(trimmed);
  if (direct != null) return direct;

  final match = _panasonicLensModelPattern.firstMatch(trimmed);
  final key = (match?.group(1) ?? trimmed).toUpperCase();

  if (_isPanasonicSxga43(projectorModel)) {
    final ratio = _panasonicSxga43Overrides[key];
    if (ratio != null) return ratio;
  }
  if (_isPanasonic08Chip(projectorModel)) {
    final ratio = _panasonic08ChipOverrides[key];
    if (ratio != null) return ratio;
  }
  return _panasonicThrowRatios[key];
}

bool _isNodeOnline(ProjectorNode node) =>
    node.connectionStatus == ConnectionStatus.connected ||
    node.connectionStatus == ConnectionStatus.unprotected;

/// Display text for the Lens section's Throw ratio row across [nodes]:
/// - `'-'` when nothing is selected, or selected projectors are offline /
///   haven't reported a throw ratio.
/// - The ratio (e.g. `'1.45–2.0:1'`) when one online projector reports it, or
///   every selected projector is online and reports the same value.
/// - `'Mixed'` when multiple selected online projectors report different known
///   throw ratios.
String selectedThrowRatioLabel(
  Iterable<ProjectorNode> nodes, {
  String? fallbackDetectedLens,
}) {
  final list = nodes.toList();
  if (list.isEmpty) return '-';

  String? ratioOf(ProjectorNode node) {
    if (!_isNodeOnline(node)) return null;
    if (node.lensThrowRatio != null && node.lensThrowRatio!.isNotEmpty) {
      return node.lensThrowRatio;
    }
    if (list.length == 1 && node.brand == ProjectorBrand.panasonic) {
      return panasonicLensThrowRatio(
        fallbackDetectedLens,
        projectorModel: node.effectiveModel,
      );
    }
    return null;
  }

  if (list.length == 1) {
    return ratioOf(list.single) ?? '-';
  }

  final known = <String>{};
  var allKnown = true;
  for (final node in list) {
    final ratio = ratioOf(node);
    if (ratio == null) {
      allKnown = false;
    } else {
      known.add(ratio);
    }
  }
  if (known.length > 1) return 'Mixed';
  if (allKnown && known.length == 1) return known.single;
  return '-';
}
