//! Abstract Syntax Tree for Zig source code.
//! For Zig syntax, the root node is at nodes[0] and contains the list of
//! sub-nodes.
//! For Zon syntax, the root node is at nodes[0] and contains lhs as the node
//! index of the main expression.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const mem = std.mem;
const Token = tknzr.Token;
const Ast = @This();
const Allocator = std.mem.Allocator;
const Parse = @import("Parse.zig");
const Writer = std.Io.Writer;
pub const tknzr = @import("tokenizer.zig");
const Tokenizer = tknzr.Tokenizer;

/// Allocator for everything the tree owns; the baseline parser took this as
/// a parameter, here the tree keeps it so update() can rebuild in place.
gpa: Allocator,

/// Source bytes with the trailing NUL sentinel; edits land here (update()
/// requires the sentinel to be kept).
bytes: std.ArrayList(u8) = .empty,

/// Convenience mapping into 'bytes'. ReadOnly
source: [:0]const u8,

tokens: TokenList.Slice,
nodes: NodeList.Slice,
/// Owned extra-data list. Lives on the tree rather than the parser so
/// incremental updates can append to it across edits; `extra_data` below is
/// its published read view, re-derived only when this list is swapped out
/// wholesale — never read while the parser is appending.
xtra_data: std.ArrayList(u32),
extra_data: []u32,
/// What to parse: .zig or .zon (the baseline's `Mode`).
kind: Kind = .zig,
/// How to parse: .standard tracks nothing; .extended records per-root-decl
/// checkpoints in root_decl_states for update() to reuse.
mode: Mode = .standard,
/// Parse checkpoints for root declarations, in source order; accumulated
/// only in .extended mode.
root_decl_states: Parse.InternalStates,

errors: []const Error,

pub const ByteOffset = u32;

pub const TokenInfo = struct {
    tag: Token.Tag,
    start: ByteOffset,
};

pub const TokenList = std.MultiArrayList(TokenInfo);
pub const NodeList = std.MultiArrayList(Node);

/// One replacement in an `update()` batch. `lo`/`hi` name the replaced range
/// in the document state produced by the preceding ranges of the same batch
/// (LSP `didChange` semantics: the first range uses pre-edit coordinates,
/// each later range the state after its predecessor was applied); `text`
/// replaces it. The engine splices the bytes itself, so the batch and the
/// buffer can never disagree.
pub const EditRange = struct {
    lo: ByteOffset,
    hi: ByteOffset,
    text: []const u8,
};

/// A resolved EditRange expressed in both frames the engine needs:
/// `old_lo`/`old_hi` in pre-edit coordinates (for removing old tokens),
/// `new_lo`/`new_hi` as the replacement text's position in the final buffer
/// (for retokenization), plus the signed length change.
const ResolvedRange = struct {
    old_lo: ByteOffset,
    old_hi: ByteOffset,
    new_lo: ByteOffset,
    new_hi: ByteOffset,
    new_len: ByteOffset,
    delta: i64,
};

/// A range's effective span after splicing clamping, in the buffer state its
/// range was applied to. Recorded by spliceRanges for resolveRanges' frame
/// math; `lo` is also where the range's replacement text starts in that state.
const Eff = struct {
    lo: ByteOffset,
    hi: ByteOffset,
};

/// How a batch is represented in the token surgery.
const BatchMode = enum {
    /// Pre-edit spans pairwise disjoint (touching endpoints included):
    /// per-region line windows, tokens outside them kept and shifted.
    precise,
    /// Spans overlap in the pre-edit frame (a range straddling text an
    /// earlier range inserted, or the seam of an earlier deletion): legal
    /// under sequential semantics, but no per-region window exists - one
    /// retok window from the first affected line to eof represents it. The
    /// final bytes are the sequential splice's result, so retokenizing them
    /// is correct however the edits interleaved.
    wide,
    /// A range points inside text an earlier range inserted: no unique
    /// pre-edit position - full rebuild.
    rebuild,
};

fn classifyRanges(resolved: []const ResolvedRange, ambiguous: bool) BatchMode {
    if (ambiguous) return .rebuild;
    for (resolved, 0..) |a, i| {
        for (resolved[0..i]) |b| {
            // Strict inequalities: touching endpoints are disjoint.
            if (a.old_lo < b.old_hi and b.old_lo < a.old_hi) return .wide;
        }
    }
    return .precise;
}

/// Whether two ranges' effective spans overlap, normalizing inverted
/// ranges (which degrade to insertions at `lo`) to their bounds. Touching
/// endpoints count as disjoint, matching classifyRanges. The ranges carry
/// their own application frames, so this approximates the resolved
/// classifier's overlap test; a misfire only changes the mechanism
/// (sequential single-range updates compose to the same result), never
/// the outcome.
fn spansOverlap(a: EditRange, b: EditRange) bool {
    const a_lo = @min(a.lo, a.hi);
    const a_hi = @max(a.lo, a.hi);
    const b_lo = @min(b.lo, b.hi);
    const b_hi = @max(b.lo, b.hi);
    return a_lo < b_hi and b_lo < a_hi;
}

/// Index into `tokens`.
pub const TokenIndex = u32;

/// Index into `tokens`, or null.
pub const OptionalTokenIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn unwrap(oti: OptionalTokenIndex) ?TokenIndex {
        return if (oti == .none) null else @backingInt(oti);
    }

    pub fn fromToken(ti: TokenIndex) OptionalTokenIndex {
        return @fromBackingInt(@intCast(ti));
    }

    pub fn fromOptional(oti: ?TokenIndex) OptionalTokenIndex {
        return if (oti) |ti| @fromBackingInt(@intCast(ti)) else .none;
    }
};

/// A relative token index.
pub const TokenOffset = enum(i32) {
    zero = 0,
    _,

    pub fn init(base: TokenIndex, destination: TokenIndex) TokenOffset {
        const base_i64: i64 = base;
        const destination_i64: i64 = destination;
        return @fromBackingInt(@intCast(destination_i64 - base_i64));
    }

    pub fn toOptional(to: TokenOffset) OptionalTokenOffset {
        const result: OptionalTokenOffset = @fromBackingInt(@intCast(@backingInt(to)));
        assert(result != .none);
        return result;
    }

    pub fn toAbsolute(offset: TokenOffset, base: TokenIndex) TokenIndex {
        return @intCast(@as(i64, base) + @backingInt(offset));
    }
};

/// A relative token index, or null.
pub const OptionalTokenOffset = enum(i32) {
    none = std.math.maxInt(i32),
    _,

    pub fn unwrap(oto: OptionalTokenOffset) ?TokenOffset {
        return if (oto == .none) null else @fromBackingInt(@intCast(@backingInt(oto)));
    }
};

pub fn tokenTag(tree: *const Ast, token_index: TokenIndex) Token.Tag {
    return tree.tokens.items(.tag)[token_index];
}

pub fn tokenStart(tree: *const Ast, token_index: TokenIndex) ByteOffset {
    return tree.tokens.items(.start)[token_index];
}

pub fn nodeTag(tree: *const Ast, node: Node.Index) Node.Tag {
    return tree.nodes.items(.tag)[@backingInt(node)];
}

pub fn nodeMainToken(tree: *const Ast, node: Node.Index) TokenIndex {
    return tree.nodes.items(.main_token)[@backingInt(node)];
}

pub fn nodeData(tree: *const Ast, node: Node.Index) Node.Data {
    return tree.nodes.items(.data)[@backingInt(node)];
}

pub fn isTokenPrecededByTags(
    tree: *const Ast,
    ti: TokenIndex,
    expected_token_tags: []const Token.Tag,
) bool {
    return std.mem.endsWith(
        Token.Tag,
        tree.tokens.items(.tag)[0..ti],
        expected_token_tags,
    );
}

pub const Location = struct {
    line: usize,
    column: usize,
    line_start: usize,
    line_end: usize,
};

pub const Span = struct {
    start: u32,
    end: u32,
    main: u32,
};

/// IMPORTANT: Result is invalidated by every .update()
pub fn toStdAst(self: *Ast) std.zig.Ast {
    if ((@backingInt(@as(std.zig.Ast.TokenList.Field, .tag)) != @backingInt(@as(TokenList.Field, .tag))) or
        (@backingInt(@as(std.zig.Ast.TokenList.Field, .start)) != @backingInt(@as(TokenList.Field, .start))))
        @compileError(
            \\Fatal: Field indexes mismatch for TokenList.
            \\TODO: Implement runtime assignment of the correct indices.
        );
    return .{
        .source = self.source,
        .mode = self.kind,
        .tokens = .{
            .ptrs = self.tokens.ptrs[0..2].*,
            .len = self.tokens.len,
            .capacity = self.tokens.capacity,
            .pointer_stability = .{},
        },
        .nodes = .{
            .ptrs = self.nodes.ptrs,
            .len = self.nodes.len,
            .capacity = self.nodes.capacity,
            .pointer_stability = .{},
        },
        .extra_data = self.xtra_data.items[0..],
        .errors = @ptrCast(self.errors),
    };
}

/// Frees the node-side data update() rebuilds: nodes, extra data, errors,
/// and root-decl states. Tokens and source bytes survive.
fn deinitNodesAndRelatedData(ast: *Ast) void {
    const gpa = ast.gpa;
    // Every deinit here leaves its container undefined, so each field is
    // reset to empty: the tree must stay destroyable after any failure
    // path (e.g. an OOM later in update()), not just after destroy().
    ast.nodes.deinit(gpa);
    ast.nodes = .empty;
    ast.xtra_data.deinit(gpa);
    ast.xtra_data = .empty;
    gpa.free(ast.errors);
    ast.errors = &.{};
    ast.extra_data = &.{}; // borrows xtra_data's buffer; must not outlive it
    ast.root_decl_states.deinit(gpa);
    ast.root_decl_states = .empty;
}

/// Frees everything except the source bytes — the state an in-progress
/// update() preserves across edits.
fn deinitAllButSourceBytes(ast: *Ast) void {
    const gpa = ast.gpa;
    ast.tokens.deinit(gpa);
    ast.tokens = .empty; // Slice.deinit leaves undefined; keep destroy() safe
    ast.deinitNodesAndRelatedData();
}

/// Full teardown, including the source bytes; the tree is unusable after.
pub fn destroy(ast: *Ast) void {
    const gpa = ast.gpa;
    ast.deinitAllButSourceBytes();
    ast.bytes.deinit(gpa);
    ast.* = undefined;
}

/// What to parse: .zig or .zon. The baseline's `Ast.Mode`, renamed because
/// `Mode` below occupies that name on a second axis.
pub const Kind = std.zig.Ast.Mode; // enum { zig, zon };
/// How to parse: .standard is stateless; .extended records per-root-decl
/// checkpoints so update() can reuse them.
pub const Mode = enum { standard, extended };

/// Result shall be freed with .deinit(), takes ownership of the slice
pub fn createFromBytesSlice(gpa: Allocator, source: [:0]const u8, kind: Kind, mode: Mode) Allocator.Error!Ast {
    var bytes: std.ArrayList(u8) = try .initCapacity(gpa, source.len + 1);
    errdefer bytes.deinit(gpa);

    bytes.appendSliceAssumeCapacity(source);
    bytes.items.len += 1;
    bytes.items[bytes.items.len - 1] = 0x00;

    defer gpa.free(source);
    return createFromBytesArray(gpa, bytes, kind, mode);
}

/// Result shall be freed with .deinit(), takes ownership of the array
pub fn createFromBytesArray(gpa: Allocator, bytes: std.ArrayList(u8), kind: Kind, mode: Mode) Allocator.Error!Ast {
    var tokens: TokenList = .empty;
    defer tokens.deinit(gpa);

    std.debug.assert(bytes.items[bytes.items.len - 1] == 0x00);

    const source = bytes.items[0 .. bytes.items.len - 1 :0];

    // Empirically, the zig std lib has an 8:1 ratio of source bytes to token count.
    const estimated_token_count = source.len / 8;
    try tokens.ensureTotalCapacity(gpa, estimated_token_count);

    var tokenizer = Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(gpa, .{
            .tag = token.tag,
            .start = @intCast(token.loc.start),
        });
        if (token.tag == .eof) break;
    }

    var parser: Parse = .{
        .gpa = gpa,
        .mode = mode,
        .source = source,
        .tokens = tokens.slice(),
        .errors = .empty,
        .nodes = .empty,
        .extra_data = .empty,
        .scratch = .empty,
        .root_decl_states = .empty,
        .tok_i = 0,
    };

    errdefer parser.root_decl_states.deinit(gpa);
    errdefer parser.extra_data.deinit(gpa); // success moves it into the tree; on failure we own it

    defer parser.errors.deinit(gpa);
    defer parser.nodes.deinit(gpa);
    defer parser.scratch.deinit(gpa);

    // Empirically, Zig source code has a 2:1 ratio of tokens to AST nodes.
    // Make sure at least 1 so we can use appendAssumeCapacity on the root node below.
    const estimated_node_count = (tokens.len + 2) / 2;
    try parser.nodes.ensureTotalCapacity(gpa, estimated_node_count);

    switch (kind) {
        .zig => try parser.parseRoot(),
        .zon => try parser.parseZon(),
    }
    const errors = try parser.errors.toOwnedSlice(gpa);
    errdefer gpa.free(errors);

    const ast: Ast = .{
        .gpa = gpa,
        .bytes = bytes,
        .source = source,
        .kind = kind,
        .mode = mode,
        .tokens = tokens.toOwnedSlice(),
        .nodes = parser.nodes.toOwnedSlice(),
        .xtra_data = parser.extra_data,
        .extra_data = parser.extra_data.items[0..],
        .errors = errors,
        .root_decl_states = parser.root_decl_states,
    };

    return ast;
}

/// Token covering source_index: the last token whose start is <=
/// source_index (a position between two tokens resolves to the one before).
/// Binary-searches down to a small window, then walks back linearly.
pub fn sourceIndexToTokenIndex(tree: *Ast, source_index: usize) Ast.TokenIndex {
    const tokens_start = tree.tokens.items(.start);

    // at which point to stop dividing and just iterate
    // good results w/ 256 as well, anything lower/higher and the cost of
    // dividing overruns the cost of iterating and vice versa
    const threshold = 336;

    var upper_index: Ast.TokenIndex = @intCast(tokens_start.len - 1); // The Ast always has a .eof token
    var lower_index: Ast.TokenIndex = 0;
    while (upper_index - lower_index > threshold) {
        const mid = lower_index + (upper_index - lower_index) / 2;
        if (tokens_start[mid] < source_index) {
            lower_index = mid;
        } else {
            upper_index = mid;
        }
    }

    while (upper_index > 0) : (upper_index -= 1) {
        const token_start = tokens_start[upper_index];
        if (token_start > source_index) continue; // checking for equality here is suboptimal
        // Handle source_index being > than the last possible token_start (max_token_start < source_index < tree.source.len)
        if (upper_index == tokens_start.len - 1) break;
        // Check if source_index is within current token
        // (`token_start - 1` to include it's loc.start source_index and avoid the equality part of the check)
        const is_within_current_token = (source_index > (token_start - 1)) and (source_index < tokens_start[upper_index + 1]);
        if (!is_within_current_token) upper_index += 1; // gone 1 past
        break;
    }

    std.debug.assert(upper_index < tree.tokens.len);
    return upper_index;
}

/// Splices the batch into `bytes` in array order - each range's `lo`/`hi` in
/// the document state produced by the preceding ranges - so the buffer and
/// the batch agree by construction. Clamped to the content length (the NUL
/// sentinel is never replaced); an inverted range degrades to an insertion
/// at `lo`. Records each range's effective span for resolveRanges.
fn spliceRanges(
    ast: *Ast,
    ranges: []const EditRange,
    out: *std.ArrayList(Eff),
) Allocator.Error!void {
    if (ranges.len > 1) {
        // n sequential replaceRange calls each memmove the buffer tail; the
        // single pass builds the same buffer with one copy per untouched
        // gap. A single range keeps the in-place call, which needs no second
        // buffer when the allocation has slack.
        if (try spliceSinglePass(ast, ranges, out)) return;
    }
    for (ranges) |r| {
        const content_end: ByteOffset = @intCast(ast.bytes.items.len - 1);
        const lo = @min(r.lo, content_end);
        const hi = @max(@min(r.hi, content_end), lo);
        try ast.bytes.replaceRange(ast.gpa, lo, hi - lo, r.text);
        try out.append(ast.gpa, .{ .lo = lo, .hi = hi });
    }
}

/// Builds the batch-applied buffer in one forward pass. The built prefix
/// followed by the not-yet-copied original suffix is exactly the document
/// state the next range's `lo`/`hi` refer to, so each range copies the
/// untouched gap, appends its text, and advances `src`. A range landing
/// inside the built prefix (earlier inserted text, or a region an earlier
/// range already passed) has no frame in this model: the caller splices
/// sequentially instead, which is the defining semantics. On
/// success `ast.bytes` is replaced; the final tail copy carries the NUL
/// sentinel over (every range stops at the content end, so `src` never
/// passes it).
fn spliceSinglePass(
    ast: *Ast,
    ranges: []const EditRange,
    out: *std.ArrayList(Eff),
) Allocator.Error!bool {
    // Dry run of the copy loop before allocating: a batch with a range
    // inside the dry_built prefix can never be represented in one pass, and
    // building the buffer only to drop it would pay a full-document copy
    // on every update. The scan mirrors the loop below (same clamps, same
    // `src` advance), so the in-loop seam check stays a backstop, not the
    // primary guard.
    var dry_built: usize = 0; // dry run: buffer size the build pass would reach
    var src: usize = 0; // next original byte not yet copied (both passes)
    for (ranges) |r| {
        const content_end: ByteOffset = @intCast(dry_built + (ast.bytes.items.len - src) - 1);
        const lo = @min(r.lo, content_end);
        const hi = @max(@min(r.hi, content_end), lo);
        if (lo < dry_built) return false;
        const seg: usize = src + (lo - dry_built);
        dry_built = seg + r.text.len;
        src = seg + (hi - lo);
    }
    src = 0; // the build pass restarts from the original buffer

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(ast.gpa);
    // Upper bound on the final size: the original buffer (content plus
    // sentinel) plus every inserted text; deletions only shrink it.
    var cap: usize = ast.bytes.items.len;
    for (ranges) |r| cap += r.text.len;
    try buf.ensureTotalCapacity(ast.gpa, cap);

    for (ranges) |r| {
        const built = buf.items.len;
        const content_end: ByteOffset = @intCast(built + (ast.bytes.items.len - src) - 1);
        const lo = @min(r.lo, content_end);
        const hi = @max(@min(r.hi, content_end), lo);
        if (lo < built) {
            buf.deinit(ast.gpa);
            out.shrinkRetainingCapacity(0); // the sequential fallback re-adds every entry
            return false;
        }
        const seg: usize = src + (lo - built);
        buf.appendSliceAssumeCapacity(ast.bytes.items[src..seg]);
        buf.appendSliceAssumeCapacity(r.text);
        try out.append(ast.gpa, .{ .lo = lo, .hi = hi });
        src = seg + (hi - lo);
    }
    buf.appendSliceAssumeCapacity(ast.bytes.items[src..]);

    // Secure the new buffer before releasing the old one, so nothing reads
    // a dangling `bytes` between the two (same order as assembleTokens).
    var old_bytes = ast.*.bytes;
    ast.*.bytes = buf;
    old_bytes.deinit(ast.gpa);
    return true;
}

/// Expresses each range in pre-edit coordinates by undoing the preceding
/// ranges in reverse application order: a position at or past a committed
/// range's inserted text shifts back by that range's delta; a position
/// inside the inserted text has no unique pre-edit position and sets
/// `ambiguous` (the batch then takes the rebuild path). Pure with respect to
/// the tree and the buffer: nothing is mutated on any exit.
fn resolveRanges(
    ast: *const Ast,
    ranges: []const EditRange,
    eff: []const Eff,
    out: *std.ArrayList(ResolvedRange),
    ambiguous: *bool,
) Allocator.Error!void {
    for (ranges, eff) |r, e| {
        var lo: i64 = e.lo;
        var hi: i64 = e.hi;
        var j = out.items.len;
        while (j > 0) {
            j -= 1;
            const text_lo: i64 = eff[j].lo;
            const text_hi: i64 = text_lo + @as(i64, @intCast(ranges[j].text.len));
            if ((lo >= text_lo and lo < text_hi) or (hi >= text_lo and hi < text_hi)) {
                ambiguous.* = true;
                return;
            }
            const delta_j: i64 = @as(i64, @intCast(ranges[j].text.len)) - @as(i64, eff[j].hi - eff[j].lo);
            if (lo >= text_hi) lo -= delta_j;
            if (hi >= text_hi) hi -= delta_j;
        }

        const delta: i64 = @as(i64, @intCast(r.text.len)) - @as(i64, e.hi - e.lo);
        try out.append(ast.gpa, .{
            .old_lo = @intCast(lo),
            .old_hi = @intCast(hi),
            .new_len = @intCast(r.text.len),
            .delta = delta,
            // Filled by sortAndLocate, which needs the sort order.
            .new_lo = undefined,
            .new_hi = undefined,
        });
    }
}

/// Sorts resolved ranges by pre-edit position - stable, so equal positions
/// keep array order (the order same-point insertions appear) - and fills
/// each range's replacement-text position in the final buffer: a region's
/// text starts at its pre-edit position plus the deltas of all regions
/// before it. Requires pairwise disjoint spans (BatchMode.precise), so no
/// interleaving.
fn sortAndLocate(resolved: []ResolvedRange) void {
    if (resolved.len > 1) {
        for (1..resolved.len) |i| {
            var j = i;
            while (j > 0 and resolved[j - 1].old_lo > resolved[j].old_lo) {
                std.mem.swap(ResolvedRange, &resolved[j - 1], &resolved[j]);
                j -= 1;
            }
        }
    }

    var cum: i64 = 0;
    for (resolved) |*r| {
        r.new_lo = @intCast(@as(i64, r.old_lo) + cum);
        r.new_hi = @intCast(@as(i64, r.new_lo) + r.new_len);
        cum += r.delta;
    }
}

/// One merged retok window: the old-token window it replaces and the
/// final-buffer byte span it retokenizes.
const Group = struct {
    token_lo: u32, // first replaced old token
    token_hi: u32, // first old token after the replaced window
    retok_start: usize, // retok span start, final-buffer coords
    retok_upper: usize, // retok span end ('\n' position or eof), final-buffer coords
    delta: i64, // summed length change of the group's ranges
};

/// Bulk-appends `n` untouched old tokens starting at `cursor`: tags copy
/// verbatim, starts carry the cumulative `shift`. Untouched runs commonly
/// span most of the list (an edit near one end), where per-token appends
/// pay a capacity check and an element store per token; `resize` secures
/// the capacity and extends `len`, then the not-yet-initialized tail is
/// fully overwritten through the slice's typed field arrays.
fn appendOldRun(
    out: *TokenList,
    gpa: Allocator,
    old_tags: []const Token.Tag,
    old_starts: []const ByteOffset,
    cursor: u32,
    n: u32,
    shift: i64,
) Allocator.Error!void {
    if (n == 0) return;
    const base = out.len;
    try out.resize(gpa, base + n);
    var s = out.slice();
    const tags = s.items(.tag);
    const starts = s.items(.start);
    @memcpy(tags[base..][0..n], old_tags[cursor..][0..n]);
    if (shift == 0) {
        @memcpy(starts[base..][0..n], old_starts[cursor..][0..n]);
    } else {
        for (0..n) |i| {
            starts[base + i] = @intCast(@as(i64, old_starts[cursor + i]) + shift);
        }
    }
}

/// Splices `ins` into `tokens` in place at `at`, replacing `remove_len`
/// entries: the tail after the replaced window shifts within the existing
/// allocation (one memmove per field), then the length is set to the new
/// size. Capacity is secured first, so the realloc (when the list has no
/// slack) is the only copy — the untouched prefix never moves.
fn spliceTokenRange(
    tokens: *TokenList,
    gpa: Allocator,
    at: usize,
    remove_len: usize,
    ins: *const TokenList,
) Allocator.Error!void {
    const old_len = tokens.len;
    const final_len = old_len - remove_len + ins.len;
    try tokens.ensureTotalCapacity(gpa, final_len);
    // Local view spanning both the pre-splice tail source range (needs
    // old_len) and the post-splice destination range (needs final_len);
    // capacity covers the max of the two.
    var s = tokens.slice();
    s.len = @max(old_len, final_len);
    const ins_slice = ins.slice();
    // Both TokenInfo fields, in place; the assert makes a third field fail
    // the build here instead of silently skipping it in the splice.
    comptime assert(@typeInfo(TokenInfo).@"struct".field_names.len == 2);
    inline for ([_]TokenList.Field{ .tag, .start }) |field| {
        const dst = s.items(field);
        const tail_from = at + remove_len;
        const tail_len = old_len - tail_from;
        if (tail_len > 0) {
            @memmove(dst[at + ins.len ..][0..tail_len], dst[tail_from..][0..tail_len]);
        }
        @memcpy(dst[at..][0..ins.len], ins_slice.items(field)[0..ins.len]);
    }
    tokens.len = final_len;
}

