## Project Stage: Prototype - *Exploring structure, algorithms, and implementation. Everything is subject to change.*

## Motivation

The standard Zig parser is no slouch,  
but it’s a full-document parser — reprocessing the entire document from scratch for every edit.

This becomes inefficient for frequent small edits, which this project aims to address through targeted optimizations.

## Goals

NOTE: **Uplift numbers** are based on small edits. Performance may vary for large-scale changes.

- [x] G1: Reuse tokens

    Achieves ~50% uplift (relatively flat latency regardless of edit location)

- [x] G2: Reuse root declarations (part 1)

    Reuse root declarations before the edit point, with performance gains increasing toward document end.
    Achieves G1 + 0–45% uplift

- [ ] G3: Reuse root declarations (part 2)

    Reuse as many root declarations as possible.
    Increased complexity (calculations/viability checks, 2 extra allocations, replace nodes range, shift indices) may lower G2’s uplift but provides a more consistent ~30–45% uplift over G1 across all edit locations

- [ ] G4: Parse only affected nodes

    High complexity. Aims to ensure flat latency across all edit locations for a G1 + 40% total uplift. 

- [x] Specialized AstCheck component

    - Early Exit Support: Checks a thread-safe flag, `change_pending: *std.atomic.Value(bool)`,     
      early in `generate()` and in the `container_decl.ast.members` loop in `structDeclInner()`    

    - -= IMPORTANT =- Given that `AstCheck.generate()` may return early,   
        **The `.instructions` field of the AstCheck result should always be treated as *undefined***

    Given that AstCheck shouldn't be called when ast.errors.len != 0, the cases that benefit are:  
    
    - rapidly inserting new lines
    - modifying existing identifiers, ie edits that don't introduce parse errors
    - distant third: ast-check errors past the 50% mark of a large document

## Measurements

<details>
<summary>Chained-edit benchmarks: std → f1a91c77 → 65a4b01b</summary>

The documents are Zig's own large files: `Sema.zig` (1.5 MB, 276K tokens)
and `codegen/x86_64/CodeGen.zig` (11 MB, 2.79M tokens). Each iteration
applies one batch of edits and times a single `update()`; the tables show
per-update latency. Columns run left to right as the progression: `std` —
`std.zig.Ast.parse` on the edited buffer (baseline); `f1a91c77` — the
single-range API, driven the way a client drives it (splice the batch into
the byte buffer, pass the spanning `lo`/`hi` in one `update()`); `65a4b01b`
— the batch API. Ratio is `65a4b01b ÷ f1a91c77`.

Scenarios: `insert_*` add one line (top / mid / bottom / EOF); `rename*`
rename N identifiers, same length, spread across the document; `imports100`
rename `@import` string contents; `fields100` rename dot-accessed field
names; `clean2` two disjoint length-changing renames; `overlap2` two
ranges straddling a seam; `whole` replace the entire document with
identical bytes. Performance governor, stage3 Zig ReleaseFast, 3
alternating passes per engine, median of the three medians; pass-to-pass
spread ≤ 3%.

**Sema.zig** (µs, median):

| scenario | std | f1a91c77 | 65a4b01b | ratio |
|---|---:|---:|---:|---:|
| insert_top | 5788 | 2483 | 2477 | 1.00 |
| insert_mid | 5861 | 1121 | 1116 | 1.00 |
| insert_bottom | 5919 | 61 | 55 | 0.90 |
| rename10 | 3847 | 3570 | 628 | 0.18 |
| rename100 | 4610 | 4697 | 574 | 0.12 |
| rename1000 | 12795 | 12991 | 1602 | 0.12 |
| imports100 | 3691 | 3634 | 463 | 0.13 |
| fields100 | 4416 | 4448 | 558 | 0.13 |
| clean2 † | 3698 | 75 | 458 | 6.11 |
| overlap2 † | 3675 | 95 | 161 | 1.69 |
| whole | 3691 | 3786 | 3596 | 0.95 |
| **total** | **15.75 s** | **7.20 s** | **2.93 s** | **0.41** |

**CodeGen.zig** (µs, median):

| scenario | std | f1a91c77 | 65a4b01b | ratio |
|---|---:|---:|---:|---:|
| insert_mid | 31248 | 10116 | 10129 | 1.00 |
| insert_eof | 30973 | 9655 | 9722 | 1.01 |
| rename100 | 31354 | 29695 | 5024 | 0.17 |
| imports100 † | 23601 | 2661 | 4857 | 1.83 |
| fields100 | 27626 | 25718 | 4996 | 0.19 |
| whole | 21083 | 19605 | 17820 | 0.91 |
| **total** | **19.68 s** | **10.33 s** | **5.17 s** | **0.50** |

† By design: with few or clustered edits, one merged-span update is cheaper
than the batch engine's per-line retok windows plus node reparse. Even on
those rows `65a4b01b` beats std by 5–23×. Against std the totals are 0.19×
(Sema) and 0.26× (CodeGen).

</details>

## Try It Out

Take [a tailored version of ZLS](https://github.com/llogick/zls/tree/zls-016-dev-faster-doc-edits) for a spin and discover if it enhances your editing experience    

**Keep in Mind:**  
Half (50%) of a small number, is an even smaller number — for tiny files or on capable hardware, the speed-up might be imperceptible.  

**Suggested Test Files:**
- Your own project files / files you are familiar with
- https://github.com/ziglang/zig/blob/master/src/Sema.zig
- https://github.com/ziglang/zig/blob/master/src/codegen/x86_64/CodeGen.zig     
    (will stress test your editor as well)


## License

This project is licensed under the [MIT License](LICENSE).

It includes large portions of code from **Zig**, which is also released under the [MIT License](LICENSE-ZIG).
