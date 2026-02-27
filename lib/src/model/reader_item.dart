/// A single content item in the reader.
///
/// Framework-agnostic — carries the data needed to identify, classify,
/// and render an item, but contains no widget or UI logic.
class ReaderItem {
  /// Unique identifier for this item (used for jump-to-ID lookups).
  final String id;

  /// Key into the [ItemTypeConfig] map, determines how this item
  /// is estimated, classified, and rendered.
  final String typeKey;

  /// Arbitrary payload. Interpreted by the type's estimator and
  /// the widget builder. Can be a String, Map, custom class, etc.
  final dynamic data;

  const ReaderItem({
    required this.id,
    required this.typeKey,
    required this.data,
  });

  @override
  String toString() => 'ReaderItem($id, $typeKey)';
}
