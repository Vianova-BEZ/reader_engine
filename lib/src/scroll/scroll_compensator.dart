/// Manages scroll offset compensation to ensure zero visual disruption
/// when item heights change.
///
/// The principle: when a height correction occurs ABOVE the current
/// viewport anchor, the scroll offset is adjusted by the delta so
/// the anchor item stays in exactly the same visual position.
///
/// Corrections AT or BELOW the anchor require no compensation —
/// the content shifts in a direction the user isn't focused on.
class ScrollCompensator {
  /// The global index of the current anchor item (typically the first
  /// fully visible item).
  int _anchorIndex = 0;

  /// Accumulated compensation that should be applied to the scroll offset.
  double _pendingCompensation = 0.0;

  /// Sets the current anchor index. Call this whenever the visible
  /// range changes (on scroll, on jump).
  void setAnchor(int index) {
    _anchorIndex = index;
  }

  /// Current anchor index.
  int get anchorIndex => _anchorIndex;

  /// Reports a height change at [itemIndex] with the given [delta].
  ///
  /// If the change is above the anchor, the delta is accumulated
  /// for compensation. Call [consumeCompensation] to apply it.
  /// Epsilon threshold for floating-point near-zero checks.
  static const _epsilon = 1e-10;

  void reportHeightChange(int itemIndex, double delta) {
    if (delta.abs() < _epsilon) return;
    if (itemIndex < _anchorIndex) {
      _pendingCompensation += delta;
    }
    // Changes at or below the anchor: no compensation needed.
  }

  /// Reports multiple height changes. Convenience method for batch updates.
  void reportHeightChanges(Map<int, double> deltas) {
    for (final entry in deltas.entries) {
      reportHeightChange(entry.key, entry.value);
    }
  }

  /// Returns and resets the pending scroll offset compensation.
  ///
  /// The caller should add this value to the current scroll offset.
  /// Positive means content above got taller → scroll down to compensate.
  /// Negative means content above got shorter → scroll up to compensate.
  double consumeCompensation() {
    final value = _pendingCompensation;
    _pendingCompensation = 0.0;
    return value;
  }

  /// Whether there's pending compensation to apply.
  bool get hasPendingCompensation => _pendingCompensation.abs() >= _epsilon;

  /// Resets all state. Call on full rebuild / jump.
  void reset() {
    _anchorIndex = 0;
    _pendingCompensation = 0.0;
  }
}
