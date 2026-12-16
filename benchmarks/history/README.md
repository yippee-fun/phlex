# Phlex then and now

Benchmarks Phlex as it was when Chris Seaton added the first benchmark (`bench/nav.rb`, 54473be, 25 July 2022) against Phlex 3.0.0.

The same seven scenarios are written twice, in `first.rb` (Phlex::Component, `template`, positional text) and `v3.rb` (Phlex::HTML, `view_template`, block text). They render the same HTML, apart from `<meta />` vs `<meta>` and the first version also escaping `&` in attribute values. `compare.rb` checks this on every run.

- Nav: the original `bench/nav.rb` component.
- Page: the page from the first `bench.rb` (29 July 2022), a 53 KB layout with a big table.
- Catalogue: a layout with 50 product card components and escaped data.
- UserTable: a 100-row table from data with escaped text and interpolated attributes.
- Article: long escaped paragraphs.
- Form: 30 fields with many attributes on void elements.
- Deep: components nested ten deep with content blocks.

3.0.0 runs in three modes: runtime (`compile false`), compiled (the default) and compiled with the C extension.

```sh
benchmarks/history/bench.sh [seconds per scenario, default 5]
```

Use Ruby 4.0+ built with YJIT. The script makes temporary worktrees of both versions, builds the C extension, runs each mode in its own process with and without YJIT, and writes `results.json` and `results.md` here.
