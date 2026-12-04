//! What the keyboard learns from one person's typing, kept in the store as
//! `typing-model.txt` next to the learned choices:
//! - the words they commit and the word before each (a personal language
//!   model whose counts fade, so last month's words weigh less than today's);
//! - where on each key their taps land on average (a thumb that always hits a
//!   little left of centre), to read touches against;
//! - which Banglish spelling rules (Phonetic.zig) their picks confirmed;
//! - autocorrections they undid, so the same one is not made again.
//!
//! Counts fade with a half-life counted in committed words, not time: a
//! keyboard unused for a month has not forgotten anything.

const Model = @This();

const std = @import("std");
const KeySlip = @import("key_slip");
const Phonetic = @import("Phonetic.zig");

gpa: std.mem.Allocator,
/// Words committed so far: the clock counts fade by.
tick: u32 = 0,
unigrams: std.StringHashMapUnmanaged(Entry) = .empty,
/// "w1\x1fw2".
bigrams: std.StringHashMapUnmanaged(Entry) = .empty,
/// "latin\x1fword": autocorrections undone.
rejections: std.StringHashMapUnmanaged(Entry) = .empty,
rule_counts: [Phonetic.rule_count]u32 = @splat(0),
keys: [26]KeyStat = @splat(.{}),

pub const Entry = struct { count: f32, last: u32 };

/// The mean offset of the taps on one letter key, in key units (KeySlip.Touch).
pub const KeyStat = struct { n: u32 = 0, dx: f32 = 0, dy: f32 = 0 };

/// Commits after which a count weighs half.
pub const half_life: f32 = 1500;
/// Entries kept per table; the weakest go beyond.
pub const capacity: usize = 4000;
pub const rejection_capacity: usize = 500;
/// Taps on a key before its mean offset is trusted.
pub const min_key_taps: u32 = 15;
/// How fast a key's mean follows new taps once it has many.
const key_rate: f32 = 0.03;

pub fn init(gpa: std.mem.Allocator) Model {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Model) void {
    inline for (.{ &self.unigrams, &self.bigrams, &self.rejections }) |map| freeMap(self.gpa, map);
}

fn freeMap(gpa: std.mem.Allocator, map: *std.StringHashMapUnmanaged(Entry)) void {
    var it = map.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    map.deinit(gpa);
}

/// Forget everything.
pub fn clear(self: *Model) void {
    self.deinit();
    self.* = .init(self.gpa);
}

fn faded(self: Model, e: Entry) f32 {
    const age: f32 = @floatFromInt(self.tick -| e.last);
    return e.count * std.math.exp2(-age / half_life);
}

fn get(self: Model, map: *const std.StringHashMapUnmanaged(Entry), key: []const u8) f32 {
    const e = map.get(key) orelse return 0;
    return self.faded(e);
}

fn bump(self: *Model, map: *std.StringHashMapUnmanaged(Entry), key: []const u8, by: f32, cap: usize) !void {
    const gop = try map.getOrPut(self.gpa, key);
    if (gop.found_existing) {
        const now = self.faded(gop.value_ptr.*) + by;
        if (now <= 0.05) {
            const k = gop.key_ptr.*;
            map.removeByPtr(gop.key_ptr);
            self.gpa.free(k);
            return;
        }
        gop.value_ptr.* = .{ .count = now, .last = self.tick };
    } else {
        if (by <= 0) {
            map.removeByPtr(gop.key_ptr);
            return;
        }
        gop.key_ptr.* = self.gpa.dupe(u8, key) catch |err| {
            map.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.value_ptr.* = .{ .count = by, .last = self.tick };
    }
    if (map.count() > cap) try self.prune(map, cap * 3 / 4);
}

/// Keep the `keep` strongest entries of `map`.
fn prune(self: *Model, map: *std.StringHashMapUnmanaged(Entry), keep: usize) !void {
    const Ranked = struct { key: []const u8, weight: f32 };
    const list = try self.gpa.alloc(Ranked, map.count());
    defer self.gpa.free(list);
    var it = map.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) list[i] = .{ .key = e.key_ptr.*, .weight = self.faded(e.value_ptr.*) };
    std.mem.sort(Ranked, list, {}, struct {
        fn more(_: void, a: Ranked, b: Ranked) bool {
            return a.weight > b.weight;
        }
    }.more);
    for (list[@min(keep, list.len)..]) |r| {
        _ = map.remove(r.key);
        self.gpa.free(r.key);
    }
}

fn pairKey(buf: []u8, a: []const u8, b: []const u8) ?[]const u8 {
    if (a.len + 1 + b.len > buf.len) return null;
    @memcpy(buf[0..a.len], a);
    buf[a.len] = 0x1f;
    @memcpy(buf[a.len + 1 ..][0..b.len], b);
    return buf[0 .. a.len + 1 + b.len];
}

// —— The personal language model ——

/// `word` was committed after `previous` ("" at the start of a text).
pub fn learn(self: *Model, word: []const u8, previous: []const u8) !void {
    if (!learnable(word)) return;
    self.tick +%= 1;
    try self.bump(&self.unigrams, word, 1, capacity);
    if (previous.len > 0 and learnable(previous)) {
        var buf: [256]u8 = undefined;
        if (pairKey(&buf, previous, word)) |k| try self.bump(&self.bigrams, k, 1, capacity);
    }
}

