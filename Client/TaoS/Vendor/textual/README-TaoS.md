# Textual, vendored

A copy of [Textual](https://github.com/gonzalezreal/textual) 0.5.0 (`01b51875a5406eefc95f52a058cb059e7bc94dc4`,
MIT, see `LICENSE`) without its tests, examples and test-only dependency. Both Apple apps draw messages with it.

It is a copy because upstream crashes on some messages, and any contact can send one. Our changes, each marked `TaoS:`:

- `Internal/TextFragment/TextBuilder.swift`: a paragraph's runs are joined as a balanced tree. Upstream folds them
  left to right and SwiftUI resolves the result recursively, so about 300 lines overflowed the iPhone's 1 MB
  main-thread stack.
- `Internal/StructuredText/BlockContent.swift`: quotes and lists nest 24 blocks deep at most.

When a release of Textual has both, go back to the package.
