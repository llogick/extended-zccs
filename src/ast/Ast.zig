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
/// a parameter, here the tree keeps it so surgery() can rebuild in place.
gpa: Allocator,

/// Source bytes with the trailing NUL sentinel; edits land here (surgery()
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
/// checkpoints in root_decl_states for surgery() to reuse.
mode: Mode = .standard,
/// Parse checkpoints for root declarations, in source order; accumulated
/// only in .extended mode.
root_decl_states: Parse.InternalStates,

/// Reusable retok window scratch for surgery() (Ast-owned across edits).
retok_groups: std.ArrayList(Group) = .empty,
/// Reusable token storage for retokenized windows during surgery().
retok: TokenList = .empty,
/// Reusable parser scratch stack for node reparses.
parse_scratch: std.ArrayList(Node.Index) = .empty,

errors: []const Error,

pub const ByteOffset = u32;

pub const TokenInfo = struct {
    tag: Token.Tag,
    start: ByteOffset,
};

pub const TokenList = std.MultiArrayList(TokenInfo);
pub const NodeList = std.MultiArrayList(Node);

/// One edit in a batch, expressed in the source frame the tree currently
/// describes. `old_lo..old_hi` is the replaced span (edits sorted by, and
/// pairwise disjoint in, this frame) and `new_len` is the replacement length
/// in the final buffer. Final coordinates follow from the cumulative length
/// delta: `new_lo = old_lo + cum_delta`, `new_hi = new_lo + new_len`.
pub const Edit = struct {
    old_lo: ByteOffset,
    old_hi: ByteOffset,
    new_len: ByteOffset,
};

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

/// IMPORTANT: Result is invalidated by every .surgery()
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

