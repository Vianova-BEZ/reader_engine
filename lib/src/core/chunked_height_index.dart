import 'dart:math';
import 'dart:typed_data';

import '../model/height_entry.dart';
import 'fenwick_tree.dart';

/// Internal bucket holding a contiguous slice of items using
/// struct-of-arrays layout for cache-friendly access.
///
/// Hot-path operations ([localOffset], [findLocal]) only touch
/// the contiguous [Float64List] of heights — no pointer chasing.
///
/// Optionally stores arbitrary per-item data (e.g. [ReaderItem] references)
/// in a separate [List<Object?>], kept off the hot path.
class Bucket {
  Float64List _heights;
  Uint8List _tiers;
  Float64List _confidences;
  Float64List _widths; // NaN = null measuredAtWidth
  List<Object?> _data; // per-item payload (cold path)
  int _length;
  double _totalHeight;

  /// Index of this bucket within the parent [ChunkedHeightIndex].
  /// Maintained by [ChunkedHeightIndex._updateBucketIndices].
  int _bucketIndex = -1;

  static const _minCapacity = 8;

  Bucket._(
    this._heights,
    this._tiers,
    this._confidences,
    this._widths,
    this._data,
    this._length,
    this._totalHeight,
  );

  /// Creates a bucket from a list of [HeightEntry]s and optional per-item data.
  factory Bucket.fromEntries(List<HeightEntry> entries, {List<Object?>? data}) {
    final len = entries.length;
    final cap = max(len, _minCapacity);
    final heights = Float64List(cap);
    final tiers = Uint8List(cap);
    final confidences = Float64List(cap);
    final widths = Float64List(cap);

    var total = 0.0;
    for (var i = 0; i < len; i++) {
      final e = entries[i];
      heights[i] = e.height;
      tiers[i] = e.tier.index;
      confidences[i] = e.confidence;
      widths[i] = e.measuredAtWidth ?? double.nan;
      total += e.height;
    }

    final dataList = List<Object?>.filled(cap, null);
    if (data != null) {
      for (var i = 0; i < len; i++) {
        dataList[i] = data[i];
      }
    }

    return Bucket._(heights, tiers, confidences, widths, dataList, len, total);
  }

  int get length => _length;
  double get totalHeight => _totalHeight;
  int get bucketIndex => _bucketIndex;

  // ── Field Accessors ───────────────────────────────────────────────────

  double heightAt(int i) => _heights[i];
  HeightTier tierAt(int i) => HeightTier.values[_tiers[i]];
  double confidenceAt(int i) => _confidences[i];

  double? widthAt(int i) {
    final w = _widths[i];
    return w.isNaN ? null : w;
  }

  /// Per-item payload stored alongside height data.
  Object? dataAt(int i) => _data[i];

  /// Reconstructs a [HeightEntry] for public API consumption.
  /// Not on the hot path — used for diagnostics and callbacks.
  HeightEntry entryAt(int i) => HeightEntry(
    height: _heights[i],
    tier: HeightTier.values[_tiers[i]],
    confidence: _confidences[i],
    measuredAtWidth: _widths[i].isNaN ? null : _widths[i],
  );

  /// Populates an existing [HeightEntry] with this item's data.
  /// Zero-allocation alternative to [entryAt] for hot loops.
  void fillEntry(int i, HeightEntry target) {
    target.height = _heights[i];
    target.tier = HeightTier.values[_tiers[i]];
    target.confidence = _confidences[i];
    target.measuredAtWidth = _widths[i].isNaN ? null : _widths[i];
  }

  // ── Mutations ─────────────────────────────────────────────────────────

  double updateHeight(
    int localIndex,
    double newHeight,
    HeightTier tier,
    double confidence,
    double? width,
  ) {
    final old = _heights[localIndex];
    _heights[localIndex] = newHeight;
    _tiers[localIndex] = tier.index;
    _confidences[localIndex] = confidence;
    _widths[localIndex] = width ?? double.nan;
    final delta = newHeight - old;
    _totalHeight += delta;
    return delta;
  }