/// In-place assembly for a single retok window: the window's new tokens go
/// to a small temp list, the old list splices around it (tail memmove, no
/// prefix copy), and the tail's starts shift by the group's delta. The
/// multi-group path below rebuilds the list instead — in-place splicing is
/// O(tail) per group, so it only pays when there is exactly one group.
fn assembleTokensSurgical(ast: *Ast, g: Group) Allocator.Error!TokenIndex {
    var tmp: TokenList = .empty;
    defer tmp.deinit(ast.gpa); // never moves into the tree; the splice copies out of it
    // Retok count tracks the replaced window's count plus the inserted
    // bytes' worth (each token is at least one byte); sizing tmp once keeps
    // whole-file windows from paying growth reallocations. The cap is a
    // hint - appends beyond it still grow correctly.
    const tmp_cap: usize = @as(usize, @intCast(g.token_hi - g.token_lo)) + @as(usize, @intCast(@max(g.delta, 0))) + 64;
    try tmp.ensureTotalCapacity(ast.gpa, tmp_cap);
    var tokenizer: Tokenizer = .{
        .buffer = ast.source,
        .index = g.retok_start,
    };
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) {
            if (g.token_hi == ast.tokens.len) {
                try tmp.append(ast.gpa, .{
                    .tag = token.tag,
                    .start = @as(u32, @intCast(token.loc.start)),
                });
            }
            break;
        }
        if (token.loc.start > g.retok_upper) break;
        try tmp.append(ast.gpa, .{
            .tag = token.tag,
            .start = @as(u32, @intCast(token.loc.start)),
        });
    }

    var owned = ast.tokens.toMultiArrayList();
    try spliceTokenRange(&owned, ast.gpa, g.token_lo, g.token_hi - g.token_lo, &tmp);
    ast.*.tokens = owned.toOwnedSlice();

    // Retok tokens already carry final-buffer coordinates; only the tail
    // after the window shifts, by this group's delta (no group precedes it).
    if (g.delta != 0) {
        const tail = g.token_lo + tmp.len;
        if (tail < ast.tokens.len) {
            const starts = ast.tokens.items(.start);
            for (starts[tail..]) |*sp| sp.* = @intCast(@as(i64, sp.*) + g.delta);
        }
    }
    return g.token_lo;
}

/// Assembles the final token list: a single retok window splices in place
/// (see assembleTokensSurgical); several groups rebuild in one forward pass,
/// where untouched old tokens carry the cumulative delta of all preceding
/// groups and retok spans contribute fresh tokens already in final-buffer
/// coords. The retok loop breaks at .eof without appending it while old
/// tokens remain after the window (eof is retained/shifted with the tail);
/// a window covering the tail (token_hi == tokens.len) appends it from the
/// retok. Returns the index of the first affected old token.
fn assembleTokens(ast: *Ast, groups: []const Group) Allocator.Error!TokenIndex {
    assert(groups.len > 0);
    if (groups.len == 1) return assembleTokensSurgical(ast, groups[0]);
    const old_tags = ast.tokens.items(.tag);
    const old_starts = ast.tokens.items(.start);

    var out_tokens: TokenList = .empty;
    errdefer out_tokens.deinit(ast.gpa); // success moves the buffer into the tree (toOwnedSlice); on failure only this runs
    try out_tokens.ensureTotalCapacity(ast.gpa, ast.tokens.len); // overkill in 90%+ of the cases, but better than realloc'ing

    var cursor: u32 = 0; // next untouched old token
    var shift: i64 = 0; // cumulative byte shift for old tokens
    for (groups) |g| {
        try appendOldRun(&out_tokens, ast.gpa, old_tags, old_starts, cursor, g.token_lo - cursor, shift);
        cursor = g.token_lo;
        var tokenizer: Tokenizer = .{
            .buffer = ast.source,
            .index = g.retok_start,
        };
        while (true) {
            const token = tokenizer.next();
            if (token.tag == .eof) {
                if (g.token_hi == ast.tokens.len) {
                    try out_tokens.append(ast.gpa, .{
                        .tag = token.tag,
                        .start = @as(u32, @intCast(token.loc.start)),
                    });
                }
                break;
            }
            if (token.loc.start > g.retok_upper) break;
            try out_tokens.append(ast.gpa, .{
                .tag = token.tag,
                .start = @as(u32, @intCast(token.loc.start)),
            });
        }
        cursor = g.token_hi; // drop the replaced window
        shift += g.delta;
    }
    try appendOldRun(&out_tokens, ast.gpa, old_tags, old_starts, cursor, @intCast(ast.tokens.len - cursor), shift);

    // Secure the new buffer, then release the old one: freeing before the
    // assignment would dangle ast.*.tokens if anything between failed.
    var old_tokens = ast.*.tokens;
    ast.*.tokens = out_tokens.toOwnedSlice();
    old_tokens.deinit(ast.gpa);
    return groups[0].token_lo;
}

/// Retokenizes from the line start of the earliest pre-edit position to eof:
/// the window representing an overlapping (BatchMode.wide) batch. Every edit
/// starts at or after min_old_lo, so no edit shifts that line's start - its
/// old-frame and final-buffer positions coincide, and retokenizing the final
/// bytes from there matches a fresh parse however the edits interleaved.
/// Tokens before the window are kept unshifted; no tail follows it.
fn updateTokensWide(ast: *Ast, min_old_lo: ByteOffset) Allocator.Error!TokenIndex {
    // Same line-boundary walk as the precise path: skip a '\n' at the edit
    // point (it floats back to the edit point), then back up to the line's
    // start.
    var b_lo: usize = min_old_lo;
    if (ast.bytes.items[b_lo] == '\n' and b_lo > 0) b_lo -= 1;
    while (b_lo != 0 and ast.bytes.items[b_lo] != '\n') b_lo -= 1;

    // The token at the line start: the last old token starting at or before
    // it is the previous line's last, so +1 moves to the window's first
    // token. token_lo == 0 => retok from the very start.
    var token_lo = ast.sourceIndexToTokenIndex(b_lo);
    if (token_lo != 0 and token_lo < ast.tokens.len - 1) token_lo += 1;
    const retok_start: usize = if (token_lo == 0) 0 else b_lo;

    // The window covers the whole tail, so assembleTokens appends eof from
    // the retok itself; the group delta is unused (nothing follows to shift).
    const group = [_]Group{.{
        .token_lo = token_lo,
        .token_hi = @intCast(ast.tokens.len),
        .retok_start = retok_start,
        .retok_upper = ast.bytes.items.len - 1,
        .delta = 0,
    }};
    return assembleTokens(ast, &group);
}

fn minOldLo(resolved: []const ResolvedRange) ByteOffset {
    var min: ByteOffset = std.math.maxInt(ByteOffset);
    for (resolved) |r| min = @min(min, r.old_lo);
    return min;
}

/// Retokenizes the whole lines around every edit range and splices the new
/// tokens in, shifting each surviving token start by the cumulative length
/// delta of all preceding ranges. `ranges` must be sorted by pre-edit
/// position and pairwise disjoint (sortAndLocate + BatchMode.precise).
/// Returns null when a range's line start lands inside text an earlier range
/// inserted - no old-frame position for the window; the caller widens.
fn updateTokensPrecise(
    ast: *Ast,
    ranges: []const ResolvedRange,
) Allocator.Error!?TokenIndex {
    const max_byte_idx = ast.bytes.items.len - 1;
    const old_starts = ast.tokens.items(.start);

    // One entry per merged retok span. Same-line regions must merge: their
    // line-extended retok spans cover the same tokens, and separate spans
    // would emit those tokens twice. Adjacent-line regions merge too, so the
    // boundary line is retokenized in a single pass.
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(ast.gpa);

    // Cumulative delta of the regions before the current one (sorted order).
    var cum: i64 = 0;
    for (ranges, 0..) |r, idx| {
        // Always retokenize whole line(s), because of .comment(s).
        //
        // Whenever deleting at a line's end the '\n' char floats back to the
        // edit point, ie
        // `const a = 1;^`                      =>         `const a = 1^`
        // removed ----^^---- new line char     =>         byte_lo -^- new line char
        var b_lo: usize = r.new_lo;
        if (ast.bytes.items[b_lo] == '\n' and b_lo > 0) b_lo -= 1; // skip it
        // Find the previous '\n'
        while (b_lo != 0 and ast.bytes.items[b_lo] != '\n') b_lo -= 1; // beginning of retok range

        // upper might be in the middle of a line => more bytes to retokenize
        // which will affect more tokens => scan forward to the line's '\n'.
        var upper: usize = r.new_hi;
        while (upper < max_byte_idx and ast.bytes.items[upper] != '\n') upper += 1; // upper boundary of retok range

        // Old-token window, pre-edit coords. The upper bound: the scan above
        // found the line's end in final-buffer coords; undo the deltas of all
        // preceding ranges plus this one (whose replacement text sits between
        // the line start and the end) to get the old-frame position.
        const old_hi_adj: i64 = @as(i64, @intCast(upper)) - cum - r.delta;

        // The line-start newline was located in the final buffer, but old
        // tokens carry old-frame starts: undo only the deltas of preceding
        // regions whose text ends at or before the line start (text past it
        // does not move the line start). A line start inside inserted text -
        // a preceding multi-line region adjacent to this line - has no
        // old-frame position; fall back to a full rebuild (null) rather than
        // guess.
        var old_b_lo: i64 = @as(i64, @intCast(b_lo));
        for (ranges[0..idx]) |prev| {
            if (prev.new_hi <= b_lo) {
                old_b_lo -= prev.delta;
            } else if (prev.new_lo <= b_lo) {
                return null;
            }
        }

        // Grab the token at the line start: the last old token starting at or
        // before it is the previous line's last, so +1 moves to the first
        // token of the edited line. Token index 0 is both a valid index and
        // sourceIndexToTokenIndex's "nothing at or before" answer, so tell
        // the two apart by token 0's start: a previous line whose last token
        // is token 0 (a file-leading token-bearing line, e.g. a doc comment)
        // still advances; a tokenless prefix (plain comments, blank lines)
        // has no previous token and stays at 0.
        var token_lo = ast.sourceIndexToTokenIndex(@intCast(old_b_lo));
        if (old_b_lo != 0 and (token_lo != 0 or old_starts[0] <= old_b_lo) and
            token_lo < ast.tokens.len - 1) token_lo += 1;
        // Retok from the line boundary in final-buffer coords; the first
        // line's boundary is byte 0. Retoking a later line from byte 0 would
        // overlap an earlier group's span and emit its tokens twice.
        const start_source_index = b_lo;

        // Find the first token at or past the old-frame upper bound.
        const old_hi: u32 = @intCast(old_hi_adj);
        var token_hi = ast.sourceIndexToTokenIndex(old_hi);
        while (old_starts[token_hi] < old_hi and token_hi < ast.tokens.len - 1) token_hi += 1;

        // The boundary arithmetic yields an ordered retok byte range and an
        // ordered token window; asserted so a regression trips in debug
        // builds. old_hi is a comparison boundary, not a bytes index: for a
        // delete it may legitimately exceed the source length - safe, its
        // only consumers compare it (sourceIndexToTokenIndex clamps
        // past-the-end to the eof token).
        assert(old_b_lo <= old_hi_adj);
        assert(token_lo <= token_hi);

        if (groups.items.len == 0 or b_lo > groups.items[groups.items.len - 1].retok_upper) {
            try groups.append(ast.gpa, .{
                .token_lo = token_lo,
                .token_hi = token_hi,
                .retok_start = start_source_index,
                .retok_upper = upper,
                .delta = r.delta,
            });
        } else {
            const g = &groups.items[groups.items.len - 1];
            g.token_lo = @min(g.token_lo, token_lo);
            // The window end takes the last member's mapping: `upper` is the
            // line end in final-buffer coords and already includes every
            // same-line range's delta, so only `upper - cum` after the last
            // member maps back to the true old-frame line end (later-sorted
            // members sit on following lines, past it). An earlier member's
            // partial-cum bound overshoots by the deltas of same-line ranges
            // sorted after it, and the window would delete old tokens whose
            // final positions land past the retok span.
            g.token_hi = token_hi;
            g.retok_upper = @max(g.retok_upper, upper);
            g.delta += r.delta;
        }
        cum += r.delta;
    }

    // Windows must not cross (a crossed window would rewind the assembly
    // cursor). Pairwise-disjoint sorted ranges make that structural; asserted
    // as debug-build insurance.
    for (1..groups.items.len) |i| {
        assert(!(groups.items[i].token_lo < groups.items[i - 1].token_hi));
        // Retok spans start at each group's line boundary, so a new group's
        // start is past the previous group's end by the split rule; asserted
        // because overlapping spans would emit their tokens twice.
        assert(groups.items[i].retok_start >= groups.items[i - 1].retok_upper);
    }
    return try assembleTokens(ast, groups.items);
}

/// Splices `ranges` into the tree: each range replaces its span in the
/// document state produced by the preceding ranges (LSP `didChange`
/// sequential semantics), clamped to the content length so the NUL sentinel
/// is never replaced, an inverted range degrading to an insertion at `lo`.
/// Tokens and nodes then match a fresh full parse of the edited source;
/// toStdAst() results are invalidated by any update(). Batches whose spans
/// overlap in the pre-edit frame take one retok window to eof; a range
/// pointing inside earlier inserted text forces a full rebuild. An empty
/// batch is a no-op.
///
/// The only failure is OOM: on failure `bytes` may be partially spliced
/// while tokens and nodes are stale. Never use the node API on a tree whose
/// update() failed - destroy() it (safe after any update() outcome) and
/// re-parse from `bytes` if you still need an AST.
pub fn update(
    ast: *Ast,
    ranges: []const EditRange,
) Allocator.Error!void {
    if (ranges.len == 0) return;

    // An overlapping pair is cheaper decomposed than windowed: each
    // single-range update is precise+surgical in its own frame, and
    // composing them yields the batch's sequential semantics (measured
    // ~0.77x of the retok-to-eof window on a 1.5MB fixture). Beyond a
    // pair the per-step reuse reparse dominates, so larger overlapping
    // batches keep the window. The size guard mirrors the rebuild gate
    // below: tiny files rebuild once, not twice.
    if (ranges.len == 2 and spansOverlap(ranges[0], ranges[1]) and
        ast.bytes.items.len >= 20 and ast.tokens.len >= 20)
    {
        try update(ast, ranges[0..1]);
        try update(ast, ranges[1..2]);
        return;
    }

    var eff: std.ArrayList(Eff) = .empty;
    defer eff.deinit(ast.gpa);
    try spliceRanges(ast, ranges, &eff);
    assert(ast.bytes.items[ast.bytes.items.len - 1] == 0);
    ast.source = ast.bytes.items[0 .. ast.bytes.items.len - 1 :0];

    var resolved: std.ArrayList(ResolvedRange) = .empty;
    defer resolved.deinit(ast.gpa);
    var ambiguous = false;
    try resolveRanges(ast, ranges, eff.items, &resolved, &ambiguous);

    // Below this size a full rebuild is cheaper than incremental surgery.
    const mode = if (ast.bytes.items.len < 20 or ast.tokens.len < 20)
        BatchMode.rebuild
    else
        classifyRanges(resolved.items, ambiguous);

    var first_token: ?TokenIndex = null;
    switch (mode) {
        .precise => {
            sortAndLocate(resolved.items);
            first_token = try ast.updateTokensPrecise(resolved.items);
            if (first_token == null) {
                // A line start landed inside earlier inserted text: the wide
                // window still represents the batch (no edit shifts the
                // earliest line's start).
                first_token = try ast.updateTokensWide(minOldLo(resolved.items));
            }
        },
        .wide => first_token = try ast.updateTokensWide(minOldLo(resolved.items)),
        .rebuild => {},
    }
    if (first_token) |first_token_lo| {
        if (ast.kind == .zig) reuse: {
            if (!(try ast.reuseRootDecls(first_token_lo))) break :reuse;
            return;
        }
        try ast.recreateNodes();
        return;
    }
    ast.deinitAllButSourceBytes();
    ast.* = try createFromBytesArray(ast.gpa, ast.bytes, ast.kind, ast.mode);
}

/// Reuses the root declarations that end before the edit: finds the last
/// recorded declaration whose post-parse state precedes first_token_lo,
/// truncates the checkpoint list there, rewinds nodes/extra data to its
/// pre-parse lengths, and reparses only the tail from the stored token
/// index. Returns false (caller recreates all nodes) when the edit touches
/// the first declaration, lands after the last recorded one, or fewer than
/// two checkpoints exist.
fn reuseRootDecls(ast: *Ast, first_token_lo: u32) Allocator.Error!bool {
    if (ast.*.root_decl_states.items.len < 2) return false; // Nothing to reuse
    const root_decl_idx = for (ast.*.root_decl_states.items, 0..) |state, root_decl_idx| {
        const aft = state.range.aft;
        if (first_token_lo > aft.token_idx and aft.errors_len == 0) continue;
        if (root_decl_idx == 0) return false;
        break root_decl_idx - 1;
    } else return false;

    const gpa = ast.gpa;

    const state = ast.root_decl_states.items[root_decl_idx];
    // `pre.token_idx` was captured against the pre-update token list. The
    // selection above should keep it below the post-update length; this is
    // the backstop — on violation, fall back to a full node recreate rather
    // than parsing from a stale index.
    if (!(state.range.pre.token_idx < ast.tokens.len)) return false;

    ast.root_decl_states.items.len = root_decl_idx;
    ast.nodes.len = state.range.pre.nodes_len;
    ast.xtra_data.items.len = state.range.pre.xtra_data_len;

    var scratch: std.ArrayList(Node.Index) = try .initCapacity(gpa, ast.root_decl_states.items.len);
    for (ast.*.root_decl_states.items) |pstate| scratch.appendAssumeCapacity(pstate.node_idx);

    var parser: Parse = .{
        .gpa = gpa,
        .mode = ast.mode,
        .source = ast.source,
        .tokens = ast.tokens,
        .errors = .empty,
        .nodes = ast.nodes.toMultiArrayList(),
        .extra_data = ast.xtra_data,
        .scratch = scratch,
        .root_decl_states = ast.root_decl_states,
        .tok_i = state.range.pre.token_idx,
        .field_state = state.range.pre.field_state,
        .last_field = state.range.pre.last_field,
    };
    defer parser.errors.deinit(gpa);
    defer parser.scratch.deinit(gpa);

    // The parser mutates the tree's buffers in place -- no copies, so a
    // reuse update costs no node-side memcpy. When a container grows it
    // reallocates, leaving the tree's field structs pointing at freed
    // memory until this funnel runs; every exit path -- success or error --
    // republishes the parser's current containers into the tree, so the
    // tree never keeps a freed pointer and nothing leaks. The node-side
    // containers are never freed by the parser: the tree owns them across
    // the whole call, truncated but intact on failure.
    defer {
        ast.*.nodes = parser.nodes.toOwnedSlice();
        ast.*.xtra_data = parser.extra_data;
        ast.*.extra_data = parser.extra_data.items[0..];
        ast.*.root_decl_states = parser.root_decl_states;
    }

    switch (ast.kind) {
        .zig => try parser.parseRoot(),
        .zon => try parser.parseZon(),
    }

    const errors = try parser.errors.toOwnedSlice(gpa);
    errdefer gpa.free(errors);

    // Free the old errors only once the replacement is secured: freeing
    // before the toOwnedSlice above would dangle ast.*.errors on OOM.
    gpa.free(ast.*.errors);
    ast.*.errors = errors;

    return true;
}

/// Frees the node-side data and reparses the whole token list from scratch —
/// the path for zon trees and the fallback whenever reuseRootDecls declines.
fn recreateNodes(ast: *Ast) Allocator.Error!void {
    const gpa = ast.gpa;

    ast.deinitNodesAndRelatedData();

    var parser: Parse = .{
        .gpa = gpa,
        .mode = ast.mode,
        .source = ast.source,
        .tokens = ast.tokens,
        .errors = .empty,
        .nodes = .empty,
        .extra_data = .empty,
        .scratch = .empty,
        .root_decl_states = .empty,
        .tok_i = 0,
    };
    defer parser.errors.deinit(gpa);
    defer parser.nodes.deinit(gpa);
    defer parser.scratch.deinit(gpa);
    // Success moves these into the tree (plain copies, so a defer would
    // double-free); on failure only the errdefer cleanups run, and they
    // own the lists.
    errdefer parser.extra_data.deinit(gpa);
    errdefer parser.root_decl_states.deinit(gpa);

    // Empirically, Zig source code has a 2:1 ratio of tokens to AST nodes.
    // Make sure at least 1 so we can use appendAssumeCapacity on the root node below.
    const estimated_node_count = (ast.tokens.len + 2) / 2;
    try parser.nodes.ensureTotalCapacity(gpa, estimated_node_count);

    switch (ast.kind) {
        .zig => try parser.parseRoot(),
        .zon => try parser.parseZon(),
    }

    const errors = try parser.errors.toOwnedSlice(gpa);
    errdefer gpa.free(errors);

    ast.*.nodes = parser.nodes.toOwnedSlice();
    ast.*.xtra_data = parser.extra_data;
    ast.*.extra_data = parser.extra_data.items[0..];
    ast.*.errors = errors;
    ast.*.root_decl_states = parser.root_decl_states;
}

// renderAlloc/render/Render are live upstream; disabled here because
// `Ast/Render.zig` is not vendored into this repo.
// `gpa` is used for allocating the resulting formatted source code.
// Caller owns the returned slice of bytes, allocated with `gpa`.
// pub fn renderAlloc(tree: Ast, gpa: Allocator) error{OutOfMemory}![]u8 {
//     var aw: std.io.Writer.Allocating = .init(gpa);
//     defer aw.deinit();
//     render(tree, gpa, &aw.writer, .{}) catch |err| switch (err) {
//         error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
//     };
//     return aw.toOwnedSlice();
// }

// pub const Render = @import("Ast/Render.zig");

// pub fn render(tree: Ast, gpa: Allocator, w: *Writer, fixups: Render.Fixups) Render.Error!void {
//     return Render.renderTree(gpa, w, tree, fixups);
// }

/// Returns an extra offset for column and byte offset of errors that
/// should point after the token in the error message.
pub fn errorOffset(tree: Ast, parse_error: Error) u32 {
    return if (parse_error.token_is_prev) @intCast(tree.tokenSlice(parse_error.token).len) else 0;
}

pub fn tokenLocation(self: Ast, start_offset: ByteOffset, token_index: TokenIndex) Location {
    var loc = Location{
        .line = 0,
        .column = 0,
        .line_start = start_offset,
        .line_end = self.source.len,
    };
    const token_start = self.tokenStart(token_index);

    // Scan to by line until we go past the token start
    while (std.mem.indexOfScalarPos(u8, self.source, loc.line_start, '\n')) |i| {
        if (i >= token_start) {
            break; // Went past
        }
        loc.line += 1;
        loc.line_start = i + 1;
    }

    const offset = loc.line_start;
    for (self.source[offset..], 0..) |c, i| {
        if (i + offset == token_start) {
            loc.line_end = i + offset;
            while (loc.line_end < self.source.len and self.source[loc.line_end] != '\n') {
                loc.line_end += 1;
            }
            return loc;
        }
        if (c == '\n') {
            loc.line += 1;
            loc.column = 0;
            loc.line_start = i + 1;
        } else {
            loc.column += 1;
        }
    }
    return loc;
}

pub fn tokenSlice(tree: Ast, token_index: TokenIndex) []const u8 {
    const token_tag = tree.tokenTag(token_index);

    // Many tokens can be determined entirely by their tag.
    if (token_tag.lexeme()) |lexeme| {
        return lexeme;
    }

    // For some tokens, re-tokenization is needed to find the end. Must be the
    // vendored tokenizer: stored tags come from it, so only its re-tokenization
    // can match (std's Tag is a distinct type and may diverge).
    var tokenizer: tknzr.Tokenizer = .{
        .buffer = tree.source,
        .index = tree.tokenStart(token_index),
    };
    const token = tokenizer.next();
    assert(token.tag == token_tag);
    return tree.source[token.loc.start..token.loc.end];
}

pub fn extraDataSlice(tree: Ast, range: Node.SubRange, comptime T: type) []const T {
    return @ptrCast(tree.extra_data[@backingInt(range.start)..@backingInt(range.end)]);
}

pub fn extraDataSliceWithLen(tree: Ast, start: ExtraIndex, len: u32, comptime T: type) []const T {
    return @ptrCast(tree.extra_data[@backingInt(start)..][0..len]);
}

pub fn extraData(tree: Ast, index: ExtraIndex, comptime T: type) T {
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        @field(result, field_name) = switch (field_type) {
            Node.Index,
            Node.OptionalIndex,
            OptionalTokenIndex,
            ExtraIndex,
            => @fromBackingInt(@intCast(tree.extra_data[@backingInt(index) + i])),
            TokenIndex => tree.extra_data[@backingInt(index) + i],
            else => @compileError("unexpected field type: " ++ @typeName(field_type)),
        };
    }
    return result;
}

fn loadOptionalNodesIntoBuffer(comptime size: usize, buffer: *[size]Node.Index, items: [size]Node.OptionalIndex) []Node.Index {
    for (buffer, items, 0..) |*node, opt_node, i| {
        node.* = opt_node.unwrap() orelse return buffer[0..i];
    }
    return buffer[0..];
}

pub fn rootDecls(tree: Ast) []const Node.Index {
    switch (tree.kind) {
        .zig => return tree.extraDataSlice(tree.nodeData(.root).extra_range, Node.Index),
        // Ensure that the returned slice points into the existing memory of the Ast
        .zon => return (&tree.nodes.items(.data)[@backingInt(Node.Index.root)].node)[0..1],
    }
}

