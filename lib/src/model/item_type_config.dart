/// How an item's height responds to viewport width changes.
enum WidthSensitivity {
  /// Height doesn't change with width.
  /// Examples: separators, fixed-height elements, icon rows.
  /// On resize: skip entirely (free).
  invariant,

  /// Height is a deterministic function of width.
  /// Examples: images with known aspect ratio.
  /// On resize: recompute with arithmetic (near-free).
  proportional,

  /// Height depends on text layout and must be re-measured.
  /// Examples: text blocks, chat bubbles, mixed content.
  /// On resize: re-estimate with TextPainter or similar.
  dependent,
}

/// Height estimation result.
typedef HeightEstimate = ({double height, double confidence});

/// Configuration for a content item type.
///
/// Each item type provides:
/// - A default estimated height (Tier 1)
/// - A width sensitivity classification
/// - An optional estimator function (Tier 2)
/// - An optional proportional height function (for images, etc.)
///
/// Register one config per item type (e.g., 'verse', 'header', 'image',
/// 'chatBubble'). The registry uses these to estimate heights at load time
/// and to handle width changes efficiently.
class ItemTypeConfig {
  final String typeName;

  /// Tier 1 default height when no estimator is available.
  final double defaultHeight;

  /// Confidence of the default height (0.0–1.0).
  final double defaultConfidence;

  /// How this type responds to width changes.
  final WidthSensitivity widthSensitivity;

  /// Tier 2 estimator: computes height from item data and available width.
  /// Returns (height, confidence). If null, [defaultHeight] is used.
  ///
  /// For text items, this typically wraps a TextPainter measurement.
  /// For complex items, it sums sub-component estimates.
  final HeightEstimate Function(dynamic data, double availableWidth)? estimator;

  /// For [WidthSensitivity.proportional] items only.
  /// Computes exact height from width (e.g., `width / aspectRatio`).
  final double Function(dynamic data, double availableWidth)?
  proportionalHeightFn;

  const ItemTypeConfig({
    required this.typeName,
    required this.defaultHeight,
    this.defaultConfidence = 0.2,
    this.widthSensitivity = WidthSensitivity.dependent,
    this.estimator,
    this.proportionalHeightFn,
  });
}
