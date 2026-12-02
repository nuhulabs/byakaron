//! Key slips on a QWERTY keyboard: the finger meant one key and hit its
//! neighbour, hit two keys, swapped two, or missed (or held) Shift. Avro reads
//! the Latin keys, so the closeness of two keys is lost once a word is Bangla:
//! ট and র are as far apart there as any two letters, though T and R touch.
//!
//! Three uses, each behind its own setting (all off by default):
//! - `layoutConfusions`: Bangla letter pairs whose keys touch, as cheap
//!   substitutions for Spell's edit distance (`layout_confusions`).
//! - `slips`: Latin words one slip away from what was typed, each with a cost,
//!   for the composer to transliterate and Spell to look up
//!   (`key_slip_corrections`).
//! - `Touch`: where on its key a tap landed, from a phone's keyboard, so a tap
//!   on the edge next to R makes R cheap and one in the middle of T does not
//!   (`touch_corrections`).
//!
//! Costs are milli-edits, Spell's unit: 1000 is one ordinary edit.

const std = @import("std");

/// Hardware keyboards stagger rows by a quarter and three quarters of a key;
/// phone keyboards by a half and one and a half (the home row is centred).
pub const Geometry = enum { hardware, touch };

pub const Point = struct { x: f32, y: f32 };

/// Where a tap landed on its key: the offset from the key's centre in key
/// widths (`dx`, right is positive) and key heights (`dy`, down is positive),
/// as the touch keyboard measured it. 0.5 is the key's edge.
pub const Touch = struct { dx: f32, dy: f32 };

pub const rows = [_][]const u8{ "qwertyuiop", "asdfghjkl", "zxcvbnm" };

fn rowOffset(geometry: Geometry, row: usize) f32 {
    return switch (geometry) {
        .hardware => ([_]f32{ 0, 0.25, 0.75 })[row],
        .touch => ([_]f32{ 0, 0.5, 1.5 })[row],
    };
}

/// The centre of a letter key in key units (either case), null for anything
/// that is not a letter.
pub fn center(geometry: Geometry, c: u8) ?Point {
    const lower = std.ascii.toLower(c);
    for (rows, 0..) |row, r| if (std.mem.indexOfScalar(u8, row, lower)) |col| {
        return .{ .x = @as(f32, @floatFromInt(col)) + rowOffset(geometry, r), .y = @floatFromInt(r) };
    };
    return null;
}

fn dist2(a: Point, b: Point) f32 {
    return (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y);
}

/// Keys whose centres are this close (in key units) are neighbours: the four
/// beside and the two or three diagonally above and below.
const neighbour_radius: f32 = 1.3;

/// Neighbours of letter key `c`, in `rows` order.
pub fn neighbours(geometry: Geometry, c: u8, out: *[8]u8) []const u8 {
    const from = center(geometry, c) orelse return out[0..0];
    var n: usize = 0;
    for (rows) |row| for (row) |k| {
        if (k == std.ascii.toLower(c)) continue;
        const to = center(geometry, k).?;
        if (dist2(from, to) > neighbour_radius * neighbour_radius) continue;
        if (n == out.len) break;
        out[n] = k;
        n += 1;
    };
    return out[0..n];
}

/// Letters Avro reads differently in upper case (t ত, T ট): a missed or held
/// Shift is a slip of its own. The others are the same letter either way.
pub const case_sensitive = "dinorstuyz";

pub fn isCaseSensitive(c: u8) bool {
    return std.mem.indexOfScalar(u8, case_sensitive, std.ascii.toLower(c)) != null;
}

// —— Costs ——

/// Hitting a neighbour: cheap when the tap landed near it, dearer the further
/// away. `d_alt2` and `d_typed2` are squared distances from where the finger
/// landed to the neighbour and to the key it hit (a Gaussian's log odds).
/// Without a touch the finger is taken to be on the key's centre: a side
/// neighbour costs `side_milli`.
pub fn neighbourMilli(d_alt2: f32, d_typed2: f32) i64 {
    const base: f32 = 170;
    const per_unit: f32 = side_milli - base;
    const m = base + per_unit * (d_alt2 - d_typed2);
    return @intFromFloat(std.math.clamp(@round(m), 150, 1_000));
}
pub const side_milli: f32 = 500;
pub const case_milli: i64 = 450;
pub const extra_key_milli: i64 = 500;
pub const swap_milli: i64 = 600;
/// Slips dearer than this are not worth a dictionary lookup.
pub const max_slip_milli: i64 = 900;

