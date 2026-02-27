import '../model/reader_item.dart';
import '../registry/item_registry.dart';
import '../scroll/scroll_compensator.dart';

/// Direction of content loading at the edges.
enum LoadDirection {
  /// Content before the current items (prepend / load older).
  before,

  /// Content after the current items (append / load newer).
  after,
}

/// The visibility state of the reader viewport.
class VisibilityState {
  final int firstVisible;
  final int lastVisible;
  final int anchorIndex;
  final double scrollOffset;

  const VisibilityState({
    this.firstVisible = -1,
    this.lastVisible = -1,
    this.anchorIndex = 0,
    this.scrollOffset = 0,
  });
}

/// Result of a jump operation.
class JumpResult {
  final double pixelOffset;
  final double estimatedError;

  const JumpResult({required this.pixelOffset, this.estimatedError = 0});
}

/// Result of a height measurement report.
class MeasurementResult {
  final double scrollCompensation;

  const MeasurementResult({required this.scrollCompensation});
}

/// The core engine that coordinates item registry, scroll compensation,
/// and visibility tracking.
///
/// Wraps [ItemRegistry] and [ScrollCompensator] to provide a unified API
/// for the Flutter layer.
class ReaderEngine {
  final ItemRegistry registry;
  final ScrollCompensator _compensator;
  double _viewportHeight = 0;
  double _scrollOffset = 0;
  VisibilityState _visibility = const VisibilityState();

  /// Called whenever the visible items change.
  void Function(VisibilityState)? onVisibilityChanged;

  ReaderEngine({required this.registry}) : _compensator = ScrollCompensator();

  // ── Queries ──────────────────────────────────────────────────────────

  double get totalHeight => registry.totalHeight;
  int get itemCount => registry.itemCount;
  VisibilityState get visibility => _visibility;
  ReaderItem itemAt(int index) => registry.itemAt(index);
  double get averageConfidence => registry.averageConfidence;

  // ── Viewport ─────────────────────────────────────────────────────────

  void setViewportHeight(double height) {
    _viewportHeight = height;
    _updateVisibility();
  }

  void reportScrollOffset(double offset) {
    _scrollOffset = offset;
    _updateVisibility();
  }

  // ── Navigation ───────────────────────────────────────────────────────

  /// Jumps to the item with [id], returning its offset and estimated error.
  /// Uses [ItemRegistry.locateById] to get both index and offset in a
  /// single bucket scan instead of two separate lookups.
  JumpResult? jumpToId(String id) {
    final loc = registry.locateById(id);
    if (loc == null) return null;
    final error = registry.estimatedJumpError(
      _visibility.anchorIndex.clamp(0, itemCount - 1),
      loc.index,
    );
    _scrollOffset = loc.offset;
    _compensator.reset();
    _updateVisibility();
    return JumpResult(pixelOffset: loc.offset, estimatedError: error);
  }

  JumpResult jumpToIndex(int index) {
    final offset = registry.offsetOfIndex(index);
    final error = registry.estimatedJumpError(
      _visibility.anchorIndex.clamp(0, itemCount - 1),
      index,
    );
    _scrollOffset = offset;
    _compensator.reset();
    _updateVisibility();
    return JumpResult(pixelOffset: offset, estimatedError: error);
  }

  // ── Measurement ──────────────────────────────────────────────────────

  MeasurementResult reportMeasuredHeight(int index, double height) {
    final delta = registry.reportMeasuredHeight(index, height);
    _compensator.reportHeightChange(index, delta);
    final compensation = _compensator.consumeCompensation();
    if (compensation != 0) {
      _scrollOffset += compensation;
    }
    _updateVisibility();
    return MeasurementResult(scrollCompensation: compensation);
  }

  /// Batch measurement: reports multiple heights and returns total compensation.
  double reportMeasuredHeights(Map<int, double> measurements) {
    var totalCompensation = 0.0;
    for (final entry in measurements.entries) {
      final delta = registry.reportMeasuredHeight(entry.key, entry.value);
      _compensator.reportHeightChange(entry.key, delta);
    }
    totalCompensation = _compensator.consumeCompensation();
    if (totalCompensation != 0) {
      _scrollOffset += totalCompensation;
    }
    _updateVisibility();
    return totalCompensation;
  }

  // ── Dynamic Content ──────────────────────────────────────────────────