pub fn renderError(tree: Ast, parse_error: Error, w: *Writer) Writer.Error!void {
    switch (parse_error.tag) {
        .chained_comparison_operators => {
            return w.writeAll("comparison operators cannot be chained");
        },
        .decl_between_fields => {
            return w.writeAll("declarations are not allowed between container fields");
        },
        .expected_block => {
            return w.print("expected block, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_block_or_assignment => {
            return w.print("expected block or assignment, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_block_or_expr => {
            return w.print("expected block or expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_block_or_field => {
            return w.print("expected block or field, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_container_members => {
            return w.print("expected test, comptime, var decl, or container field, found '{s}'", .{
                tree.tokenTag(parse_error.token).symbol(),
            });
        },
        .expected_expr => {
            return w.print("expected expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_expr_or_assignment => {
            return w.print("expected expression or assignment, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_expr_or_var_decl => {
            return w.print("expected expression or var decl, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_fn => {
            return w.print("expected function, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_inlinable => {
            return w.print("expected 'while' or 'for', found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_labelable => {
            return w.print("expected 'while', 'for', 'inline', or '{{', found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_param_list => {
            return w.print("expected parameter list, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_prefix_expr => {
            return w.print("expected prefix expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_primary_type_expr => {
            return w.print("expected primary type expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_pub_item => {
            return w.writeAll("expected function or variable declaration after pub");
        },
        .expected_return_type => {
            return w.print("expected return type expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_semi_or_else => {
            return w.writeAll("expected ';' or 'else' after statement");
        },
        .expected_semi_or_lbrace => {
            return w.writeAll("expected ';' or block after function prototype");
        },
        .expected_statement => {
            return w.print("expected statement, found '{s}'", .{
                tree.tokenTag(parse_error.token).symbol(),
            });
        },
        .expected_suffix_op => {
            return w.print("expected pointer dereference, optional unwrap, or field access, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_type_expr => {
            return w.print("expected type expression, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_var_decl => {
            return w.print("expected variable declaration, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_var_decl_or_fn => {
            return w.print("expected variable declaration or function, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_loop_payload => {
            return w.print("expected loop payload, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .expected_container => {
            return w.print("expected a struct, enum or union, found '{s}'", .{
                tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev)).symbol(),
            });
        },
        .extern_fn_body => {
            return w.writeAll("extern functions have no body");
        },
        .extra_addrspace_qualifier => {
            return w.writeAll("extra addrspace qualifier");
        },
        .extra_align_qualifier => {
            return w.writeAll("extra align qualifier");
        },
        .ptr_mod_on_array_child_type => {
            return w.print("pointer modifier '{s}' not allowed on array child type", .{
                tree.tokenTag(parse_error.token).symbol(),
            });
        },
        .invalid_bit_range => {
            return w.writeAll("bit range not allowed on slices and arrays");
        },
        .same_line_doc_comment => {
            return w.writeAll("same line documentation comment");
        },
        .unattached_doc_comment => {
            return w.writeAll("unattached documentation comment");
        },
        .test_doc_comment => {
            return w.writeAll("documentation comments cannot be attached to tests");
        },
        .comptime_doc_comment => {
            return w.writeAll("documentation comments cannot be attached to comptime blocks");
        },
        .varargs_nonfinal => {
            return w.writeAll("function prototype has parameter after varargs");
        },

        .expected_semi_after_decl => {
            return w.writeAll("expected ';' after declaration");
        },
        .expected_semi_after_stmt => {
            return w.writeAll("expected ';' after statement");
        },
        .expected_comma_after_field => {
            return w.writeAll("expected ',' after field");
        },
        .expected_comma_after_arg => {
            return w.writeAll("expected ',' after argument");
        },
        .expected_comma_after_param => {
            return w.writeAll("expected ',' after parameter");
        },
        .expected_comma_after_initializer => {
            return w.writeAll("expected ',' after initializer");
        },
        .expected_comma_after_switch_prong => {
            return w.writeAll("expected ',' after switch prong");
        },
        .expected_comma_after_for_operand => {
            return w.writeAll("expected ',' after for operand");
        },
        .expected_comma_after_capture => {
            return w.writeAll("expected ',' after for capture");
        },
        .expected_initializer => {
            return w.writeAll("expected field initializer");
        },
        .mismatched_binary_op_whitespace => {
            return w.print("binary operator '{s}' has whitespace on one side, but not the other", .{tree.tokenTag(parse_error.token).lexeme().?});
        },
        .invalid_ampersand_ampersand => {
            return w.writeAll("ambiguous use of '&&'; use 'and' for logical AND, or change whitespace to ' & &' for bitwise AND");
        },
        .c_style_container => {
            return w.print("'{s} {s}' is invalid", .{
                parse_error.extra.expected_tag.symbol(), tree.tokenSlice(parse_error.token),
            });
        },
        .zig_style_container => {
            return w.print("to declare a container do 'const {s} = {s}'", .{
                tree.tokenSlice(parse_error.token), parse_error.extra.expected_tag.symbol(),
            });
        },
        .previous_field => {
            return w.writeAll("field before declarations here");
        },
        .next_field => {
            return w.writeAll("field after declarations here");
        },
        .expected_var_const => {
            return w.writeAll("expected 'var' or 'const' before variable declaration");
        },
        .wrong_equal_var_decl => {
            return w.writeAll("variable initialized with '==' instead of '='");
        },
        .var_const_decl => {
            return w.writeAll("use 'var' or 'const' to declare variable");
        },
        .ambiguous_operator_precedence => {
            return w.print("ambiguous operator precedence with operators ... {s} ... {s} ...; use parentheses to disambiguate", .{
                tree.tokenTag(parse_error.token - @as(u32, @intCast(parse_error.extra.offset))).lexeme().?,
                tree.tokenTag(parse_error.token).lexeme().?,
            });
        },
        .previous_ambiguous_operator => {
            return w.writeAll("previous ambiguous operator here");
        },
        .illegal_chained_operators => {
            return w.print("repetition of non-chainable operators ... {s} ... {s} ...; use parentheses to disambiguate", .{
                tree.tokenTag(parse_error.token - @as(u32, @intCast(parse_error.extra.offset))).lexeme().?,
                tree.tokenTag(parse_error.token).lexeme().?,
            });
        },
        .hint_operator_precedence_left => {
            return w.print("in zig 0.17.x, this was evaluated as (... {s} ...) {s} ...", .{
                tree.tokenTag(parse_error.token - @as(u32, @intCast(parse_error.extra.offset))).lexeme().?,
                tree.tokenTag(parse_error.token).lexeme().?,
            });
        },
        .hint_operator_precedence_right => {
            return w.print("in zig 0.17.x, this was evaluated as ... {s} (... {s} ...)", .{
                tree.tokenTag(parse_error.token - @as(u32, @intCast(parse_error.extra.offset))).lexeme().?,
                tree.tokenTag(parse_error.token).lexeme().?,
            });
        },

        .invalid_byte => {
            const tok_slice = tree.source[tree.tokens.items(.start)[parse_error.token]..];
            return w.print("{s} contains invalid byte: '{f}'", .{
                switch (tok_slice[0]) {
                    '\'' => "character literal",
                    '"', '\\' => "string literal",
                    '/' => "comment",
                    else => unreachable,
                },
                std.zig.fmtChar(tok_slice[parse_error.extra.offset]),
            });
        },

        .expected_token => {
            const found_tag = tree.tokenTag(parse_error.token + @intFromBool(parse_error.token_is_prev));
            const expected_symbol = parse_error.extra.expected_tag.symbol();
            switch (found_tag) {
                .invalid => return w.print("expected '{s}', found invalid bytes", .{
                    expected_symbol,
                }),
                else => return w.print("expected '{s}', found '{s}'", .{
                    expected_symbol, found_tag.symbol(),
                }),
            }
        },
    }
}

pub fn firstToken(tree: Ast, node: Node.Index) TokenIndex {
    var end_offset: u32 = 0;
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .root => return 0,

        .test_decl,
        .@"errdefer",
        .@"defer",
        .bool_not,
        .negation,
        .bit_not,
        .negation_wrap,
        .address_of,
        .@"try",
        .optional_type,
        .@"switch",
        .switch_comma,
        .if_simple,
        .@"if",
        .@"suspend",
        .@"resume",
        .@"continue",
        .@"break",
        .@"return",
        .anyframe_type,
        .identifier,
        .anyframe_literal,
        .char_literal,
        .number_literal,
        .unreachable_literal,
        .string_literal,
        .multiline_string_literal,
        .grouped_expression,
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        .error_set_decl,
        .@"comptime",
        .@"nosuspend",
        .asm_simple,
        .@"asm",
        .array_type,
        .array_type_sentinel,
        .error_value,
        => return tree.nodeMainToken(n) - end_offset,

        .array_init_dot,
        .array_init_dot_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .enum_literal,
        => return tree.nodeMainToken(n) - 1 - end_offset,

        .@"catch",
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign,
        .merge_error_sets,
        .mul,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .cat,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .@"orelse",
        .bool_and,
        .bool_or,
        .slice_open,
        .array_access,
        .array_init_one,
        .array_init_one_comma,
        .switch_range,
        .error_union,
        => n = tree.nodeData(n).node_and_node[0],

        .for_range,
        .call_one,
        .call_one_comma,
        .struct_init_one,
        .struct_init_one_comma,
        => n = tree.nodeData(n).node_and_opt_node[0],

        .field_access,
        .unwrap_optional,
        => n = tree.nodeData(n).node_and_token[0],

        .slice,
        .slice_sentinel,
        .array_init,
        .array_init_comma,
        .struct_init,
        .struct_init_comma,
        .call,
        .call_comma,
        => n = tree.nodeData(n).node_and_extra[0],

        .deref => n = tree.nodeData(n).node,

        .assign_destructure => n = tree.assignDestructure(n).ast.variables[0],

        .fn_decl,
        .fn_proto_simple,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto,
        => {
            var i = tree.nodeMainToken(n); // fn token
            while (i > 0) {
                i -= 1;
                switch (tree.tokenTag(i)) {
                    .keyword_extern,
                    .keyword_export,
                    .keyword_pub,
                    .keyword_inline,
                    .keyword_noinline,
                    .string_literal,
                    => continue,

                    else => return i + 1 - end_offset,
                }
            }
            return i - end_offset;
        },

        .container_field_init,
        .container_field_align,
        .container_field,
        => {
            const name_token = tree.nodeMainToken(n);
            const has_comptime_token = tree.isTokenPrecededByTags(name_token, &.{.keyword_comptime});
            end_offset += @intFromBool(has_comptime_token);
            return name_token - end_offset;
        },

        .global_var_decl,
        .local_var_decl,
        .simple_var_decl,
        .aligned_var_decl,
        => {
            var i = tree.nodeMainToken(n); // mut token
            while (i > 0) {
                i -= 1;
                switch (tree.tokenTag(i)) {
                    .keyword_extern,
                    .keyword_export,
                    .keyword_comptime,
                    .keyword_pub,
                    .keyword_threadlocal,
                    .string_literal,
                    => continue,

                    else => return i + 1 - end_offset,
                }
            }
            return i - end_offset;
        },

        .block,
        .block_semicolon,
        .block_two,
        .block_two_semicolon,
        => {
            // Look for a label.
            const lbrace = tree.nodeMainToken(n);
            if (tree.isTokenPrecededByTags(lbrace, &.{ .identifier, .colon })) {
                end_offset += 2;
            }
            return lbrace - end_offset;
        },

        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => {
            const main_token = tree.nodeMainToken(n);
            switch (tree.tokenTag(main_token -| 1)) {
                .keyword_bitpack, .keyword_packed, .keyword_extern => end_offset += 1,
                else => {},
            }
            return main_token - end_offset;
        },

        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        => return tree.nodeMainToken(n) - end_offset,

        .switch_case_one,
        .switch_case_inline_one,
        .switch_case,
        .switch_case_inline,
        => {
            const full_switch = tree.fullSwitchCase(n).?;
            if (full_switch.inline_token) |inline_token| {
                return inline_token;
            } else if (full_switch.ast.values.len == 0) {
                return full_switch.ast.arrow_token - 1 - end_offset; // else token
            } else {
                n = full_switch.ast.values[0];
            }
        },

        .asm_output, .asm_input => {
            assert(tree.tokenTag(tree.nodeMainToken(n) - 1) == .l_bracket);
            return tree.nodeMainToken(n) - 1 - end_offset;
        },

        .while_simple,
        .while_cont,
        .@"while",
        .for_simple,
        .@"for",
        => {
            // Look for a label and inline.
            const main_token = tree.nodeMainToken(n);
            var result = main_token;
            if (tree.isTokenPrecededByTags(result, &.{.keyword_inline})) {
                result = result - 1;
            }
            if (tree.isTokenPrecededByTags(result, &.{ .identifier, .colon })) {
                result = result - 2;
            }
            return result - end_offset;
        },
    };
}

pub fn lastToken(tree: Ast, node: Node.Index) TokenIndex {
    var n = node;
    var end_offset: u32 = 0;
    while (true) switch (tree.nodeTag(n)) {
        .root => return @intCast(tree.tokens.len - 1),

        .bool_not,
        .negation,
        .bit_not,
        .negation_wrap,
        .address_of,
        .@"try",
        .optional_type,
        .@"suspend",
        .@"resume",
        .@"nosuspend",
        .@"comptime",
        => n = tree.nodeData(n).node,

        .@"catch",
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign,
        .merge_error_sets,
        .mul,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .cat,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .@"orelse",
        .bool_and,
        .bool_or,
        .error_union,
        .if_simple,
        .while_simple,
        .for_simple,
        .fn_decl,
        .array_type,
        .switch_range,
        => n = tree.nodeData(n).node_and_node[1],

        .test_decl => n = tree.nodeData(n).opt_token_and_node[1],
        .@"defer", .@"errdefer" => n = tree.nodeData(n).node,
        .anyframe_type => n = tree.nodeData(n).token_and_node[1],

        .switch_case_one,
        .switch_case_inline_one,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        => n = tree.nodeData(n).opt_node_and_node[1],

        .assign_destructure,
        .ptr_type,
        .ptr_type_bit_range,
        .switch_case,
        .switch_case_inline,
        => n = tree.nodeData(n).extra_and_node[1],

        .fn_proto_simple => n = tree.nodeData(n).opt_node_and_opt_node[1].unwrap().?,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto,
        => n = tree.nodeData(n).extra_and_opt_node[1].unwrap().?,

        .for_range => {
            n = tree.nodeData(n).node_and_opt_node[1].unwrap() orelse {
                return tree.nodeMainToken(n) + end_offset;
            };
        },

        .field_access,
        .unwrap_optional,
        .asm_simple,
        => return tree.nodeData(n).node_and_token[1] + end_offset,
        .grouped_expression, .asm_input => return tree.nodeData(n).node_and_token[1] + end_offset,
        .multiline_string_literal, .error_set_decl => return tree.nodeData(n).token_and_token[1] + end_offset,
        .asm_output => return tree.nodeData(n).opt_node_and_token[1] + end_offset,
        .error_value => return tree.nodeMainToken(n) + 2 + end_offset,

        .anyframe_literal,
        .char_literal,
        .number_literal,
        .unreachable_literal,
        .identifier,
        .deref,
        .enum_literal,
        .string_literal,
        => return tree.nodeMainToken(n) + end_offset,

        .@"return" => {
            n = tree.nodeData(n).opt_node.unwrap() orelse {
                return tree.nodeMainToken(n) + end_offset;
            };
        },

        .call => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const params = tree.extraData(extra_index, Node.SubRange);
            assert(params.start != params.end);
            end_offset += 1; // for the rparen
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(params.end) - 1])); // last parameter
        },
        .tagged_union_enum_tag => {
            const arg, const extra_index = tree.nodeData(n).node_and_extra;
            const members = tree.extraData(extra_index, Node.SubRange);
            if (members.start == members.end) {
                end_offset += 4; // for the rparen + rparen + lbrace + rbrace
                n = arg;
            } else {
                end_offset += 1; // for the rbrace
                n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(members.end) - 1])); // last parameter
            }
        },
        .call_comma,
        .tagged_union_enum_tag_trailing,
        => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const params = tree.extraData(extra_index, Node.SubRange);
            assert(params.start != params.end);
            end_offset += 2; // for the comma/semicolon + rparen/rbrace
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(params.end) - 1])); // last parameter
        },
        .@"switch" => {
            const condition, const extra_index = tree.nodeData(n).node_and_extra;
            const cases = tree.extraData(extra_index, Node.SubRange);
            if (cases.start == cases.end) {
                end_offset += 3; // rparen, lbrace, rbrace
                n = condition;
            } else {
                end_offset += 1; // for the rbrace
                n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(cases.end) - 1])); // last case
            }
        },
        .container_decl_arg => {
            const arg, const extra_index = tree.nodeData(n).node_and_extra;
            const members = tree.extraData(extra_index, Node.SubRange);
            if (members.end == members.start) {
                end_offset += 3; // for the rparen + lbrace + rbrace
                n = arg;
            } else {
                end_offset += 1; // for the rbrace
                n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(members.end) - 1])); // last parameter
            }
        },
        .@"asm" => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.Asm);
            return extra.rparen + end_offset;
        },
        .array_init,
        .struct_init,
        => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const elements = tree.extraData(extra_index, Node.SubRange);
            assert(elements.start != elements.end);
            end_offset += 1; // for the rbrace
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(elements.end) - 1])); // last element
        },
        .array_init_comma,
        .struct_init_comma,
        .container_decl_arg_trailing,
        .switch_comma,
        => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const members = tree.extraData(extra_index, Node.SubRange);
            assert(members.start != members.end);
            end_offset += 2; // for the comma + rbrace
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(members.end) - 1])); // last parameter
        },
        .array_init_dot,
        .struct_init_dot,
        .block,
        .container_decl,
        .tagged_union,
        .builtin_call,
        => {
            const range = tree.nodeData(n).extra_range;
            assert(range.start != range.end);
            end_offset += 1; // for the rbrace
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(range.end) - 1])); // last statement
        },
        .array_init_dot_comma,
        .struct_init_dot_comma,
        .block_semicolon,
        .container_decl_trailing,
        .tagged_union_trailing,
        .builtin_call_comma,
        => {
            const range = tree.nodeData(n).extra_range;
            assert(range.start != range.end);
            end_offset += 2; // for the comma/semicolon + rbrace/rparen
            n = @fromBackingInt(@intCast(tree.extra_data[@backingInt(range.end) - 1])); // last member
        },
        .call_one,
        => {
            _, const first_param = tree.nodeData(n).node_and_opt_node;
            end_offset += 1; // for the rparen
            n = first_param.unwrap() orelse {
                return tree.nodeMainToken(n) + end_offset;
            };
        },

        .array_init_dot_two,
        .block_two,
        .builtin_call_two,
        .struct_init_dot_two,
        .container_decl_two,
        .tagged_union_two,
        => {
            const opt_lhs, const opt_rhs = tree.nodeData(n).opt_node_and_opt_node;
            if (opt_rhs.unwrap()) |rhs| {
                end_offset += 1; // for the rparen/rbrace
                n = rhs;
            } else if (opt_lhs.unwrap()) |lhs| {
                end_offset += 1; // for the rparen/rbrace
                n = lhs;
            } else {
                switch (tree.nodeTag(n)) {
                    .array_init_dot_two,
                    .block_two,
                    .struct_init_dot_two,
                    => end_offset += 1, // rbrace
                    .builtin_call_two => end_offset += 2, // lparen/lbrace + rparen/rbrace
                    .container_decl_two => {
                        var i: u32 = 2; // lbrace + rbrace
                        while (tree.tokenTag(tree.nodeMainToken(n) + i) == .container_doc_comment) i += 1;
                        end_offset += i;
                    },
                    .tagged_union_two => {
                        var i: u32 = 5; // (enum) {}
                        while (tree.tokenTag(tree.nodeMainToken(n) + i) == .container_doc_comment) i += 1;
                        end_offset += i;
                    },
                    else => unreachable,
                }
                return tree.nodeMainToken(n) + end_offset;
            }
        },
        .array_init_dot_two_comma,
        .builtin_call_two_comma,
        .block_two_semicolon,
        .struct_init_dot_two_comma,
        .container_decl_two_trailing,
        .tagged_union_two_trailing,
        => {
            const opt_lhs, const opt_rhs = tree.nodeData(n).opt_node_and_opt_node;
            end_offset += 2; // for the comma/semicolon + rbrace/rparen
            if (opt_rhs.unwrap()) |rhs| {
                n = rhs;
            } else if (opt_lhs.unwrap()) |lhs| {
                n = lhs;
            } else {
                unreachable;
            }
        },
        .simple_var_decl => {
            const type_node, const init_node = tree.nodeData(n).opt_node_and_opt_node;
            if (init_node.unwrap()) |rhs| {
                n = rhs;
            } else if (type_node.unwrap()) |lhs| {
                n = lhs;
            } else {
                end_offset += 1; // from mut token to name
                return tree.nodeMainToken(n) + end_offset;
            }
        },
        .aligned_var_decl => {
            const align_node, const init_node = tree.nodeData(n).node_and_opt_node;
            if (init_node.unwrap()) |rhs| {
                n = rhs;
            } else {
                end_offset += 1; // for the rparen
                n = align_node;
            }
        },
        .global_var_decl => {
            const extra_index, const init_node = tree.nodeData(n).extra_and_opt_node;
            if (init_node.unwrap()) |rhs| {
                n = rhs;
            } else {
                const extra = tree.extraData(extra_index, Node.GlobalVarDecl);
                if (extra.section_node.unwrap()) |section_node| {
                    end_offset += 1; // for the rparen
                    n = section_node;
                } else if (extra.addrspace_node.unwrap()) |addrspace_node| {
                    end_offset += 1; // for the rparen
                    n = addrspace_node;
                } else if (extra.align_node.unwrap()) |align_node| {
                    end_offset += 1; // for the rparen
                    n = align_node;
                } else if (extra.type_node.unwrap()) |type_node| {
                    n = type_node;
                } else {
                    end_offset += 1; // from mut token to name
                    return tree.nodeMainToken(n) + end_offset;
                }
            }
        },
        .local_var_decl => {
            const extra_index, const init_node = tree.nodeData(n).extra_and_opt_node;
            if (init_node.unwrap()) |rhs| {
                n = rhs;
            } else {
                const extra = tree.extraData(extra_index, Node.LocalVarDecl);
                end_offset += 1; // for the rparen
                n = extra.align_node;
            }
        },
        .container_field_init => {
            const type_expr, const value_expr = tree.nodeData(n).node_and_opt_node;
            n = value_expr.unwrap() orelse type_expr;
        },

        .array_access,
        .array_init_one,
        .container_field_align,
        => {
            _, const rhs = tree.nodeData(n).node_and_node;
            end_offset += 1; // for the rbracket/rbrace/rparen
            n = rhs;
        },
        .container_field => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.ContainerField);
            n = extra.value_expr;
        },

        .struct_init_one => {
            _, const first_field = tree.nodeData(n).node_and_opt_node;
            end_offset += 1; // rbrace
            n = first_field.unwrap() orelse {
                return tree.nodeMainToken(n) + end_offset;
            };
        },
        .slice_open => {
            _, const start_node = tree.nodeData(n).node_and_node;
            end_offset += 2; // ellipsis2 + rbracket, or comma + rparen
            n = start_node;
        },
        .array_init_one_comma => {
            _, const first_element = tree.nodeData(n).node_and_node;
            end_offset += 2; // comma + rbrace
            n = first_element;
        },
        .call_one_comma,
        .struct_init_one_comma,
        => {
            _, const first_field = tree.nodeData(n).node_and_opt_node;
            end_offset += 2; // ellipsis2 + rbracket, or comma + rparen
            n = first_field.unwrap().?;
        },
        .slice => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.Slice);
            end_offset += 1; // rbracket
            n = extra.end;
        },
        .slice_sentinel => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.SliceSentinel);
            end_offset += 1; // rbracket
            n = extra.sentinel;
        },

        .@"continue", .@"break" => {
            const opt_label, const opt_rhs = tree.nodeData(n).opt_token_and_opt_node;
            if (opt_rhs.unwrap()) |rhs| {
                n = rhs;
            } else if (opt_label.unwrap()) |lhs| {
                return lhs + end_offset;
            } else {
                return tree.nodeMainToken(n) + end_offset;
            }
        },
        .while_cont => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.WhileCont);
            n = extra.then_expr;
        },
        .@"while" => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.While);
            n = extra.else_expr;
        },
        .@"if" => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.If);
            n = extra.else_expr;
        },
        .@"for" => {
            const extra_index, const extra = tree.nodeData(n).@"for";
            const index = @backingInt(extra_index) + extra.inputs + @intFromBool(extra.has_else);
            n = @fromBackingInt(@intCast(tree.extra_data[index]));
        },
        .array_type_sentinel => {
            _, const extra_index = tree.nodeData(n).node_and_extra;
            const extra = tree.extraData(extra_index, Node.ArrayTypeSentinel);
            n = extra.elem_type;
        },
    };
}

pub fn tokensOnSameLine(tree: Ast, token1: TokenIndex, token2: TokenIndex) bool {
    const source = tree.source[tree.tokenStart(token1)..tree.tokenStart(token2)];
    return mem.indexOfScalar(u8, source, '\n') == null;
}

