# Changelog

## 1.0.0+1

* Initial release.
* Fenwick tree-backed two-level height index with O(log N) prefix sums and reverse lookups.
* Three-tier height estimation: type defaults, TextPainter pre-measurement, and ground-truth layout.
* Scroll compensation to prevent visual jank during height convergence.
* Width sensitivity classification (invariant, proportional, dependent) for responsive resize.
* Batch insert/remove with automatic bucket splitting and merging.