/// Frees the node-side data surgery() rebuilds: nodes, extra data, errors,
/// and root-decl states. Tokens and source bytes survive.
fn deinitNodesAndRelatedData(ast: *Ast) void {
    const gpa = ast.gpa;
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

/// Frees everything except the source bytes (used only by destroy()).
fn deinitAllButSourceBytes(ast: *Ast) void {
    const gpa = ast.gpa;
    ast.tokens.deinit(gpa);
    ast.tokens = .empty; // Slice.deinit leaves undefined; keep destroy() safe
    ast.retok.deinit(gpa);
    ast.retok = .empty;
    ast.retok_groups.deinit(gpa);
    ast.retok_groups = .empty;
    ast.parse_scratch.deinit(gpa);
    ast.parse_scratch = .empty;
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
/// checkpoints so surgery() can reuse them.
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

fn fatalOom() noreturn {
    std.debug.print("extended-zccs: fatal: out of memory\n", .{});
    std.process.exit(1);
}

fn fatalDesync(comptime msg: []const u8, args: anytype) noreturn {
    std.debug.print("extended-zccs: fatal AST desync: " ++ msg ++ "\n", args);
    std.process.exit(1);
}

const max_u32_i64: i64 = std.math.maxInt(u32);

/// One merged retok window: the old-token window it replaces and the
/// final-buffer byte span it retokenizes.
const Group = struct {
    token_lo: u32, // first replaced old token
    token_hi: u32, // first old token after the replaced window
    retok_start: usize, // retok span start, final-buffer coords
    retok_upper: usize, // retok span end ('\n' position or eof), final-buffer coords
    shift_after: i64, // cumulative byte delta through the group's last edit
    retok_lo: u32 = 0, // slice start in ast.retok
    retok_len: u32 = 0, // slice length in ast.retok
    tok_before: i64 = 0, // token-index delta before this group
    tok_after: i64 = 0, // token-index delta after this group
};

/// A surviving run of old tokens between (or around) retok windows. `dest`
/// is where the run belongs in the final token list, `byte_shift` is added
/// to each token's start.
const Gap = struct {
    src: usize,
    dest: usize,
    len: usize,
    byte_shift: i64,
};

const EditBounds = struct {
    old_content_len: u32,
};

/// Validates the edit batch and the final source buffer against the contract.
/// Any violation is a caller/engine desync: fatal, never recovered.
fn validateEdits(ast: *const Ast, edits: []const Edit) EditBounds {
    const bytes_len = ast.bytes.items.len;
    if (bytes_len == 0 or ast.bytes.items[bytes_len - 1] != 0)
        fatalDesync("bytes missing trailing NUL sentinel", .{});
    const final_content_len = bytes_len - 1;
    if (final_content_len > max_u32_i64)
        fatalDesync("final content length {d} exceeds u32", .{final_content_len});
    if (edits.len == 0) return .{ .old_content_len = @intCast(final_content_len) };

    var total_delta: i64 = 0;
    for (edits, 0..) |e, idx| {
        if (e.old_lo > e.old_hi)
            fatalDesync("edit {d}: old_lo {d} > old_hi {d}", .{ idx, e.old_lo, e.old_hi });
        if (idx != 0 and e.old_lo < edits[idx - 1].old_hi)
            fatalDesync("edit {d}: old span [{d}, {d}) overlaps or precedes [{d}, {d})", .{
                idx, e.old_lo, e.old_hi, edits[idx - 1].old_lo, edits[idx - 1].old_hi,
            });
        const old_span_len: i64 = @as(i64, e.old_hi) - @as(i64, e.old_lo);
        total_delta += @as(i64, e.new_len) - old_span_len;
    }

    const old_content_len_i = @as(i64, @intCast(final_content_len)) - total_delta;
    if (old_content_len_i < 0 or old_content_len_i > max_u32_i64)
        fatalDesync("edit batch implies invalid old content length {d}", .{old_content_len_i});
    const old_content_len: u32 = @intCast(old_content_len_i);

    var cum: i64 = 0;
    var prev_new_hi: i64 = 0;
    for (edits, 0..) |e, idx| {
        if (e.old_hi > old_content_len)
            fatalDesync("edit {d}: old_hi {d} exceeds old content length {d}", .{ idx, e.old_hi, old_content_len });
        const old_span_len: i64 = @as(i64, e.old_hi) - @as(i64, e.old_lo);
        const new_lo = @as(i64, e.old_lo) + cum;
        const new_hi = new_lo + @as(i64, e.new_len);
        if (new_lo < 0 or new_hi < new_lo or new_hi > @as(i64, @intCast(final_content_len)))
            fatalDesync("edit {d}: final span [{d}, {d}) out of bounds (final length {d})", .{
                idx, new_lo, new_hi, final_content_len,
            });
        if (idx != 0 and new_lo < prev_new_hi)
            fatalDesync("edit {d}: final span starts at {d} before previous end {d}", .{ idx, new_lo, prev_new_hi });
        prev_new_hi = new_hi;
        cum += @as(i64, e.new_len) - old_span_len;
    }
    return .{ .old_content_len = old_content_len };
}

/// Rebuilds tokens and nodes in place after the caller has spliced `bytes`
/// for `edits` and republished its own derived state (such as a line index).
/// `edits` is sorted by, and pairwise disjoint in, pre-edit coordinates;
/// `new_len` carries each replacement's final-buffer length. Final positions
/// derive as `new_lo = old_lo + cumulative delta`. Requires the trailing NUL
/// sentinel in `bytes`.
///
/// OOM and contract/invariant violations are fatal to the process: this
/// function never returns a partially updated tree.
pub fn surgery(ast: *Ast, edits: []const Edit) void {
    surgeryInner(ast, edits) catch |err| switch (err) {
        error.OutOfMemory => fatalOom(),
    };
}

fn surgeryInner(ast: *Ast, edits: []const Edit) Allocator.Error!void {
    const bounds = validateEdits(ast, edits);
    // ast.source.len is the pre-edit content length; only its length metadata
    // is read because the caller may have reallocated ast.bytes' backing buffer.
    if (@as(usize, bounds.old_content_len) != ast.source.len)
        fatalDesync("edit batch implies old content length {d}, tree source length is {d}", .{
            bounds.old_content_len, ast.source.len,
        });
    if (edits.len == 0) return;
    ast.source = ast.bytes.items[0 .. ast.bytes.items.len - 1 :0];

    // Below this size a full retokenize plus node recreate is cheaper than
    // incremental surgery.
    if (ast.bytes.items.len < 20 or ast.tokens.len < 20) {
        try retokenizeAll(ast);
        try ast.recreateNodes();
        return;
    }

    try ast.updateTokens(edits, bounds.old_content_len);
    const first_token_lo = ast.retok_groups.items[0].token_lo;
    if (ast.kind == .zig and try ast.reuseRootDecls(first_token_lo)) return;
    try ast.recreateNodes();
}

/// Retokenizes the final buffer from scratch into the existing token buffer.
fn retokenizeAll(ast: *Ast) Allocator.Error!void {
    var owned = ast.tokens.toMultiArrayList();
    owned.len = 0;
    var tokenizer = Tokenizer.init(ast.source);
    while (true) {
        const token = tokenizer.next();
        try owned.append(ast.gpa, .{
            .tag = token.tag,
            .start = @intCast(token.loc.start),
        });
        if (token.tag == .eof) break;
    }
    ast.tokens = owned.toOwnedSlice();
}

/// Computes the merged retok windows into `ast.retok_groups` and retokenizes
/// them into `ast.retok`.
fn buildRetokWindows(ast: *Ast, edits: []const Edit, old_content_len: u32) Allocator.Error!void {
    const old_token_len = ast.tokens.len;
    if (old_token_len == 0) fatalDesync("token list is empty", .{});
    const old_starts = ast.tokens.items(.start);
    const max_byte_idx = ast.bytes.items.len - 1;

    ast.retok_groups.clearRetainingCapacity();
    ast.retok.clearRetainingCapacity();

    var cum_before: i64 = 0;
    for (edits, 0..) |e, idx| {
        const old_span_len: i64 = @as(i64, e.old_hi) - @as(i64, e.old_lo);
        const delta: i64 = @as(i64, e.new_len) - old_span_len;
        const new_lo: usize = @intCast(@as(i64, e.old_lo) + cum_before);
        const new_hi: usize = @intCast(@as(i64, e.old_lo) + cum_before + @as(i64, e.new_len));
        const cum_after = cum_before + delta;

        // Always retokenize whole line(s), because of .comment(s).
        //
        // Whenever deleting at a line's end the '\n' char floats back to the
        // edit point, ie
        // `const a = 1;^`                      =>         `const a = 1^`
        // removed ----^^---- new line char     =>         byte_lo -^- new line char
        var b_lo: usize = new_lo;
        if (ast.bytes.items[b_lo] == '\n' and b_lo > 0) b_lo -= 1; // skip it
        while (b_lo != 0 and ast.bytes.items[b_lo] != '\n') b_lo -= 1; // beginning of retok range

        var upper: usize = new_hi;
        while (upper < max_byte_idx and ast.bytes.items[upper] != '\n') upper += 1; // upper boundary of retok range

        // Map the final-frame line end back to old-token coordinates.
        const old_hi_adj = @as(i64, @intCast(upper)) - cum_after;
        if (old_hi_adj < 0 or old_hi_adj > max_u32_i64)
            fatalDesync("edit {d}: mapped old upper bound {d} out of range", .{ idx, old_hi_adj });
        const old_hi: u32 = @intCast(old_hi_adj);
        var token_hi = ast.sourceIndexToTokenIndex(old_hi);
        while (old_starts[token_hi] < old_hi and token_hi < old_token_len - 1) token_hi += 1;

        const groups = &ast.retok_groups;
        if (groups.items.len == 0 or b_lo > groups.items[groups.items.len - 1].retok_upper) {
            // A new window: every earlier edit ends before this line start
            // in the final frame, so its cumulative delta maps b_lo back.
            const old_b_lo_i = @as(i64, @intCast(b_lo)) - cum_before;
            if (old_b_lo_i < 0 or old_b_lo_i > @as(i64, old_content_len))
                fatalDesync("edit {d}: mapped old line start {d} out of range 0..{d}", .{ idx, old_b_lo_i, old_content_len });
            const old_b_lo: u32 = @intCast(old_b_lo_i);
            var token_lo = ast.sourceIndexToTokenIndex(old_b_lo);
            if (old_b_lo != 0 and (token_lo != 0 or old_starts[0] <= old_b_lo) and token_lo < old_token_len - 1) token_lo += 1;
            if (token_lo > token_hi)
                fatalDesync("edit {d}: token window [{d}, {d}) is inverted", .{ idx, token_lo, token_hi });
            if (token_hi >= old_token_len)
                fatalDesync("edit {d}: token window end {d} exceeds token count {d}", .{ idx, token_hi, old_token_len });
            if (groups.items.len > 0) {
                const prev = groups.items[groups.items.len - 1];
                if (token_lo < prev.token_hi)
                    fatalDesync("edit {d}: old token window [{d}, {d}) crosses previous window ending {d}", .{
                        idx, token_lo, token_hi, prev.token_hi,
                    });
            }
            try groups.append(ast.gpa, .{
                .token_lo = token_lo,
                .token_hi = token_hi,
                .retok_start = b_lo,
                .retok_upper = upper,
                .shift_after = cum_after,
            });
        } else {
            // Same/overlapping line window (or a line start inside earlier
            // inserted text): merge into the open group. The window end
            // takes this member's mapping, which already includes every
            // preceding delta through the line end.
            const g = &groups.items[groups.items.len - 1];
            g.token_hi = token_hi;
            g.retok_upper = @max(g.retok_upper, upper);
            g.shift_after = cum_after;
        }
        cum_before = cum_after;
    }

    if (ast.retok_groups.items.len == 0) fatalDesync("no retok windows built", .{});
    for (ast.retok_groups.items, 0..) |g, gi| {
        if (g.token_lo > g.token_hi or g.token_hi >= old_token_len)
            fatalDesync("group {d}: invalid old token window [{d}, {d}) (token count {d})", .{
                gi, g.token_lo, g.token_hi, old_token_len,
            });
        if (gi != 0) {
            const prev = ast.retok_groups.items[gi - 1];
            if (g.token_lo < prev.token_hi)
                fatalDesync("group {d}: token window [{d}, {d}) crosses previous ending {d}", .{
                    gi, g.token_lo, g.token_hi, prev.token_hi,
                });
            if (g.retok_start < prev.retok_upper)
                fatalDesync("group {d}: retok span start {d} precedes previous end {d}", .{
                    gi, g.retok_start, prev.retok_upper,
                });
        }
    }

    for (ast.retok_groups.items) |*g| {
        const retok_lo_start = ast.retok.len;
        var tokenizer: Tokenizer = .{
            .buffer = ast.source,
            .index = g.retok_start,
        };
        while (true) {
            const token = tokenizer.next();
            if (token.tag == .eof) break;
            if (token.loc.start > g.retok_upper) break;
            try ast.retok.append(ast.gpa, .{
                .tag = token.tag,
                .start = @intCast(token.loc.start),
            });
        }
        const retok_len = ast.retok.len - retok_lo_start;
        if (retok_lo_start > max_u32_i64 or retok_len > max_u32_i64)
            fatalDesync("retok slice exceeds u32", .{});
        g.retok_lo = @intCast(retok_lo_start);
        g.retok_len = @intCast(retok_len);
    }
}

fn gapInfo(
    groups: []const Group,
    old_token_len: usize,
    final_token_len: usize,
    index: usize,
) Gap {
    if (index < groups.len) {
        const g = groups[index];
        const src = if (index == 0) 0 else groups[index - 1].token_hi;
        const src_end = g.token_lo;
        const byte_shift: i64 = if (index == 0) 0 else groups[index - 1].shift_after;
        if (src_end < src)
            fatalDesync("gap {d}: inverted source range [{d}, {d})", .{ index, src, src_end });
        const dest_i = @as(i64, @intCast(src)) + g.tok_before;
        if (dest_i < 0 or dest_i > @as(i64, @intCast(final_token_len)))
            fatalDesync("gap {d}: destination {d} out of bounds (final token count {d})", .{ index, dest_i, final_token_len });
        const len = src_end - src;
        if (dest_i + @as(i64, @intCast(len)) > @as(i64, @intCast(final_token_len)))
            fatalDesync("gap {d}: destination range exceeds final token count", .{index});
        return .{ .src = src, .dest = @intCast(dest_i), .len = len, .byte_shift = byte_shift };
    }
    // Tail gap after the last group.
    const last = groups[groups.len - 1];
    const src = last.token_hi;
    const src_end = old_token_len;
    if (src_end < src)
        fatalDesync("tail gap: inverted source range [{d}, {d})", .{ src, src_end });
    const dest_i = @as(i64, @intCast(src)) + last.tok_after;
    if (dest_i < 0 or dest_i > @as(i64, @intCast(final_token_len)))
        fatalDesync("tail gap: destination {d} out of bounds (final token count {d})", .{ dest_i, final_token_len });
    const len = src_end - src;
    if (dest_i + @as(i64, @intCast(len)) > @as(i64, @intCast(final_token_len)))
        fatalDesync("tail gap: destination range exceeds final token count", .{});
    return .{ .src = src, .dest = @intCast(dest_i), .len = len, .byte_shift = last.shift_after };
}

const MoveDirection = enum { forward, backward };

fn moveTokens(
    tags: []Token.Tag,
    starts: []ByteOffset,
    src: usize,
    dst: usize,
    len: usize,
    byte_shift: i64,
    comptime direction: MoveDirection,
) void {
    if (len == 0) return;
    if (dst != src) @memmove(tags[dst..][0..len], tags[src..][0..len]);
    if (byte_shift == 0) {
        if (dst != src) @memmove(starts[dst..][0..len], starts[src..][0..len]);
        return;
    }
    switch (direction) {
        .forward => for (0..len) |i| {
            const shifted = @as(i64, starts[src + i]) + byte_shift;
            if (shifted < 0 or shifted > max_u32_i64) fatalDesync("token start shift out of range", .{});
            starts[dst + i] = @intCast(shifted);
        },
        .backward => {
            var i = len;
            while (i > 0) {
                i -= 1;
                const shifted = @as(i64, starts[src + i]) + byte_shift;
                if (shifted < 0 or shifted > max_u32_i64) fatalDesync("token start shift out of range", .{});
                starts[dst + i] = @intCast(shifted);
            }
        },
    }
}

/// Retokenizes the affected line windows and splices old/retok runs into the
/// final token list in place. Returns nothing; contract violations are fatal.
fn updateTokens(ast: *Ast, edits: []const Edit, old_content_len: u32) Allocator.Error!void {
    const old_token_len = ast.tokens.len;
    try buildRetokWindows(ast, edits, old_content_len);

    const groups = ast.retok_groups.items;
    var tok_delta: i64 = 0;
    var old_window_total: usize = 0;
    for (groups) |*g| {
        g.tok_before = tok_delta;
        tok_delta += @as(i64, g.retok_len) - (@as(i64, g.token_hi) - @as(i64, g.token_lo));
        g.tok_after = tok_delta;
        old_window_total += @as(usize, g.token_hi - g.token_lo);
    }
    const final_token_len_i = @as(i64, @intCast(old_token_len)) - @as(i64, @intCast(old_window_total)) + @as(i64, @intCast(ast.retok.len));
    if (final_token_len_i < 0 or final_token_len_i > max_u32_i64)
        fatalDesync("final token count {d} out of range", .{final_token_len_i});
    const final_token_len: usize = @intCast(final_token_len_i);
    if (@as(i64, @intCast(old_token_len)) + tok_delta != final_token_len_i)
        fatalDesync("token count delta mismatch", .{});

    // Resize once; splice surviving runs and retok windows in place.
    var owned = ast.tokens.toMultiArrayList();
    try owned.ensureTotalCapacity(ast.gpa, final_token_len);
    var s = owned.slice();
    s.len = @max(old_token_len, final_token_len);
    const tags = s.items(.tag);
    const starts = s.items(.start);

    const gap_count = groups.len + 1;

    // Left-shifting gaps forward; each destination lies before its source,
    // so earlier blocks are already vacated and no unread source is touched.
    for (0..gap_count) |gi| {
        const gap = gapInfo(groups, old_token_len, final_token_len, gi);
        if (gap.dest < gap.src) {
            moveTokens(tags, starts, gap.src, gap.dest, gap.len, gap.byte_shift, .forward);
        }
    }
    // Right-shifting gaps backward, for the same reason in the other direction.
    var gi = gap_count;
    while (gi > 0) {
        gi -= 1;
        const gap = gapInfo(groups, old_token_len, final_token_len, gi);
        if (gap.dest > gap.src) {
            moveTokens(tags, starts, gap.src, gap.dest, gap.len, gap.byte_shift, .backward);
        }
    }
    // Gaps staying at the same token indices only need their starts shifted.
    for (0..gap_count) |gix| {
        const gap = gapInfo(groups, old_token_len, final_token_len, gix);
        if (gap.len == 0 or gap.dest != gap.src or gap.byte_shift == 0) continue;
        for (starts[gap.src..][0..gap.len]) |*sp| {
            const shifted = @as(i64, sp.*) + gap.byte_shift;
            if (shifted < 0 or shifted > max_u32_i64) fatalDesync("token start shift out of range", .{});
            sp.* = @intCast(shifted);
        }
    }
    // Fresh tokens carry final-buffer coordinates already.
    const retok_slice = ast.retok.slice();
    const retok_tags = retok_slice.items(.tag);
    const retok_starts = retok_slice.items(.start);
    for (groups) |g| {
        const dst_i = @as(i64, g.token_lo) + g.tok_before;
        if (dst_i < 0) fatalDesync("retok destination is negative", .{});
        const dst: usize = @intCast(dst_i);
        const len: usize = g.retok_len;
        if (dst + len > final_token_len)
            fatalDesync("retok destination [{d}, {d}) exceeds final token count {d}", .{ dst, dst + len, final_token_len });
        if (len == 0) continue;
        const rlo: usize = g.retok_lo;
        @memcpy(tags[dst..][0..len], retok_tags[rlo..][0..len]);
        @memcpy(starts[dst..][0..len], retok_starts[rlo..][0..len]);
    }

    owned.len = final_token_len;
    ast.tokens = owned.toOwnedSlice();
}

/// Reuses the root declarations that end before the edit: finds the last
/// recorded declaration whose post-parse state precedes first_token_lo,
/// truncates the checkpoint list there, rewinds nodes/extra data to its
/// pre-parse lengths, and reparses only the tail from the stored token
/// index. Returns false (caller recreates all nodes) when the edit touches
/// the first declaration, lands after the last recorded one, fewer than two
/// checkpoints exist, or a checkpoint no longer fits the token list.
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

    ast.parse_scratch.clearRetainingCapacity();
    for (ast.*.root_decl_states.items) |pstate| {
        try ast.parse_scratch.append(gpa, pstate.node_idx);
    }

    var parser: Parse = .{
        .gpa = gpa,
        .mode = ast.mode,
        .source = ast.source,
        .tokens = ast.tokens,
        .errors = .empty,
        .nodes = ast.nodes.toMultiArrayList(),
        .extra_data = ast.xtra_data,
        .scratch = ast.parse_scratch,
        .root_decl_states = ast.root_decl_states,
        .tok_i = state.range.pre.token_idx,
        .field_state = state.range.pre.field_state,
        .last_field = state.range.pre.last_field,
    };

    // The parser mutates the tree's buffers in place -- no copies, so a
    // reuse update costs no node-side memcpy. Republish the parser's
    // current containers on every exit so the tree never keeps stale
    // pointers after a growth reallocation.
    defer {
        ast.*.nodes = parser.nodes.toOwnedSlice();
        ast.*.xtra_data = parser.extra_data;
        ast.*.extra_data = parser.extra_data.items[0..];
        ast.*.root_decl_states = parser.root_decl_states;
        ast.*.parse_scratch = parser.scratch;
    }

    switch (ast.kind) {
        .zig => try parser.parseRoot(),
        .zon => try parser.parseZon(),
    }

    const errors = try parser.errors.toOwnedSlice(gpa);
    gpa.free(ast.*.errors);
    ast.*.errors = errors;

    return true;
}

/// Reparses the whole token list from scratch, reusing the tree's existing
/// node-side buffers (trimmed to zero) rather than freeing and reallocating.
fn recreateNodes(ast: *Ast) Allocator.Error!void {
    const gpa = ast.gpa;

    ast.nodes.len = 0;
    ast.xtra_data.items.len = 0;
    ast.extra_data = &.{};
    ast.root_decl_states.items.len = 0;
    ast.parse_scratch.clearRetainingCapacity();

    var parser: Parse = .{
        .gpa = gpa,
        .mode = ast.mode,
        .source = ast.source,
        .tokens = ast.tokens,
        .errors = .empty,
        .nodes = ast.nodes.toMultiArrayList(),
        .extra_data = ast.xtra_data,
        .scratch = ast.parse_scratch,
        .root_decl_states = ast.root_decl_states,
        .tok_i = 0,
    };
    defer {
        ast.nodes = parser.nodes.toOwnedSlice();
        ast.xtra_data = parser.extra_data;
        ast.extra_data = parser.extra_data.items[0..];
        ast.root_decl_states = parser.root_decl_states;
        ast.parse_scratch = parser.scratch;
    }

    // Empirically, Zig source code has a 2:1 ratio of tokens to AST nodes.
    // Make sure at least 1 so we can use appendAssumeCapacity on the root node below.
    const estimated_node_count = (ast.tokens.len + 2) / 2;
    try parser.nodes.ensureTotalCapacity(gpa, estimated_node_count);

    switch (ast.kind) {
        .zig => try parser.parseRoot(),
        .zon => try parser.parseZon(),
    }

    const errors = try parser.errors.toOwnedSlice(gpa);
    gpa.free(ast.errors);
    ast.errors = errors;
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

// --- Round-trip tests for incremental `surgery()` ---
//
// Each test applies pre-resolved edits: splice `bytes` keeping the NUL
// sentinel, then hand the same sorted, disjoint old-frame spans to
// `surgery()`. The oracle asserts the incremental result matches a fresh full
// parse of the edited source.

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

fn expectErrorMatches(expected: Error, actual: Error) !void {
    try testing.expectEqual(expected.tag, actual.tag);
    try testing.expectEqual(expected.is_note, actual.is_note);
    try testing.expectEqual(expected.token_is_prev, actual.token_is_prev);
    try testing.expectEqual(expected.token, actual.token);
    switch (expected.tag) {
        .expected_token => try testing.expectEqual(expected.extra.expected_tag, actual.extra.expected_tag),
        .invalid_byte => try testing.expectEqual(expected.extra.offset, actual.extra.offset),
        else => {},
    }
}

/// Compares the full tree state (tokens, nodes, extra data, root decls,
/// checkpoints, and parse errors) against a fresh parse of `ast.source`.
fn expectAstMatchesFresh(ast: *Ast, fresh: *Ast) !void {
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
    try testing.expectEqual(fresh.errors.len, ast.errors.len);
    for (fresh.errors, ast.errors, 0..) |expected, actual, i| {
        expectErrorMatches(expected, actual) catch |err| {
            std.debug.print("errors[{d}] mismatch: fresh tag={s} token={d}, ast tag={s} token={d}\n", .{
                i,
                @tagName(expected.tag),
                expected.token,
                @tagName(actual.tag),
                actual.token,
            });
            return err;
        };
    }
}

fn expectMatchesFreshParse(gpa: Allocator, ast: *Ast) !void {
    var fresh = try createFromBytesArray(gpa, try bytesWithNul(gpa, ast.source), ast.kind, ast.mode);
    defer fresh.destroy();

    try testing.expectEqual(@as(usize, 0), fresh.errors.len);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
    try expectAstMatchesFresh(ast, &fresh);
}

fn fuzzCompare(gpa: Allocator, ast: *Ast) !void {
    var fresh = try createFromBytesArray(gpa, try bytesWithNul(gpa, ast.source), ast.kind, ast.mode);
    defer fresh.destroy();
    try expectAstMatchesFresh(ast, &fresh);
}

/// Fills `buf` with random bytes across the full 0..=255 alphabet, with a
/// fraction biased toward whitespace/newlines so edits stress line-window
/// boundaries and CR/LF handling as well as invalid tokens.
fn fillRandomBytes(rand: std.Random, buf: []u8) void {
    const structural = "\n\r\t ";
    for (buf) |*b| {
        if (rand.uintLessThan(u8, 8) == 0) {
            b.* = structural[rand.uintLessThan(usize, structural.len)];
        } else {
            b.* = rand.int(u8);
        }
    }
}

/// Uniformly picks a line start whose line begins with a top-level-ish
/// declaration prefix, for inserting complete comment lines that keep a real
/// file valid while exercising reuse across many declarations.
fn randomTopLevelLineStart(source: []const u8, rand: std.Random) ?usize {
    var chosen: ?usize = null;
    var seen: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, pos, '\n')) |nl| {
        const start = nl + 1;
        pos = start;
        if (start == source.len) break;
        const line = source[start..];
        const is_decl = std.mem.startsWith(u8, line, "pub ") or
            std.mem.startsWith(u8, line, "const ") or
            std.mem.startsWith(u8, line, "fn ") or
            std.mem.startsWith(u8, line, "test ") or
            std.mem.startsWith(u8, line, "comptime ") or
            std.mem.startsWith(u8, line, "var ");
        if (!is_decl) continue;
        seen += 1;
        if (rand.uintLessThan(usize, seen) == 0) chosen = start;
    }
    return chosen;
}