  /// Inserts an item at [index] and returns scroll compensation.
  /// Uses [ItemRegistry.heightAt] to avoid allocating a HeightEntry.
  double insertItem(int index, ReaderItem item, {double? estimatedHeight}) {
    registry.insert(index, item, estimatedHeight: estimatedHeight);
    final insertedHeight = registry.heightAt(index);
    _compensator.reportHeightChange(index, insertedHeight);
    final compensation = _compensator.consumeCompensation();
    if (compensation != 0) {
      _scrollOffset += compensation;
    }
    _updateVisibility();
    return compensation;
  }

  /// Removes the item at [index] and returns scroll compensation.
  /// Uses [ItemRegistry.heightAt] to avoid allocating a HeightEntry.
  double removeItem(int index) {
    final removedHeight = registry.heightAt(index);
    registry.removeAt(index);
    _compensator.reportHeightChange(index, -removedHeight);
    final compensation = _compensator.consumeCompensation();
    if (compensation != 0) {
      _scrollOffset += compensation;
    }
    _updateVisibility();
    return compensation;
  }

  /// Inserts [items] at [index] in a single batch and returns scroll
  /// compensation.
  ///
  /// Reports the total height of all inserted items as a single change
  /// at the insertion point. If the insertion is above the anchor, the
  /// scroll offset adjusts so the anchor stays visually pinned.
  double insertItems(
    int index,
    List<ReaderItem> items, {
    List<double?>? estimatedHeights,
  }) {
    if (items.isEmpty) return 0.0;

    registry.insertAll(index, items, estimatedHeights: estimatedHeights);

    var totalInsertedHeight = 0.0;
    for (var i = 0; i < items.length; i++) {
      totalInsertedHeight += registry.heightAt(index + i);
    }

    _compensator.reportHeightChange(index, totalInsertedHeight);
    final compensation = _compensator.consumeCompensation();
    if (compensation != 0) {
      _scrollOffset += compensation;
    }
    _updateVisibility();
    return compensation;
  }

  /// Removes [count] items starting at [startIndex] and returns scroll
  /// compensation.
  ///
  /// Heights are summed before removal, then reported as a single
  /// negative change at the removal point.
  double removeItems(int startIndex, int count) {
    if (count <= 0) return 0.0;

    var totalRemovedHeight = 0.0;
    for (var i = startIndex; i < startIndex + count; i++) {
      totalRemovedHeight += registry.heightAt(i);
    }

    registry.removeRange(startIndex, count);

    _compensator.reportHeightChange(startIndex, -totalRemovedHeight);
    final compensation = _compensator.consumeCompensation();
    if (compensation != 0) {
      _scrollOffset += compensation;
    }
    _updateVisibility();
    return compensation;
  }

  // ── Diagnostics ──────────────────────────────────────────────────────

  /// Returns indices of items with low measurement confidence.
  List<int> nextItemsToMeasure({int count = 20, double threshold = 0.5}) {
    return registry.lowConfidenceItems(threshold: threshold, limit: count);
  }

  // ── Width Change ─────────────────────────────────────────────────────

  double onWidthChanged(double newWidth) {
    final anchorIndex = _visibility.anchorIndex;
    final clampedAnchor = anchorIndex.clamp(
      0,
      (registry.itemCount - 1).clamp(0, registry.itemCount),
    );
    final oldAnchorOffset = registry.offsetOfIndex(clampedAnchor);

    final (first, last) = _viewportHeight > 0
        ? registry.visibleRange(_scrollOffset, _viewportHeight)
        : (-1, -1);

    registry.onWidthChanged(
      newWidth,
      viewportRange: first >= 0 ? (first, last) : null,
    );

    final newAnchorOffset = registry.offsetOfIndex(clampedAnchor);
    final compensation = newAnchorOffset - oldAnchorOffset;
    _scrollOffset += compensation;
    _updateVisibility();
    return compensation;
  }

  // ── Private ──────────────────────────────────────────────────────────

  void _updateVisibility() {
    if (_viewportHeight <= 0) return;

    final (first, last) = registry.visibleRange(_scrollOffset, _viewportHeight);
    _compensator.setAnchor(first >= 0 ? first : 0);

    final newState = VisibilityState(
      firstVisible: first,
      lastVisible: last,
      anchorIndex: first >= 0 ? first : 0,
      scrollOffset: _scrollOffset,
    );

    if (newState.firstVisible != _visibility.firstVisible ||
        newState.lastVisible != _visibility.lastVisible ||
        newState.anchorIndex != _visibility.anchorIndex ||
        newState.scrollOffset != _visibility.scrollOffset) {
      _visibility = newState;
      onVisibilityChanged?.call(_visibility);
    }
  }
}