pub fn getNodeSource(tree: Ast, node: Node.Index) []const u8 {
    const first_token = tree.firstToken(node);
    const last_token = tree.lastToken(node);
    const start = tree.tokenStart(first_token);
    const end = tree.tokenStart(last_token) + tree.tokenSlice(last_token).len;
    return tree.source[start..end];
}

pub fn globalVarDecl(tree: Ast, node: Node.Index) full.VarDecl {
    assert(tree.nodeTag(node) == .global_var_decl);
    const extra_index, const init_node = tree.nodeData(node).extra_and_opt_node;
    const extra = tree.extraData(extra_index, Node.GlobalVarDecl);
    return tree.fullVarDeclComponents(.{
        .type_node = extra.type_node,
        .align_node = extra.align_node,
        .addrspace_node = extra.addrspace_node,
        .section_node = extra.section_node,
        .init_node = init_node,
        .mut_token = tree.nodeMainToken(node),
    });
}

pub fn localVarDecl(tree: Ast, node: Node.Index) full.VarDecl {
    assert(tree.nodeTag(node) == .local_var_decl);
    const extra_index, const init_node = tree.nodeData(node).extra_and_opt_node;
    const extra = tree.extraData(extra_index, Node.LocalVarDecl);
    return tree.fullVarDeclComponents(.{
        .type_node = extra.type_node.toOptional(),
        .align_node = extra.align_node.toOptional(),
        .addrspace_node = .none,
        .section_node = .none,
        .init_node = init_node,
        .mut_token = tree.nodeMainToken(node),
    });
}

pub fn simpleVarDecl(tree: Ast, node: Node.Index) full.VarDecl {
    assert(tree.nodeTag(node) == .simple_var_decl);
    const type_node, const init_node = tree.nodeData(node).opt_node_and_opt_node;
    return tree.fullVarDeclComponents(.{
        .type_node = type_node,
        .align_node = .none,
        .addrspace_node = .none,
        .section_node = .none,
        .init_node = init_node,
        .mut_token = tree.nodeMainToken(node),
    });
}

pub fn alignedVarDecl(tree: Ast, node: Node.Index) full.VarDecl {
    assert(tree.nodeTag(node) == .aligned_var_decl);
    const align_node, const init_node = tree.nodeData(node).node_and_opt_node;
    return tree.fullVarDeclComponents(.{
        .type_node = .none,
        .align_node = align_node.toOptional(),
        .addrspace_node = .none,
        .section_node = .none,
        .init_node = init_node,
        .mut_token = tree.nodeMainToken(node),
    });
}

pub fn assignDestructure(tree: Ast, node: Node.Index) full.AssignDestructure {
    const extra_index, const value_expr = tree.nodeData(node).extra_and_node;
    const variable_count = tree.extra_data[@backingInt(extra_index)];
    return tree.fullAssignDestructureComponents(.{
        .variables = tree.extraDataSliceWithLen(@fromBackingInt(@intCast(@backingInt(extra_index) + 1)), variable_count, Node.Index),
        .equal_token = tree.nodeMainToken(node),
        .value_expr = value_expr,
    });
}

pub fn ifSimple(tree: Ast, node: Node.Index) full.If {
    assert(tree.nodeTag(node) == .if_simple);
    const cond_expr, const then_expr = tree.nodeData(node).node_and_node;
    return tree.fullIfComponents(.{
        .cond_expr = cond_expr,
        .then_expr = then_expr,
        .else_expr = .none,
        .if_token = tree.nodeMainToken(node),
    });
}

pub fn ifFull(tree: Ast, node: Node.Index) full.If {
    assert(tree.nodeTag(node) == .@"if");
    const cond_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.If);
    return tree.fullIfComponents(.{
        .cond_expr = cond_expr,
        .then_expr = extra.then_expr,
        .else_expr = extra.else_expr.toOptional(),
        .if_token = tree.nodeMainToken(node),
    });
}

pub fn containerField(tree: Ast, node: Node.Index) full.ContainerField {
    assert(tree.nodeTag(node) == .container_field);
    const type_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.ContainerField);
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerFieldComponents(.{
        .main_token = main_token,
        .type_expr = type_expr.toOptional(),
        .align_expr = extra.align_expr.toOptional(),
        .value_expr = extra.value_expr.toOptional(),
        .tuple_like = tree.tokenTag(main_token) != .identifier or
            tree.tokenTag(main_token + 1) != .colon,
    });
}

pub fn containerFieldInit(tree: Ast, node: Node.Index) full.ContainerField {
    assert(tree.nodeTag(node) == .container_field_init);
    const type_expr, const value_expr = tree.nodeData(node).node_and_opt_node;
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerFieldComponents(.{
        .main_token = main_token,
        .type_expr = type_expr.toOptional(),
        .align_expr = .none,
        .value_expr = value_expr,
        .tuple_like = tree.tokenTag(main_token) != .identifier or
            tree.tokenTag(main_token + 1) != .colon,
    });
}

pub fn containerFieldAlign(tree: Ast, node: Node.Index) full.ContainerField {
    assert(tree.nodeTag(node) == .container_field_align);
    const type_expr, const align_expr = tree.nodeData(node).node_and_node;
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerFieldComponents(.{
        .main_token = main_token,
        .type_expr = type_expr.toOptional(),
        .align_expr = align_expr.toOptional(),
        .value_expr = .none,
        .tuple_like = tree.tokenTag(main_token) != .identifier or
            tree.tokenTag(main_token + 1) != .colon,
    });
}

pub fn fnProtoSimple(tree: Ast, buffer: *[1]Node.Index, node: Node.Index) full.FnProto {
    assert(tree.nodeTag(node) == .fn_proto_simple);
    const first_param, const return_type = tree.nodeData(node).opt_node_and_opt_node;
    const params = loadOptionalNodesIntoBuffer(1, buffer, .{first_param});
    return tree.fullFnProtoComponents(.{
        .proto_node = node,
        .fn_token = tree.nodeMainToken(node),
        .return_type = return_type,
        .params = params,
        .align_expr = .none,
        .addrspace_expr = .none,
        .section_expr = .none,
        .callconv_expr = .none,
    });
}

pub fn fnProtoMulti(tree: Ast, node: Node.Index) full.FnProto {
    assert(tree.nodeTag(node) == .fn_proto_multi);
    const extra_index, const return_type = tree.nodeData(node).extra_and_opt_node;
    const params = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return tree.fullFnProtoComponents(.{
        .proto_node = node,
        .fn_token = tree.nodeMainToken(node),
        .return_type = return_type,
        .params = params,
        .align_expr = .none,
        .addrspace_expr = .none,
        .section_expr = .none,
        .callconv_expr = .none,
    });
}

pub fn fnProtoOne(tree: Ast, buffer: *[1]Node.Index, node: Node.Index) full.FnProto {
    assert(tree.nodeTag(node) == .fn_proto_one);
    const extra_index, const return_type = tree.nodeData(node).extra_and_opt_node;
    const extra = tree.extraData(extra_index, Node.FnProtoOne);
    const params = loadOptionalNodesIntoBuffer(1, buffer, .{extra.param});
    return tree.fullFnProtoComponents(.{
        .proto_node = node,
        .fn_token = tree.nodeMainToken(node),
        .return_type = return_type,
        .params = params,
        .align_expr = extra.align_expr,
        .addrspace_expr = extra.addrspace_expr,
        .section_expr = extra.section_expr,
        .callconv_expr = extra.callconv_expr,
    });
}

pub fn fnProto(tree: Ast, node: Node.Index) full.FnProto {
    assert(tree.nodeTag(node) == .fn_proto);
    const extra_index, const return_type = tree.nodeData(node).extra_and_opt_node;
    const extra = tree.extraData(extra_index, Node.FnProto);
    const params = tree.extraDataSlice(.{ .start = extra.params_start, .end = extra.params_end }, Node.Index);
    return tree.fullFnProtoComponents(.{
        .proto_node = node,
        .fn_token = tree.nodeMainToken(node),
        .return_type = return_type,
        .params = params,
        .align_expr = extra.align_expr,
        .addrspace_expr = extra.addrspace_expr,
        .section_expr = extra.section_expr,
        .callconv_expr = extra.callconv_expr,
    });
}

pub fn structInitOne(tree: Ast, buffer: *[1]Node.Index, node: Node.Index) full.StructInit {
    assert(tree.nodeTag(node) == .struct_init_one or
        tree.nodeTag(node) == .struct_init_one_comma);
    const type_expr, const first_field = tree.nodeData(node).node_and_opt_node;
    const fields = loadOptionalNodesIntoBuffer(1, buffer, .{first_field});
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .fields = fields,
            .type_expr = type_expr.toOptional(),
        },
    };
}

pub fn structInitDotTwo(tree: Ast, buffer: *[2]Node.Index, node: Node.Index) full.StructInit {
    assert(tree.nodeTag(node) == .struct_init_dot_two or
        tree.nodeTag(node) == .struct_init_dot_two_comma);
    const fields = loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .fields = fields,
            .type_expr = .none,
        },
    };
}

pub fn structInitDot(tree: Ast, node: Node.Index) full.StructInit {
    assert(tree.nodeTag(node) == .struct_init_dot or
        tree.nodeTag(node) == .struct_init_dot_comma);
    const fields = tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .fields = fields,
            .type_expr = .none,
        },
    };
}

pub fn structInit(tree: Ast, node: Node.Index) full.StructInit {
    assert(tree.nodeTag(node) == .struct_init or
        tree.nodeTag(node) == .struct_init_comma);
    const type_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const fields = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .fields = fields,
            .type_expr = type_expr.toOptional(),
        },
    };
}

pub fn arrayInitOne(tree: Ast, buffer: *[1]Node.Index, node: Node.Index) full.ArrayInit {
    assert(tree.nodeTag(node) == .array_init_one or
        tree.nodeTag(node) == .array_init_one_comma);
    const type_expr, buffer[0] = tree.nodeData(node).node_and_node;
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .elements = buffer[0..1],
            .type_expr = type_expr.toOptional(),
        },
    };
}

pub fn arrayInitDotTwo(tree: Ast, buffer: *[2]Node.Index, node: Node.Index) full.ArrayInit {
    assert(tree.nodeTag(node) == .array_init_dot_two or
        tree.nodeTag(node) == .array_init_dot_two_comma);
    const elements = loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .elements = elements,
            .type_expr = .none,
        },
    };
}

pub fn arrayInitDot(tree: Ast, node: Node.Index) full.ArrayInit {
    assert(tree.nodeTag(node) == .array_init_dot or
        tree.nodeTag(node) == .array_init_dot_comma);
    const elements = tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .elements = elements,
            .type_expr = .none,
        },
    };
}

pub fn arrayInit(tree: Ast, node: Node.Index) full.ArrayInit {
    assert(tree.nodeTag(node) == .array_init or
        tree.nodeTag(node) == .array_init_comma);
    const type_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const elements = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return .{
        .ast = .{
            .lbrace = tree.nodeMainToken(node),
            .elements = elements,
            .type_expr = type_expr.toOptional(),
        },
    };
}

pub fn arrayType(tree: Ast, node: Node.Index) full.ArrayType {
    assert(tree.nodeTag(node) == .array_type);
    const elem_count, const elem_type = tree.nodeData(node).node_and_node;
    return .{
        .ast = .{
            .lbracket = tree.nodeMainToken(node),
            .elem_count = elem_count,
            .sentinel = .none,
            .elem_type = elem_type,
        },
    };
}

pub fn arrayTypeSentinel(tree: Ast, node: Node.Index) full.ArrayType {
    assert(tree.nodeTag(node) == .array_type_sentinel);
    const elem_count, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.ArrayTypeSentinel);
    return .{
        .ast = .{
            .lbracket = tree.nodeMainToken(node),
            .elem_count = elem_count,
            .sentinel = extra.sentinel.toOptional(),
            .elem_type = extra.elem_type,
        },
    };
}

pub fn ptrTypeAligned(tree: Ast, node: Node.Index) full.PtrType {
    assert(tree.nodeTag(node) == .ptr_type_aligned);
    const align_node, const child_type = tree.nodeData(node).opt_node_and_node;
    return tree.fullPtrTypeComponents(.{
        .main_token = tree.nodeMainToken(node),
        .align_node = align_node,
        .addrspace_node = .none,
        .sentinel = .none,
        .bit_range_start = .none,
        .bit_range_end = .none,
        .child_type = child_type,
    });
}

pub fn ptrTypeSentinel(tree: Ast, node: Node.Index) full.PtrType {
    assert(tree.nodeTag(node) == .ptr_type_sentinel);
    const sentinel, const child_type = tree.nodeData(node).opt_node_and_node;
    return tree.fullPtrTypeComponents(.{
        .main_token = tree.nodeMainToken(node),
        .align_node = .none,
        .addrspace_node = .none,
        .sentinel = sentinel,
        .bit_range_start = .none,
        .bit_range_end = .none,
        .child_type = child_type,
    });
}

pub fn ptrType(tree: Ast, node: Node.Index) full.PtrType {
    assert(tree.nodeTag(node) == .ptr_type);
    const extra_index, const child_type = tree.nodeData(node).extra_and_node;
    const extra = tree.extraData(extra_index, Node.PtrType);
    return tree.fullPtrTypeComponents(.{
        .main_token = tree.nodeMainToken(node),
        .align_node = extra.align_node,
        .addrspace_node = extra.addrspace_node,
        .sentinel = extra.sentinel,
        .bit_range_start = .none,
        .bit_range_end = .none,
        .child_type = child_type,
    });
}

pub fn ptrTypeBitRange(tree: Ast, node: Node.Index) full.PtrType {
    assert(tree.nodeTag(node) == .ptr_type_bit_range);
    const extra_index, const child_type = tree.nodeData(node).extra_and_node;
    const extra = tree.extraData(extra_index, Node.PtrTypeBitRange);
    return tree.fullPtrTypeComponents(.{
        .main_token = tree.nodeMainToken(node),
        .align_node = extra.align_node.toOptional(),
        .addrspace_node = extra.addrspace_node,
        .sentinel = extra.sentinel,
        .bit_range_start = extra.bit_range_start.toOptional(),
        .bit_range_end = extra.bit_range_end.toOptional(),
        .child_type = child_type,
    });
}

pub fn sliceOpen(tree: Ast, node: Node.Index) full.Slice {
    assert(tree.nodeTag(node) == .slice_open);
    const sliced, const start = tree.nodeData(node).node_and_node;
    return .{
        .ast = .{
            .sliced = sliced,
            .lbracket = tree.nodeMainToken(node),
            .start = start,
            .end = .none,
            .sentinel = .none,
        },
    };
}

pub fn slice(tree: Ast, node: Node.Index) full.Slice {
    assert(tree.nodeTag(node) == .slice);
    const sliced, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.Slice);
    return .{
        .ast = .{
            .sliced = sliced,
            .lbracket = tree.nodeMainToken(node),
            .start = extra.start,
            .end = extra.end.toOptional(),
            .sentinel = .none,
        },
    };
}

pub fn sliceSentinel(tree: Ast, node: Node.Index) full.Slice {
    assert(tree.nodeTag(node) == .slice_sentinel);
    const sliced, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.SliceSentinel);
    return .{
        .ast = .{
            .sliced = sliced,
            .lbracket = tree.nodeMainToken(node),
            .start = extra.start,
            .end = extra.end,
            .sentinel = extra.sentinel.toOptional(),
        },
    };
}

pub fn containerDeclTwo(tree: Ast, buffer: *[2]Node.Index, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .container_decl_two or
        tree.nodeTag(node) == .container_decl_two_trailing);
    const members = loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node);
    return tree.fullContainerDeclComponents(.{
        .main_token = tree.nodeMainToken(node),
        .enum_token = null,
        .members = members,
        .arg = .none,
    });
}

pub fn containerDecl(tree: Ast, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .container_decl or
        tree.nodeTag(node) == .container_decl_trailing);
    const members = tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index);
    return tree.fullContainerDeclComponents(.{
        .main_token = tree.nodeMainToken(node),
        .enum_token = null,
        .members = members,
        .arg = .none,
    });
}

pub fn containerDeclArg(tree: Ast, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .container_decl_arg or
        tree.nodeTag(node) == .container_decl_arg_trailing);
    const arg, const extra_index = tree.nodeData(node).node_and_extra;
    const members = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return tree.fullContainerDeclComponents(.{
        .main_token = tree.nodeMainToken(node),
        .enum_token = null,
        .members = members,
        .arg = arg.toOptional(),
    });
}

pub fn containerDeclRoot(tree: Ast) full.ContainerDecl {
    return .{
        .layout_token = null,
        .ast = .{
            .main_token = 0,
            .enum_token = null,
            .members = tree.rootDecls(),
            .arg = .none,
        },
    };
}

pub fn taggedUnionTwo(tree: Ast, buffer: *[2]Node.Index, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .tagged_union_two or
        tree.nodeTag(node) == .tagged_union_two_trailing);
    const members = loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node);
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerDeclComponents(.{
        .main_token = main_token,
        .enum_token = main_token + 2, // union lparen enum
        .members = members,
        .arg = .none,
    });
}

pub fn taggedUnion(tree: Ast, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .tagged_union or
        tree.nodeTag(node) == .tagged_union_trailing);
    const members = tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index);
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerDeclComponents(.{
        .main_token = main_token,
        .enum_token = main_token + 2, // union lparen enum
        .members = members,
        .arg = .none,
    });
}

pub fn taggedUnionEnumTag(tree: Ast, node: Node.Index) full.ContainerDecl {
    assert(tree.nodeTag(node) == .tagged_union_enum_tag or
        tree.nodeTag(node) == .tagged_union_enum_tag_trailing);
    const arg, const extra_index = tree.nodeData(node).node_and_extra;
    const members = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    const main_token = tree.nodeMainToken(node);
    return tree.fullContainerDeclComponents(.{
        .main_token = main_token,
        .enum_token = main_token + 2, // union lparen enum
        .members = members,
        .arg = arg.toOptional(),
    });
}

pub fn switchFull(tree: Ast, node: Node.Index) full.Switch {
    const main_token = tree.nodeMainToken(node);
    const switch_token: TokenIndex, const label_token: ?TokenIndex = switch (tree.tokenTag(main_token)) {
        .identifier => .{ main_token + 2, main_token },
        .keyword_switch => .{ main_token, null },
        else => unreachable,
    };
    const condition, const extra_index = tree.nodeData(node).node_and_extra;
    const cases = tree.extraDataSlice(tree.extraData(extra_index, Ast.Node.SubRange), Node.Index);
    return .{
        .ast = .{
            .switch_token = switch_token,
            .condition = condition,
            .cases = cases,
        },
        .label_token = label_token,
    };
}

pub fn switchCaseOne(tree: Ast, node: Node.Index) full.SwitchCase {
    const first_value, const target_expr = tree.nodeData(node).opt_node_and_node;
    return tree.fullSwitchCaseComponents(.{
        .values = if (first_value == .none)
            &.{}
        else
            // Ensure that the returned slice points into the existing memory of the Ast
            (@as(*const Node.Index, @ptrCast(&tree.nodes.items(.data)[@backingInt(node)].opt_node_and_node[0])))[0..1],
        .arrow_token = tree.nodeMainToken(node),
        .target_expr = target_expr,
    }, node);
}

pub fn switchCase(tree: Ast, node: Node.Index) full.SwitchCase {
    const extra_index, const target_expr = tree.nodeData(node).extra_and_node;
    const values = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return tree.fullSwitchCaseComponents(.{
        .values = values,
        .arrow_token = tree.nodeMainToken(node),
        .target_expr = target_expr,
    }, node);
}

pub fn asmSimple(tree: Ast, node: Node.Index) full.Asm {
    const template, const rparen = tree.nodeData(node).node_and_token;
    return tree.fullAsmComponents(.{
        .asm_token = tree.nodeMainToken(node),
        .template = template,
        .items = &.{},
        .rparen = rparen,
        .clobbers = .none,
    });
}

pub fn asmFull(tree: Ast, node: Node.Index) full.Asm {
    const template, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.Asm);
    const items = tree.extraDataSlice(.{ .start = extra.items_start, .end = extra.items_end }, Node.Index);
    return tree.fullAsmComponents(.{
        .asm_token = tree.nodeMainToken(node),
        .template = template,
        .items = items,
        .clobbers = extra.clobbers,
        .rparen = extra.rparen,
    });
}

pub fn whileSimple(tree: Ast, node: Node.Index) full.While {
    const cond_expr, const then_expr = tree.nodeData(node).node_and_node;
    return tree.fullWhileComponents(.{
        .while_token = tree.nodeMainToken(node),
        .cond_expr = cond_expr,
        .cont_expr = .none,
        .then_expr = then_expr,
        .else_expr = .none,
    });
}

pub fn whileCont(tree: Ast, node: Node.Index) full.While {
    const cond_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.WhileCont);
    return tree.fullWhileComponents(.{
        .while_token = tree.nodeMainToken(node),
        .cond_expr = cond_expr,
        .cont_expr = extra.cont_expr.toOptional(),
        .then_expr = extra.then_expr,
        .else_expr = .none,
    });
}

pub fn whileFull(tree: Ast, node: Node.Index) full.While {
    const cond_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const extra = tree.extraData(extra_index, Node.While);
    return tree.fullWhileComponents(.{
        .while_token = tree.nodeMainToken(node),
        .cond_expr = cond_expr,
        .cont_expr = extra.cont_expr,
        .then_expr = extra.then_expr,
        .else_expr = extra.else_expr.toOptional(),
    });
}

pub fn forSimple(tree: Ast, node: Node.Index) full.For {
    const data = &tree.nodes.items(.data)[@backingInt(node)].node_and_node;
    return tree.fullForComponents(.{
        .for_token = tree.nodeMainToken(node),
        .inputs = (&data[0])[0..1],
        .then_expr = data[1],
        .else_expr = .none,
    });
}

pub fn forFull(tree: Ast, node: Node.Index) full.For {
    const extra_index, const extra = tree.nodeData(node).@"for";
    const inputs = tree.extraDataSliceWithLen(extra_index, extra.inputs, Node.Index);
    const then_expr: Node.Index = @fromBackingInt(@intCast(tree.extra_data[@backingInt(extra_index) + extra.inputs]));
    const else_expr: Node.OptionalIndex = if (extra.has_else) @fromBackingInt(@intCast(tree.extra_data[@backingInt(extra_index) + extra.inputs + 1])) else .none;
    return tree.fullForComponents(.{
        .for_token = tree.nodeMainToken(node),
        .inputs = inputs,
        .then_expr = then_expr,
        .else_expr = else_expr,
    });
}

pub fn callOne(tree: Ast, buffer: *[1]Node.Index, node: Node.Index) full.Call {
    const fn_expr, const first_param = tree.nodeData(node).node_and_opt_node;
    const params = loadOptionalNodesIntoBuffer(1, buffer, .{first_param});
    return .{ .ast = .{
        .lparen = tree.nodeMainToken(node),
        .fn_expr = fn_expr,
        .params = params,
    } };
}

pub fn callFull(tree: Ast, node: Node.Index) full.Call {
    const fn_expr, const extra_index = tree.nodeData(node).node_and_extra;
    const params = tree.extraDataSlice(tree.extraData(extra_index, Node.SubRange), Node.Index);
    return .{ .ast = .{
        .lparen = tree.nodeMainToken(node),
        .fn_expr = fn_expr,
        .params = params,
    } };
}

fn fullVarDeclComponents(tree: Ast, info: full.VarDecl.Components) full.VarDecl {
    var result: full.VarDecl = .{
        .ast = info,
        .visib_token = null,
        .extern_export_token = null,
        .lib_name = null,
        .threadlocal_token = null,
        .comptime_token = null,
    };
    var i = info.mut_token;
    while (i > 0) {
        i -= 1;
        switch (tree.tokenTag(i)) {
            .keyword_extern, .keyword_export => result.extern_export_token = i,
            .keyword_comptime => result.comptime_token = i,
            .keyword_pub => result.visib_token = i,
            .keyword_threadlocal => result.threadlocal_token = i,
            .string_literal => result.lib_name = i,
            else => break,
        }
    }
    return result;
}

fn fullAssignDestructureComponents(tree: Ast, info: full.AssignDestructure.Components) full.AssignDestructure {
    var result: full.AssignDestructure = .{
        .comptime_token = null,
        .ast = info,
    };
    const first_variable_token = tree.firstToken(info.variables[0]);
    const maybe_comptime_token = switch (tree.nodeTag(info.variables[0])) {
        .global_var_decl,
        .local_var_decl,
        .aligned_var_decl,
        .simple_var_decl,
        => first_variable_token,
        else => first_variable_token - 1,
    };
    if (tree.tokenTag(maybe_comptime_token) == .keyword_comptime) {
        result.comptime_token = maybe_comptime_token;
    }
    return result;
}

fn fullIfComponents(tree: Ast, info: full.If.Components) full.If {
    var result: full.If = .{
        .ast = info,
        .payload_token = null,
        .error_token = null,
        .else_token = undefined,
    };
    // if (cond_expr) |x|
    //              ^ ^
    const payload_pipe = tree.lastToken(info.cond_expr) + 2;
    if (tree.tokenTag(payload_pipe) == .pipe) {
        result.payload_token = payload_pipe + 1;
    }
    if (info.else_expr != .none) {
        // then_expr else |x|
        //           ^    ^
        result.else_token = tree.lastToken(info.then_expr) + 1;
        if (tree.tokenTag(result.else_token + 1) == .pipe) {
            result.error_token = result.else_token + 2;
        }
    }
    return result;
}

