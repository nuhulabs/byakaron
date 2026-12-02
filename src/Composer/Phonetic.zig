//! Banglish spelling variants: the other Latin a Bangla word is often typed
//! with. Avro's dictionary search already reads every consonant spelling (s for
//! স শ ষ, t for ত ট, j for জ য, ph for ফ), so these are what it cannot: a vowel
//! heard differently (kotha for katha, kemon for kamon), a long vowel spelled
//! English-style (ee, oo), w or y for a vowel, a doubled letter left out.
//!
//! `variants` rewrites a typed word with one rule, or two, each at a cost in
//! milli-edits (Spell's unit, as in KeySlip.zig). The composer searches Avro's
//! dictionary for each, cheapest first, when what was typed is no word. Rules a
//! user's own picks have confirmed get cheaper (`Model.rule_counts`).

const std = @import("std");

pub const Rule = struct {
    from: []const u8,
    to: []const u8,
    milli: i64,
    /// Only where the word ends (`y` for a final vowel).
    at_end: bool = false,
};

/// Every rule, in a fixed order: `Model` keeps a count per index.
pub const rules = [_]Rule{
    .{ .from = "o", .to = "a", .milli = 400 },
    .{ .from = "a", .to = "o", .milli = 400 },
    .{ .from = "e", .to = "a", .milli = 450 },
    .{ .from = "a", .to = "e", .milli = 450 },
    .{ .from = "i", .to = "e", .milli = 450 },
    .{ .from = "e", .to = "i", .milli = 450 },
    .{ .from = "u", .to = "o", .milli = 400 },
    .{ .from = "o", .to = "u", .milli = 400 },
    .{ .from = "ee", .to = "i", .milli = 250 },
    .{ .from = "oo", .to = "u", .milli = 250 },
    .{ .from = "ou", .to = "o", .milli = 350 },
    .{ .from = "w", .to = "o", .milli = 400 },
    .{ .from = "y", .to = "i", .milli = 350, .at_end = true },
    .{ .from = "y", .to = "e", .milli = 400, .at_end = true },
    .{ .from = "ai", .to = "oi", .milli = 350 },
    .{ .from = "oi", .to = "ai", .milli = 350 },
    .{ .from = "cc", .to = "cch", .milli = 300 },
    .{ .from = "ch", .to = "cch", .milli = 400 },
};

pub const rule_count = rules.len;

/// What a rule costs once the user's picks confirmed it `count` times: down by
/// `learned_step` a time, to `min_milli`.
pub fn ruleMilli(index: usize, count: u32) i64 {
    const learned: i64 = @intCast(@min(count, max_learned));
    return @max(min_milli, rules[index].milli - learned * learned_step);
}
pub const learned_step: i64 = 30;
pub const max_learned: u32 = 8;
pub const min_milli: i64 = 150;

/// Two rules together cost at most this.
pub const max_milli: i64 = 850;

pub const Variant = struct {
    latin: []const u8,
    milli: i64,
    /// The rules applied (indices into `rules`), null where fewer.
    applied: [2]?u8 = .{ null, null },
};

/// The longest word variants are made for.
pub const max_len = 20;

/// Latin words one or two rules from `latin`, cheapest first, at most `limit`,
/// without `latin` itself. `counts` (one per rule, or empty) lowers the cost of
/// rules the user has confirmed. Strings live in `arena`.
pub fn variants(arena: std.mem.Allocator, latin: []const u8, counts: []const u32, limit: usize) ![]Variant {
    if (latin.len < 2 or latin.len > max_len) return &.{};
    var best: std.StringArrayHashMapUnmanaged(Variant) = .empty;
    var singles: std.ArrayList(Variant) = .empty;
    try applyAll(arena, latin, counts, null, &best, &singles);
    // A second rule on top of each cheap first one.
    std.mem.sort(Variant, singles.items, {}, cheaper);
    for (singles.items[0..@min(singles.items.len, 12)]) |first| {
        try applyAll(arena, first.latin, counts, first, &best, null);
    }
    _ = best.swapRemove(latin);

    const out = try arena.alloc(Variant, best.count());
    @memcpy(out, best.values());
    std.mem.sort(Variant, out, {}, cheaper);
    return out[0..@min(out.len, limit)];
}