  double insert(int localIndex, HeightEntry entry, {Object? data}) {
    if (_length == _heights.length) _grow();
    // Shift right
    for (var i = _length; i > localIndex; i--) {
      _heights[i] = _heights[i - 1];
      _tiers[i] = _tiers[i - 1];
      _confidences[i] = _confidences[i - 1];
      _widths[i] = _widths[i - 1];
      _data[i] = _data[i - 1];
    }
    _heights[localIndex] = entry.height;
    _tiers[localIndex] = entry.tier.index;
    _confidences[localIndex] = entry.confidence;
    _widths[localIndex] = entry.measuredAtWidth ?? double.nan;
    _data[localIndex] = data;
    _length++;
    _totalHeight += entry.height;
    return entry.height;
  }

  double removeAt(int localIndex) {
    final removed = _heights[localIndex];
    // Shift left
    for (var i = localIndex; i < _length - 1; i++) {
      _heights[i] = _heights[i + 1];
      _tiers[i] = _tiers[i + 1];
      _confidences[i] = _confidences[i + 1];
      _widths[i] = _widths[i + 1];
      _data[i] = _data[i + 1];
    }
    _data[_length - 1] = null; // Release reference
    _length--;
    _totalHeight -= removed;
    return removed;
  }

  // ── Queries (hot path — only touches _heights) ────────────────────────

  double localOffset(int localIndex) {
    var sum = 0.0;
    for (var i = 0; i < localIndex; i++) {
      sum += _heights[i];
    }
    return sum;
  }

  int findLocal(double localPixelOffset) {
    var cumulative = 0.0;
    for (var i = 0; i < _length; i++) {
      if (cumulative + _heights[i] > localPixelOffset) return i;
      cumulative += _heights[i];
    }
    return _length - 1;
  }

  void recalculateTotal() {
    var sum = 0.0;
    for (var i = 0; i < _length; i++) {
      sum += _heights[i];
    }
    _totalHeight = sum;
  }

  Bucket split(int splitIndex) {
    final rightLen = _length - splitIndex;
    final rightCap = max(rightLen, _minCapacity);
    final rHeights = Float64List(rightCap);
    final rTiers = Uint8List(rightCap);
    final rConfidences = Float64List(rightCap);
    final rWidths = Float64List(rightCap);
    final rData = List<Object?>.filled(rightCap, null);

    for (var i = 0; i < rightLen; i++) {
      rHeights[i] = _heights[splitIndex + i];
      rTiers[i] = _tiers[splitIndex + i];
      rConfidences[i] = _confidences[splitIndex + i];
      rWidths[i] = _widths[splitIndex + i];
      rData[i] = _data[splitIndex + i];
    }

    // Clear moved references from this bucket
    for (var i = splitIndex; i < _length; i++) {
      _data[i] = null;
    }

    var rightTotal = 0.0;
    for (var i = 0; i < rightLen; i++) {
      rightTotal += rHeights[i];
    }

    _length = splitIndex;
    recalculateTotal();

    return Bucket._(
      rHeights,
      rTiers,
      rConfidences,
      rWidths,
      rData,
      rightLen,
      rightTotal,
    );
  }

  void merge(Bucket other) {
    final newLen = _length + other._length;
    if (newLen > _heights.length) {
      _growTo(max(newLen, _heights.length * 2));
    }
    for (var i = 0; i < other._length; i++) {
      _heights[_length + i] = other._heights[i];
      _tiers[_length + i] = other._tiers[i];
      _confidences[_length + i] = other._confidences[i];
      _widths[_length + i] = other._widths[i];
      _data[_length + i] = other._data[i];
    }
    _length = newLen;
    _totalHeight += other._totalHeight;
  }

  // ── Private ───────────────────────────────────────────────────────────

  void _grow() {
    _growTo(max(_heights.length * 2, _minCapacity));
  }