fn fullContainerFieldComponents(tree: Ast, info: full.ContainerField.Components) full.ContainerField {
    var result: full.ContainerField = .{
        .ast = info,
        .comptime_token = null,
    };
    if (tree.isTokenPrecededByTags(info.main_token, &.{.keyword_comptime})) {
        // comptime type = init,
        // ^        ^
        // comptime name: type = init,
        // ^        ^
        result.comptime_token = info.main_token - 1;
    }
    return result;
}

fn fullFnProtoComponents(tree: Ast, info: full.FnProto.Components) full.FnProto {
    var result: full.FnProto = .{
        .ast = info,
        .visib_token = null,
        .extern_export_inline_token = null,
        .lib_name = null,
        .name_token = null,
        .lparen = undefined,
    };
    var i = info.fn_token;
    while (i > 0) {
        i -= 1;
        switch (tree.tokenTag(i)) {
            .keyword_extern,
            .keyword_export,
            .keyword_inline,
            .keyword_noinline,
            => result.extern_export_inline_token = i,
            .keyword_pub => result.visib_token = i,
            .string_literal => result.lib_name = i,
            else => break,
        }
    }
    const after_fn_token = info.fn_token + 1;
    if (tree.tokenTag(after_fn_token) == .identifier) {
        result.name_token = after_fn_token;
        result.lparen = after_fn_token + 1;
    } else {
        result.lparen = after_fn_token;
    }
    assert(tree.tokenTag(result.lparen) == .l_paren);

    return result;
}

fn fullPtrTypeComponents(tree: Ast, info: full.PtrType.Components) full.PtrType {
    const size: std.lang.Type.Pointer.Size = switch (tree.tokenTag(info.main_token)) {
        .asterisk => .one,
        .l_bracket => switch (tree.tokenTag(info.main_token + 1)) {
            .asterisk => if (tree.tokenTag(info.main_token + 2) == .identifier) .c else .many,
            else => .slice,
        },
        else => unreachable,
    };
    var result: full.PtrType = .{
        .size = size,
        .allowzero_token = null,
        .const_token = null,
        .volatile_token = null,
        .duplicate_token = null,
        .ast = info,
    };
    // We need to be careful that we don't iterate over any sub-expressions
    // here while looking for modifiers as that could result in false
    // positives. Therefore, start after a sentinel if there is one and
    // skip over any align node and bit range nodes.
    var i = (if (info.sentinel.unwrap()) |sentinel| tree.lastToken(sentinel) + 1 else switch (size) {
        .one => info.main_token,
        .slice => info.main_token + 1,
        .many => info.main_token + 2,
        .c => info.main_token + 3,
    }) + 1;
    const end = tree.firstToken(info.child_type);
    while (i < end) : (i += 1) {
        switch (tree.tokenTag(i)) {
            .keyword_allowzero => {
                if (result.allowzero_token != null) {
                    result.duplicate_token = i;
                }
                result.allowzero_token = i;
            },
            .keyword_const => {
                if (result.const_token != null) {
                    result.duplicate_token = i;
                }
                result.const_token = i;
            },
            .keyword_volatile => {
                if (result.volatile_token != null) {
                    result.duplicate_token = i;
                }
                result.volatile_token = i;
            },
            .keyword_align => {
                if (info.bit_range_end.unwrap()) |bit_range_end| {
                    assert(info.bit_range_start != .none);
                    i = tree.lastToken(bit_range_end) + 1;
                } else if (info.align_node.unwrap()) |align_node| {
                    i = tree.lastToken(align_node) + 1;
                } else unreachable;
            },
            .keyword_addrspace => i = tree.lastToken(info.addrspace_node.unwrap().?) + 1,
            else => unreachable,
        }
    }
    return result;
}

fn fullContainerDeclComponents(tree: Ast, info: full.ContainerDecl.Components) full.ContainerDecl {
    var result: full.ContainerDecl = .{
        .ast = info,
        .layout_token = null,
    };

    if (info.main_token == 0) return result; // .root
    const previous_token = info.main_token - 1;

    switch (tree.tokenTag(previous_token)) {
        .keyword_bitpack, .keyword_extern, .keyword_packed => result.layout_token = previous_token,
        else => {},
    }
    return result;
}

fn fullSwitchComponents(tree: Ast, info: full.Switch.Components) full.Switch {
    const tok_i = info.switch_token -| 1;
    var result: full.Switch = .{
        .ast = info,
        .label_token = null,
    };
    if (tree.tokenTag(tok_i) == .colon and
        tree.tokenTag(tok_i -| 1) == .identifier)
    {
        result.label_token = tok_i - 1;
    }
    return result;
}

fn fullSwitchCaseComponents(tree: Ast, info: full.SwitchCase.Components, node: Node.Index) full.SwitchCase {
    var result: full.SwitchCase = .{
        .ast = info,
        .payload_token = null,
        .inline_token = null,
    };
    if (tree.tokenTag(info.arrow_token + 1) == .pipe) {
        result.payload_token = info.arrow_token + 2;
    }
    result.inline_token = switch (tree.nodeTag(node)) {
        .switch_case_inline, .switch_case_inline_one => if (result.ast.values.len == 0)
            info.arrow_token - 2
        else
            tree.firstToken(result.ast.values[0]) - 1,
        else => null,
    };
    return result;
}

fn fullAsmComponents(tree: Ast, info: full.Asm.Components) full.Asm {
    var result: full.Asm = .{
        .ast = info,
        .volatile_token = null,
        .inputs = &.{},
        .outputs = &.{},
    };
    if (tree.tokenTag(info.asm_token + 1) == .keyword_volatile) {
        result.volatile_token = info.asm_token + 1;
    }
    const outputs_end: usize = for (info.items, 0..) |item, i| {
        switch (tree.nodeTag(item)) {
            .asm_output => continue,
            else => break i,
        }
    } else info.items.len;

    result.outputs = info.items[0..outputs_end];
    result.inputs = info.items[outputs_end..];

    return result;
}

fn fullWhileComponents(tree: Ast, info: full.While.Components) full.While {
    var result: full.While = .{
        .ast = info,
        .inline_token = null,
        .label_token = null,
        .payload_token = null,
        .else_token = undefined,
        .error_token = null,
    };
    var tok_i = info.while_token;
    if (tree.isTokenPrecededByTags(tok_i, &.{.keyword_inline})) {
        result.inline_token = tok_i - 1;
        tok_i = tok_i - 1;
    }
    if (tree.isTokenPrecededByTags(tok_i, &.{ .identifier, .colon })) {
        result.label_token = tok_i - 2;
    }
    const last_cond_token = tree.lastToken(info.cond_expr);
    if (tree.tokenTag(last_cond_token + 2) == .pipe) {
        result.payload_token = last_cond_token + 3;
    }
    if (info.else_expr != .none) {
        // then_expr else |x|
        //           ^    ^
        result.else_token = tree.lastToken(info.then_expr) + 1;
        if (tree.tokenTag(result.else_token + 1) == .pipe) {
            result.error_token = result.else_token + 2;
        }
    }
    return result;
}

fn fullForComponents(tree: Ast, info: full.For.Components) full.For {
    var result: full.For = .{
        .ast = info,
        .inline_token = null,
        .label_token = null,
        .payload_token = undefined,
        .else_token = undefined,
    };
    var tok_i = info.for_token;
    if (tree.isTokenPrecededByTags(tok_i, &.{.keyword_inline})) {
        result.inline_token = tok_i - 1;
        tok_i = tok_i - 1;
    }
    if (tree.isTokenPrecededByTags(tok_i, &.{ .identifier, .colon })) {
        result.label_token = tok_i - 2;
    }
    const last_cond_token = tree.lastToken(info.inputs[info.inputs.len - 1]);
    result.payload_token = last_cond_token + @as(u32, 3) + @intFromBool(tree.tokenTag(last_cond_token + 1) == .comma);
    if (info.else_expr != .none) {
        result.else_token = tree.lastToken(info.then_expr) + 1;
    }
    return result;
}

pub fn fullVarDecl(tree: Ast, node: Node.Index) ?full.VarDecl {
    return switch (tree.nodeTag(node)) {
        .global_var_decl => tree.globalVarDecl(node),
        .local_var_decl => tree.localVarDecl(node),
        .aligned_var_decl => tree.alignedVarDecl(node),
        .simple_var_decl => tree.simpleVarDecl(node),
        else => null,
    };
}

pub fn fullIf(tree: Ast, node: Node.Index) ?full.If {
    return switch (tree.nodeTag(node)) {
        .if_simple => tree.ifSimple(node),
        .@"if" => tree.ifFull(node),
        else => null,
    };
}

pub fn fullWhile(tree: Ast, node: Node.Index) ?full.While {
    return switch (tree.nodeTag(node)) {
        .while_simple => tree.whileSimple(node),
        .while_cont => tree.whileCont(node),
        .@"while" => tree.whileFull(node),
        else => null,
    };
}

pub fn fullFor(tree: Ast, node: Node.Index) ?full.For {
    return switch (tree.nodeTag(node)) {
        .for_simple => tree.forSimple(node),
        .@"for" => tree.forFull(node),
        else => null,
    };
}

pub fn fullContainerField(tree: Ast, node: Node.Index) ?full.ContainerField {
    return switch (tree.nodeTag(node)) {
        .container_field_init => tree.containerFieldInit(node),
        .container_field_align => tree.containerFieldAlign(node),
        .container_field => tree.containerField(node),
        else => null,
    };
}

pub fn fullFnProto(tree: Ast, buffer: *[1]Ast.Node.Index, node: Node.Index) ?full.FnProto {
    return switch (tree.nodeTag(node)) {
        .fn_proto => tree.fnProto(node),
        .fn_proto_multi => tree.fnProtoMulti(node),
        .fn_proto_one => tree.fnProtoOne(buffer, node),
        .fn_proto_simple => tree.fnProtoSimple(buffer, node),
        .fn_decl => tree.fullFnProto(buffer, tree.nodeData(node).node_and_node[0]),
        else => null,
    };
}

pub fn fullStructInit(tree: Ast, buffer: *[2]Ast.Node.Index, node: Node.Index) ?full.StructInit {
    return switch (tree.nodeTag(node)) {
        .struct_init_one, .struct_init_one_comma => tree.structInitOne(buffer[0..1], node),
        .struct_init_dot_two, .struct_init_dot_two_comma => tree.structInitDotTwo(buffer, node),
        .struct_init_dot, .struct_init_dot_comma => tree.structInitDot(node),
        .struct_init, .struct_init_comma => tree.structInit(node),
        else => null,
    };
}

pub fn fullArrayInit(tree: Ast, buffer: *[2]Node.Index, node: Node.Index) ?full.ArrayInit {
    return switch (tree.nodeTag(node)) {
        .array_init_one, .array_init_one_comma => tree.arrayInitOne(buffer[0..1], node),
        .array_init_dot_two, .array_init_dot_two_comma => tree.arrayInitDotTwo(buffer, node),
        .array_init_dot, .array_init_dot_comma => tree.arrayInitDot(node),
        .array_init, .array_init_comma => tree.arrayInit(node),
        else => null,
    };
}

pub fn fullArrayType(tree: Ast, node: Node.Index) ?full.ArrayType {
    return switch (tree.nodeTag(node)) {
        .array_type => tree.arrayType(node),
        .array_type_sentinel => tree.arrayTypeSentinel(node),
        else => null,
    };
}

pub fn fullPtrType(tree: Ast, node: Node.Index) ?full.PtrType {
    return switch (tree.nodeTag(node)) {
        .ptr_type_aligned => tree.ptrTypeAligned(node),
        .ptr_type_sentinel => tree.ptrTypeSentinel(node),
        .ptr_type => tree.ptrType(node),
        .ptr_type_bit_range => tree.ptrTypeBitRange(node),
        else => null,
    };
}

pub fn fullSlice(tree: Ast, node: Node.Index) ?full.Slice {
    return switch (tree.nodeTag(node)) {
        .slice_open => tree.sliceOpen(node),
        .slice => tree.slice(node),
        .slice_sentinel => tree.sliceSentinel(node),
        else => null,
    };
}

pub fn fullContainerDecl(tree: Ast, buffer: *[2]Ast.Node.Index, node: Node.Index) ?full.ContainerDecl {
    return switch (tree.nodeTag(node)) {
        .root => tree.containerDeclRoot(),
        .container_decl, .container_decl_trailing => tree.containerDecl(node),
        .container_decl_arg, .container_decl_arg_trailing => tree.containerDeclArg(node),
        .container_decl_two, .container_decl_two_trailing => tree.containerDeclTwo(buffer, node),
        .tagged_union, .tagged_union_trailing => tree.taggedUnion(node),
        .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => tree.taggedUnionEnumTag(node),
        .tagged_union_two, .tagged_union_two_trailing => tree.taggedUnionTwo(buffer, node),
        else => null,
    };
}

pub fn fullSwitch(tree: Ast, node: Node.Index) ?full.Switch {
    return switch (tree.nodeTag(node)) {
        .@"switch", .switch_comma => tree.switchFull(node),
        else => null,
    };
}

pub fn fullSwitchCase(tree: Ast, node: Node.Index) ?full.SwitchCase {
    return switch (tree.nodeTag(node)) {
        .switch_case_one, .switch_case_inline_one => tree.switchCaseOne(node),
        .switch_case, .switch_case_inline => tree.switchCase(node),
        else => null,
    };
}

pub fn fullAsm(tree: Ast, node: Node.Index) ?full.Asm {
    return switch (tree.nodeTag(node)) {
        .asm_simple => tree.asmSimple(node),
        .@"asm" => tree.asmFull(node),
        else => null,
    };
}

pub fn fullCall(tree: Ast, buffer: *[1]Ast.Node.Index, node: Node.Index) ?full.Call {
    return switch (tree.nodeTag(node)) {
        .call, .call_comma => tree.callFull(node),
        .call_one, .call_one_comma => tree.callOne(buffer, node),
        else => null,
    };
}

pub fn builtinCallParams(tree: Ast, buffer: *[2]Ast.Node.Index, node: Ast.Node.Index) ?[]const Node.Index {
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node),
        .builtin_call, .builtin_call_comma => tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index),
        else => null,
    };
}

pub fn blockStatements(tree: Ast, buffer: *[2]Ast.Node.Index, node: Ast.Node.Index) ?[]const Node.Index {
    return switch (tree.nodeTag(node)) {
        .block_two, .block_two_semicolon => loadOptionalNodesIntoBuffer(2, buffer, tree.nodeData(node).opt_node_and_opt_node),
        .block, .block_semicolon => tree.extraDataSlice(tree.nodeData(node).extra_range, Node.Index),
        else => null,
    };
}

/// Fully assembled AST node information.
pub const full = struct {
    pub const VarDecl = struct {
        visib_token: ?TokenIndex,
        extern_export_token: ?TokenIndex,
        lib_name: ?TokenIndex,
        threadlocal_token: ?TokenIndex,
        comptime_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            mut_token: TokenIndex,
            type_node: Node.OptionalIndex,
            align_node: Node.OptionalIndex,
            addrspace_node: Node.OptionalIndex,
            section_node: Node.OptionalIndex,
            init_node: Node.OptionalIndex,
        };

        pub fn firstToken(var_decl: VarDecl) TokenIndex {
            return var_decl.visib_token orelse
                var_decl.extern_export_token orelse
                var_decl.threadlocal_token orelse
                var_decl.comptime_token orelse
                var_decl.ast.mut_token;
        }
    };

    pub const AssignDestructure = struct {
        comptime_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            variables: []const Node.Index,
            equal_token: TokenIndex,
            value_expr: Node.Index,
        };
    };

    pub const If = struct {
        /// Points to the first token after the `|`. Will either be an identifier or
        /// a `*` (with an identifier immediately after it).
        payload_token: ?TokenIndex,
        /// Points to the identifier after the `|`.
        error_token: ?TokenIndex,
        /// Populated only if else_expr != .none.
        else_token: TokenIndex,
        ast: Components,

        pub const Components = struct {
            if_token: TokenIndex,
            cond_expr: Node.Index,
            then_expr: Node.Index,
            else_expr: Node.OptionalIndex,
        };
    };

    pub const While = struct {
        ast: Components,
        inline_token: ?TokenIndex,
        label_token: ?TokenIndex,
        payload_token: ?TokenIndex,
        error_token: ?TokenIndex,
        /// Populated only if else_expr != none.
        else_token: TokenIndex,

        pub const Components = struct {
            while_token: TokenIndex,
            cond_expr: Node.Index,
            cont_expr: Node.OptionalIndex,
            then_expr: Node.Index,
            else_expr: Node.OptionalIndex,
        };
    };

    pub const For = struct {
        ast: Components,
        inline_token: ?TokenIndex,
        label_token: ?TokenIndex,
        payload_token: TokenIndex,
        /// Populated only if else_expr != .none.
        else_token: ?TokenIndex,

        pub const Components = struct {
            for_token: TokenIndex,
            inputs: []const Node.Index,
            then_expr: Node.Index,
            else_expr: Node.OptionalIndex,
        };
    };

    pub const ContainerField = struct {
        comptime_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            main_token: TokenIndex,
            /// Can only be `.none` after calling `convertToNonTupleLike`.
            type_expr: Node.OptionalIndex,
            align_expr: Node.OptionalIndex,
            value_expr: Node.OptionalIndex,
            tuple_like: bool,
        };

        pub fn firstToken(cf: ContainerField) TokenIndex {
            return cf.comptime_token orelse cf.ast.main_token;
        }

        pub fn convertToNonTupleLike(cf: *ContainerField, tree: *const Ast) void {
            if (!cf.ast.tuple_like) return;
            if (tree.nodeTag(cf.ast.type_expr.unwrap().?) != .identifier) return;

            cf.ast.type_expr = .none;
            cf.ast.tuple_like = false;
        }
    };

    pub const FnProto = struct {
        visib_token: ?TokenIndex,
        extern_export_inline_token: ?TokenIndex,
        lib_name: ?TokenIndex,
        name_token: ?TokenIndex,
        lparen: TokenIndex,
        ast: Components,

        pub const Components = struct {
            proto_node: Node.Index,
            fn_token: TokenIndex,
            return_type: Node.OptionalIndex,
            params: []const Node.Index,
            align_expr: Node.OptionalIndex,
            addrspace_expr: Node.OptionalIndex,
            section_expr: Node.OptionalIndex,
            callconv_expr: Node.OptionalIndex,
        };

        pub const Param = struct {
            first_doc_comment: ?TokenIndex,
            name_token: ?TokenIndex,
            comptime_noalias: ?TokenIndex,
            anytype_ellipsis3: ?TokenIndex,
            type_expr: ?Node.Index,
        };

        pub fn firstToken(fn_proto: FnProto) TokenIndex {
            return fn_proto.visib_token orelse
                fn_proto.extern_export_inline_token orelse
                fn_proto.ast.fn_token;
        }

        /// Abstracts over the fact that anytype and ... are not included
        /// in the params slice, since they are simple identifiers and
        /// not sub-expressions.
        pub const Iterator = struct {
            tree: *const Ast,
            fn_proto: *const FnProto,
            param_i: usize,
            tok_i: TokenIndex,
            tok_flag: bool,

            pub fn next(it: *Iterator) ?Param {
                const tree = it.tree;
                while (true) {
                    var first_doc_comment: ?TokenIndex = null;
                    var comptime_noalias: ?TokenIndex = null;
                    var name_token: ?TokenIndex = null;
                    if (!it.tok_flag) {
                        if (it.param_i >= it.fn_proto.ast.params.len) {
                            return null;
                        }
                        const param_type = it.fn_proto.ast.params[it.param_i];
                        var tok_i = tree.firstToken(param_type) - 1;
                        while (true) : (tok_i -= 1) switch (tree.tokenTag(tok_i)) {
                            .colon => continue,
                            .identifier => name_token = tok_i,
                            .doc_comment => first_doc_comment = tok_i,
                            .keyword_comptime, .keyword_noalias => comptime_noalias = tok_i,
                            else => break,
                        };
                        it.param_i += 1;
                        it.tok_i = tree.lastToken(param_type) + 1;
                        // Look for anytype and ... params afterwards.
                        if (tree.tokenTag(it.tok_i) == .comma) {
                            it.tok_i += 1;
                        }
                        it.tok_flag = true;
                        return Param{
                            .first_doc_comment = first_doc_comment,
                            .comptime_noalias = comptime_noalias,
                            .name_token = name_token,
                            .anytype_ellipsis3 = null,
                            .type_expr = param_type,
                        };
                    }
                    if (tree.tokenTag(it.tok_i) == .comma) {
                        it.tok_i += 1;
                    }
                    if (tree.tokenTag(it.tok_i) == .r_paren) {
                        return null;
                    }
                    if (tree.tokenTag(it.tok_i) == .doc_comment) {
                        first_doc_comment = it.tok_i;
                        while (tree.tokenTag(it.tok_i) == .doc_comment) {
                            it.tok_i += 1;
                        }
                    }
                    switch (tree.tokenTag(it.tok_i)) {
                        .ellipsis3 => {
                            it.tok_flag = false; // Next iteration should return null.
                            return Param{
                                .first_doc_comment = first_doc_comment,
                                .comptime_noalias = null,
                                .name_token = null,
                                .anytype_ellipsis3 = it.tok_i,
                                .type_expr = null,
                            };
                        },
                        .keyword_noalias, .keyword_comptime => {
                            comptime_noalias = it.tok_i;
                            it.tok_i += 1;
                        },
                        else => {},
                    }
                    if (tree.tokenTag(it.tok_i) == .identifier and
                        tree.tokenTag(it.tok_i + 1) == .colon)
                    {
                        name_token = it.tok_i;
                        it.tok_i += 2;
                    }
                    if (tree.tokenTag(it.tok_i) == .keyword_anytype) {
                        it.tok_i += 1;
                        return Param{
                            .first_doc_comment = first_doc_comment,
                            .comptime_noalias = comptime_noalias,
                            .name_token = name_token,
                            .anytype_ellipsis3 = it.tok_i - 1,
                            .type_expr = null,
                        };
                    }
                    it.tok_flag = false;
                }
            }
        };

        pub fn iterate(fn_proto: *const FnProto, tree: *const Ast) Iterator {
            return .{
                .tree = tree,
                .fn_proto = fn_proto,
                .param_i = 0,
                .tok_i = fn_proto.lparen + 1,
                .tok_flag = true,
            };
        }
    };

    pub const StructInit = struct {
        ast: Components,

        pub const Components = struct {
            lbrace: TokenIndex,
            fields: []const Node.Index,
            type_expr: Node.OptionalIndex,
        };
    };

    pub const ArrayInit = struct {
        ast: Components,

        pub const Components = struct {
            lbrace: TokenIndex,
            elements: []const Node.Index,
            type_expr: Node.OptionalIndex,
        };
    };

    pub const ArrayType = struct {
        ast: Components,

        pub const Components = struct {
            lbracket: TokenIndex,
            elem_count: Node.Index,
            sentinel: Node.OptionalIndex,
            elem_type: Node.Index,
        };
    };

    pub const PtrType = struct {
        size: std.lang.Type.Pointer.Size,
        allowzero_token: ?TokenIndex,
        const_token: ?TokenIndex,
        volatile_token: ?TokenIndex,
        duplicate_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            main_token: TokenIndex,
            align_node: Node.OptionalIndex,
            addrspace_node: Node.OptionalIndex,
            sentinel: Node.OptionalIndex,
            bit_range_start: Node.OptionalIndex,
            bit_range_end: Node.OptionalIndex,
            child_type: Node.Index,
        };
    };

    pub const Slice = struct {
        ast: Components,

        pub const Components = struct {
            sliced: Node.Index,
            lbracket: TokenIndex,
            start: Node.Index,
            end: Node.OptionalIndex,
            sentinel: Node.OptionalIndex,
        };
    };

    pub const ContainerDecl = struct {
        layout_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            main_token: TokenIndex,
            /// Populated when main_token is Keyword_union.
            enum_token: ?TokenIndex,
            members: []const Node.Index,
            arg: Node.OptionalIndex,
        };
    };

    pub const Switch = struct {
        ast: Components,
        label_token: ?TokenIndex,

        pub const Components = struct {
            switch_token: TokenIndex,
            condition: Node.Index,
            cases: []const Node.Index,
        };
    };

    pub const SwitchCase = struct {
        inline_token: ?TokenIndex,
        /// Points to the first token after the `|`. Will either be an identifier or
        /// a `*` (with an identifier immediately after it).
        payload_token: ?TokenIndex,
        ast: Components,

        pub const Components = struct {
            /// If empty, this is an else case
            values: []const Node.Index,
            arrow_token: TokenIndex,
            target_expr: Node.Index,
        };
    };

    pub const Asm = struct {
        ast: Components,
        volatile_token: ?TokenIndex,
        outputs: []const Node.Index,
        inputs: []const Node.Index,

        pub const Components = struct {
            asm_token: TokenIndex,
            template: Node.Index,
            items: []const Node.Index,
            clobbers: Node.OptionalIndex,
            rparen: TokenIndex,
        };
    };

    pub const Call = struct {
        ast: Components,

        pub const Components = struct {
            lparen: TokenIndex,
            fn_expr: Node.Index,
            params: []const Node.Index,
        };
    };
};