// —— Slips of a typed Latin word ——

pub const Slip = struct {
    latin: []const u8,
    milli: i64,
};

pub const Options = struct {
    geometry: Geometry = .hardware,
    /// One per typed character, where the shell knew it (null where not, or
    /// empty for a hardware keyboard).
    touches: []const ?Touch = &.{},
};

/// The longest word slips are made for: a long word has enough letters left
/// for Spell's own edit distance.
pub const max_len = 24;

/// Every Latin word one slip from `latin`, cheapest cost per word, cheapest
/// first. `latin` itself is not among them. Strings are allocated with
/// `allocator` (an arena is expected).
pub fn slips(allocator: std.mem.Allocator, latin: []const u8, options: Options) ![]Slip {
    var best: std.StringArrayHashMapUnmanaged(i64) = .empty;
    if (latin.len == 0 or latin.len > max_len) return &.{};

    const add = struct {
        fn f(a: std.mem.Allocator, map: *std.StringArrayHashMapUnmanaged(i64), original: []const u8, word: []u8, milli: i64) !void {
            if (milli > max_slip_milli or word.len == 0 or std.mem.eql(u8, word, original)) {
                a.free(word);
                return;
            }
            const gop = try map.getOrPut(a, word);
            if (gop.found_existing) {
                a.free(word);
                gop.value_ptr.* = @min(gop.value_ptr.*, milli);
            } else gop.value_ptr.* = milli;
        }
    }.f;

    for (latin, 0..) |c, i| {
        const touch: ?Touch = if (i < options.touches.len) options.touches[i] else null;
        // A neighbour instead of `c`, in `c`'s case.
        if (center(options.geometry, c)) |typed_at| {
            const landed: Point = if (touch) |t| .{ .x = typed_at.x + t.dx, .y = typed_at.y + t.dy } else typed_at;
            const d_typed2 = dist2(landed, typed_at);
            var buf: [8]u8 = undefined;
            for (neighbours(options.geometry, c, &buf)) |n| {
                const milli = neighbourMilli(dist2(landed, center(options.geometry, n).?), d_typed2);
                const word = try allocator.dupe(u8, latin);
                word[i] = if (std.ascii.isUpper(c)) std.ascii.toUpper(n) else n;
                try add(allocator, &best, latin, word, milli);
            }
        }
        // Shift missed or held.
        if (std.ascii.isAlphabetic(c) and isCaseSensitive(c)) {
            const word = try allocator.dupe(u8, latin);
            word[i] = if (std.ascii.isUpper(c)) std.ascii.toLower(c) else std.ascii.toUpper(c);
            try add(allocator, &best, latin, word, case_milli);
        }
        // An extra key: a doubled letter, or one beside the letter before or
        // after it (the finger brushed both).
        if (latin.len > 1 and extraKey(options.geometry, latin, i)) {
            const word = try allocator.alloc(u8, latin.len - 1);
            @memcpy(word[0..i], latin[0..i]);
            @memcpy(word[i..], latin[i + 1 ..]);
            try add(allocator, &best, latin, word, extra_key_milli);
        }
        // Two keys swapped.
        if (i + 1 < latin.len and latin[i] != latin[i + 1]) {
            const word = try allocator.dupe(u8, latin);
            std.mem.swap(u8, &word[i], &word[i + 1]);
            try add(allocator, &best, latin, word, swap_milli);
        }
    }

    const out = try allocator.alloc(Slip, best.count());
    for (best.keys(), best.values(), out) |k, v, *s| s.* = .{ .latin = k, .milli = v };
    std.mem.sort(Slip, out, {}, struct {
        fn less(_: void, a: Slip, b: Slip) bool {
            if (a.milli != b.milli) return a.milli < b.milli;
            return std.mem.order(u8, a.latin, b.latin) == .lt;
        }
    }.less);
    best.deinit(allocator);
    return out;
}

fn extraKey(geometry: Geometry, latin: []const u8, i: usize) bool {
    const c = latin[i];
    const here = center(geometry, c) orelse return false;
    for ([_]?usize{ if (i > 0) i - 1 else null, if (i + 1 < latin.len) i + 1 else null }) |j_opt| {
        const j = j_opt orelse continue;
        const other = latin[j];
        if (other == c) return true;
        const there = center(geometry, other) orelse continue;
        if (dist2(here, there) <= neighbour_radius * neighbour_radius) return true;
    }
    return false;
}

// —— Bangla letter pairs whose keys touch ——