/// One edit in pre-edit coordinates; edits are supplied sorted and disjoint.
const TestEdit = struct {
    old_lo: usize,
    old_hi: usize,
    new_text: []const u8,
};

/// Applies a sorted, disjoint batch: splices `bytes` in place right-to-left
/// so old-frame offsets remain valid, then calls `surgery()` with the same
/// old-frame spans and each replacement's length.
fn editAndUpdateMulti(ast: *Ast, edits: []const TestEdit) !void {
    var resolved: [16]Edit = undefined;
    assert(edits.len <= resolved.len);
    for (edits, 0..) |e, i| {
        assert(e.old_lo <= e.old_hi);
        assert(i == 0 or e.old_lo >= edits[i - 1].old_hi);
        resolved[i] = .{
            .old_lo = @intCast(e.old_lo),
            .old_hi = @intCast(e.old_hi),
            .new_len = @intCast(e.new_text.len),
        };
    }
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        try ast.bytes.replaceRange(ast.gpa, e.old_lo, e.old_hi - e.old_lo, e.new_text);
    }
    ast.surgery(resolved[0..edits.len]);
}

fn editAndUpdate(ast: *Ast, start: usize, end: usize, new_text: []const u8) !void {
    const one = [_]TestEdit{.{
        .old_lo = start,
        .old_hi = end,
        .new_text = new_text,
    }};
    try editAndUpdateMulti(ast, &one);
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
    // Same-length renames of `a` and `b`, given in sorted pre-edit coords.
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = a, .old_hi = a + 1, .new_text = "x" },
        .{ .old_lo = a + 4, .old_hi = a + 5, .new_text = "y" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: length-changing rename plus later shrink" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // The first rename grows `a` to `long_name` (+8); the later `42` -> `7`
    // shrink must see every token between the two ranges shifted by +8 - a
    // tail-only shift would corrupt them, and the oracle compares all token
    // starts.
    const a_at = std.mem.indexOf(u8, test_source, "return a + b;").? + "return ".len;
    const v42 = std.mem.indexOf(u8, test_source, "= 42;").? + "= ".len;
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = a_at, .old_hi = a_at + 1, .new_text = "long_name" },
        .{ .old_lo = v42, .old_hi = v42 + 2, .new_text = "7" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: delete at start and insert at end" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    // Far-apart regions with opposite-signed deltas: delete the whole first
    // line and append a decl at EOF, both in pre-edit coordinates.
    const line1_len = std.mem.indexOfScalar(u8, test_source, '\n').? + 1;
    const eof = test_source.len;
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 0, .old_hi = line1_len, .new_text = "" },
        .{ .old_lo = eof, .old_hi = eof, .new_text = "const extra: u8 = 9;" },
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
        .{ .old_lo = a, .old_hi = a, .new_text = "(" },
        .{ .old_lo = a + 5, .old_hi = a + 5, .new_text = ")" },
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
        .{ .old_lo = a, .old_hi = a + 1, .new_text = "x" },
        .{ .old_lo = a + 4, .old_hi = a + 5, .new_text = "y" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
    const c = std.mem.indexOf(u8, ast.source, "return x + y;").? + "return ".len;
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = c, .old_hi = c + 1, .new_text = "1" },
        .{ .old_lo = c + 4, .old_hi = c + 5, .new_text = "2" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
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

    // Sorted pre-edit spans: insertion before 'x' and replacement of '1',
    // both on line 1. The merged window's old-frame upper bound must undo
    // every delta on the line -- including the later replacement's -- or it
    // drops next-line tokens whose final positions sit past the retok span.
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 6, .old_hi = 6, .new_text = "QQQQQ" }, // before 'x'
        .{ .old_lo = 10, .old_hi = 11, .new_text = "222222" }, // '1' on line 1
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: line start inside earlier inserted text merges into that window" {
    // The insertion ends without a newline, so the following edit's line
    // starts inside the inserted text. Its old-frame line start has no anchor;
    // it must merge into the open retok window instead of mapping back.
    const src =
        \\const x = 1;
        \\const y = 2;
        \\const z = 3;
        \\const w = 4;
    ;
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 0, .old_hi = 0, .new_text = "// note\nconst q = 1;" },
        .{ .old_lo = 0, .old_hi = 5, .new_text = "const" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: adjacent edited lines merge into one retok window" {
    const src =
        \\const x = 1;
        \\const y = 2;
        \\const z = 3;
        \\const w = 4;
    ;
    var ast = try createFromBytesArray(testing.allocator, try bytesWithNul(testing.allocator, src), .zig, .extended);
    defer ast.destroy();

    // Lines 1 and 2 are adjacent; both retok windows must merge so the
    // shared newline boundary is tokenized once.
    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 10, .old_hi = 11, .new_text = "11" },
        .{ .old_lo = 23, .old_hi = 24, .new_text = "22" },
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

    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 3, .old_hi = 9, .new_text = "header\nconst x = 1;" },
        .{ .old_lo = 17, .old_hi = 18, .new_text = "q" },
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

    try editAndUpdateMulti(&ast, &.{
        .{ .old_lo = 4, .old_hi = 7, .new_text = "documentation" },
        .{ .old_lo = 15, .old_hi = 16, .new_text = "q" },
    });
    try expectMatchesFreshParse(testing.allocator, &ast);
}