pub const Error = struct {
    tag: Tag,
    is_note: bool = false,
    /// True if `token` points to the token before the token causing an issue.
    token_is_prev: bool = false,
    token: TokenIndex,
    extra: union {
        none: void,
        expected_tag: Token.Tag,
        offset: usize,
    } = .{ .none = {} },

    pub const Tag = enum {
        chained_comparison_operators,
        decl_between_fields,
        expected_block,
        expected_block_or_assignment,
        expected_block_or_expr,
        expected_block_or_field,
        expected_container_members,
        expected_expr,
        expected_expr_or_assignment,
        expected_expr_or_var_decl,
        expected_fn,
        expected_inlinable,
        expected_labelable,
        expected_param_list,
        expected_prefix_expr,
        expected_primary_type_expr,
        expected_pub_item,
        expected_return_type,
        expected_semi_or_else,
        expected_semi_or_lbrace,
        expected_statement,
        expected_suffix_op,
        expected_type_expr,
        expected_var_decl,
        expected_var_decl_or_fn,
        expected_loop_payload,
        expected_container,
        extern_fn_body,
        extra_addrspace_qualifier,
        extra_align_qualifier,
        ptr_mod_on_array_child_type,
        invalid_bit_range,
        same_line_doc_comment,
        unattached_doc_comment,
        test_doc_comment,
        comptime_doc_comment,
        varargs_nonfinal,
        expected_semi_after_decl,
        expected_semi_after_stmt,
        expected_comma_after_field,
        expected_comma_after_arg,
        expected_comma_after_param,
        expected_comma_after_initializer,
        expected_comma_after_switch_prong,
        expected_comma_after_for_operand,
        expected_comma_after_capture,
        expected_initializer,
        mismatched_binary_op_whitespace,
        invalid_ampersand_ampersand,
        c_style_container,
        expected_var_const,
        wrong_equal_var_decl,
        var_const_decl,
        ambiguous_operator_precedence,
        previous_ambiguous_operator,
        hint_operator_precedence_left,
        hint_operator_precedence_right,
        illegal_chained_operators,

        zig_style_container,
        previous_field,
        next_field,

        /// `expected_tag` is populated.
        expected_token,

        /// `offset` is populated
        invalid_byte,
    };
};

/// Index into `extra_data`.
pub const ExtraIndex = enum(u32) {
    _,
};

pub const Node = struct {
    tag: Tag,
    main_token: TokenIndex,
    data: Data,

    /// Index into `nodes`.
    pub const Index = enum(u32) {
        root = 0,
        _,

        pub fn toOptional(i: Index) OptionalIndex {
            const result: OptionalIndex = @fromBackingInt(@intCast(@backingInt(i)));
            assert(result != .none);
            return result;
        }

        pub fn toOffset(base: Index, destination: Index) Offset {
            const base_i64: i64 = @backingInt(base);
            const destination_i64: i64 = @backingInt(destination);
            return @fromBackingInt(@intCast(destination_i64 - base_i64));
        }
    };

    /// Index into `nodes`, or null.
    pub const OptionalIndex = enum(u32) {
        root = 0,
        none = std.math.maxInt(u32),
        _,

        pub fn unwrap(oi: OptionalIndex) ?Index {
            return if (oi == .none) null else @fromBackingInt(@intCast(@backingInt(oi)));
        }

        pub fn fromOptional(oi: ?Index) OptionalIndex {
            return if (oi) |i| i.toOptional() else .none;
        }
    };

    /// A relative node index.
    pub const Offset = enum(i32) {
        zero = 0,
        _,

        pub fn toOptional(o: Offset) OptionalOffset {
            const result: OptionalOffset = @fromBackingInt(@intCast(@backingInt(o)));
            assert(result != .none);
            return result;
        }

        pub fn toAbsolute(offset: Offset, base: Index) Index {
            return @fromBackingInt(@intCast(@as(i64, @backingInt(base)) + @backingInt(offset)));
        }
    };

    /// A relative node index, or null.
    pub const OptionalOffset = enum(i32) {
        none = std.math.maxInt(i32),
        _,

        pub fn unwrap(oo: OptionalOffset) ?Offset {
            return if (oo == .none) null else @fromBackingInt(@intCast(@backingInt(oo)));
        }
    };

    comptime {
        // Goal is to keep this under one byte for efficiency.
        assert(@sizeOf(Tag) == 1);

        if (!std.debug.runtime_safety) {
            assert(@sizeOf(Data) == 8);
        }
    }

    /// The FooComma/FooSemicolon variants exist to ease the implementation of
    /// `Ast.lastToken()`
    pub const Tag = enum {
        /// The root node which is guaranteed to be at `Node.Index.root`.
        /// The meaning of the `data` field depends on whether it is a `.zig` or
        /// `.zon` file.
        ///
        /// The `main_token` field is the first token for the source file.
        root,
        /// `test {}`,
        /// `test "name" {}`,
        /// `test identifier {}`.
        ///
        /// The `data` field is a `.opt_token_and_node`:
        ///   1. a `OptionalTokenIndex` to the test name token (must be string literal or identifier), if any.
        ///   2. a `Node.Index` to the block.
        ///
        /// The `main_token` field is the `test` token.
        test_decl,
        /// The `data` field is a `.extra_and_opt_node`:
        ///   1. a `ExtraIndex` to `GlobalVarDecl`.
        ///   2. a `Node.OptionalIndex` to the initialization expression.
        ///
        /// The `main_token` field is the `var` or `const` token.
        ///
        /// The initialization expression can't be `.none` unless it is part of
        /// a `assign_destructure` node or a parsing error occured.
        global_var_decl,
        /// `var a: b align(c) = d`.
        /// `const main_token: type_node align(align_node) = init_expr`.
        ///
        /// The `data` field is a `.extra_and_opt_node`:
        ///   1. a `ExtraIndex` to `LocalVarDecl`.
        ///   2. a `Node.OptionalIndex` to the initialization expression-
        ///
        /// The `main_token` field is the `var` or `const` token.
        ///
        /// The initialization expression can't be `.none` unless it is part of
        /// a `assign_destructure` node or a parsing error occured.
        local_var_decl,
        /// `var a: b = c`.
        /// `const name_token: type_expr = init_expr`.
        /// Can be local or global.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the type expression, if any.
        ///   2. a `Node.OptionalIndex` to the initialization expression.
        ///
        /// The `main_token` field is the `var` or `const` token.
        ///
        /// The initialization expression can't be `.none` unless it is part of
        /// a `assign_destructure` node or a parsing error occured.
        simple_var_decl,
        /// `var a align(b) = c`.
        /// `const name_token align(align_expr) = init_expr`.
        /// Can be local or global.
        ///
        /// The `data` field is a `.node_and_opt_node`:
        ///   1. a `Node.Index` to the alignment expression.
        ///   2. a `Node.OptionalIndex` to the initialization expression.
        ///
        /// The `main_token` field is the `var` or `const` token.
        ///
        /// The initialization expression can't be `.none` unless it is part of
        /// a `assign_destructure` node or a parsing error occured.
        aligned_var_decl,
        /// `errdefer expr`,
        ///
        /// The `data` field is a `.node` to the deferred expression.
        ///
        /// The `main_token` field is the `errdefer` token.
        @"errdefer",
        /// `defer expr`.
        ///
        /// The `data` field is a `.node` to the deferred expression.
        ///
        /// The `main_token` field is the `defer` token.
        @"defer",
        /// `lhs catch rhs`,
        /// `lhs catch |err| rhs`.
        ///
        /// The `main_token` field is the `catch` token.
        ///
        /// The error payload is determined by looking at the next token after
        /// the `catch` token.
        @"catch",
        /// `lhs.a`.
        ///
        /// The `data` field is a `.node_and_token`:
        ///   1. a `Node.Index` to the left side of the field access.
        ///   2. a `TokenIndex` to the field name identifier.
        ///
        /// The `main_token` field is the `.` token.
        field_access,
        /// `lhs.?`.
        ///
        /// The `data` field is a `.node_and_token`:
        ///   1. a `Node.Index` to the left side of the optional unwrap.
        ///   2. a `TokenIndex` to the `?` token.
        ///
        /// The `main_token` field is the `.` token.
        unwrap_optional,
        /// `lhs == rhs`. The `main_token` field is the `==` token.
        equal_equal,
        /// `lhs != rhs`. The `main_token` field is the `!=` token.
        bang_equal,
        /// `lhs < rhs`. The `main_token` field is the `<` token.
        less_than,
        /// `lhs > rhs`. The `main_token` field is the `>` token.
        greater_than,
        /// `lhs <= rhs`. The `main_token` field is the `<=` token.
        less_or_equal,
        /// `lhs >= rhs`. The `main_token` field is the `>=` token.
        greater_or_equal,
        /// `lhs *= rhs`. The `main_token` field is the `*=` token.
        assign_mul,
        /// `lhs /= rhs`. The `main_token` field is the `/=` token.
        assign_div,
        /// `lhs %= rhs`. The `main_token` field is the `%=` token.
        assign_mod,
        /// `lhs += rhs`. The `main_token` field is the `+=` token.
        assign_add,
        /// `lhs -= rhs`. The `main_token` field is the `-=` token.
        assign_sub,
        /// `lhs <<= rhs`. The `main_token` field is the `<<=` token.
        assign_shl,
        /// `lhs <<|= rhs`. The `main_token` field is the `<<|=` token.
        assign_shl_sat,
        /// `lhs >>= rhs`. The `main_token` field is the `>>=` token.
        assign_shr,
        /// `lhs &= rhs`. The `main_token` field is the `&=` token.
        assign_bit_and,
        /// `lhs ^= rhs`. The `main_token` field is the `^=` token.
        assign_bit_xor,
        /// `lhs |= rhs`. The `main_token` field is the `|=` token.
        assign_bit_or,
        /// `lhs *%= rhs`. The `main_token` field is the `*%=` token.
        assign_mul_wrap,
        /// `lhs +%= rhs`. The `main_token` field is the `+%=` token.
        assign_add_wrap,
        /// `lhs -%= rhs`. The `main_token` field is the `-%=` token.
        assign_sub_wrap,
        /// `lhs *|= rhs`. The `main_token` field is the `*%=` token.
        assign_mul_sat,
        /// `lhs +|= rhs`. The `main_token` field is the `+|=` token.
        assign_add_sat,
        /// `lhs -|= rhs`. The `main_token` field is the `-|=` token.
        assign_sub_sat,
        /// `lhs = rhs`. The `main_token` field is the `=` token.
        assign,
        /// `a, b, ... = rhs`.
        ///
        /// The `data` field is a `.extra_and_node`:
        ///   1. a `ExtraIndex`. Further explained below.
        ///   2. a `Node.Index` to the initialization expression.
        ///
        /// The `main_token` field is the `=` token.
        ///
        /// The `ExtraIndex` stores the following data:
        /// ```
        /// elem_count: u32,
        /// variables: [elem_count]Node.Index,
        /// ```
        ///
        /// Each node in `variables` has one of the following tags:
        ///   - `global_var_decl`
        ///   - `local_var_decl`
        ///   - `simple_var_decl`
        ///   - `aligned_var_decl`
        ///   - Any expression node
        ///
        /// The first 4 tags correspond to a `var` or `const` lhs node (note
        /// that their initialization expression is always `.none`).
        /// An expression node corresponds to a standard assignment LHS (which
        /// must be evaluated as an lvalue). There may be a preceding
        /// `comptime` token, which does not create a corresponding `comptime`
        /// node so must be manually detected.
        assign_destructure,
        /// `lhs || rhs`. The `main_token` field is the `||` token.
        merge_error_sets,
        /// `lhs * rhs`. The `main_token` field is the `*` token.
        mul,
        /// `lhs / rhs`. The `main_token` field is the `/` token.
        div,
        /// `lhs % rhs`. The `main_token` field is the `%` token.
        mod,
        /// `lhs *% rhs`. The `main_token` field is the `*%` token.
        mul_wrap,
        /// `lhs *| rhs`. The `main_token` field is the `*|` token.
        mul_sat,
        /// `lhs + rhs`. The `main_token` field is the `+` token.
        add,
        /// `lhs - rhs`. The `main_token` field is the `-` token.
        sub,
        /// `lhs ++ rhs`. The `main_token` field is the `++` token.
        cat,
        /// `lhs +% rhs`. The `main_token` field is the `+%` token.
        add_wrap,
        /// `lhs -% rhs`. The `main_token` field is the `-%` token.
        sub_wrap,
        /// `lhs +| rhs`. The `main_token` field is the `+|` token.
        add_sat,
        /// `lhs -| rhs`. The `main_token` field is the `-|` token.
        sub_sat,
        /// `lhs << rhs`. The `main_token` field is the `<<` token.
        shl,
        /// `lhs <<| rhs`. The `main_token` field is the `<<|` token.
        shl_sat,
        /// `lhs >> rhs`. The `main_token` field is the `>>` token.
        shr,
        /// `lhs & rhs`. The `main_token` field is the `&` token.
        bit_and,
        /// `lhs ^ rhs`. The `main_token` field is the `^` token.
        bit_xor,
        /// `lhs | rhs`. The `main_token` field is the `|` token.
        bit_or,
        /// `lhs orelse rhs`. The `main_token` field is the `orelse` token.
        @"orelse",
        /// `lhs and rhs`. The `main_token` field is the `and` token.
        bool_and,
        /// `lhs or rhs`. The `main_token` field is the `or` token.
        bool_or,
        /// `!expr`. The `main_token` field is the `!` token.
        bool_not,
        /// `-expr`. The `main_token` field is the `-` token.
        negation,
        /// `~expr`. The `main_token` field is the `~` token.
        bit_not,
        /// `-%expr`. The `main_token` field is the `-%` token.
        negation_wrap,
        /// `&expr`. The `main_token` field is the `&` token.
        address_of,
        /// `try expr`. The `main_token` field is the `try` token.
        @"try",
        /// `?expr`. The `main_token` field is the `?` token.
        optional_type,
        /// `[lhs]rhs`. The `main_token` field is the `[` token.
        array_type,
        /// `[lhs:a]b`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the length expression.
        ///   2. a `ExtraIndex` to `ArrayTypeSentinel`.
        ///
        /// The `main_token` field is the `[` token.
        array_type_sentinel,
        /// `[*]align(lhs) rhs`,
        /// `*align(lhs) rhs`,
        /// `[]rhs`.
        ///
        /// The `data` field is a `.opt_node_and_node`:
        ///   1. a `Node.OptionalIndex` to the alignment expression, if any.
        ///   2. a `Node.Index` to the element type expression.
        ///
        /// The `main_token` is the asterisk if a single item pointer or the
        /// lbracket if a slice, many-item pointer, or C-pointer.
        ptr_type_aligned,
        /// `[*:lhs]rhs`,
        /// `*rhs`,
        /// `[:lhs]rhs`.
        ///
        /// The `data` field is a `.opt_node_and_node`:
        ///   1. a `Node.OptionalIndex` to the sentinel expression, if any.
        ///   2. a `Node.Index` to the element type expression.
        ///
        /// The `main_token` is the asterisk if a single item pointer or the
        /// lbracket if a slice, many-item pointer, or C-pointer.
        ptr_type_sentinel,
        /// The `data` field is a `.extra_and_node`:
        ///   1. a `ExtraIndex` to `PtrType`.
        ///   2. a `Node.Index` to the element type expression.
        ///
        /// The `main_token` is the asterisk if a single item pointer or the
        /// lbracket if a slice, many-item pointer, or C-pointer.
        ptr_type,
        /// The `data` field is a `.extra_and_node`:
        ///   1. a `ExtraIndex` to `PtrTypeBitRange`.
        ///   2. a `Node.Index` to the element type expression.
        ///
        /// The `main_token` is the asterisk if a single item pointer or the
        /// lbracket if a slice, many-item pointer, or C-pointer.
        ptr_type_bit_range,
        /// `lhs[rhs..]`
        ///
        /// The `main_token` field is the `[` token.
        slice_open,
        /// `sliced[start..end]`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the sliced expression.
        ///   2. a `ExtraIndex` to `Slice`.
        ///
        /// The `main_token` field is the `[` token.
        slice,
        /// `sliced[start..end :sentinel]`,
        /// `sliced[start.. :sentinel]`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the sliced expression.
        ///   2. a `ExtraIndex` to `SliceSentinel`.
        ///
        /// The `main_token` field is the `[` token.
        slice_sentinel,
        /// `expr.*`.
        ///
        /// The `data` field is a `.node` to expr.
        ///
        /// The `main_token` field is the `*` token.
        deref,
        /// `lhs[rhs]`.
        ///
        /// The `main_token` field is the `[` token.
        array_access,
        /// `lhs{rhs}`.
        ///
        /// The `main_token` field is the `{` token.
        array_init_one,
        /// Same as `array_init_one` except there is known to be a trailing
        /// comma before the final rbrace.
        array_init_one_comma,
        /// `.{a}`,
        /// `.{a, b}`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first element. Never `.none`
        ///   2. a `Node.OptionalIndex` to the second element, if any.
        ///
        /// The `main_token` field is the `{` token.
        array_init_dot_two,
        /// Same as `array_init_dot_two` except there is known to be a trailing
        /// comma before the final rbrace.
        array_init_dot_two_comma,
        /// `.{a, b, c}`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each element.
        ///
        /// The `main_token` field is the `{` token.
        array_init_dot,
        /// Same as `array_init_dot` except there is known to be a trailing
        /// comma before the final rbrace.
        array_init_dot_comma,
        /// `a{b, c}`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the type expression.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each element.
        ///
        /// The `main_token` field is the `{` token.
        array_init,
        /// Same as `array_init` except there is known to be a trailing comma
        /// before the final rbrace.
        array_init_comma,
        /// `a{.x = b}`, `a{}`.
        ///
        /// The `data` field is a `.node_and_opt_node`:
        ///   1. a `Node.Index` to the type expression.
        ///   2. a `Node.OptionalIndex` to the first field initialization, if any.
        ///
        /// The `main_token` field is the `{` token.
        ///
        /// The field name is determined by looking at the tokens preceding the
        /// field initialization.
        struct_init_one,
        /// Same as `struct_init_one` except there is known to be a trailing comma
        /// before the final rbrace.
        struct_init_one_comma,
        /// `.{.x = a, .y = b}`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first field initialization. Never `.none`
        ///   2. a `Node.OptionalIndex` to the second field initialization, if any.
        ///
        /// The `main_token` field is the '{' token.
        ///
        /// The field name is determined by looking at the tokens preceding the
        /// field initialization.
        struct_init_dot_two,
        /// Same as `struct_init_dot_two` except there is known to be a trailing
        /// comma before the final rbrace.
        struct_init_dot_two_comma,
        /// `.{.x = a, .y = b, .z = c}`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each field initialization.
        ///
        /// The `main_token` field is the `{` token.
        ///
        /// The field name is determined by looking at the tokens preceding the
        /// field initialization.
        struct_init_dot,
        /// Same as `struct_init_dot` except there is known to be a trailing
        /// comma before the final rbrace.
        struct_init_dot_comma,
        /// `a{.x = b, .y = c}`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the type expression.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each field initialization.
        ///
        /// The `main_token` field is the `{` token.
        ///
        /// The field name is determined by looking at the tokens preceding the
        /// field initialization.
        struct_init,
        /// Same as `struct_init` except there is known to be a trailing comma
        /// before the final rbrace.
        struct_init_comma,
        /// `a(b)`, `a()`.
        ///
        /// The `data` field is a `.node_and_opt_node`:
        ///   1. a `Node.Index` to the function expression.
        ///   2. a `Node.OptionalIndex` to the first argument, if any.
        ///
        /// The `main_token` field is the `(` token.
        call_one,
        /// Same as `call_one` except there is known to be a trailing comma
        /// before the final rparen.
        call_one_comma,
        /// `a(b, c, d)`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the function expression.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each argument.
        ///
        /// The `main_token` field is the `(` token.
        call,
        /// Same as `call` except there is known to be a trailing comma before
        /// the final rparen.
        call_comma,
        /// `switch(a) {}`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the switch operand.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each switch case.
        ///
        /// `The `main_token` field` is the identifier of a preceding label, if any; otherwise `switch`.
        @"switch",
        /// Same as `switch` except there is known to be a trailing comma before
        /// the final rbrace.
        switch_comma,
        /// `a => b`,
        /// `else => b`.
        ///
        /// The `data` field is a `.opt_node_and_node`:
        ///   1. a `Node.OptionalIndex` where `.none` means `else`.
        ///   2. a `Node.Index` to the target expression.
        ///
        /// The `main_token` field is the `=>` token.
        switch_case_one,
        /// Same as `switch_case_one` but the case is inline.
        switch_case_inline_one,
        /// `a, b, c => d`.
        ///
        /// The `data` field is a `.extra_and_node`:
        ///   1. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each switch item.
        ///   2. a `Node.Index` to the target expression.
        ///
        /// The `main_token` field is the `=>` token.
        switch_case,
        /// Same as `switch_case` but the case is inline.
        switch_case_inline,
        /// `lhs...rhs`.
        ///
        /// The `main_token` field is the `...` token.
        switch_range,
        /// `while (a) b`,
        /// `while (a) |x| b`.
        while_simple,
        /// `while (a) : (b) c`,
        /// `while (a) |x| : (b) c`.
        while_cont,
        /// `while (a) : (b) c else d`,
        /// `while (a) |x| : (b) c else d`,
        /// `while (a) |x| : (b) c else |y| d`.
        /// The continue expression part `: (b)` may be omitted.
        @"while",
        /// `for (a) b`.
        for_simple,
        /// `for (lhs[0..inputs]) lhs[inputs + 1] else lhs[inputs + 2]`. `For[rhs]`.
        @"for",
        /// `lhs..rhs`, `lhs..`.
        for_range,
        /// `if (a) b`.
        /// `if (b) |x| b`.
        if_simple,
        /// `if (a) b else c`.
        /// `if (a) |x| b else c`.
        /// `if (a) |x| b else |y| d`.
        @"if",
        /// `suspend expr`.
        ///
        /// The `data` field is a `.node` to expr.
        ///
        /// The `main_token` field is the `suspend` token.
        @"suspend",
        /// `resume expr`.
        ///
        /// The `data` field is a `.node` to expr.
        ///
        /// The `main_token` field is the `resume` token.
        @"resume",
        /// `continue :label expr`,
        /// `continue expr`,
        /// `continue :label`,
        /// `continue`.
        ///
        /// The `data` field is a `.opt_token_and_opt_node`:
        ///   1. a `OptionalTokenIndex` to the label identifier, if any.
        ///   2. a `Node.OptionalIndex` to the target expression, if any.
        ///
        /// The `main_token` field is the `continue` token.
        @"continue",
        /// `break :label expr`,
        /// `break expr`,
        /// `break :label`,
        /// `break`.
        ///
        /// The `data` field is a `.opt_token_and_opt_node`:
        ///   1. a `OptionalTokenIndex` to the label identifier, if any.
        ///   2. a `Node.OptionalIndex` to the target expression, if any.
        ///
        /// The `main_token` field is the `break` token.
        @"break",
        /// `return expr`, `return`.
        ///
        /// The `data` field is a `.opt_node` to the return value, if any.
        ///
        /// The `main_token` field is the `return` token.
        @"return",
        /// `fn (a: type_expr) return_type`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first parameter type expression, if any.
        ///   2. a `Node.OptionalIndex` to the return type expression. Can't be
        ///      `.none` unless a parsing error occured.
        ///
        /// The `main_token` field is the `fn` token.
        ///
        /// `anytype` and `...` parameters are omitted from the AST tree.
        /// Extern function declarations use this tag.
        fn_proto_simple,
        /// `fn (a: b, c: d) return_type`.
        ///
        /// The `data` field is a `.extra_and_opt_node`:
        ///   1. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each parameter type expression.
        ///   2. a `Node.OptionalIndex` to the return type expression. Can't be
        ///      `.none` unless a parsing error occured.
        ///
        /// The `main_token` field is the `fn` token.
        ///
        /// `anytype` and `...` parameters are omitted from the AST tree.
        /// Extern function declarations use this tag.
        fn_proto_multi,
        /// `fn (a: b) addrspace(e) linksection(f) callconv(g) return_type`.
        /// zero or one parameters.
        ///
        /// The `data` field is a `.extra_and_opt_node`:
        ///   1. a `Node.ExtraIndex` to `FnProtoOne`.
        ///   2. a `Node.OptionalIndex` to the return type expression. Can't be
        ///      `.none` unless a parsing error occured.
        ///
        /// The `main_token` field is the `fn` token.
        ///
        /// `anytype` and `...` parameters are omitted from the AST tree.
        /// Extern function declarations use this tag.
        fn_proto_one,
        /// `fn (a: b, c: d) addrspace(e) linksection(f) callconv(g) return_type`.
        ///
        /// The `data` field is a `.extra_and_opt_node`:
        ///   1. a `Node.ExtraIndex` to `FnProto`.
        ///   2. a `Node.OptionalIndex` to the return type expression. Can't be
        ///      `.none` unless a parsing error occured.
        ///
        /// The `main_token` field is the `fn` token.
        ///
        /// `anytype` and `...` parameters are omitted from the AST tree.
        /// Extern function declarations use this tag.
        fn_proto,
        /// Extern function declarations use the fn_proto tags rather than this one.
        ///
        /// The `data` field is a `.node_and_node`:
        ///   1. a `Node.Index` to `fn_proto_*`.
        ///   2. a `Node.Index` to function body block.
        ///
        /// The `main_token` field is the `fn` token.
        fn_decl,
        /// `anyframe->return_type`.
        ///
        /// The `data` field is a `.token_and_node`:
        ///   1. a `TokenIndex` to the `->` token.
        ///   2. a `Node.Index` to the function frame return type expression.
        ///
        /// The `main_token` field is the `anyframe` token.
        anyframe_type,
        /// The `data` field is unused.
        anyframe_literal,
        /// The `data` field is unused.
        char_literal,
        /// The `data` field is unused.
        number_literal,
        /// The `data` field is unused.
        unreachable_literal,
        /// The `data` field is unused.
        ///
        /// Most identifiers will not have explicit AST nodes, however for
        /// expressions which could be one of many different kinds of AST nodes,
        /// there will be an identifier AST node for it.
        identifier,
        /// `.foo`.
        ///
        /// The `data` field is unused.
        ///
        /// The `main_token` field is the identifier.
        enum_literal,
        /// The `data` field is unused.
        ///
        /// The `main_token` field is the string literal token.
        string_literal,
        /// The `data` field is a `.token_and_token`:
        ///   1. a `TokenIndex` to the first `.multiline_string_literal_line` token.
        ///   2. a `TokenIndex` to the last `.multiline_string_literal_line` token.
        ///
        /// The `main_token` field is the first token index (redundant with `data`).
        multiline_string_literal,
        /// `(expr)`.
        ///
        /// The `data` field is a `.node_and_token`:
        ///   1. a `Node.Index` to the sub-expression
        ///   2. a `TokenIndex` to the `)` token.
        ///
        /// The `main_token` field is the `(` token.
        grouped_expression,
        /// `@a(b, c)`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first argument, if any.
        ///   2. a `Node.OptionalIndex` to the second argument, if any.
        ///
        /// The `main_token` field is the builtin token.
        builtin_call_two,
        /// Same as `builtin_call_two` except there is known to be a trailing comma
        /// before the final rparen.
        builtin_call_two_comma,
        /// `@a(b, c, d)`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each argument.
        ///
        /// The `main_token` field is the builtin token.
        builtin_call,
        /// Same as `builtin_call` except there is known to be a trailing comma
        /// before the final rparen.
        builtin_call_comma,
        /// `error{a, b}`.
        ///
        /// The `data` field is a `.token_and_token`:
        ///   1. a `TokenIndex` to the `{` token.
        ///   2. a `TokenIndex` to the `}` token.
        ///
        /// The `main_token` field is the `error`.
        error_set_decl,
        /// `struct {}`, `union {}`, `opaque {}`, `enum {}`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each container member.
        ///
        /// The `main_token` field is the `struct`, `union`, `opaque` or `enum` token.
        container_decl,
        /// Same as `container_decl` except there is known to be a trailing
        /// comma before the final rbrace.
        container_decl_trailing,
        /// `struct {lhs, rhs}`, `union {lhs, rhs}`, `opaque {lhs, rhs}`, `enum {lhs, rhs}`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first container member, if any.
        ///   2. a `Node.OptionalIndex` to the second container member, if any.
        ///
        /// The `main_token` field is the `struct`, `union`, `opaque` or `enum` token.
        container_decl_two,
        /// Same as `container_decl_two` except there is known to be a trailing
        /// comma before the final rbrace.
        container_decl_two_trailing,
        /// `struct(arg)`, `union(arg)`, `enum(arg)`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to arg.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each container member.
        ///
        /// The `main_token` field is the `struct`, `union` or `enum` token.
        container_decl_arg,
        /// Same as `container_decl_arg` except there is known to be a trailing
        /// comma before the final rbrace.
        container_decl_arg_trailing,
        /// `union(enum) {}`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each container member.
        ///
        /// The `main_token` field is the `union` token.
        ///
        /// A tagged union with explicitly provided enums will instead be
        /// represented by `container_decl_arg`.
        tagged_union,
        /// Same as `tagged_union` except there is known to be a trailing comma
        /// before the final rbrace.
        tagged_union_trailing,
        /// `union(enum) {lhs, rhs}`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first container member, if any.
        ///   2. a `Node.OptionalIndex` to the second container member, if any.
        ///
        /// The `main_token` field is the `union` token.
        ///
        /// A tagged union with explicitly provided enums will instead be
        /// represented by `container_decl_arg`.
        tagged_union_two,
        /// Same as `tagged_union_two` except there is known to be a trailing
        /// comma before the final rbrace.
        tagged_union_two_trailing,
        /// `union(enum(arg)) {}`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to arg.
        ///   2. a `ExtraIndex` to a `SubRange` that stores a `Node.Index` for
        ///      each container member.
        ///
        /// The `main_token` field is the `union` token.
        tagged_union_enum_tag,
        /// Same as `tagged_union_enum_tag` except there is known to be a
        /// trailing comma before the final rbrace.
        tagged_union_enum_tag_trailing,
        /// `a: lhs = rhs,`,
        /// `a: lhs,`.
        ///
        /// The `data` field is a `.node_and_opt_node`:
        ///   1. a `Node.Index` to the field type expression.
        ///   2. a `Node.OptionalIndex` to the default value expression, if any.
        ///
        /// The `main_token` field is the field name identifier.
        ///
        /// `lastToken()` does not include the possible trailing comma.
        container_field_init,
        /// `a: lhs align(rhs),`.
        ///
        /// The `data` field is a `.node_and_node`:
        ///   1. a `Node.Index` to the field type expression.
        ///   2. a `Node.Index` to the alignment expression.
        ///
        /// The `main_token` field is the field name identifier.
        ///
        /// `lastToken()` does not include the possible trailing comma.
        container_field_align,
        /// `a: lhs align(c) = d,`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to the field type expression.
        ///   2. a `ExtraIndex` to `ContainerField`.
        ///
        /// The `main_token` field is the field name identifier.
        ///
        /// `lastToken()` does not include the possible trailing comma.
        container_field,
        /// `comptime expr`.
        ///
        /// The `data` field is a `.node` to expr.
        ///
        /// The `main_token` field is the `comptime` token.
        @"comptime",
        /// `nosuspend expr`.
        ///
        /// The `data` field is a `.node` to expr.
        ///
        /// The `main_token` field is the `nosuspend` token.
        @"nosuspend",
        /// `{lhs rhs}`.
        ///
        /// The `data` field is a `.opt_node_and_opt_node`:
        ///   1. a `Node.OptionalIndex` to the first statement, if any.
        ///   2. a `Node.OptionalIndex` to the second statement, if any.
        ///
        /// The `main_token` field is the `{` token.
        block_two,
        /// Same as `block_two` except there is known to be a trailing
        /// comma before the final rbrace.
        block_two_semicolon,
        /// `{a b}`.
        ///
        /// The `data` field is a `.extra_range` that stores a `Node.Index` for
        /// each statement.
        ///
        /// The `main_token` field is the `{` token.
        block,
        /// Same as `block` except there is known to be a trailing comma before
        /// the final rbrace.
        block_semicolon,
        /// `asm(a)`.
        ///
        /// The `main_token` field is the `asm` token.
        asm_simple,
        /// `asm(a, b)`.
        ///
        /// The `data` field is a `.node_and_extra`:
        ///   1. a `Node.Index` to a.
        ///   2. a `ExtraIndex` to `Asm`.
        ///
        /// The `main_token` field is the `asm` token.
        @"asm",
        /// `[a] "b" (c)`.
        /// `[a] "b" (-> lhs)`.
        ///
        /// The `data` field is a `.opt_node_and_token`:
        ///   1. a `Node.OptionalIndex` to lhs, if any.
        ///   2. a `TokenIndex` to the `)` token.
        ///
        /// The `main_token` field is `a`.
        asm_output,
        /// `[a] "b" (lhs)`.
        ///
        /// The `data` field is a `.node_and_token`:
        ///   1. a `Node.Index` to lhs.
        ///   2. a `TokenIndex` to the `)` token.
        ///
        /// The `main_token` field is `a`.
        asm_input,
        /// `error.a`.
        ///
        /// The `data` field is unused.
        ///
        /// The `main_token` field is `error` token.
        error_value,
        /// `lhs!rhs`.
        ///
        /// The `main_token` field is the `!` token.
        error_union,

        pub fn isContainerField(tag: Tag) bool {
            return switch (tag) {
                .container_field_init,
                .container_field_align,
                .container_field,
                => true,

                else => false,
            };
        }
    };

    pub const Data = union {
        node: Index,
        opt_node: OptionalIndex,
        token: TokenIndex,
        node_and_node: struct { Index, Index },
        opt_node_and_opt_node: struct { OptionalIndex, OptionalIndex },
        node_and_opt_node: struct { Index, OptionalIndex },
        opt_node_and_node: struct { OptionalIndex, Index },
        node_and_extra: struct { Index, ExtraIndex },
        extra_and_node: struct { ExtraIndex, Index },
        extra_and_opt_node: struct { ExtraIndex, OptionalIndex },
        node_and_token: struct { Index, TokenIndex },
        token_and_node: struct { TokenIndex, Index },
        token_and_token: struct { TokenIndex, TokenIndex },
        opt_node_and_token: struct { OptionalIndex, TokenIndex },
        opt_token_and_node: struct { OptionalTokenIndex, Index },
        opt_token_and_opt_node: struct { OptionalTokenIndex, OptionalIndex },
        opt_token_and_opt_token: struct { OptionalTokenIndex, OptionalTokenIndex },
        @"for": struct { ExtraIndex, For },
        extra_range: SubRange,
    };

    pub const LocalVarDecl = struct {
        type_node: Index,
        align_node: Index,
    };

    pub const ArrayTypeSentinel = struct {
        sentinel: Index,
        elem_type: Index,
    };

    pub const PtrType = struct {
        sentinel: OptionalIndex,
        align_node: OptionalIndex,
        addrspace_node: OptionalIndex,
    };

    pub const PtrTypeBitRange = struct {
        sentinel: OptionalIndex,
        align_node: Index,
        addrspace_node: OptionalIndex,
        bit_range_start: Index,
        bit_range_end: Index,
    };

    pub const SubRange = struct {
        /// Index into extra_data.
        start: ExtraIndex,
        /// Index into extra_data.
        end: ExtraIndex,
    };

    pub const If = struct {
        then_expr: Index,
        else_expr: Index,
    };

    pub const ContainerField = struct {
        align_expr: Index,
        value_expr: Index,
    };

    pub const GlobalVarDecl = struct {
        /// Populated if there is an explicit type ascription.
        type_node: OptionalIndex,
        /// Populated if align(A) is present.
        align_node: OptionalIndex,
        /// Populated if addrspace(A) is present.
        addrspace_node: OptionalIndex,
        /// Populated if linksection(A) is present.
        section_node: OptionalIndex,
    };

    pub const Slice = struct {
        start: Index,
        end: Index,
    };

    pub const SliceSentinel = struct {
        start: Index,
        /// May be .none if the slice is "open"
        end: OptionalIndex,
        sentinel: Index,
    };

    pub const While = struct {
        cont_expr: OptionalIndex,
        then_expr: Index,
        else_expr: Index,
    };

    pub const WhileCont = struct {
        cont_expr: Index,
        then_expr: Index,
    };

    pub const For = bitpack struct(u32) {
        inputs: u31,
        has_else: bool,
    };

    pub const FnProtoOne = struct {
        /// Populated if there is exactly 1 parameter. Otherwise there are 0 parameters.
        param: OptionalIndex,
        /// Populated if align(A) is present.
        align_expr: OptionalIndex,
        /// Populated if addrspace(A) is present.
        addrspace_expr: OptionalIndex,
        /// Populated if linksection(A) is present.
        section_expr: OptionalIndex,
        /// Populated if callconv(A) is present.
        callconv_expr: OptionalIndex,
    };

    pub const FnProto = struct {
        params_start: ExtraIndex,
        params_end: ExtraIndex,
        /// Populated if align(A) is present.
        align_expr: OptionalIndex,
        /// Populated if addrspace(A) is present.
        addrspace_expr: OptionalIndex,
        /// Populated if linksection(A) is present.
        section_expr: OptionalIndex,
        /// Populated if callconv(A) is present.
        callconv_expr: OptionalIndex,
    };

    pub const Asm = struct {
        items_start: ExtraIndex,
        items_end: ExtraIndex,
        clobbers: OptionalIndex,
        /// Needed to make lastToken() work.
        rparen: TokenIndex,
    };
};