  void _growTo(int newCapacity) {
    final newHeights = Float64List(newCapacity);
    final newTiers = Uint8List(newCapacity);
    final newConfidences = Float64List(newCapacity);
    final newWidths = Float64List(newCapacity);
    final newData = List<Object?>.filled(newCapacity, null);
    for (var i = 0; i < _length; i++) {
      newHeights[i] = _heights[i];
      newTiers[i] = _tiers[i];
      newConfidences[i] = _confidences[i];
      newWidths[i] = _widths[i];
      newData[i] = _data[i];
    }
    _heights = newHeights;
    _tiers = newTiers;
    _confidences = newConfidences;
    _widths = newWidths;
    _data = newData;
  }
}

/// Internal helper for bucket + local index pair.
class ItemLocation {
  final int bucketIndex;
  final int localIndex;

  const ItemLocation({required this.bucketIndex, required this.localIndex});
}

/// A two-level indexed structure for O(B + log(N/B)) prefix sums,
/// reverse lookups, updates, inserts, and deletes on a dynamic list
/// of heterogeneous item heights.
///
/// Level 1: Buckets of individual heights (each up to ~2×[targetBucketSize]).
/// Level 2: A Fenwick Tree over bucket totals.
///
/// Also stores per-item [Object?] data payloads, co-located in buckets
/// so that insert/remove only shifts O(B) items instead of the full list.
class ChunkedHeightIndex {
  final int targetBucketSize;
  final List<Bucket> _buckets;
  FenwickTree _fenwick;
  Int32List _bucketStarts;
  int _totalItems;

  ChunkedHeightIndex._({
    required this.targetBucketSize,
    required List<Bucket> buckets,
    required FenwickTree fenwick,
    required Int32List bucketStarts,
    required int totalItems,
  }) : _buckets = buckets,
       _fenwick = fenwick,
       _bucketStarts = bucketStarts,
       _totalItems = totalItems;

  /// Creates a [ChunkedHeightIndex] from a flat list of [HeightEntry]s
  /// and optional parallel [data] payloads.
  factory ChunkedHeightIndex.build(
    List<HeightEntry> entries, {
    int targetBucketSize = 128,
    List<Object?>? data,
  }) {
    if (entries.isEmpty) {
      return ChunkedHeightIndex._(
        targetBucketSize: targetBucketSize,
        buckets: [],
        fenwick: FenwickTree(0),
        bucketStarts: Int32List(0),
        totalItems: 0,
      );
    }

    final buckets = <Bucket>[];
    for (var i = 0; i < entries.length; i += targetBucketSize) {
      final end = (i + targetBucketSize < entries.length)
          ? i + targetBucketSize
          : entries.length;
      buckets.add(Bucket.fromEntries(
        entries.sublist(i, end),
        data: data?.sublist(i, end),
      ));
    }

    final bucketTotals = buckets.map((b) => b.totalHeight).toList();
    final fenwick = FenwickTree.fromList(bucketTotals);
    final bucketStarts = _buildBucketStarts(buckets);
    _assignBucketIndices(buckets);

    return ChunkedHeightIndex._(
      targetBucketSize: targetBucketSize,
      buckets: buckets,
      fenwick: fenwick,
      bucketStarts: bucketStarts,
      totalItems: entries.length,
    );
  }

  // ── Queries ──────────────────────────────────────────────────────────

  int get itemCount => _totalItems;
  double get totalHeight => _fenwick.totalSum;
  int get bucketCount => _buckets.length;

  /// Returns the bucket at index [bi].
  Bucket bucketAt(int bi) => _buckets[bi];

  /// Returns the pixel offset of bucket [bi]'s start via Fenwick prefix sum.
  double offsetOfBucketStart(int bi) =>
      bi > 0 ? _fenwick.prefixSum(bi - 1) : 0.0;

  /// Returns the global item index where bucket [bi] starts.
  int bucketStartAt(int bi) => _bucketStarts[bi];