test "update: empty batch is a no-op" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();
    ast.surgery(&.{});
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
        fillRandomBytes(rand, snip[0..snip_len]);
        try editAndUpdate(&ast, lo, hi, snip[0..snip_len]);
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: fuzz three-range batches match fresh parse" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // Three sorted, disjoint pre-edit spans per batch (cut points from the
    // current source), exercising multi-range assembly and same-line merges
    // against the oracle. Each batch is applied to the current source, so
    // chained composition is covered too.
    var prng = std.Random.DefaultPrng.init(0x3c0de5eed1234567);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 60) : (i += 1) {
        const len = ast.source.len;
        if (len == 0 or len > 4096) break; // keep the random walk bounded
        var cuts: [6]usize = undefined;
        for (&cuts) |*c| c.* = rand.uintLessThan(usize, len + 1);
        // insertion sort, 6 elements
        for (1..cuts.len) |a| {
            const v = cuts[a];
            var b = a;
            while (b > 0 and cuts[b - 1] > v) : (b -= 1) cuts[b] = cuts[b - 1];
            cuts[b] = v;
        }
        var texts: [3][9]u8 = undefined;
        var lens: [3]usize = undefined;
        for (0..3) |k| {
            lens[k] = rand.uintLessThan(usize, 9);
            fillRandomBytes(rand, texts[k][0..lens[k]]);
        }
        try editAndUpdateMulti(&ast, &.{
            .{ .old_lo = cuts[0], .old_hi = cuts[1], .new_text = texts[0][0..lens[0]] },
            .{ .old_lo = cuts[2], .old_hi = cuts[3], .new_text = texts[1][0..lens[1]] },
            .{ .old_lo = cuts[4], .old_hi = cuts[5], .new_text = texts[2][0..lens[2]] },
        });
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: fuzz two-range batches match fresh parse" {
    var ast = try makeTestAst(testing.allocator, .extended);
    defer ast.destroy();

    // Two sorted, disjoint pre-edit spans per batch, often on the same line
    // and frequently touching (insertion/deletion mix), against the oracle.
    var prng = std.Random.DefaultPrng.init(0xa5a5f00d1234abcd);
    const rand = prng.random();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const len = ast.source.len;
        if (len == 0 or len > 4096) break; // keep the random walk bounded
        var cuts: [4]usize = undefined;
        for (&cuts) |*c| c.* = rand.uintLessThan(usize, len + 1);
        for (1..cuts.len) |a| {
            const v = cuts[a];
            var b = a;
            while (b > 0 and cuts[b - 1] > v) : (b -= 1) cuts[b] = cuts[b - 1];
            cuts[b] = v;
        }
        var texts: [2][17]u8 = undefined;
        var lens: [2]usize = undefined;
        for (0..2) |k| {
            lens[k] = rand.uintLessThan(usize, 17);
            fillRandomBytes(rand, texts[k][0..lens[k]]);
        }
        try editAndUpdateMulti(&ast, &.{
            .{ .old_lo = cuts[0], .old_hi = cuts[1], .new_text = texts[0][0..lens[0]] },
            .{ .old_lo = cuts[2], .old_hi = cuts[3], .new_text = texts[1][0..lens[1]] },
        });
        try fuzzCompare(testing.allocator, &ast);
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

    try editAndUpdate(&ast, lo, lo + decl.len, "const c = 4;");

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
        fillRandomBytes(rand, snip[0..snip_len]);
        try editAndUpdate(&ast, lo, hi, snip[0..snip_len]);
        try fuzzCompare(testing.allocator, &ast);
    }
}