pub fn nodeToSpan(tree: *const Ast, node: Ast.Node.Index) Span {
    return tokensToSpan(
        tree,
        tree.firstToken(node),
        tree.lastToken(node),
        tree.nodeMainToken(node),
    );
}

pub fn tokenToSpan(tree: *const Ast, token: Ast.TokenIndex) Span {
    return tokensToSpan(tree, token, token, token);
}

pub fn tokensToSpan(tree: *const Ast, start: Ast.TokenIndex, end: Ast.TokenIndex, main: Ast.TokenIndex) Span {
    var start_tok = start;
    var end_tok = end;

    if (tree.tokensOnSameLine(start, end)) {
        // do nothing
    } else if (tree.tokensOnSameLine(start, main)) {
        end_tok = main;
    } else if (tree.tokensOnSameLine(main, end)) {
        start_tok = main;
    } else {
        start_tok = main;
        end_tok = main;
    }
    const start_off = tree.tokenStart(start_tok);
    const end_off = tree.tokenStart(end_tok) + @as(u32, @intCast(tree.tokenSlice(end_tok).len));
    return Span{ .start = start_off, .end = end_off, .main = tree.tokenStart(main) };
}

// --- Round-trip tests for incremental `update()` ---
//
// Each test applies edits through the same protocol zigscient drives
// (mutate `bytes` keeping the NUL sentinel, record the prev length, express
// each replaced range in the state produced by the preceding ranges - LSP
// didChange sequential semantics), then asserts the incremental result
// matches a fresh full parse of the edited source.

const test_source =
    \\const std = @import("std");
    \\
    \\const Point = struct {
    \\    x: i32,
    \\    y: i32,
    \\};
    \\
    \\pub fn add(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\
    \\const value: u8 = 42;
    \\// trailing note
;

// Shapes the base fixture never produces: doc comments (file-leading,
// pre-decl, and field-level), a quoted string literal, and multi-line
// `\\` string lines (each a separate multiline_string_literal_line
// token). No trailing newline, like test_source.
const shape_source =
    \\/// Doc for the whole fixture.
    \\const Shape = struct {
    \\    name: []const u8 = "std lib",
    \\    /// Doc for a field.
    \\    size: u32 = 42,
    \\};
    \\/// Doc for multi.
    \\const multi =
    \\\\first line
    \\\\second line
    \\;
    \\// trailing note
;

fn bytesWithNul(gpa: Allocator, source: []const u8) !std.ArrayList(u8) {
    var bytes: std.ArrayList(u8) = try .initCapacity(gpa, source.len + 1);
    bytes.appendSliceAssumeCapacity(source);
    bytes.appendAssumeCapacity(0);
    return bytes;
}

/// Same as bytesWithNul, but every `\n` becomes `\r\n` (the `\r` is
/// inserted before each newline; the NUL sentinel is unaffected).
fn bytesWithNulCrlf(gpa: Allocator, source: []const u8) !std.ArrayList(u8) {
    var bytes: std.ArrayList(u8) = try .initCapacity(gpa, source.len * 2 + 1);
    for (source) |c| {
        if (c == '\n') bytes.appendAssumeCapacity('\r');
        bytes.appendAssumeCapacity(c);
    }
    bytes.appendAssumeCapacity(0);
    return bytes;
}

fn expectMatchesFreshParse(gpa: Allocator, ast: *Ast) !void {
    var fresh = try createFromBytesArray(gpa, try bytesWithNul(gpa, ast.source), ast.kind, ast.mode);
    defer fresh.destroy();

    try testing.expectEqual(@as(usize, 0), fresh.errors.len);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
    try testing.expectEqual(fresh.tokens.len, ast.tokens.len);
    try testing.expectEqualSlices(Token.Tag, fresh.tokens.items(.tag), ast.tokens.items(.tag));
    try testing.expectEqualSlices(ByteOffset, fresh.tokens.items(.start), ast.tokens.items(.start));
    try testing.expectEqual(fresh.nodes.len, ast.nodes.len);
    try testing.expectEqualSlices(Node.Tag, fresh.nodes.items(.tag), ast.nodes.items(.tag));
    try testing.expectEqualSlices(TokenIndex, fresh.nodes.items(.main_token), ast.nodes.items(.main_token));
    // Node.Data is an untagged union: no ==, no switch, no activeTag, and raw
    // bytes are unsafe (padding is garbage where the parser writes .data
    // undefined, e.g. the root node before patching). Spans are derived
    // through .data via firstToken/lastToken, so comparing them exercises
    // the data without guessing variants.
    for (0..fresh.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(@as(u32, @intCast(i))));
        try testing.expectEqual(fresh.nodeToSpan(node), ast.nodeToSpan(node));
    }
    try testing.expectEqualSlices(u32, fresh.extra_data, ast.extra_data);
    try testing.expectEqualSlices(Node.Index, fresh.rootDecls(), ast.rootDecls());
    // Checkpoints must match too: a stale root_decl_state only corrupts the
    // NEXT update, so single-edit tests can't catch it by themselves.
    try testing.expectEqual(fresh.root_decl_states.items.len, ast.root_decl_states.items.len);
    for (fresh.root_decl_states.items, ast.root_decl_states.items, 0..) |f_state, a_state, i| {
        if (f_state.node_idx != a_state.node_idx) {
            std.debug.print("root_decl_states node_idx mismatch at {d}\n", .{i});
            return error.TestUnexpectedResult;
        }
        inline for (.{ "pre", "aft" }) |which| {
            const f_rs = @field(f_state.range, which);
            const a_rs = @field(a_state.range, which);
            try testing.expectEqual(f_rs.nodes_len, a_rs.nodes_len);
            try testing.expectEqual(f_rs.xtra_data_len, a_rs.xtra_data_len);
            try testing.expectEqual(f_rs.token_idx, a_rs.token_idx);
            try testing.expectEqual(f_rs.errors_len, a_rs.errors_len);
            try testing.expectEqual(f_rs.field_state, a_rs.field_state);
            // last_field is `undefined` until the first root-level field is
            // parsed; comparing it while field_state == .none is not safe.
            if (f_rs.field_state != .none) {
                try testing.expectEqual(f_rs.last_field, a_rs.last_field);
            }
        }
    }
}

fn fuzzCompare(gpa: Allocator, ast: *Ast) !void {
    var fresh = try createFromBytesArray(gpa, try bytesWithNul(gpa, ast.source), ast.kind, ast.mode);
    defer fresh.destroy();
    if (fresh.errors.len != 0) {
        // Random edits usually yield invalid Zig. Tokenization is independent
        // of parse errors, so the token list must still match a fresh parse.
        try testing.expectEqual(fresh.tokens.len, ast.tokens.len);
        try testing.expectEqualSlices(Token.Tag, fresh.tokens.items(.tag), ast.tokens.items(.tag));
        try testing.expectEqualSlices(ByteOffset, fresh.tokens.items(.start), ast.tokens.items(.start));
        return;
    }
    // Clean source: the full oracle (also asserts ast.errors.len == 0, so an
    // engine that fails to parse clean source is caught here).
    try expectMatchesFreshParse(gpa, ast);
}

fn editAndUpdate(ast: *Ast, start: usize, end: usize, new_text: []const u8) !void {
    const one = [_]EditRange{.{
        .lo = @intCast(start),
        .hi = @intCast(end),
        .text = new_text,
    }};
    try ast.update(&one);
}

/// One edit expressed in the buffer state at the time it is applied.
const TestEdit = struct {
    start: usize,
    end: usize,
    new_text: []const u8,
};

/// Issues one update with all edits - each start/end in the buffer state
/// after the preceding edit (the sequential contract) - mirroring what
/// zigscient does for a didChange batch.
fn editAndUpdateMulti(ast: *Ast, edits: []const TestEdit) !void {
    var buf: [16]EditRange = undefined;
    assert(edits.len <= buf.len);
    for (edits, 0..) |e, i| {
        buf[i] = .{
            .lo = @intCast(e.start),
            .hi = @intCast(e.end),
            .text = e.new_text,
        };
    }
    try ast.update(buf[0..edits.len]);
}

fn makeTestAst(gpa: Allocator, mode: Mode) !Ast {
    return createFromBytesArray(gpa, try bytesWithNul(gpa, test_source), .zig, mode);
}

fn makeShapeAst(gpa: Allocator, mode: Mode) !Ast {
    return createFromBytesArray(gpa, try bytesWithNul(gpa, shape_source), .zig, mode);
}

