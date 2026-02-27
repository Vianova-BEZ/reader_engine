import 'package:flutter/foundation.dart';
import 'package:reader_engine/src/core/chunked_height_index.dart';

import '../model/height_entry.dart';
import '../model/item_type_config.dart';
import '../model/reader_item.dart';

/// The Item Registry: manages the flat ordered list of items,
/// ID → bucket lookup, and coordinates with the [ChunkedHeightIndex].
///
/// Items are stored inside the [ChunkedHeightIndex]'s bucket structure
/// so that insert/remove at any position is O(B) instead of O(n).
///
/// Uses bucket-reference ID mapping: `Map<String, Bucket>` instead of
/// `Map<String, int>`. This avoids O(n) index shifts on every insert/remove —
/// appends are O(1) and mid-list inserts are O(B + log B_count).
class ItemRegistry {
  final Map<String, ItemTypeConfig> _typeConfigs;
  final Map<String, Bucket> _idToBucket;
  final ChunkedHeightIndex _heightIndex;
  double _currentWidth;

  ItemRegistry._({
    required Map<String, ItemTypeConfig> typeConfigs,
    required Map<String, Bucket> idToBucket,
    required ChunkedHeightIndex heightIndex,
    required double currentWidth,
  }) : _typeConfigs = typeConfigs,
       _idToBucket = idToBucket,
       _heightIndex = heightIndex,
       _currentWidth = currentWidth;

  /// Builds a registry from a list of items, type configurations,
  /// and initial viewport width.
  factory ItemRegistry.build({
    required List<ReaderItem> items,
    required Map<String, ItemTypeConfig> typeConfigs,
    required double initialWidth,
    int bucketSize = 128,
  }) {
    final entries = <HeightEntry>[];
    for (final item in items) {
      final config = typeConfigs[item.typeKey];
      if (config == null) {
        assert(() {
          debugPrint(
            'ItemRegistry: No ItemTypeConfig for typeKey "${item.typeKey}" '
            '(item id: "${item.id}"). Falling back to 50px / 0.1 confidence.',
          );
          return true;
        }());
        entries.add(HeightEntry(height: 50.0, confidence: 0.1));
        continue;
      }

      if (config.estimator != null) {
        final est = config.estimator!(item.data, initialWidth);
        entries.add(
          HeightEntry(
            height: est.height,
            tier: HeightTier.premeasured,
            confidence: est.confidence,
            measuredAtWidth: initialWidth,
          ),
        );
      } else if (config.widthSensitivity == WidthSensitivity.proportional &&
          config.proportionalHeightFn != null) {
        final h = config.proportionalHeightFn!(item.data, initialWidth);
        entries.add(
          HeightEntry(
            height: h,
            tier: HeightTier.premeasured,
            confidence: 0.99,
            measuredAtWidth: initialWidth,
          ),
        );
      } else {
        entries.add(
          HeightEntry(
            height: config.defaultHeight,
            tier: HeightTier.estimate,
            confidence: config.defaultConfidence,
            measuredAtWidth: initialWidth,
          ),
        );
      }
    }

    final heightIndex = ChunkedHeightIndex.build(
      entries,
      targetBucketSize: bucketSize,
      data: List<Object?>.from(items),
    );

    final idToBucket = <String, Bucket>{};
    heightIndex.forEachItemWithBucket((globalIndex, data, bucket) {
      idToBucket[(data as ReaderItem).id] = bucket;
    });

    return ItemRegistry._(
      typeConfigs: typeConfigs,
      idToBucket: idToBucket,
      heightIndex: heightIndex,
      currentWidth: initialWidth,
    );
  }

  // ── Queries ──────────────────────────────────────────────────────────

  int get itemCount => _heightIndex.itemCount;
  double get totalHeight => _heightIndex.totalHeight;
  double get currentWidth => _currentWidth;

  ReaderItem itemAt(int index) => _heightIndex.dataAt(index) as ReaderItem;