fn cheaper(_: void, a: Variant, b: Variant) bool {
    if (a.milli != b.milli) return a.milli < b.milli;
    return std.mem.order(u8, a.latin, b.latin) == .lt;
}

/// Each rule at each place it matches in `word`, on top of `base` (a first
/// rule's variant, or null for the word as typed).
fn applyAll(
    arena: std.mem.Allocator,
    word: []const u8,
    counts: []const u32,
    base: ?Variant,
    best: *std.StringArrayHashMapUnmanaged(Variant),
    singles: ?*std.ArrayList(Variant),
) !void {
    for (rules, 0..) |r, ri| {
        const milli = (if (base) |b| b.milli else 0) + ruleMilli(ri, if (ri < counts.len) counts[ri] else 0);
        if (milli > max_milli) continue;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, word, at, r.from)) |i| : (at = i + 1) {
            if (r.at_end and i + r.from.len != word.len) continue;
            // `ch` for `cch` only where it is not already doubled.
            if (std.mem.eql(u8, r.from, "ch") and i > 0 and word[i - 1] == 'c') continue;
            // A vowel rule inside a longer vowel spelling it would split (the
            // `o` of `ou`, the `a` of `ai`) is left to that spelling's rule.
            if (r.from.len == 1 and partOfDigraph(word, i)) continue;
            const v = try std.mem.concat(arena, u8, &.{ word[0..i], r.to, word[i + r.from.len ..] });
            var applied: [2]?u8 = .{ @intCast(ri), null };
            if (base) |b| applied = .{ b.applied[0], @intCast(ri) };
            const variant: Variant = .{ .latin = v, .milli = milli, .applied = applied };
            const gop = try best.getOrPut(arena, v);
            if (!gop.found_existing or gop.value_ptr.milli > milli) gop.value_ptr.* = variant;
            if (singles) |s| try s.append(arena, variant);
        }
    }
}

fn partOfDigraph(word: []const u8, i: usize) bool {
    const pairs = [_][]const u8{ "ou", "oi", "ai", "ee", "oo" };
    for (pairs) |p| {
        if (i + 1 < word.len and word[i] == p[0] and word[i + 1] == p[1]) return true;
        if (i > 0 and word[i - 1] == p[0] and word[i] == p[1]) return true;
    }
    return false;
}

// ------------ TESTING ------------
const testing = std.testing;

test "variants: a vowel heard differently, cheapest first, never the word itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try variants(a, "kotha", &.{}, 100);
    var katha = false;
    for (list, 0..) |v, i| {
        try testing.expect(!std.mem.eql(u8, v.latin, "kotha"));
        if (std.mem.eql(u8, v.latin, "katha")) katha = v.milli == 400;
        if (i > 0) try testing.expect(list[i - 1].milli <= v.milli);
    }
    try testing.expect(katha);
    // Two rules: kamon from kemun (e→a, u→o).
    var two = false;
    for (try variants(a, "kemun", &.{}, 200)) |v| two = two or (std.mem.eql(u8, v.latin, "kamon") and v.applied[1] != null);
    try testing.expect(two);
}

test "variants: end-only rules, digraphs, learned rules are cheaper" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var end_i = false;
    for (try variants(a, "korchy", &.{}, 100)) |v| {
        end_i = end_i or std.mem.eql(u8, v.latin, "korchi");
        // y only at the end.
        try testing.expect(!std.mem.eql(u8, v.latin, "koichy"));
    }
    try testing.expect(end_i);
    // The o of `ou` is not rewritten alone (`au` would be a new spelling).
    for (try variants(a, "bou", &.{}, 100)) |v| try testing.expect(!std.mem.eql(u8, v.latin, "bau"));

    var counts: [rule_count]u32 = @splat(0);
    counts[0] = 5; // o → a, confirmed five times
    const learned = try variants(a, "kotha", &counts, 100);
    try testing.expectEqualStrings("katha", learned[0].latin);
    try testing.expectEqual(@as(i64, 400 - 5 * learned_step), learned[0].milli);
}