/// Take back a `learn` (its word was an autocorrection the user undid).
pub fn unlearn(self: *Model, word: []const u8, previous: []const u8) !void {
    if (!learnable(word)) return;
    try self.bump(&self.unigrams, word, -1, capacity);
    if (previous.len > 0) {
        var buf: [256]u8 = undefined;
        if (pairKey(&buf, previous, word)) |k| try self.bump(&self.bigrams, k, -1, capacity);
    }
}

/// A word worth counting: some letters, no space, not too long.
fn learnable(word: []const u8) bool {
    if (word.len == 0 or word.len > 120) return false;
    if (std.mem.indexOfAny(u8, word, " \t\n\x1f") != null) return false;
    for (word) |c| if (c >= 0x80 or std.ascii.isAlphabetic(c)) return true;
    return false;
}

/// How often (faded) `word` was committed.
pub fn count(self: Model, word: []const u8) f32 {
    return self.get(&self.unigrams, word);
}

/// How often (faded) `word` was committed right after `previous`.
pub fn pairCount(self: Model, previous: []const u8, word: []const u8) f32 {
    var buf: [256]u8 = undefined;
    const k = pairKey(&buf, previous, word) orelse return 0;
    return self.get(&self.bigrams, k);
}

// —— Autocorrections undone ——

pub fn reject(self: *Model, latin: []const u8, word: []const u8) !void {
    var buf: [256]u8 = undefined;
    const k = pairKey(&buf, latin, word) orelse return;
    try self.bump(&self.rejections, k, 1, rejection_capacity);
}

pub fn rejected(self: Model, latin: []const u8, word: []const u8) f32 {
    var buf: [256]u8 = undefined;
    const k = pairKey(&buf, latin, word) orelse return 0;
    return self.get(&self.rejections, k);
}

/// The user chose `word` for `latin` themselves: an undo of that correction
/// no longer holds it back.
pub fn forgive(self: *Model, latin: []const u8, word: []const u8) void {
    var buf: [256]u8 = undefined;
    const k = pairKey(&buf, latin, word) orelse return;
    const kv = self.rejections.fetchRemove(k) orelse return;
    self.gpa.free(kv.key);
}

// —— Spelling rules and touches ——

pub fn confirmRule(self: *Model, index: usize) void {
    if (index < self.rule_counts.len) self.rule_counts[index] +|= 1;
}

/// A tap on letter `c` landed at `touch` on a word typed as meant.
pub fn learnTouch(self: *Model, c: u8, touch: KeySlip.Touch) void {
    const i = letterIndex(c) orelse return;
    if (!std.math.isFinite(touch.dx) or !std.math.isFinite(touch.dy)) return;
    if (@abs(touch.dx) > 1 or @abs(touch.dy) > 1) return;
    const s = &self.keys[i];
    s.n +|= 1;
    const rate = @max(1 / @as(f32, @floatFromInt(s.n)), key_rate);
    s.dx += rate * (touch.dx - s.dx);
    s.dy += rate * (touch.dy - s.dy);
}

/// `touch` read against where this person's taps on `c` usually land: a tap
/// at their usual spot counts as the key's centre.
pub fn adjustTouch(self: Model, c: u8, touch: KeySlip.Touch) KeySlip.Touch {
    const i = letterIndex(c) orelse return touch;
    const s = self.keys[i];
    if (s.n < min_key_taps) return touch;
    const m = max_key_shift;
    return .{ .dx = touch.dx - std.math.clamp(s.dx, -m, m), .dy = touch.dy - std.math.clamp(s.dy, -m, m) };
}

/// How far a key's learned centre may move from the drawn one, in key units:
/// further, and a thumb's habit would hide real slips onto the next key.
pub const max_key_shift: f32 = 0.3;

fn letterIndex(c: u8) ?usize {
    const l = std.ascii.toLower(c);
    return if (l >= 'a' and l <= 'z') l - 'a' else null;
}

// —— Text form ——
//
// v1 <tick>
// u <count> <last> <word>
// b <count> <last> <w1> <w2>
// r <count> <last> <latin> <word>
// p <rule> <count>
// k <letter> <n> <dx> <dy>
//
// Fields are tab-separated; unknown lines are skipped, so a newer file loads.

pub fn serialize(self: Model, allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "v1\t{d}\n", .{self.tick});
    const tables = .{ .{ "u", &self.unigrams }, .{ "b", &self.bigrams }, .{ "r", &self.rejections } };
    inline for (tables) |t| {
        var it = t[1].iterator();
        while (it.next()) |e| {
            try out.print(allocator, "{s}\t{d:.3}\t{d}\t", .{ t[0], e.value_ptr.count, e.value_ptr.last });
            for (e.key_ptr.*) |c| try out.append(allocator, if (c == 0x1f) '\t' else c);
            try out.append(allocator, '\n');
        }
    }
    for (self.rule_counts, 0..) |n, i| if (n > 0) try out.print(allocator, "p\t{d}\t{d}\n", .{ i, n });
    for (self.keys, 0..) |s, i| if (s.n > 0) try out.print(allocator, "k\t{c}\t{d}\t{d:.4}\t{d:.4}\n", .{ @as(u8, @intCast('a' + i)), s.n, s.dx, s.dy });
    return out.toOwnedSlice(allocator);
}

