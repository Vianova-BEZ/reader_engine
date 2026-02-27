import 'dart:typed_data';

/// A Fenwick Tree (Binary Indexed Tree) for efficient prefix sum queries
/// and point updates.
///
/// Supports:
/// - Point update: O(log n)
/// - Prefix sum query: O(log n)
/// - Reverse lookup (find index at cumulative value): O(log n)
/// - Rebuild from array: O(n)
///
/// Uses [Float64List] for cache-friendly contiguous memory layout.
/// Internally 1-indexed for bit-manipulation efficiency.
/// Externally 0-indexed for consumer convenience.
class FenwickTree {
  Float64List _tree;
  int _size;
  double _totalSum;

  FenwickTree(int size)
    : _size = size,
      _tree = Float64List(size + 1),
      _totalSum = 0.0;

  /// Current number of elements.
  int get size => _size;

  /// Total sum of all elements, cached for O(1) access.
  double get totalSum => _totalSum;

  /// Builds the tree from a list of values in O(n).
  /// More efficient than calling [update] n times.
  factory FenwickTree.fromList(List<double> values) {
    final n = values.length;
    final tree = FenwickTree(n);
    var total = 0.0;
    // Copy values into 1-indexed positions
    for (var i = 0; i < n; i++) {
      tree._tree[i + 1] = values[i];
      total += values[i];
    }
    tree._totalSum = total;
    // Propagate partial sums upward
    for (var i = 1; i <= n; i++) {
      final parent = i + (i & (-i));
      if (parent <= n) {
        tree._tree[parent] += tree._tree[i];
      }
    }
    return tree;
  }

  /// Adds [delta] to the value at 0-indexed [index].
  void update(int index, double delta) {
    assert(
      index >= 0 && index < _size,
      'Index $index out of range [0, $_size)',
    );
    _totalSum += delta;
    var i = index + 1;
    while (i <= _size) {
      _tree[i] += delta;
      i += i & (-i);
    }
  }

  /// Sets the value at 0-indexed [index] to [newValue].
  /// Requires knowing the current value — pass it, or use with tracked values.
  void set(int index, double oldValue, double newValue) {
    update(index, newValue - oldValue);
  }

  /// Returns the prefix sum from index 0 to [index] inclusive (0-indexed).
  /// i.e., sum of elements at positions 0, 1, ..., index.
  double prefixSum(int index) {
    assert(
      index >= 0 && index < _size,
      'Index $index out of range [0, $_size)',
    );
    var sum = 0.0;
    var i = index + 1;
    while (i > 0) {
      sum += _tree[i];
      i -= i & (-i);
    }
    return sum;
  }

  /// Returns the sum of elements in range [left, right] inclusive (0-indexed).
  double rangeSum(int left, int right) {
    assert(left >= 0 && left <= right && right < _size);
    if (left == 0) return prefixSum(right);
    return prefixSum(right) - prefixSum(left - 1);
  }

  /// Finds the 0-indexed position of the item containing [pixelOffset].
  ///
  /// Specifically, returns the largest index i where the start offset of item i
  /// (i.e., sum of items 0..i-1) is <= [pixelOffset].
  ///
  /// Returns -1 if [pixelOffset] >= totalSum (beyond all items).
  /// Returns 0 if [pixelOffset] < 0.
  ///
  /// O(log n) using binary lifting — no separate binary search needed.
  int findItemAtOffset(double pixelOffset) {
    if (_size == 0) return -1;
    if (pixelOffset < 0) return 0;
    if (pixelOffset >= _totalSum) return -1;

    // Binary lifting on the 1-indexed tree.
    // We find the largest 1-indexed pos where prefixSum(1..pos) <= pixelOffset.
    // This pos equals the 0-indexed item whose start offset <= pixelOffset.
    var pos = 0;
    var remaining = pixelOffset;
    var bitMask = 1 << (_size.bitLength - 1);

    while (bitMask > 0) {
      final next = pos + bitMask;
      if (next <= _size && _tree[next] <= remaining) {
        pos = next;
        remaining -= _tree[next];
      }
      bitMask >>= 1;
    }

    // pos is now the 0-indexed item index.
    return pos;
  }

  /// Resizes the tree to [newSize].
  /// Preserves existing values up to min(oldSize, newSize).
  /// New positions are initialized to 0.
  void resize(int newSize) {
    if (newSize == _size) return;

    // Extract current values
    final oldValues = <double>[];
    for (var i = 0; i < _size; i++) {
      oldValues.add(i == 0 ? prefixSum(0) : rangeSum(i, i));
    }

    // Rebuild with new size
    _size = newSize;
    _tree = Float64List(newSize + 1);
    _totalSum = 0.0;

    final limit = oldValues.length < newSize ? oldValues.length : newSize;
    for (var i = 0; i < limit; i++) {
      _tree[i + 1] = oldValues[i];
      _totalSum += oldValues[i];
    }
    for (var i = 1; i <= newSize; i++) {
      final parent = i + (i & (-i));
      if (parent <= newSize) {
        _tree[parent] += _tree[i];
      }
    }
  }
}
