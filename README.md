# reader_engine

[![pub package](https://img.shields.io/pub/v/reader_engine.svg)](https://pub.dev/packages/reader_engine)

A high-performance, pure-Dart engine for scrollable content with **O(log N) jump-to-item**, three-tier height estimation, and zero-jank scroll compensation. Designed for datasets ranging from hundreds to millions of items.

## Installation

```yaml
dependencies:
  reader_engine: ^1.0.0
```

## Table of Contents

- [Why reader\_engine?](#why-reader_engine)
- [Architecture](#architecture)
- [Quick Start](#quick-start)
- [Core Concepts](#core-concepts)
  - [Items and Type Configs](#items-and-type-configs)
  - [Height Estimation Tiers](#height-estimation-tiers)
  - [Width Sensitivity](#width-sensitivity)
  - [Scroll Compensation](#scroll-compensation)
  - [Visibility Tracking](#visibility-tracking)
- [API Reference](#api-reference)
  - [ReaderEngine](#readerengine-1)
  - [ReaderItem](#readeritem)
  - [ItemTypeConfig](#itemtypeconfig)
  - [HeightEntry](#heightentry)
  - [VisibilityState](#visibilitystate)
  - [JumpResult](#jumpresult)
  - [MeasurementResult](#measurementresult)
  - [LoadDirection](#loaddirection)
  - [ItemRegistry](#itemregistry)
  - [ScrollCompensator](#scrollcompensator)
  - [ChunkedHeightIndex](#chunkedheightindex)
  - [FenwickTree](#fenwicktree)
- [Navigation](#navigation)
- [Measurement](#measurement)
- [Dynamic Content](#dynamic-content)
- [Width Changes](#width-changes)
- [Diagnostics](#diagnostics)
- [Performance](#performance)
- [Do's and Don'ts](#dos-and-donts)
- [Testing](#testing)

---

## Why reader_engine?

Most scrollable list solutions estimate scroll extent using `averageItemHeight * itemCount`. This breaks down when items have wildly different heights — a Bible with chapter headings, verses, footnotes, and cross-references will land hundreds of pixels off target when jumping to item #10,000.

**reader_engine** solves this with:

- **Per-item height tracking** via a two-level bucketed index backed by a Fenwick tree
- **Three-tier height convergence** from rough type-based estimate to pixel-perfect measured
- **Automatic scroll compensation** when heights change above the viewport
- **O(log N) jumps** to any item by ID or index
- **Batch mutations** with single-pass compensation for lazy-loading / infinite scroll
- **Zero external dependencies** — pure Dart, Flutter SDK only

---

## Architecture

```
┌──────────────────────────────────────────────────────────┐
│                      ReaderEngine                         │
│     Coordinator: queries, navigation, measurements        │
└─────────────────┬────────────────────────────────────────┘
                  │
       ┌──────────┴──────────┐
       │                     │
┌──────▼───────────┐  ┌─────▼─────────────┐
│  ItemRegistry    │  │ ScrollCompensator  │
│  Items + Heights │  │  Offset correction │
└──────┬───────────┘  └───────────────────┘
       │
┌──────▼───────────────────────────────────┐
│          ChunkedHeightIndex              │
│  Level 2: FenwickTree over bucket totals │
│  Level 1: Bucket array (struct-of-arrays)│
└──────┬───────────────────────────────────┘
       │
┌──────▼───────────────────┐
│   Individual Buckets     │
│  Float64List heights     │ ← hot path, cache-friendly
│  Uint8List tiers         │
│  Float64List confidence  │
│  Float64List widths      │
│  List<Object?> data      │ ← cold path
└──────────────────────────┘
```

**Two-level indexing** is the key design:

1. **Bucket level** — Items are stored in contiguous buckets (default 128 each) using struct-of-arrays layout for cache-friendly access.
2. **Fenwick tree level** — A binary indexed tree over bucket totals provides O(log B_count) prefix sums, where B_count is the number of buckets.

Jumping to item #25,000 in a 31,000-item Bible requires ~7 Fenwick hops + a linear scan of ~128 items within a bucket.

---

## Quick Start

```dart
import 'package:reader_engine/reader_engine.dart';

// 1. Define item types with default heights
final typeConfigs = {
  'chapter': const ItemTypeConfig(
    typeName: 'chapter',
    defaultHeight: 44.0,
    defaultConfidence: 0.9,
    widthSensitivity: WidthSensitivity.invariant,
  ),
  'verse': const ItemTypeConfig(
    typeName: 'verse',
    defaultHeight: 56.0,
    defaultConfidence: 0.3,
    widthSensitivity: WidthSensitivity.dependent,
  ),
};

// 2. Build items
final items = [
  ReaderItem(id: 'ch_1', typeKey: 'chapter', data: 'Genesis 1'),
  ReaderItem(id: 'gen_1_1', typeKey: 'verse', data: 'In the beginning...'),
  ReaderItem(id: 'gen_1_2', typeKey: 'verse', data: 'And the earth was...'),
  // ... 31,000 items
];

// 3. Create the registry and engine
final registry = ItemRegistry.build(
  items: items,
  typeConfigs: typeConfigs,
  initialWidth: 390,
);
final engine = ReaderEngine(registry: registry);
engine.setViewportHeight(800);

// 4. Jump to an item
final result = engine.jumpToId('gen_1_1');
print(result?.pixelOffset);       // Pixel offset to scroll to
print(result?.estimatedError);    // How inaccurate the jump might be

// 5. Report scroll position for visibility tracking
engine.reportScrollOffset(result!.pixelOffset);
print(engine.visibility.firstVisible);  // First visible item index
print(engine.visibility.lastVisible);   // Last visible item index

// 6. Report actual measured height (Tier 3)
final measurement = engine.reportMeasuredHeight(0, 48.0);
// Apply scroll compensation if needed
if (measurement.scrollCompensation != 0) {
  // scrollController.jumpTo(offset + measurement.scrollCompensation);
}
```

---

## Core Concepts

### Items and Type Configs

Every item has three properties:

```dart
const ReaderItem({
  required String id,        // Unique identifier for jump-to-ID
  required String typeKey,   // Maps to an ItemTypeConfig
  required Object? data,     // Arbitrary payload (text, map, etc.)
});
```

Type configs define the default behavior for a category of items:

```dart
const ItemTypeConfig({
  required String typeName,
  required double defaultHeight,       // Tier 1 fallback height
  double defaultConfidence = 0.2,      // How trustworthy the default is (0-1)
  WidthSensitivity widthSensitivity = WidthSensitivity.dependent,
  HeightEstimate Function(dynamic data, double width)? estimator,
  double Function(dynamic data, double width)? proportionalHeightFn,
});
```

### Height Estimation Tiers

Heights converge through three tiers of increasing accuracy:

```
Tier 1: estimate (construction time)
├── Source:      ItemTypeConfig.defaultHeight
├── Confidence:  ItemTypeConfig.defaultConfidence (typically 0.2)
├── Cost:        O(1), no measurement
└── When:        Immediately at build time

Tier 2: premeasured (background)
├── Source:      ItemTypeConfig.estimator(data, width)
├── Confidence:  0.85–0.9 (returned by estimator)
├── Cost:        TextPainter layout (no rendering)
└── When:        Background pass or idle frames

Tier 3: measured (after render)
├── Source:      Actual rendered height from layout
├── Confidence:  1.0 (ground truth)
├── Cost:        Requires item to appear on screen
└── When:        After the widget is laid out
```

The engine works with any mix of tiers simultaneously. Scroll compensation ensures that tier transitions don't cause visual jank.

### Width Sensitivity

When the viewport width changes (device rotation, split view, etc.), different item types behave differently:

| Sensitivity | Behavior | Examples |
|---|---|---|
| `invariant` | Height stays the same | Dividers, icons, fixed-height headers |
| `proportional` | `height = f(width)` | Images with aspect ratios |
| `dependent` | Must be re-estimated | Text blocks that reflow |

```dart
// Invariant: chapter headers are always 44px
const ItemTypeConfig(
  typeName: 'chapter',
  defaultHeight: 44.0,
  widthSensitivity: WidthSensitivity.invariant,
);

// Dependent: verse text reflows on width change
const ItemTypeConfig(
  typeName: 'verse',
  defaultHeight: 56.0,
  widthSensitivity: WidthSensitivity.dependent,
);

// Proportional: image with 16:9 aspect ratio
ItemTypeConfig(
  typeName: 'image',
  defaultHeight: 200.0,
  widthSensitivity: WidthSensitivity.proportional,
  proportionalHeightFn: (data, width) => width * 9 / 16,
);
```

### Scroll Compensation

When a height change occurs **above** the viewport anchor, the scroll offset is adjusted so the user sees no visual shift:

```
Before measurement:           After measurement:
┌────────────────┐            ┌────────────────┐
│ Item A (est 50)│            │ Item A (act 80) │  ← grew by 30px
├────────────────┤            │                 │
│ Item B (est 50)│            ├────────────────┤
├────────────────┤ ← anchor   │ Item B (est 50) │
│ Item C         │            ├────────────────┤  ← anchor (same visual pos)
│ (visible)      │            │ Item C          │
└────────────────┘            │ (visible)       │
                              └────────────────┘

scrollOffset += 30  →  user sees no jank
```

**Rule:** Changes above anchor → compensation. Changes at or below anchor → no compensation.

### Visibility Tracking

After every scroll or layout change, the engine computes which items are in the viewport:

```dart
engine.reportScrollOffset(scrollController.offset);

final vis = engine.visibility;
vis.firstVisible;   // First visible item index (-1 if none)
vis.lastVisible;    // Last visible item index (-1 if none)
vis.anchorIndex;    // First fully visible item (compensation anchor)
vis.scrollOffset;   // Current scroll offset

// Listen for changes
engine.onVisibilityChanged = (state) {
  updateChapterIndicator(state.firstVisible);
};
```

---

## API Reference

### ReaderEngine

The top-level coordinator. Wraps `ItemRegistry` and `ScrollCompensator`.

```dart
ReaderEngine({required ItemRegistry registry})
```

#### Properties

| Property | Type | Description |
|---|---|---|
| `registry` | `ItemRegistry` | The underlying item registry |
| `totalHeight` | `double` | Sum of all item heights |
| `itemCount` | `int` | Number of items |
| `visibility` | `VisibilityState` | Current viewport state |
| `averageConfidence` | `double` | Average height confidence (0.0–1.0) |
| `onVisibilityChanged` | `void Function(VisibilityState)?` | Visibility change callback |

#### Viewport Methods

| Method | Returns | Description |
|---|---|---|
| `setViewportHeight(double)` | `void` | Set viewport height in pixels |
| `reportScrollOffset(double)` | `void` | Report current scroll position |

#### Navigation Methods

| Method | Returns | Description |
|---|---|---|
| `jumpToId(String)` | `JumpResult?` | Jump to item by ID. Returns `null` if not found |
| `jumpToIndex(int)` | `JumpResult` | Jump to item by index |

#### Measurement Methods

| Method | Returns | Description |
|---|---|---|
| `reportMeasuredHeight(int, double)` | `MeasurementResult` | Report Tier 3 height for one item |
| `reportMeasuredHeights(Map<int,double>)` | `double` | Batch report, returns total compensation |
| `itemAt(int)` | `ReaderItem` | Get item at index |

#### Dynamic Content Methods

| Method | Returns | Description |
|---|---|---|
| `insertItem(int, ReaderItem, {double?})` | `double` | Insert one item, returns compensation |
| `removeItem(int)` | `double` | Remove one item, returns compensation |
| `insertItems(int, List, {List?})` | `double` | Batch insert, returns compensation |
| `removeItems(int, int)` | `double` | Batch remove, returns compensation |

#### Width & Diagnostics

| Method | Returns | Description |
|---|---|---|
| `onWidthChanged(double)` | `double` | Handle viewport width change, returns compensation |
| `nextItemsToMeasure({int, double})` | `List<int>` | Indices of low-confidence items |

### ReaderItem

```dart
const ReaderItem({
  required String id,        // Unique identifier for jumpToId()
  required String typeKey,   // Key into typeConfigs map
  required Object? data,     // Arbitrary payload — String, Map, null, etc.
});
```

### ItemTypeConfig

```dart
const ItemTypeConfig({
  required String typeName,
  required double defaultHeight,
  double defaultConfidence = 0.2,
  WidthSensitivity widthSensitivity = WidthSensitivity.dependent,
  HeightEstimate Function(dynamic data, double width)? estimator,
  double Function(dynamic data, double width)? proportionalHeightFn,
});
```

| Parameter | Default | Description |
|---|---|---|
| `typeName` | required | Human-readable name |
| `defaultHeight` | required | Tier 1 fallback height in pixels |
| `defaultConfidence` | `0.2` | Confidence of the default (0.0–1.0) |
| `widthSensitivity` | `dependent` | How height responds to width changes |
| `estimator` | `null` | Tier 2 estimator: `(data, width) → ({height, confidence})` |
| `proportionalHeightFn` | `null` | For `proportional` items: `(data, width) → height` |

### HeightEntry

Internal per-item height state:

```dart
HeightEntry({
  required double height,
  HeightTier tier = HeightTier.estimate,       // estimate, premeasured, measured
  double confidence = 0.2,                      // 0.0 to 1.0
  double? measuredAtWidth,                      // viewport width when measured
});
```

### VisibilityState

```dart
const VisibilityState({
  int firstVisible = -1,     // First visible item index (-1 if none)
  int lastVisible = -1,      // Last visible item index (-1 if none)
  int anchorIndex = 0,       // First fully visible item
  double scrollOffset = 0,   // Current scroll offset
});
```

### JumpResult

```dart
const JumpResult({
  required double pixelOffset,    // Pixel offset to scroll to
  double estimatedError = 0,      // Accumulated height estimation error
});
```

### MeasurementResult

```dart
const MeasurementResult({
  required double scrollCompensation,  // Offset adjustment to apply
});
```

### LoadDirection

```dart
enum LoadDirection {
  before,  // Content before current items (prepend / load older)
  after,   // Content after current items (append / load newer)
}
```

### ItemRegistry

The storage layer. Manages items, heights, and the two-level index. Usually accessed through `ReaderEngine`.

```dart
factory ItemRegistry.build({
  required List<ReaderItem> items,
  required Map<String, ItemTypeConfig> typeConfigs,
  required double initialWidth,
  int bucketSize = 128,
})
```

#### Key Methods

| Method | Complexity | Description |
|---|---|---|
| `indexOfId(id)` | O(1) + O(B) | ID to index lookup |
| `offsetOfIndex(i)` | O(log B_count + B) | Index to pixel offset |
| `locateById(id)` | O(1 + B + log B_count) | ID to index + offset (single scan) |
| `itemIndexAtOffset(px)` | O(log B_count + B) | Pixel offset to item index |
| `visibleRange(scroll, vh)` | O(log B_count + B) | First and last visible item |
| `reportMeasuredHeight(i, h)` | O(log B_count) | Update height, return delta |
| `insert(i, item)` | O(B + log B_count) | Insert single item |
| `removeAt(i)` | O(B + log B_count) | Remove single item |
| `insertAll(i, items)` | O(n) for large batches | Batch insert |
| `removeRange(i, count)` | O(n) for large batches | Batch remove |
| `lowConfidenceItems(...)` | O(n) | Find items needing measurement |
| `averageConfidence` | O(n) | Average confidence across all items |
| `estimatedJumpError(from, to)` | O(range) | Accumulated error estimate |

### ScrollCompensator

Accumulates height deltas above the anchor. Used internally by `ReaderEngine`.

```dart
compensator.setAnchor(firstVisibleIndex);
compensator.reportHeightChange(itemIndex, delta);
final compensation = compensator.consumeCompensation();
```

| Method | Description |
|---|---|
| `setAnchor(int)` | Set the anchor index (first visible item) |
| `reportHeightChange(int, double)` | Report delta at index. Above anchor → accumulated |
| `reportHeightChanges(Map<int,double>)` | Batch report |
| `consumeCompensation()` | Get and reset pending compensation |
| `hasPendingCompensation` | Whether there's unretrieved compensation |
| `reset()` | Full state reset |

Rules:
- Changes **above** anchor → compensation (positive = taller, negative = shorter)
- Changes **at or below** anchor → ignored
- Epsilon threshold `1e-10` prevents floating-point noise

### ChunkedHeightIndex

The two-level data structure. Rarely used directly.

```dart
factory ChunkedHeightIndex.build(
  List<HeightEntry> entries, {
  int targetBucketSize = 128,
  List<Object?>? data,
})
```

Buckets auto-split at `2 * targetBucketSize` and merge below `targetBucketSize / 2`.

Key methods:

| Method | Complexity | Description |
|---|---|---|
| `locateItem(globalIndex)` | O(log B_count) | Get bucket + local index pair |
| `offsetOfItem(globalIndex)` | O(log B_count + B) | Pixel offset of item |
| `itemAtOffset(pixelOffset)` | O(log B_count + B) | Item index at pixel position |
| `visibleRange(scroll, vh)` | O(log B_count + B) | First/last visible items |
| `updateHeight(globalIndex, ...)` | O(log B_count) | Update height, return delta |
| `insert(globalIndex, entry)` | O(B + log B_count) | Insert at index |
| `removeAt(globalIndex)` | O(B + log B_count) | Remove at index |
| `insertAll(globalIndex, entries)` | O(n) for large | Batch insert, rebuilds if > bucketSize |
| `removeRange(start, count)` | O(n) for large | Batch remove, rebuilds if > bucketSize |
| `onWidthChanged(...)` | O(k * log B_count) | Incremental width-change recompute |

### FenwickTree

Binary indexed tree for O(log n) prefix sums over bucket totals:

```dart
final tree = FenwickTree.fromList([10.0, 20.0, 30.0, 40.0]);

tree.prefixSum(2);          // 60.0 (sum of indices 0–2)
tree.rangeSum(1, 3);        // 90.0 (sum of indices 1–3)
tree.findItemAtOffset(35);  // 1 (bucket at pixel offset 35)
tree.update(1, 5.0);        // Add 5.0 to index 1
tree.set(1, 20.0, 25.0);   // Set index 1 from 20.0 to 25.0
tree.totalSum;              // O(1) cached total
```

| Operation | Complexity |
|---|---|
| Build from list | O(n) |
| Prefix sum | O(log n) |
| Point update | O(log n) |
| Reverse lookup (`findItemAtOffset`) | O(log n) using binary lifting |
| Resize | O(n) |

Implementation: `Float64List` for cache-friendly memory, 1-indexed internally, 0-indexed API.

---

## Navigation

### Jump to ID

```dart
final result = engine.jumpToId('verse_42');
if (result != null) {
  scrollController.jumpTo(result.pixelOffset);
  print('Estimated error: ${result.estimatedError}px');
}
```

### Jump to Index

```dart
final result = engine.jumpToIndex(500);
scrollController.jumpTo(result.pixelOffset);
```

### Estimated Error

`estimatedError` sums `(1 - confidence) * height` for items between the current anchor and the target. A high error suggests nearby items should be measured for better accuracy:

```dart
final result = engine.jumpToIndex(500);
if (result.estimatedError > 200) {
  final toMeasure = engine.nextItemsToMeasure(count: 20);
  // Measure these items, then re-jump for a more accurate position
}
```

### Locate by ID (combined lookup)

Use `registry.locateById()` instead of separate `indexOfId()` + `offsetOfIndex()` calls — it finds both in a single bucket scan:

```dart
final loc = engine.registry.locateById('verse_42');
if (loc != null) {
  print('Index: ${loc.index}, Offset: ${loc.offset}');
}
```

---

## Measurement

### Single Item

```dart
final result = engine.reportMeasuredHeight(index, actualHeight);
if (result.scrollCompensation != 0) {
  scrollController.jumpTo(scrollController.offset + result.scrollCompensation);
}
```

### Batch Measurement

More efficient when measuring multiple items at once:

```dart
final compensation = engine.reportMeasuredHeights({
  10: 62.0,
  11: 48.0,
  12: 71.0,
});
if (compensation != 0) {
  scrollController.jumpTo(scrollController.offset + compensation);
}
```

---

## Dynamic Content

### Single Item Operations

```dart
// Insert at index 5
final compensation = engine.insertItem(
  5,
  const ReaderItem(id: 'new', typeKey: 'verse', data: 'New text'),
  estimatedHeight: 60.0, // optional — uses type default if omitted
);

// Remove at index 5
final compensation = engine.removeItem(5);

// Always apply compensation
scrollController.jumpTo(scrollController.offset + compensation);
```

### Batch Operations

For inserting or removing multiple contiguous items — more efficient than looping single operations:

```dart
// Prepend 10 items (insert at index 0)
final items = List.generate(
  10,
  (i) => ReaderItem(id: 'prepend_$i', typeKey: 'verse', data: null),
);
final compensation = engine.insertItems(0, items);

// Append 10 items (insert at end)
engine.insertItems(engine.itemCount, items);

// Remove 5 items starting at index 20
final compensation = engine.removeItems(20, 5);

// With custom estimated heights
engine.insertItems(0, items, estimatedHeights: [60.0, 55.0, null, 70.0, ...]);
// null entries use the type default
```

**How batch compensation works:** All inserted items are contiguous at `index`. The total height of the batch is reported as a single `reportHeightChange(index, totalHeight)`. If `index < anchor`, the full batch contributes to compensation. If `index >= anchor`, nothing does. This is equivalent to N individual calls but with a single Fenwick update.

**Edge cases:**
- `insertItems(index, [])` → returns `0.0`, no-op
- `removeItems(index, 0)` → returns `0.0`, no-op

---

## Width Changes

When the viewport width changes (device rotation, split view):

```dart
final compensation = engine.onWidthChanged(newWidth);
scrollController.jumpTo(scrollController.offset + compensation);
```

The engine:
1. Saves the anchor item's current offset
2. Recomputes heights based on `WidthSensitivity`:
   - **`invariant`** items: untouched
   - **`proportional`** items: recalculated via `proportionalHeightFn`
   - **`dependent`** items: reset to Tier 1 estimate (need re-measurement)
3. Prioritizes items in the current viewport range
4. Returns compensation to keep the anchor visually pinned

---

## Diagnostics

```dart
// Average measurement confidence across all items
// 0.0 = all rough estimates, 1.0 = all measured
print(engine.averageConfidence);

// Find items that need measurement
final toMeasure = engine.nextItemsToMeasure(
  count: 20,          // max items to return
  threshold: 0.5,     // only items below this confidence
);
print('Items needing measurement: ${toMeasure.length}');
```

---

## Performance

### Complexity Table

| Operation | Complexity | Notes |
|---|---|---|
| Build (n items) | O(n) | Single pass, bucket allocation |
| Jump to ID | O(1 + B + log B_count) | Map + bucket scan + Fenwick |
| Jump to index | O(B + log B_count) | Fenwick descent + bucket scan |
| Height lookup | O(B + log B_count) | O(1) with `ItemLocation` hint |
| Report measurement | O(log B_count) | Fenwick point update |
| Single insert/remove | O(B + log B_count) | Bucket shift + Fenwick update |
| Batch insert (k items) | O(n) if k > B, else O(k + B) | Full rebuild for large batches |
| Visible range | O(B + log B_count) | Two Fenwick lookups |
| Width change | O(k * log B_count) | k = items that changed |
| Prefix sum | O(log B_count) | Fenwick tree |

Where **B** = bucket size (default 128) and **B_count** = number of buckets.

### Benchmarks

Real hardware benchmarks for a Bible-sized dataset:

| Operation | 31K items | 100K items | 500K items |
|---|---|---|---|
| Build | 1.0 ms | 3.5 ms | 12 ms |
| Jump to item | 0.3 us | 0.3 us | 0.5 us |
| Reverse lookup | 0.3 us | 0.3 us | 0.5 us |
| Height update | 0.2 us | 0.2 us | — |
| Insert | 1.9 us | — | — |
| Delete | 1.5 us | — | — |

A Flutter frame is 16,000 us. Every operation is **< 0.003% of a frame budget**.

### Memory Layout

Buckets use struct-of-arrays for cache efficiency:

```
Hot path (every scroll):       Float64List heights    →  8 bytes/item
Warm path (on measurement):    Uint8List tiers         →  1 byte/item
                               Float64List confidence  →  8 bytes/item
                               Float64List widths      →  8 bytes/item
Cold path (data queries):      List<Object?> data      →  pointer/item
```

For a 31,000-item Bible at bucket size 128:
- ~242 buckets
- Fenwick tree: 242 doubles = **1.9 KB**
- Per-item hot storage: 31K * 8 bytes = **248 KB**
- Total overhead: **~1 MB** (including all metadata)

---

## Do's and Don'ts

### Do

| Practice | Why |
|---|---|
| Define accurate `defaultHeight` values | Closer Tier 1 estimates = less jank on first jumps |
| Provide `estimator` for text-heavy items | Tier 2 (0.85–0.9 confidence) dramatically reduces jump error |
| Apply scroll compensation immediately | Every mutation method returns compensation — apply it now |
| Use batch operations for multiple items | `insertItems()`/`removeItems()` are more efficient than single-item loops |
| Set `invariant` for fixed-height items | Prevents unnecessary recomputation on width change |
| Use `locateById()` over `indexOfId()` + `offsetOfIndex()` | Single bucket scan vs. two separate lookups |
| Call `setViewportHeight()` before jumping | Visibility tracking depends on knowing the viewport size |
| Report scroll offset on every scroll event | The engine needs this for correct visibility + compensation |
| Set different `defaultConfidence` per type | Headers (0.9) are more predictable than verse text (0.3) |

### Don't

| Anti-pattern | Why |
|---|---|
| Use bucket sizes below 32 or above 512 | Below 32 hurts Fenwick efficiency; above 512 hurts bucket scans |
| Skip applying compensation | Viewport will visually jump when items are inserted/removed/measured |
| Jump before calling `setViewportHeight()` | Visibility won't be tracked, compensation won't work |
| Pass estimated heights to `reportMeasuredHeight()` | That method is for Tier 3 (actual render) only. Use `estimator` for Tier 2 |
| Assume `jumpToId()` returns non-null | Returns `null` if the ID doesn't exist in the registry |
| Mutate the registry directly (bypass engine) | Engine won't know about the change; compensation and visibility will be stale |
| Call `reportMeasuredHeight()` with the same value | Wastes a Fenwick update. Check if height actually changed first |
| Build multiple engines for the same registry | They'll have separate compensators and visibility state — results will conflict |

---

## Testing

Run the full suite:

```bash
flutter test packages/reader_engine/
```

### Test Coverage: 91 Tests

| Group | Count | What's Tested |
|---|---|---|
| FenwickTree | 6 | Prefix sums, point updates, reverse lookup, resize, edge cases |
| ChunkedHeightIndex — construction | 5 | Basic, empty, single item, bucket count, total height |
| ChunkedHeightIndex — queries | 4 | Offset lookup, reverse lookup, visible range, height entry |
| ChunkedHeightIndex — mutations | 5 | Insert, remove, update, batch insert, batch remove |
| ChunkedHeightIndex — splits & merges | 3 | Auto-split, auto-merge, structural integrity |
| ChunkedHeightIndex — width changes | 3 | Invariant, dependent, proportional items |
| ChunkedHeightIndex — iteration | 5 | forEach variants, data consistency |
| ScrollCompensator | 7 | Above/below/at anchor, batch, reset, epsilon |
| ItemRegistry | 20 | Build, queries, mutations, ID lookup, width changes |
| ReaderEngine — jump | 4 | By ID, by index, nonexistent, error estimation |
| ReaderEngine — measurement | 3 | Above viewport, below viewport, batch |
| ReaderEngine — dynamic content | 3 | Insert above/below, remove above |
| ReaderEngine — visibility | 3 | At offset 0, after scroll, callback |
| ReaderEngine — diagnostics | 3 | Item count, total height, low-confidence items |
| ReaderEngine — full round trip | 2 | Build → jump → measure → jump; accuracy improvement |
| ReaderEngine — batch mutations | 8 | Insert/remove above/below, compensation, no-ops, height consistency |

---

## License

Apache 2.0. See [LICENSE](LICENSE) for details.