/// Replace the model with `text` (`serialize`'s form).
pub fn load(self: *Model, text: []const u8) !void {
    self.clear();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const kind = f.first();
        if (std.mem.eql(u8, kind, "v1")) {
            self.tick = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch 0;
        } else if (kind.len == 1 and std.mem.indexOfScalar(u8, "ubr", kind[0]) != null) {
            const c = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
            const last = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            const a = f.next() orelse continue;
            var buf: [256]u8 = undefined;
            const key = if (kind[0] == 'u') a else pairKey(&buf, a, f.next() orelse continue) orelse continue;
            if (!std.math.isFinite(c) or c <= 0) continue;
            const map = switch (kind[0]) {
                'u' => &self.unigrams,
                'b' => &self.bigrams,
                else => &self.rejections,
            };
            const gop = try map.getOrPut(self.gpa, key);
            if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, key);
            gop.value_ptr.* = .{ .count = c, .last = last };
        } else if (std.mem.eql(u8, kind, "p")) {
            const i = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
            const n = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            if (i < self.rule_counts.len) self.rule_counts[i] = n;
        } else if (std.mem.eql(u8, kind, "k")) {
            const l = f.next() orelse continue;
            if (l.len != 1) continue;
            const i = letterIndex(l[0]) orelse continue;
            const n = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            const dx = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
            const dy = std.fmt.parseFloat(f32, f.next() orelse continue) catch continue;
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) continue;
            self.keys[i] = .{ .n = n, .dx = std.math.clamp(dx, -1, 1), .dy = std.math.clamp(dy, -1, 1) };
        }
    }
}

// ------------ TESTING ------------
const testing = std.testing;

test "words and pairs are counted, fade, and are taken back" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try m.learn("আমি", "");
    try m.learn("ভালো", "আমি");
    try m.learn("ভালো", "আমি");
    try testing.expectApproxEqAbs(@as(f32, 2), m.count("ভালো"), 0.01);
    try testing.expect(m.pairCount("আমি", "ভালো") > 1.9);
    try testing.expectEqual(@as(f32, 0), m.pairCount("ভালো", "আমি"));
    // Half a half-life later, less.
    m.tick += @intFromFloat(half_life);
    try testing.expect(m.count("ভালো") < 1.01);
    try m.unlearn("ভালো", "আমি");
    try testing.expect(m.count("ভালো") < 0.05);
    // Not words.
    try m.learn("১২", "");
    try m.learn("আমি ভালো", "");
    try testing.expectEqual(@as(f32, 0), m.count("আমি ভালো"));
}

test "the weakest entries go when a table is full" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    var buf: [16]u8 = undefined;
    for (0..capacity + 10) |i| try m.learn(try std.fmt.bufPrint(&buf, "w{d}", .{i}), "");
    try testing.expect(m.unigrams.count() <= capacity);
    // The newest is kept.
    try testing.expect(m.count(try std.fmt.bufPrint(&buf, "w{d}", .{capacity + 9})) > 0.9);
}

test "touches: a key's usual spot becomes its centre once trusted" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    const t: KeySlip.Touch = .{ .dx = -0.2, .dy = 0.1 };
    for (0..min_key_taps - 1) |_| m.learnTouch('t', t);
    try testing.expectEqual(t.dx, m.adjustTouch('t', t).dx);
    m.learnTouch('T', t);
    const adjusted = m.adjustTouch('t', t);
    try testing.expectApproxEqAbs(@as(f32, 0), adjusted.dx, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), adjusted.dy, 0.001);
    // Other keys are untouched.
    try testing.expectEqual(t.dx, m.adjustTouch('r', t).dx);
}

test "serialize and load round-trip" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try m.learn("আমি", "");
    try m.learn("ভালো", "আমি");
    try m.reject("amibhalo", "আমি ভাল");
    m.confirmRule(3);
    for (0..20) |_| m.learnTouch('k', .{ .dx = 0.1, .dy = -0.1 });
    const text = try m.serialize(testing.allocator);
    defer testing.allocator.free(text);

    var n = Model.init(testing.allocator);
    defer n.deinit();
    try n.load(text);
    try n.load(text); // a second load replaces, never adds
    try testing.expectEqual(m.tick, n.tick);
    try testing.expectApproxEqAbs(m.count("ভালো"), n.count("ভালো"), 0.01);
    try testing.expect(n.pairCount("আমি", "ভালো") > 0.9);
    try testing.expect(n.rejected("amibhalo", "আমি ভাল") > 0.9);
    try testing.expectEqual(@as(u32, 1), n.rule_counts[3]);
    try testing.expectEqual(@as(u32, 20), n.keys['k' - 'a'].n);
    try n.load("garbage\nu\tx\n\n");
    try testing.expectEqual(@as(usize, 0), n.unigrams.count());
}