  /// Returns the global index for an item ID.
  /// O(1) map lookup + O(B) bucket scan.
  int? indexOfId(String id) {
    final bucket = _idToBucket[id];
    if (bucket == null) return null;
    for (var i = 0; i < bucket.length; i++) {
      final data = bucket.dataAt(i);
      if (data is ReaderItem && data.id == id) {
        return _heightIndex.bucketStartAt(bucket.bucketIndex) + i;
      }
    }
    return null;
  }

  double offsetOfIndex(int index) => _heightIndex.offsetOfItem(index);

  /// Returns the pixel offset for an item ID.
  /// O(1) map + O(B) scan + O(log B_count) Fenwick.
  /// Bypasses locateItem entirely.
  double? offsetOfId(String id) {
    final bucket = _idToBucket[id];
    if (bucket == null) return null;
    for (var i = 0; i < bucket.length; i++) {
      final data = bucket.dataAt(i);
      if (data is ReaderItem && data.id == id) {
        double offset = _heightIndex.offsetOfBucketStart(bucket.bucketIndex);
        offset += bucket.localOffset(i);
        return offset;
      }
    }
    return null;
  }

  /// Returns both index and offset for an item ID in a single bucket scan.
  /// Used by [ReaderEngine.jumpToId] to avoid two separate lookups.
  ({int index, double offset})? locateById(String id) {
    final bucket = _idToBucket[id];
    if (bucket == null) return null;
    for (var i = 0; i < bucket.length; i++) {
      final data = bucket.dataAt(i);
      if (data is ReaderItem && data.id == id) {
        final globalIndex =
            _heightIndex.bucketStartAt(bucket.bucketIndex) + i;
        double offset = _heightIndex.offsetOfBucketStart(bucket.bucketIndex);
        offset += bucket.localOffset(i);
        return (index: globalIndex, offset: offset);
      }
    }
    return null;
  }

  int itemIndexAtOffset(double pixelOffset) =>
      _heightIndex.itemAtOffset(pixelOffset);

  (int first, int last) visibleRange(
    double scrollOffset,
    double viewportHeight,
  ) => _heightIndex.visibleRange(scrollOffset, viewportHeight);

  HeightEntry heightEntryAt(int index) => _heightIndex.entryAt(index);

  /// Returns just the height at [index] without allocating a HeightEntry.
  double heightAt(int index) => _heightIndex.heightAt(index);

  double get averageConfidence => _heightIndex.averageConfidence;

  List<int> lowConfidenceItems({double threshold = 0.5, int limit = 100}) =>
      _heightIndex.lowConfidenceItems(threshold: threshold, limit: limit);

  double estimatedJumpError(int from, int to) =>
      _heightIndex.estimatedJumpError(from, to);

  ItemTypeConfig? typeConfigFor(String typeKey) => _typeConfigs[typeKey];

  WidthSensitivity sensitivityAt(int index) {
    final item = itemAt(index);
    final config = _typeConfigs[item.typeKey];
    return config?.widthSensitivity ?? WidthSensitivity.dependent;
  }

  // ── Mutations ────────────────────────────────────────────────────────

  double reportMeasuredHeight(int index, double measuredHeight) {
    return _heightIndex.updateHeight(
      index,
      newHeight: measuredHeight,
      tier: HeightTier.measured,
      confidence: 1.0,
      measuredAtWidth: _currentWidth,
    );
  }

  void insert(int index, ReaderItem item, {double? estimatedHeight}) {
    final entry = _buildHeightEntry(item, estimatedHeight: estimatedHeight);
    final oldBucketCount = _heightIndex.bucketCount;
    _heightIndex.insert(index, entry, data: item);

    if (_heightIndex.bucketCount != oldBucketCount) {
      // Structural change (split), refresh all bucket references
      _refreshBucketMap();
    } else {
      // No split — just add the new item's bucket reference
      final loc = _heightIndex.locateItem(index);
      _idToBucket[item.id] = _heightIndex.bucketAt(loc.bucketIndex);
    }
  }