  /// Locates the bucket and local index for a global item index.
  /// Exposed for callers that need to reuse the location across
  /// multiple operations (e.g., ItemRegistry.locateById).
  ItemLocation locateItem(int globalIndex) {
    assert(
      globalIndex >= 0 && globalIndex < _totalItems,
      'Index $globalIndex out of range [0, $_totalItems)',
    );
    var lo = 0;
    var hi = _buckets.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_bucketStarts[mid] <= globalIndex) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return ItemLocation(
      bucketIndex: lo,
      localIndex: globalIndex - _bucketStarts[lo],
    );
  }

  double offsetOfItem(int globalIndex, {ItemLocation? hint}) {
    assert(
      globalIndex >= 0 && globalIndex < _totalItems,
      'Index $globalIndex out of range [0, $_totalItems)',
    );

    final loc = hint ?? locateItem(globalIndex);
    double offset = loc.bucketIndex > 0
        ? _fenwick.prefixSum(loc.bucketIndex - 1)
        : 0.0;
    offset += _buckets[loc.bucketIndex].localOffset(loc.localIndex);
    return offset;
  }

  int itemAtOffset(double pixelOffset) {
    if (_totalItems == 0) return -1;
    if (pixelOffset < 0) return 0;
    if (pixelOffset >= totalHeight) return -1;

    final bucketIndex = _fenwick.findItemAtOffset(pixelOffset);
    final bucketStart = bucketIndex > 0
        ? _fenwick.prefixSum(bucketIndex - 1)
        : 0.0;
    final localOffset = pixelOffset - bucketStart;
    final localIndex = _buckets[bucketIndex].findLocal(localOffset);
    return _bucketStarts[bucketIndex] + localIndex;
  }

  HeightEntry entryAt(int globalIndex, {ItemLocation? hint}) {
    final loc = hint ?? locateItem(globalIndex);
    return _buckets[loc.bucketIndex].entryAt(loc.localIndex);
  }

  /// Returns just the height at [globalIndex] without allocating a HeightEntry.
  double heightAt(int globalIndex, {ItemLocation? hint}) {
    final loc = hint ?? locateItem(globalIndex);
    return _buckets[loc.bucketIndex].heightAt(loc.localIndex);
  }

  /// Returns the per-item data payload at [globalIndex].
  Object? dataAt(int globalIndex, {ItemLocation? hint}) {
    final loc = hint ?? locateItem(globalIndex);
    return _buckets[loc.bucketIndex].dataAt(loc.localIndex);
  }

  (int first, int last) visibleRange(
    double scrollOffset,
    double viewportHeight,
  ) {
    final first = itemAtOffset(scrollOffset);
    if (first == -1) return (-1, -1);
    final last = itemAtOffset(scrollOffset + viewportHeight);
    return (first, last == -1 ? _totalItems - 1 : last);
  }

  // ── Mutations ────────────────────────────────────────────────────────

  double updateHeight(
    int globalIndex, {
    required double newHeight,
    required HeightTier tier,
    required double confidence,
    double? measuredAtWidth,
    ItemLocation? hint,
  }) {
    final loc = hint ?? locateItem(globalIndex);
    final bucket = _buckets[loc.bucketIndex];
    final delta = bucket.updateHeight(
      loc.localIndex,
      newHeight,
      tier,
      confidence,
      measuredAtWidth,
    );
    if (delta != 0.0) {
      _fenwick.update(loc.bucketIndex, delta);
    }
    return delta;
  }

  void insert(int globalIndex, HeightEntry entry, {Object? data}) {
    if (_buckets.isEmpty) {
      _buckets.add(Bucket.fromEntries([entry], data: [data]));
      _fenwick = FenwickTree.fromList([entry.height]);
      _bucketStarts = Int32List.fromList([0]);
      _totalItems = 1;
      _updateBucketIndices();
      return;
    }

    final loc = _locateItemForInsert(globalIndex);
    final bucket = _buckets[loc.bucketIndex];
    bucket.insert(loc.localIndex, entry, data: data);
    _fenwick.update(loc.bucketIndex, entry.height);
    _totalItems++;

    if (bucket.length > targetBucketSize * 2) {
      _splitBucket(loc.bucketIndex);
    }
    _rebuildBucketStarts();
  }

  void removeAt(int globalIndex) {
    assert(globalIndex >= 0 && globalIndex < _totalItems);
    final loc = locateItem(globalIndex);
    final bucket = _buckets[loc.bucketIndex];
    final removedHeight = bucket.removeAt(loc.localIndex);
    _fenwick.update(loc.bucketIndex, -removedHeight);
    _totalItems--;

    if (bucket.length < targetBucketSize ~/ 2 && _buckets.length > 1) {
      _tryMergeBucket(loc.bucketIndex);
    }
    if (bucket.length == 0) {
      _buckets.removeAt(loc.bucketIndex);
      _rebuildFenwick();
    }
    _rebuildBucketStarts();
  }

  void insertAll(
    int globalIndex,
    List<HeightEntry> entries, {
    List<Object?>? data,
  }) {
    if (entries.isEmpty) return;
    if (entries.length > targetBucketSize) {
      final all = _extractAll();
      all.entries.insertAll(globalIndex, entries);
      if (data != null) {
        all.data.insertAll(globalIndex, data);
      } else {
        all.data.insertAll(
          globalIndex,
          List<Object?>.filled(entries.length, null),
        );
      }
      _rebuildFromAll(all.entries, all.data);
      return;
    }
    for (var i = 0; i < entries.length; i++) {
      insert(globalIndex + i, entries[i], data: data?[i]);
    }
  }

  void removeRange(int startIndex, int count) {
    if (count <= 0) return;
    if (count > targetBucketSize) {
      final all = _extractAll();
      all.entries.removeRange(startIndex, startIndex + count);
      all.data.removeRange(startIndex, startIndex + count);
      _rebuildFromAll(all.entries, all.data);
      return;
    }
    for (var i = count - 1; i >= 0; i--) {
      removeAt(startIndex + i);
    }
  }

  // ── Sequential Iteration ────────────────────────────────────────────

  /// Iterates all items sequentially through buckets, calling [callback]
  /// with each global index and its data payload. O(n) with no binary
  /// search overhead — used for bulk index rebuilds.
  void forEachData(void Function(int globalIndex, Object? data) callback) {
    var globalIndex = 0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        callback(globalIndex, bucket.dataAt(i));
        globalIndex++;
      }
    }
  }

  /// Like [forEachData] but starts from [fromIndex].
  void forEachDataFrom(
    int fromIndex,
    void Function(int globalIndex, Object? data) callback,
  ) {
    var globalIndex = 0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        if (globalIndex >= fromIndex) {
          callback(globalIndex, bucket.dataAt(i));
        }
        globalIndex++;
      }
    }
  }

  /// Iterates all items with their bucket references. Used by
  /// [ItemRegistry] to rebuild its bucket-reference ID map.
  void forEachItemWithBucket(
    void Function(int globalIndex, Object? data, Bucket bucket) callback,
  ) {
    var globalIndex = 0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        callback(globalIndex, bucket.dataAt(i), bucket);
        globalIndex++;
      }
    }
  }

  // ── Width Change Support ─────────────────────────────────────────────

  /// Recomputes heights for all items after a viewport width change.
  ///
  /// Uses incremental Fenwick updates instead of a full rebuild —
  /// O(k × log B) where k = number of changed items, B = bucket count.
  /// Uses a single reusable [HeightEntry] to avoid per-item allocations.
  List<int> onWidthChanged({
    required double newWidth,
    required ({double height, double confidence}) Function(
      int globalIndex,
      HeightEntry current,
    )
    recomputeHeight,
    (int start, int end)? prioritizeRange,
  }) {
    final changedIndices = <int>[];
    final reusable = HeightEntry(height: 0);

    void processAt(int globalIndex, int bucketIndex, int localIndex) {
      final bucket = _buckets[bucketIndex];
      bucket.fillEntry(localIndex, reusable);
      final result = recomputeHeight(globalIndex, reusable);
      final oldHeight = bucket.heightAt(localIndex);

      if ((result.height - oldHeight).abs() > 0.01) {
        final delta = bucket.updateHeight(
          localIndex,
          result.height,
          HeightTier.premeasured,
          result.confidence,
          newWidth,
        );
        _fenwick.update(bucketIndex, delta);
        changedIndices.add(globalIndex);
      }
    }

    // Process priority range first (uses binary search per item,
    // acceptable since viewport range is small).
    int rangeStart = 0;
    int rangeEnd = -1;
    if (prioritizeRange != null) {
      rangeStart = prioritizeRange.$1.clamp(0, _totalItems - 1);
      rangeEnd = prioritizeRange.$2.clamp(0, _totalItems - 1);
      for (var i = rangeStart; i <= rangeEnd; i++) {
        final loc = locateItem(i);
        processAt(i, loc.bucketIndex, loc.localIndex);
      }
    }

    // Process remaining items sequentially through buckets,
    // avoiding locateItem binary search overhead.
    var globalIndex = 0;
    for (var bi = 0; bi < _buckets.length; bi++) {
      final bucket = _buckets[bi];
      for (var li = 0; li < bucket.length; li++) {
        if (prioritizeRange == null ||
            globalIndex < rangeStart ||
            globalIndex > rangeEnd) {
          processAt(globalIndex, bi, li);
        }
        globalIndex++;
      }
    }

    return changedIndices;
  }

  /// Recomputes heights for specific items.
  /// Uses a single reusable [HeightEntry] to avoid per-item allocations.
  List<int> batchReestimate(
    List<int> indices,
    ({double height, double confidence}) Function(
      int globalIndex,
      HeightEntry current,
    )
    recomputeHeight,
    double atWidth,
  ) {
    final changed = <int>[];
    final reusable = HeightEntry(height: 0);
    for (final globalIndex in indices) {
      if (globalIndex < 0 || globalIndex >= _totalItems) continue;
      final loc = locateItem(globalIndex);
      final bucket = _buckets[loc.bucketIndex];
      bucket.fillEntry(loc.localIndex, reusable);
      final result = recomputeHeight(globalIndex, reusable);
      final oldHeight = bucket.heightAt(loc.localIndex);

      if ((result.height - oldHeight).abs() > 0.01) {
        final delta = bucket.updateHeight(
          loc.localIndex,
          result.height,
          HeightTier.premeasured,
          result.confidence,
          atWidth,
        );
        _fenwick.update(loc.bucketIndex, delta);
        changed.add(globalIndex);
      }
    }
    return changed;
  }

  // ── Diagnostics ──────────────────────────────────────────────────────

  List<int> lowConfidenceItems({double threshold = 0.5, int limit = 100}) {
    final candidates = <(int, double)>[];
    var globalIndex = 0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        final conf = bucket.confidenceAt(i);
        if (conf < threshold) {
          candidates.add((globalIndex, conf));
        }
        globalIndex++;
      }
    }
    candidates.sort((a, b) => a.$2.compareTo(b.$2));
    return candidates.take(limit).map((c) => c.$1).toList();
  }

  double get averageConfidence {
    if (_totalItems == 0) return 1.0;
    var sum = 0.0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        sum += bucket.confidenceAt(i);
      }
    }
    return sum / _totalItems;
  }

  double estimatedJumpError(int fromIndex, int toIndex) {
    if (fromIndex > toIndex) {
      final tmp = fromIndex;
      fromIndex = toIndex;
      toIndex = tmp;
    }
    var errorSum = 0.0;
    var globalIndex = 0;
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        if (globalIndex >= fromIndex && globalIndex < toIndex) {
          if (bucket.tierAt(i) != HeightTier.measured) {
            errorSum += bucket.heightAt(i) * (1.0 - bucket.confidenceAt(i));
          }
        }
        globalIndex++;
        if (globalIndex > toIndex) break;
      }
      if (globalIndex > toIndex) break;
    }
    return errorSum;
  }

  // ── Private Helpers ──────────────────────────────────────────────────

  ItemLocation _locateItemForInsert(int globalIndex) {
    if (globalIndex >= _totalItems) {
      return ItemLocation(
        bucketIndex: _buckets.length - 1,
        localIndex: _buckets.last.length,
      );
    }
    return locateItem(globalIndex);
  }

  void _splitBucket(int bucketIndex) {
    final bucket = _buckets[bucketIndex];
    final splitPoint = bucket.length ~/ 2;
    final newBucket = bucket.split(splitPoint);
    _buckets.insert(bucketIndex + 1, newBucket);
    _rebuildFenwick();
    _rebuildBucketStarts();
  }

  void _tryMergeBucket(int bucketIndex) {
    if (_buckets.length <= 1) return;
    if (bucketIndex > 0 &&
        (_buckets[bucketIndex - 1].length + _buckets[bucketIndex].length <=
            targetBucketSize * 2)) {
      _buckets[bucketIndex - 1].merge(_buckets[bucketIndex]);
      _buckets.removeAt(bucketIndex);
      _rebuildFenwick();
      _rebuildBucketStarts();
    } else if (bucketIndex < _buckets.length - 1 &&
        (_buckets[bucketIndex].length + _buckets[bucketIndex + 1].length <=
            targetBucketSize * 2)) {
      _buckets[bucketIndex].merge(_buckets[bucketIndex + 1]);
      _buckets.removeAt(bucketIndex + 1);
      _rebuildFenwick();
      _rebuildBucketStarts();
    }
  }

  void _rebuildFenwick() {
    final totals = _buckets.map((b) => b.totalHeight).toList();
    _fenwick = FenwickTree.fromList(totals);
  }

  void _rebuildBucketStarts() {
    _bucketStarts = _buildBucketStarts(_buckets);
    _updateBucketIndices();
  }

  /// Assigns each bucket its index within this index.
  /// Called after any structural change (split, merge, rebuild).
  void _updateBucketIndices() {
    for (var i = 0; i < _buckets.length; i++) {
      _buckets[i]._bucketIndex = i;
    }
  }

  static Int32List _buildBucketStarts(List<Bucket> buckets) {
    final starts = Int32List(buckets.length);
    var cumulative = 0;
    for (var i = 0; i < buckets.length; i++) {
      starts[i] = cumulative;
      cumulative += buckets[i].length;
    }
    return starts;
  }

  /// Sets bucket indices on freshly-built buckets (static, for factory use).
  static void _assignBucketIndices(List<Bucket> buckets) {
    for (var i = 0; i < buckets.length; i++) {
      buckets[i]._bucketIndex = i;
    }
  }

  ({List<HeightEntry> entries, List<Object?> data}) _extractAll() {
    final entries = <HeightEntry>[];
    final data = <Object?>[];
    for (final bucket in _buckets) {
      for (var i = 0; i < bucket.length; i++) {
        entries.add(bucket.entryAt(i));
        data.add(bucket.dataAt(i));
      }
    }
    return (entries: entries, data: data);
  }

  void _rebuildFromAll(List<HeightEntry> entries, List<Object?> data) {
    _buckets.clear();
    _totalItems = entries.length;
    if (entries.isEmpty) {
      _fenwick = FenwickTree(0);
      _bucketStarts = Int32List(0);
      return;
    }
    for (var i = 0; i < entries.length; i += targetBucketSize) {
      final end = (i + targetBucketSize < entries.length)
          ? i + targetBucketSize
          : entries.length;
      _buckets.add(Bucket.fromEntries(
        entries.sublist(i, end),
        data: data.sublist(i, end),
      ));
    }
    _rebuildFenwick();
    _rebuildBucketStarts();
  }
}
