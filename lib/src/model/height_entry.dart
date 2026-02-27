/// Accuracy tier of a height measurement.
enum HeightTier {
  /// Type-based constant estimate. Lowest accuracy.
  estimate,

  /// Content-aware pre-measurement (e.g., TextPainter). High accuracy.
  premeasured,

  /// Actual rendered measurement. Ground truth.
  measured,
}

/// A single item's height state.
class HeightEntry {
  double height;
  HeightTier tier;
  double confidence;

  /// The viewport width at which this height was determined.
  double? measuredAtWidth;

  HeightEntry({
    required this.height,
    this.tier = HeightTier.estimate,
    this.confidence = 0.2,
    this.measuredAtWidth,
  });

  HeightEntry copyWith({
    double? height,
    HeightTier? tier,
    double? confidence,
    double? measuredAtWidth,
  }) {
    return HeightEntry(
      height: height ?? this.height,
      tier: tier ?? this.tier,
      confidence: confidence ?? this.confidence,
      measuredAtWidth: measuredAtWidth ?? this.measuredAtWidth,
    );
  }
}