/// One key's Bangla, as Avro types it: `alone` at the start of a word, `sign`
/// after a consonant (a vowel's sign; a consonant is itself).
const KeyLetter = struct { key: u8, alone: []const u8, sign: []const u8 };

/// Single keys that make a single Bangla letter (`zig build test` checks each
/// against the transliterator). Keys that make a cluster (x ক্স, y ইয়) or
/// join the next (h after k) are left out.
pub const key_letters = [_]KeyLetter{
    .{ .key = 'b', .alone = "ব", .sign = "ব" },  .{ .key = 'c', .alone = "চ", .sign = "চ" },
    .{ .key = 'd', .alone = "দ", .sign = "দ" },  .{ .key = 'D', .alone = "ড", .sign = "ড" },
    .{ .key = 'f', .alone = "ফ", .sign = "ফ" },  .{ .key = 'g', .alone = "গ", .sign = "গ" },
    .{ .key = 'j', .alone = "জ", .sign = "জ" },  .{ .key = 'k', .alone = "ক", .sign = "ক" },
    .{ .key = 'l', .alone = "ল", .sign = "ল" },  .{ .key = 'm', .alone = "ম", .sign = "ম" },
    .{ .key = 'n', .alone = "ন", .sign = "ন" },  .{ .key = 'N', .alone = "ণ", .sign = "ণ" },
    .{ .key = 'p', .alone = "প", .sign = "প" },  .{ .key = 'r', .alone = "র", .sign = "র" },
    .{ .key = 'R', .alone = "\u{09DC}", .sign = "\u{09DC}" }, .{ .key = 's', .alone = "স", .sign = "স" },
    .{ .key = 'S', .alone = "শ", .sign = "শ" },  .{ .key = 't', .alone = "ত", .sign = "ত" },
    .{ .key = 'T', .alone = "ট", .sign = "ট" },  .{ .key = 'v', .alone = "ভ", .sign = "ভ" },
    .{ .key = 'z', .alone = "য", .sign = "য" },  .{ .key = 'a', .alone = "আ", .sign = "া" },
    .{ .key = 'e', .alone = "এ", .sign = "ে" },  .{ .key = 'i', .alone = "ই", .sign = "ি" },
    .{ .key = 'I', .alone = "ঈ", .sign = "ী" },  .{ .key = 'u', .alone = "উ", .sign = "ু" },
    .{ .key = 'U', .alone = "ঊ", .sign = "ূ" },  .{ .key = 'O', .alone = "ও", .sign = "ো" },
};

fn isVowel(l: KeyLetter) bool {
    return !std.mem.eql(u8, l.alone, l.sign);
}

fn keyLetter(k: u8) ?KeyLetter {
    for (key_letters) |l| if (l.key == k) return l;
    return null;
}

/// What a layout confusion costs over the same slip typed in Latin: Spell
/// sees only the Bangla, where a swap of two touching keys' letters is less
/// sure to be a slip than the keys themselves.
pub const layout_extra_milli: i64 = 250;

pub const Confusion = struct {
    from: []const u8,
    to: []const u8,
    milli: i64,
};

/// Bangla letters (and vowel signs) whose keys touch, both ways: what Spell
/// adds to its confusion table with `layout_confusions` on. A neighbour costs
/// what `slips` charges for it from the key's centre; a missed Shift
/// `case_milli`. Static: the same every call.
pub fn layoutConfusions() []const Confusion {
    return &layout_confusion_table;
}

const layout_confusion_table = blk: {
    @setEvalBranchQuota(200_000);
    var list: [512]Confusion = undefined;
    var n: usize = 0;
    for (key_letters) |a| for (key_letters) |b| {
        if (a.key == b.key) continue;
        // A consonant for a vowel sign (d for e: দ for ে) is a slip in Latin
        // but a change of shape in Bangla; priced cheap it let corpus junk
        // win (থেকেে for theked).
        if (isVowel(a) != isVowel(b)) continue;
        const milli: i64 = layout_extra_milli + if (std.ascii.toLower(a.key) == std.ascii.toLower(b.key))
            case_milli
        else if (std.ascii.isUpper(a.key) == std.ascii.isUpper(b.key) or !isCaseSensitive(a.key) or !isCaseSensitive(b.key)) m: {
            const pa = center(.hardware, a.key).?;
            const pb = center(.hardware, b.key).?;
            if (dist2(pa, pb) > neighbour_radius * neighbour_radius) continue;
            break :m neighbourMilli(dist2(pa, pb), 0);
        } else continue;
        for ([_][2][]const u8{ .{ a.alone, b.alone }, .{ a.sign, b.sign } }) |pair| {
            if (std.mem.eql(u8, pair[0], pair[1])) continue;
            var dup = false;
            for (list[0..n]) |e| dup = dup or (std.mem.eql(u8, e.from, pair[0]) and std.mem.eql(u8, e.to, pair[1]));
            if (dup) continue;
            list[n] = .{ .from = pair[0], .to = pair[1], .milli = milli };
            n += 1;
        }
    };
    var final: [n]Confusion = undefined;
    @memcpy(&final, list[0..n]);
    break :blk final;
};