  void removeAt(int index) {
    final removed = itemAt(index);
    final oldBucketCount = _heightIndex.bucketCount;
    _heightIndex.removeAt(index);
    _idToBucket.remove(removed.id);

    if (_heightIndex.bucketCount != oldBucketCount) {
      // Structural change (merge/empty bucket), refresh
      _refreshBucketMap();
    }
  }

  /// Batch insert: inserts [items] at [index] in a single pass.
  ///
  /// For large batches (> bucket size), triggers a full rebuild of the
  /// height index, followed by a single bucket map rebuild — O(n + k).
  void insertAll(int index, List<ReaderItem> items, {
    List<double?>? estimatedHeights,
  }) {
    if (items.isEmpty) return;

    final entries = <HeightEntry>[];
    for (var i = 0; i < items.length; i++) {
      entries.add(_buildHeightEntry(
        items[i],
        estimatedHeight: estimatedHeights?[i],
      ));
    }

    _heightIndex.insertAll(index, entries, data: List<Object?>.from(items));
    _refreshBucketMap();
  }

  /// Batch remove: removes [count] items starting at [startIndex].
  void removeRange(int startIndex, int count) {
    if (count <= 0) return;

    // Collect IDs to remove before the height index changes.
    final idsToRemove = <String>[];
    for (var i = startIndex; i < startIndex + count; i++) {
      idsToRemove.add(itemAt(i).id);
    }

    _heightIndex.removeRange(startIndex, count);

    for (final id in idsToRemove) {
      _idToBucket.remove(id);
    }
    _refreshBucketMap();
  }

  List<int> onWidthChanged(double newWidth, {(int, int)? viewportRange}) {
    final oldWidth = _currentWidth;
    _currentWidth = newWidth;

    return _heightIndex.onWidthChanged(
      newWidth: newWidth,
      prioritizeRange: viewportRange,
      recomputeHeight: (globalIndex, current) {
        final item = _heightIndex.dataAt(globalIndex) as ReaderItem;
        final config = _typeConfigs[item.typeKey];

        if (config == null) {
          return (height: current.height, confidence: current.confidence);
        }

        switch (config.widthSensitivity) {
          case WidthSensitivity.invariant:
            return (height: current.height, confidence: current.confidence);

          case WidthSensitivity.proportional:
            if (config.proportionalHeightFn != null) {
              return (
                height: config.proportionalHeightFn!(item.data, newWidth),
                confidence: 0.99,
              );
            }
            return (height: current.height, confidence: current.confidence);

          case WidthSensitivity.dependent:
            if (config.estimator != null) {
              return config.estimator!(item.data, newWidth);
            }
            assert(() {
              debugPrint(
                'ItemRegistry: WidthSensitivity.dependent item '
                '"${item.typeKey}" has no estimator. '
                'Using aspect-ratio heuristic which may be inaccurate for text.',
              );
              return true;
            }());
            final ratio = oldWidth / newWidth;
            return (
              height: current.height * ratio,
              confidence: current.confidence * 0.5,
            );
        }
      },
    );
  }

  // ── Private ──────────────────────────────────────────────────────────

  HeightEntry _buildHeightEntry(
    ReaderItem item, {
    double? estimatedHeight,
  }) {
    if (estimatedHeight != null) {
      return HeightEntry(
        height: estimatedHeight,
        tier: HeightTier.estimate,
        confidence: 0.5,
      );
    }

    final config = _typeConfigs[item.typeKey];
    if (config?.estimator != null) {
      final est = config!.estimator!(item.data, _currentWidth);
      return HeightEntry(
        height: est.height,
        tier: HeightTier.premeasured,
        confidence: est.confidence,
        measuredAtWidth: _currentWidth,
      );
    }

    return HeightEntry(
      height: config?.defaultHeight ?? 50.0,
      tier: HeightTier.estimate,
      confidence: config?.defaultConfidence ?? 0.2,
    );
  }

  /// Full bucket map rebuild via sequential bucket iteration — O(n).
  void _refreshBucketMap() {
    _idToBucket.clear();
    _heightIndex.forEachItemWithBucket((globalIndex, data, bucket) {
      _idToBucket[(data as ReaderItem).id] = bucket;
    });
  }
}