test "update: fuzz chained edits over a large real file match fresh parse" {
    const large_source = @embedFile("Parse.zig");
    var ast = try createFromBytesArray(
        testing.allocator,
        try bytesWithNul(testing.allocator, large_source),
        .zig,
        .extended,
    );
    defer ast.destroy();
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
    try testing.expect(ast.source.len > 100_000);

    var prng = std.Random.DefaultPrng.init(0x1a2e3c4d5f607182);
    const rand = prng.random();

    // Clean phase: insert complete comment lines before random top-level
    // declarations, keeping the source valid so root-decl reuse runs on a
    // large token/node graph and the full valid-tree oracle applies.
    for (0..20) |i| {
        const at = randomTopLevelLineStart(ast.source, rand) orelse return error.TestUnexpectedResult;
        var buf: [32]u8 = undefined;
        const comment = std.fmt.bufPrint(&buf, "// fuzz {d}\n", .{i}) catch unreachable;
        try editAndUpdate(&ast, at, at, comment);
        try expectMatchesFreshParse(testing.allocator, &ast);
    }

    // Error phase: arbitrary-byte edits chained on top of the grown file; the
    // oracle now compares the full tree including parse errors.
    for (0..30) |_| {
        const len = ast.source.len;
        const lo = rand.uintLessThan(usize, len);
        const hi = @min(lo + rand.uintLessThan(usize, 24), len);
        var snip: [24]u8 = undefined;
        const snip_len = rand.uintLessThan(usize, snip.len + 1);
        fillRandomBytes(rand, snip[0..snip_len]);
        try editAndUpdate(&ast, lo, hi, snip[0..snip_len]);
        try fuzzCompare(testing.allocator, &ast);
    }
}

test {
    _ = Parse;
    // _ = Render;
}