test "update: insert decl at start" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    try editAndUpdate(&ast, 0, 0, "const zero: u8 = 0;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: insert decl mid-file" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "pub fn add").?;
    try editAndUpdate(&ast, at, at, "const extra: u8 = 1;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: insert field into struct decl" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "    y: i32,\n").? + "    y: i32,\n".len;
    try editAndUpdate(&ast, at, at, "    z: i32,\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: insert at end" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // The fixture's last line is a comment with no trailing `\n`, so the
    // insert leads with one to terminate the comment and land a real decl
    // at eof.
    try editAndUpdate(&ast, test_source.len, test_source.len, "\nconst tail: u8 = 9;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: delete whole decl mid-file" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const lo = std.mem.indexOf(u8, test_source, "pub fn add").?;
    const hi = std.mem.indexOf(u8, test_source, "const value").?;
    try editAndUpdate(&ast, lo, hi, "");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: delete char floating newline back to edit point" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Deleting a line's last char floats that line's `\n` back to the edit
    // point (byte_lo), exercising updateTokens' step-back over a floated
    // newline. The fixture's final line is a comment with no trailing `\n`,
    // so we delete the LAST struct field's trailing `,`: the closing `}`
    // terminates the field list, so no separator is required after it and
    // the program stays valid.
    const at = std.mem.indexOf(u8, test_source, "    y: i32,\n").? + "    y: i32".len;
    try editAndUpdate(&ast, at, at + 1, "");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: delete newline joining decls" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "};\n").? + "};".len;
    try editAndUpdate(&ast, at, at + 1, "");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: same-length replace" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "pub fn add").? + "pub fn ".len;
    try editAndUpdate(&ast, at, at + "add".len, "sub");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: length-changing replace" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "a: i32").? + "a: ".len;
    try editAndUpdate(&ast, at, at + "i32".len, "isize");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: below threshold falls back to full recreate" {
    const tiny = "const a = 1;";
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, tiny), .zig, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, tiny, "1").?;
    try editAndUpdate(&ast, at, at + 1, "2");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: standard mode rebuilds nodes" {
    var ast = try makeTestAst(testing.allocator, .standard);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "pub fn add").?;
    try editAndUpdate(&ast, at, at, "const extra: u8 = 1;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: zon recreates nodes" {
    const zon_source = "f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)\n";

    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, zon_source), .zon, .extended);
    defer ast.destroy();
    try testing.expectEqual(@as(usize, 0), ast.errors.len);

    const at = std.mem.indexOf(u8, ast.source, "7,") orelse return error.TestUnexpectedResult;
    try editAndUpdate(&ast, at, at + 1, "77");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: chained edits match fresh parse at every step" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // 1. insert before `pub fn add`: reuse path for the decls above it.
    const at_add = std.mem.indexOf(u8, ast.source, "pub fn add").?;
    try editAndUpdate(&ast, at_add, at_add, "const extra: u8 = 1;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 2. length-changing rename inside the inserted decl: the checkpoints of
    //    the earlier decls must have survived step 1's token splice.
    const at_extra = std.mem.indexOf(u8, ast.source, "const extra").?;
    try editAndUpdate(&ast, at_extra + "const ".len, at_extra + "const extra".len, "renamed_identifier");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 3. delete the whole Point struct block (multi-line, before other
    //    decls): reuse selection must shift with the changed decl list.
    const pt_lo = std.mem.indexOf(u8, ast.source, "const Point").?;
    const pt_end = std.mem.indexOf(u8, ast.source[pt_lo..], "};\n").? + pt_lo + "};\n".len;
    try editAndUpdate(&ast, pt_lo, pt_end, "");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 4. append a multi-line decl at the tail. The fixture's last line is a
    //    comment with no trailing newline, so the insert leads with one.
    try editAndUpdate(&ast, ast.source.len, ast.source.len, "\npub fn sub(a: i32, b: i32) i32 {\n    return a - b;\n}\n");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 5. shrink replace inside `const value: u8 = 42;`.
    const at_42 = std.mem.indexOf(u8, ast.source, "42").?;
    try editAndUpdate(&ast, at_42, at_42 + 2, "7");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 6. insert at byte 0: the edit touches the first decl, so
    //    reuseRootDecls declines and the nodes are recreated wholesale.
    try editAndUpdate(&ast, 0, 0, "const first: u8 = 0;\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: two same-line renames in one batch" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const a = std.mem.indexOf(u8, test_source, "a + b").?;
    // Same-length renames of `a` and `b`; the second range is expressed in
    // the state after the first (equal lengths, so no shift).
    try editAndUpdateMulti(&ast, &.{
        .{ .start = a, .end = a + 1, .new_text = "x" },
        .{ .start = a + 4, .end = a + 5, .new_text = "y" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: length-changing rename plus later shrink" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // The first rename grows `a` to `long_name` (+8); the later `42` -> `7`
    // shrink must see every token between the two ranges shifted by +8 - a
    // tail-only shift would corrupt them, and the oracle compares all token
    // starts. The second range's coords are in the post-first-edit state.
    const a_at = std.mem.indexOf(u8, test_source, "return a + b;").? + "return ".len;
    const v42 = std.mem.indexOf(u8, test_source, "= 42;").? + "= ".len;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = a_at, .end = a_at + 1, .new_text = "long_name" },
        .{ .start = v42 + 8, .end = v42 + 8 + 2, .new_text = "7" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: delete at start and insert at end" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Far-apart regions with opposite-signed deltas: delete the whole first
    // line, then append a decl at EOF (coordinates in the post-delete state).
    const line1_len = std.mem.indexOfScalar(u8, test_source, '\n').? + 1;
    const eof = test_source.len;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = 0, .end = line1_len, .new_text = "" },
        .{ .start = eof - line1_len, .end = eof - line1_len, .new_text = "const extra: u8 = 9;" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: two insertions on the same line" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Wrap `a + b` in parens with two zero-length ranges on one line; the
    // retok spans must merge (they share the line's tokens).
    const a = std.mem.indexOf(u8, test_source, "a + b").?;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = a, .end = a, .new_text = "(" },
        .{ .start = a + 6, .end = a + 6, .new_text = ")" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: reverse-order batch" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // The later-in-document edit is listed first: spec-legal (changes apply
    // in array order), and the engine sorts by pre-edit position. The second
    // range's coordinates are unaffected by the first (later in document).
    const a = std.mem.indexOf(u8, test_source, "a + b").?;
    const v42 = std.mem.indexOf(u8, test_source, "= 42;").? + "= ".len;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = v42, .end = v42 + 2, .new_text = "7" },
        .{ .start = a, .end = a + 1, .new_text = "q" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: chained multi-range batches" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Two batches in sequence; the oracle after each catches a checkpoint
    // left stale by the first batch's multi-region surgery.
    const a = std.mem.indexOf(u8, test_source, "a + b").?;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = a, .end = a + 1, .new_text = "x" },
        .{ .start = a + 4, .end = a + 5, .new_text = "y" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
    const c = std.mem.indexOf(u8, ast.source, "return x + y;").? + "return ".len;
    try editAndUpdateMulti(&ast, &.{
        .{ .start = c, .end = c + 1, .new_text = "1" },
        .{ .start = c + 4, .end = c + 5, .new_text = "2" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

fn resolvedSpan(old_lo: ByteOffset, old_hi: ByteOffset) ResolvedRange {
    return .{
        .old_lo = old_lo,
        .old_hi = old_hi,
        .new_lo = old_lo,
        .new_hi = old_hi,
        .new_len = old_hi - old_lo,
        .delta = 0,
    };
}

test "classify: disjoint precise, overlapping wide, ambiguous rebuild" {
    const disjoint = [_]ResolvedRange{ resolvedSpan(0, 5), resolvedSpan(5, 9) }; // touching: disjoint
    try testing.expectEqual(BatchMode.precise, classifyRanges(&disjoint, false));
    const overlapping = [_]ResolvedRange{ resolvedSpan(0, 5), resolvedSpan(3, 9) };
    try testing.expectEqual(BatchMode.wide, classifyRanges(&overlapping, false));
    try testing.expectEqual(BatchMode.rebuild, classifyRanges(&overlapping, true));
}

test "update: overlapping pair decomposes to sequential singles" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Range 0 deletes "42"; range 1's post-delete coords cover the space
    // before the seam and the ';' after it: undoing range 0 stretches its
    // pre-edit span over the deleted region, so the spans overlap and no
    // per-region window exists. The pair decomposes into two single-range
    // updates (their composition is the batch's sequential semantics);
    // the oracle checks the result against a fresh parse.
    const v = std.mem.indexOf(u8, test_source, "42").?;
    try ast.update(&.{
        .{ .lo = @intCast(v), .hi = @intCast(v + 2), .text = "" },
        .{ .lo = @intCast(v - 1), .hi = @intCast(v), .text = " 7" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: seam-straddling pair decomposes to sequential singles" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Delete "42", then replace the seam itself (space + ';'): the range
    // covers bytes from before and after the deleted region in the
    // post-delete state, straddling the seam. Same decomposition.
    const v = std.mem.indexOf(u8, test_source, "42").?;
    try ast.update(&.{
        .{ .lo = @intCast(v), .hi = @intCast(v + 2), .text = "" },
        .{ .lo = @intCast(v - 1), .hi = @intCast(v + 1), .text = " 7;" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: range past eof clamps, sentinel intact" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    const at = std.mem.indexOf(u8, test_source, "= 42;").? + "= ".len;
    // hi overshoots the document by 100 bytes: clamped to the content end,
    // so the tail (through the NUL sentinel's position) is replaced.
    try ast.update(&.{
        .{ .lo = @intCast(at), .hi = @intCast(test_source.len + 100), .text = "1;" },
    });
    try testing.expectEqual(@as(u8, 0), ast.bytes.items[ast.bytes.items.len - 1]);
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: inverted and past-eof ranges clamp to an insertion at eof" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // lo and hi both past the content end, inverted relative to each other:
    // both clamp to the content end, so the text lands after the last byte -
    // the trailing comment simply grows.
    try ast.update(&.{
        .{ .lo = @intCast(test_source.len + 50), .hi = @intCast(test_source.len + 60), .text = " and more" },
    });
    try testing.expect(std.mem.endsWith(u8, ast.source, "// trailing note and more"));
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: edit inside earlier inserted text rebuilds" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Range 0 inserts "XX" into the trailing comment; range 1 points inside
    // that inserted text - no unique pre-edit position, full rebuild path.
    const c = std.mem.indexOf(u8, test_source, "// trailing").? + "//".len;
    try ast.update(&.{
        .{ .lo = @intCast(c), .hi = @intCast(c), .text = "XX" },
        .{ .lo = @intCast(c + 1), .hi = @intCast(c + 2), .text = "" },
    });
    try testing.expect(std.mem.indexOf(u8, ast.source, "//X trailing") != null);
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: overlapping batch equals sequential single-range updates" {
    // A batch's defining semantics are sequential application: range k's
    // coordinates refer to the buffer state the preceding ranges produce.
    // An overlapping two-range batch must land on the state the same two
    // ranges produce as single updates in order — both the decomposed
    // pair path and the window path have to honor it, and a swapped
    // application order lands on different bytes.
    var ast_batch = try makeTestAst(testing.allocator, .extended);
    var ast_seq = try makeTestAst(testing.allocator, .extended);
    defer ast_batch.destroy();
    defer ast_seq.destroy();

    const v = std.mem.indexOf(u8, test_source, "42").?;
    const r0 = EditRange{ .lo = @intCast(v), .hi = @intCast(v + 2), .text = "" };
    const r1 = EditRange{ .lo = @intCast(v - 1), .hi = @intCast(v + 1), .text = " 7;" };
    try ast_batch.update(&.{ r0, r1 });
    try editAndUpdate(&ast_seq, r0.lo, r0.hi, r0.text);
    try editAndUpdate(&ast_seq, r1.lo, r1.hi, r1.text);

    try testing.expectEqualSlices(u8, ast_seq.source, ast_batch.source);
    try testing.expectEqual(ast_seq.tokens.len, ast_batch.tokens.len);
    try testing.expectEqualSlices(ByteOffset, ast_seq.tokens.items(.start), ast_batch.tokens.items(.start));
    try expectMatchesFreshParse(testing.allocator, &ast_batch);
}

test "update: same-line insert+replace keeps the next line's first token" {
    // Fixture stays above the rebuild gate (>=20 bytes, >=20 tokens) so
    // the batch takes the precise path the regression guards.
    const src =
        \\const x = 1;
        \\const y = 2;
        \\const z = 3;
        \\const w = 4;
    ;
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    // The replacement is first in input order (its coordinates predate the
    // insertion); sorting puts the insertion first on their shared line.
    // The merged window's old-frame upper bound must undo every delta on
    // the line -- including the later-sorted replacement's -- or it drops
    // next-line tokens whose final positions sit past the retok span.
    try ast.update(&.{
        .{ .lo = 10, .hi = 11, .text = "222222" }, // '1' on line 1
        .{ .lo = 6, .hi = 6, .text = "QQQQQ" }, // before 'x', same line
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: leading comment prefix does not rewind the retok span" {
    // A plain comment is not a token, so a file can start with a tokenless
    // prefix. When a later range's line start has no token at or before it,
    // the retok must still begin at that line's boundary: starting at byte 0
    // would overlap an earlier group's retok span and emit its tokens twice.
    const src = "// header\n\nconst a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\n";
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    try ast.update(&.{
        .{ .lo = 3, .hi = 9, .text = "header\nconst x = 1;" },
        .{ .lo = 30, .hi = 31, .text = "q" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: leading doc comment is not mistaken for a missing previous token" {
    // A doc comment IS a token, so token 0 can be the previous line's last.
    // The window's first token must advance past it even though its index is
    // 0 -- overlapping the previous group's window underflows the assembly
    // cursor once the overlap assertion is compiled out.
    const src = "//! doc\n\nconst a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\n";
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    try ast.update(&.{
        .{ .lo = 4, .hi = 7, .text = "documentation" },
        .{ .lo = 25, .hi = 26, .text = "q" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: empty batch is a no-op" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    try ast.update(&.{});
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: fuzz random edits match fresh parse" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // Fixed seed: deterministic regression guard. Random printable-byte range
    // edits exercise the incremental splice/shift/step-back against a fresh
    // full parse after every step (chained composition, not single edits).
    var prng = std.Random.DefaultPrng.init(0x9e12345f7bad01);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 300) : (i += 1) {
        const len = ast.source.len;
        if (len == 0 or len > 4096) break; // keep the random walk bounded
        const lo = rand.uintLessThan(usize, len);
        const hi = @min(lo + rand.uintLessThan(usize, 16), len);
        const snip_len = rand.uintLessThan(usize, 17);
        var snip: [17]u8 = undefined;
        for (0..snip_len) |j| {
            snip[j] = 32 + rand.uintLessThan(u8, 95); // printable ASCII
        }
        try editAndUpdate(&ast, lo, hi, snip[0..snip_len]);
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: fuzz three-range batches match fresh parse" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // Three-range batches exercise multi-range assembly beyond the pair
    // cap: out-of-order precise batches, window batches and rebuilds,
    // against the oracle. Range coords are simulated in the state each
    // preceding range produces (spec-legal sequential edits), like the
    // two-range fuzz test.
    var prng = std.Random.DefaultPrng.init(0x3c0de5eed1234567);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const len0 = ast.source.len;
        if (len0 == 0 or len0 > 4096) break; // keep the random walk bounded
        const lo0 = rand.uintLessThan(usize, len0);
        const hi0 = @min(lo0 + rand.uintLessThan(usize, 8), len0);
        var s0: [9]u8 = undefined;
        const n0 = rand.uintLessThan(usize, 9);
        for (0..n0) |j| s0[j] = 32 + rand.uintLessThan(u8, 95);

        const len1 = len0 - (hi0 - lo0) + n0;
        const lo1 = if (len1 == 0) 0 else rand.uintLessThan(usize, len1);
        const hi1 = if (len1 == 0) 0 else @min(lo1 + rand.uintLessThan(usize, 8), len1);
        var s1: [9]u8 = undefined;
        const n1 = rand.uintLessThan(usize, 9);
        for (0..n1) |j| s1[j] = 32 + rand.uintLessThan(u8, 95);

        const len2 = len1 - (hi1 - lo1) + n1;
        const lo2 = if (len2 == 0) 0 else rand.uintLessThan(usize, len2);
        const hi2 = if (len2 == 0) 0 else @min(lo2 + rand.uintLessThan(usize, 8), len2);
        var s2: [9]u8 = undefined;
        const n2 = rand.uintLessThan(usize, 9);
        for (0..n2) |j| s2[j] = 32 + rand.uintLessThan(u8, 95);

        try ast.update(&.{
            .{ .lo = @intCast(lo0), .hi = @intCast(hi0), .text = s0[0..n0] },
            .{ .lo = @intCast(lo1), .hi = @intCast(hi1), .text = s1[0..n1] },
            .{ .lo = @intCast(lo2), .hi = @intCast(hi2), .text = s2[0..n2] },
        });
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: fuzz overlapping multi-range batches match fresh parse" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // Two-range batches with randomly positioned, frequently overlapping
    // spans: exercises the wide and rebuild paths (and same-line merges)
    // against the oracle. Range 1's coords are simulated in the state range
    // 0 produces, so the batches are spec-legal sequential edits.
    var prng = std.Random.DefaultPrng.init(0xa5a5f00d1234abcd);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const len0 = ast.source.len;
        if (len0 == 0 or len0 > 4096) break; // keep the random walk bounded
        const lo0 = rand.uintLessThan(usize, len0);
        const hi0 = @min(lo0 + rand.uintLessThan(usize, 16), len0);
        var snip0: [17]u8 = undefined;
        const snip0_len = rand.uintLessThan(usize, 17);
        for (0..snip0_len) |j| {
            snip0[j] = 32 + rand.uintLessThan(u8, 95); // printable ASCII
        }
        const len1 = len0 - (hi0 - lo0) + snip0_len;
        const lo1 = if (len1 == 0) 0 else rand.uintLessThan(usize, len1);
        const hi1 = if (len1 == 0) 0 else @min(lo1 + rand.uintLessThan(usize, 16), len1);
        var snip1: [17]u8 = undefined;
        const snip1_len = rand.uintLessThan(usize, 17);
        for (0..snip1_len) |j| {
            snip1[j] = 32 + rand.uintLessThan(u8, 95); // printable ASCII
        }
        try ast.update(&.{
            .{ .lo = @intCast(lo0), .hi = @intCast(hi0), .text = snip0[0..snip0_len] },
            .{ .lo = @intCast(lo1), .hi = @intCast(hi1), .text = snip1[0..snip1_len] },
        });
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: OOM mid-rebuild leaves a destroyable, leak-free tree" {
    // Probe how many allocations tree creation consumes, so the sweep starts
    // past it: creation always succeeds and every induced failure lands in
    // an update. FailingAllocator latches at fail_index (that allocation and
    // all later ones fail), so each i exercises one distinct failure point.
    var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var probe_ast = try makeTestAst(probe.allocator(), .extended);
    const n_create = probe.allocations;
    probe_ast.destroy();

    var i: usize = n_create;
    // The whole lifecycle (create + two edits + destroy) consumes ~24
    // allocations (measured); past that fail_index latches on nothing and
    // the iteration tests nothing, so sweep just past the measured total.
    while (i < n_create + 32) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = i });
        var ast = try makeTestAst(fa.allocator(), .extended);

        // Edit 1: drop the `;` after `42`. The reparse yields parse errors,
        // so the tree ends up owning a NON-empty errors slice — a double
        // free of an empty slice would be invisible to the allocator.
        const s1 = std.mem.indexOf(u8, ast.source, "42").? + "42".len;
        editAndUpdate(&ast, s1, s1 + 1, "") catch {
            ast.destroy(); // edit 1 OOMed: the tree must still be destroyable
            continue;
        };

        // Edit 2: drop the first decl's `;`. reuseRootDecls declines (the
        // edit touches the first declaration), so recreateNodes tears the
        // node side down and reparses. An OOM anywhere in that reparse must
        // leave the tree destroyable (the teardown funnel resets every
        // field to empty; the parser's errdefer cleanups free its lists) —
        // the sweep lands on several such allocations.
        const s2 = std.mem.indexOf(u8, ast.source, "@import(\"std\")").? + "@import(\"std\")".len;
        editAndUpdate(&ast, s2, s2 + 1, "") catch {};

        ast.destroy(); // safe after a failed update is part of the contract
    }
}

test "update: OOM in reuseRootDecls leaves a destroyable, leak-free tree" {
    // The reuse path reparses from a mid-file decl into the tree's own
    // buffers; list growth reallocates them mid-parse. A failure that left
    // the tree's field structs pointing at the freed old buffer would make
    // destroy() invalid-free -- the rebind funnel in reuseRootDecls exists
    // exactly to prevent that. The sweep makes every allocation index fail
    // in turn, so growth-induced OOMs land inside the reuse parse; the tree
    // must stay destroyable and balanced.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    {
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            var line: [32]u8 = undefined;
            const s = try std.fmt.bufPrint(&line, "const c{d} = {d};\n", .{ i, i });
            try big.appendSlice(testing.allocator, s);
        }
    }
    const src = "const a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\nconst e = 5;\n";
    const decl = "const c = 3;";

    // Probe the allocation counts: creation alone (the sweep starts past
    // it, so creation never fails) and the whole create + reuse update.
    var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const n_create, const total = blk: {
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(probe.allocator(), src);
        try bytes.append(probe.allocator(), 0);
        var ast = try Ast.createFromBytesArray(probe.allocator(), bytes, .zig, .extended);
        defer ast.destroy();
        const n = probe.allocations;
        const lo = std.mem.indexOf(u8, ast.source, decl).?;
        try ast.update(&.{.{ .lo = @intCast(lo), .hi = @intCast(lo + decl.len), .text = big.items }});
        break :blk .{ n, probe.allocations };
    };

    var i: usize = n_create;
    while (i <= total) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = i });
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(fa.allocator(), src); // i >= n_create: cannot fail
        try bytes.append(fa.allocator(), 0);
        var ast = try Ast.createFromBytesArray(fa.allocator(), bytes, .zig, .extended);
        const lo = std.mem.indexOf(u8, ast.source, decl).?;
        ast.update(&.{.{ .lo = @intCast(lo), .hi = @intCast(lo + decl.len), .text = big.items }}) catch {
            ast.destroy(); // safe after a failed update is part of the contract
            try testing.expectEqual(fa.deallocations, fa.allocations); // leak-free
            continue;
        };
        ast.destroy();
        try testing.expectEqual(fa.deallocations, fa.allocations);
    }
}

test "update: reuse reparse reuses the tree's buffers in place" {
    // The server's whole pipeline reads the AST off this path, so the reuse
    // reparse must not copy the node-side containers: an OOM there is fatal
    // downstream anyway (the rebind funnel keeps the tree destroyable), and
    // a clone would tax every reuse update with a full-buffer memcpy. An
    // identical-shape replacement grows no container, so the buffers must
    // come out byte-identical; reintroduce a copy and this fails.
    const src = "const a = 1;\nconst b = 2;\nconst c = 3;\nconst d = 4;\nconst e = 5;\n";
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    const decl = "const c = 3;";
    const lo = std.mem.indexOf(u8, ast.source, decl).?;
    const nodes_before = ast.nodes.ptrs;
    const xtra_before = ast.xtra_data.items.ptr;
    const states_before = ast.root_decl_states.items.ptr;

    try ast.update(&.{.{ .lo = @intCast(lo), .hi = @intCast(lo + decl.len), .text = "const c = 4;" }});

    // capacity > 0 rules out the empty sentinel's undefined ptrs, so the
    // comparison below has teeth.
    try testing.expect(ast.nodes.capacity > 0);
    try testing.expectEqual(nodes_before, ast.nodes.ptrs);
    try testing.expectEqual(xtra_before, ast.xtra_data.items.ptr);
    try testing.expectEqual(states_before, ast.root_decl_states.items.ptr);
}

test "update: string-literal edits match fresh parse" {
    var ast = try makeShapeAst(testing.allocator, .extended);
    defer ast.destroy();

    // 1. Length-changing edit inside a string literal (the edit lands in
    //    the first decl, so nodes are recreated; every later token start
    //    must still shift by the byte delta).
    const at = std.mem.indexOf(u8, ast.source, "\"std lib\"").?;
    try editAndUpdate(&ast, at, at + "\"std lib\"".len, "\"standard library\"");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 2. Replace with a string containing an escaped quote: same tag,
    //    different length — the retok window must re-derive the string
    //    token rather than splice a stale one.
    const at2 = std.mem.indexOf(u8, ast.source, "\"standard library\"").?;
    try editAndUpdate(&ast, at2, at2 + "\"standard library\"".len, "\"a\\\"b\"");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 3. Length-changing edit inside a multi-line string continuation
    //    line: the `\\` line is its own token, and the retok window
    //    starts at the line start, so the tokenizer re-enters the
    //    multiline state from there. The edit lands after the first
    //    decl, so the earlier decl's checkpoint is reused.
    const at3 = std.mem.indexOf(u8, ast.source, "first line").?;
    try editAndUpdate(&ast, at3, at3 + "first".len, "f");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 4. Growing edit in the second continuation line.
    const at4 = std.mem.indexOf(u8, ast.source, "second line").?;
    try editAndUpdate(&ast, at4, at4 + "second line".len, "second line, extended");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: doc-comment tag flips match fresh parse" {
    var ast = try makeShapeAst(testing.allocator, .extended);
    defer ast.destroy();

    // Plain `//` comments emit no token; only doc comments do. So the
    // `///` <-> `//` flip REMOVES the doc_comment token and `//` -> `//!`
    // re-adds it as container_doc_comment — the splice must handle the
    // token-count change. Flips at the file-leading comment: token 0, so
    // reuseRootDecls declines and nodes are recreated. `//!` is only
    // valid here — at tok_i == 0 parseRoot eats container_doc_comments;
    // mid-file they would be unattached-doc-comment errors.
    const lead = "Doc for the whole fixture.";
    const at = std.mem.indexOf(u8, ast.source, lead).? - "/// ".len;
    try editAndUpdate(&ast, at, at + 3, "//"); // doc_comment token removed
    try expectMatchesFreshParse(testing.allocator, &ast);
    try editAndUpdate(&ast, at, at + 2, "//!"); // container_doc_comment re-added
    try expectMatchesFreshParse(testing.allocator, &ast);
    try editAndUpdate(&ast, at, at + 3, "///"); // doc_comment restored

    // Flips on the doc comment before `const multi` (the second decl):
    // the first decl's checkpoint precedes the edit, so it is reused and
    // multi reparses from its pre-doc-comment checkpoint state.
    const mdoc = std.mem.indexOf(u8, ast.source, "Doc for multi.").? - "/// ".len;
    try editAndUpdate(&ast, mdoc, mdoc + 3, "//");
    try expectMatchesFreshParse(testing.allocator, &ast);
    // Length change inside the doc comment text (tag unchanged).
    const at5 = std.mem.indexOf(u8, ast.source, "Doc for multi.").?;
    try editAndUpdate(&ast, at5, at5 + "Doc for multi.".len, "Documentation for multi.");
    try expectMatchesFreshParse(testing.allocator, &ast);
    try editAndUpdate(&ast, mdoc, mdoc + 2, "///"); // flip back

    // Flip on the field-level doc comment inside the first decl.
    const fdoc = std.mem.indexOf(u8, ast.source, "Doc for a field.").? - "/// ".len;
    try editAndUpdate(&ast, fdoc, fdoc + 3, "//");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: CRLF edits match fresh parse" {
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNulCrlf(testing.allocator, shape_source), .zig, .extended);
    defer ast.destroy();

    // 1. Drop the `\r` from the first line's `\r\n`: the floating-newline
    //    step-back now sees a bare `\n` at byte_lo and must walk back over
    //    the collapsed line end (there is no preceding line, so it lands on
    //    byte 0 and retokenizes the whole first line).
    const at = std.mem.indexOfScalar(u8, ast.source, '\r').?;
    try editAndUpdate(&ast, at, at + 1, "");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 2. Convert that line back to CRLF: insert a `\r` before the bare `\n`.
    const at2 = std.mem.indexOfScalarPos(u8, ast.source, at, '\n').?;
    try editAndUpdate(&ast, at2, at2, "\r");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 3. Insert a bare `\n` after a `\r\n` — an empty LF-terminated line
    //    between `};` and the next doc comment.
    const at3 = std.mem.indexOf(u8, ast.source, "};\r\n").? + "};\r\n".len;
    try editAndUpdate(&ast, at3, at3, "\n");
    try expectMatchesFreshParse(testing.allocator, &ast);

    // 4. Inside the multi-line string: replace a continuation line's
    //    `\r\n` with a bare `\n` (the tokenizer accepts either terminator
    //    there); the retok window starts at the `\\` line start.
    const at4 = std.mem.indexOf(u8, ast.source, "first line\r\n").? + "first line".len;
    try editAndUpdate(&ast, at4, at4 + 2, "\n");
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: fuzz random edits match fresh parse (crlf fixture)" {
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNulCrlf(testing.allocator, shape_source), .zig, .extended);
    defer ast.destroy();

    // Fixed seed: deterministic regression guard. The CRLF-converted
    // shape fixture makes random edits straddle `\r\n` boundaries and hit
    // doc comments, string literals, and multi-line string lines — shapes
    // the base fixture's fuzz never produces.
    var prng = std.Random.DefaultPrng.init(0x5eedc0de1be5);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 300) : (i += 1) {
        const len = ast.source.len;
        if (len == 0 or len > 4096) break; // keep the random walk bounded
        const lo = rand.uintLessThan(usize, len);
        const hi = @min(lo + rand.uintLessThan(usize, 16), len);
        const snip_len = rand.uintLessThan(usize, 17);
        var snip: [17]u8 = undefined;
        for (0..snip_len) |j| {
            snip[j] = 32 + rand.uintLessThan(u8, 95); // printable ASCII
        }
        try editAndUpdate(&ast, lo, hi, snip[0..snip_len]);
        try fuzzCompare(testing.allocator, &ast);
    }
}

test {
    _ = Parse;
    // _ = Render;
}