// ------------ TESTING ------------
const testing = std.testing;

test "neighbours on a hardware keyboard" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("etdf", neighbours(.hardware, 'r', &buf));
    try testing.expectEqualStrings("qwsz", neighbours(.hardware, 'a', &buf));
    try testing.expectEqualStrings("hjbm", neighbours(.hardware, 'n', &buf));
    try testing.expectEqualStrings("", neighbours(.hardware, '1', &buf));
}

test "a side neighbour costs side_milli, a tap on the edge next to it much less" {
    const r = center(.touch, 'r').?;
    const t = center(.touch, 't').?;
    try testing.expectEqual(@as(i64, 500), neighbourMilli(dist2(r, t), 0));
    // The tap landed 0.45 of a key from r's centre, towards t.
    const landed: Point = .{ .x = r.x + 0.45, .y = r.y };
    try testing.expect(neighbourMilli(dist2(landed, t), dist2(landed, r)) < 220);
    // ... and away from t: dearer than with no touch at all.
    const away: Point = .{ .x = r.x - 0.45, .y = r.y };
    try testing.expect(neighbourMilli(dist2(away, t), dist2(away, r)) > 600);
}

test "slips of amt: a neighbour, a missed Shift, an extra key, a swap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try slips(arena.allocator(), "amt", .{});
    var found_r = false;
    var found_T = false;
    var found_swap = false;
    for (list) |s| {
        try testing.expect(s.milli <= max_slip_milli);
        try testing.expect(!std.mem.eql(u8, s.latin, "amt"));
        if (std.mem.eql(u8, s.latin, "amr")) found_r = s.milli == 500;
        if (std.mem.eql(u8, s.latin, "amT")) found_T = s.milli == case_milli;
        if (std.mem.eql(u8, s.latin, "atm")) found_swap = true;
    }
    try testing.expect(found_r and found_T and found_swap);
    // Cheapest first.
    for (list[1..], list[0 .. list.len - 1]) |b, a| try testing.expect(a.milli <= b.milli);
    // "ammar": the doubled m may be an extra key.
    const doubled = try slips(arena.allocator(), "ammar", .{});
    var found_amar = false;
    for (doubled) |s| found_amar = found_amar or std.mem.eql(u8, s.latin, "amar");
    try testing.expect(found_amar);
}

test "a touch near the next key makes that key the cheapest slip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const touches = [_]?Touch{ null, null, .{ .dx = -0.45, .dy = 0 } };
    const list = try slips(arena.allocator(), "amt", .{ .geometry = .touch, .touches = &touches });
    try testing.expectEqualStrings("amr", list[0].latin);
    try testing.expect(list[0].milli < 250);
}

test "layout confusions: neighbouring letters both ways, a missed Shift, no pair twice" {
    const table = layoutConfusions();
    try testing.expect(table.len > 40);
    var rt = false;
    var tr = false;
    var t_shift = false;
    var kar = false;
    for (table, 0..) |e, i| {
        rt = rt or (std.mem.eql(u8, e.from, "র") and std.mem.eql(u8, e.to, "ত"));
        tr = tr or (std.mem.eql(u8, e.from, "ত") and std.mem.eql(u8, e.to, "র"));
        t_shift = t_shift or (std.mem.eql(u8, e.from, "ত") and std.mem.eql(u8, e.to, "ট") and e.milli == case_milli + layout_extra_milli);
        // d is beside e, but দ for ে changes the word's shape: not a pair.
        try testing.expect(!(std.mem.eql(u8, e.from, "দ") and std.mem.eql(u8, e.to, "ে")));
        kar = kar or (std.mem.eql(u8, e.from, "ি") and std.mem.eql(u8, e.to, "ু"));
        for (table[0..i]) |p| try testing.expect(!(std.mem.eql(u8, p.from, e.from) and std.mem.eql(u8, p.to, e.to)));
    }
    try testing.expect(rt and tr and t_shift and kar);
}
