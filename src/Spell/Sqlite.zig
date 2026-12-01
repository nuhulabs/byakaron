//! SQLite-backed `Spell.VTable` on `zx.Db`: ziex's bundled SQLite
//! (`zx.Db.Sqlite`), or on iOS the same backend over Apple's libsqlite3
//! (`db_sqlite`, see build.zig `addEngine`).
//!
//! Opens a lexicon database (dictionary / deletes / bigrams / confusions) and
//! exposes the same `Spell` engine API used by apps/web and the macOS FFI.
//!
//! Two construction modes:
//! - `init` — open a private readonly connection to `path` (FFI / standalone).
//! - `initBorrowed` — use an existing `zx.Db` (ziex app global `zx.db`).

const Sqlite = @This();

const std = @import("std");
const Spell = @import("spell");
const zx = @import("zx");

/// The `zx.Db` SQLite backend: on iOS ziex's `Backend` over Apple's libsqlite3,
/// since ziex's own build of the amalgamation needs headers Zig lacks there.
const DbSqlite = if (@import("builtin").os.tag == .ios) @import("db_sqlite").Backend(zx.Db) else zx.Db.Sqlite;

allocator: std.mem.Allocator,
/// Set only when this backend opened the connection itself (`init`).
owned_db: zx.Db = undefined,
owns_db: bool = false,
db: *zx.Db,
spell: Spell,

/// Open `path` (plain filesystem path or `file:…` URL) and wrap it as a Spell backend.
pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !*Sqlite {
    const self = try allocator.create(Sqlite);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .owned_db = try DbSqlite.open(allocator, io, .{ .scheme = "sqlite", .path = .{ .raw = path } }, .{
            .readonly = true,
            .create = false,
            .max_pool_size = 1,
        }),
        .owns_db = true,
        .db = undefined,
        .spell = undefined,
    };
    errdefer self.owned_db.deinit();
    self.db = &self.owned_db;

    self.spell = Spell.init(&vtable, self);
    return self;
}

/// Wrap an existing app database into a caller-owned `Sqlite` slot (no heap alloc).
pub fn initBorrowedInto(self: *Sqlite, db: *zx.Db) void {
    self.* = .{
        .allocator = undefined,
        .owns_db = false,
        .db = db,
        .spell = undefined,
    };
    self.spell = Spell.init(&vtable, self);
}

/// Wrap an existing app database (does not take ownership; `deinit` only frees `self`).
pub fn initBorrowed(allocator: std.mem.Allocator, db: *zx.Db) !*Sqlite {
    const self = try allocator.create(Sqlite);
    initBorrowedInto(self, db);
    self.allocator = allocator;
    return self;
}

pub fn deinit(self: *Sqlite) void {
    if (self.owns_db) self.owned_db.deinit();
    self.allocator.destroy(self);
}

pub fn engine(self: *Sqlite) *Spell {
    return &self.spell;
}

const vtable = Spell.VTable{
    .lookup_words = lookupWords,
    .lookup_deletes = lookupDeletes,
    .prefix_suggest = prefixSuggestDb,
    .next_word_suggest = nextWordSuggestDb,
    .trigram_next_word_suggest = trigramNextWordSuggestDb,
    .lookup_bigrams = lookupBigrams,
    .lookup_bigrams_right = lookupBigramsRight,
    .lookup_trigrams = lookupTrigrams,
    .load_confusions = loadConfusions,
};

const ConfusionRow = struct {
    from_g: []const u8,
    to_g: []const u8,
    weight: f64,
};

fn asSelf(ctx: *anyopaque) *Sqlite {
    return @ptrCast(@alignCast(ctx));
}

fn lookupWords(ctx: *anyopaque, allocator: std.mem.Allocator, words: []const []const u8) ![]const Spell.LexiconEntry {
    return try asSelf(ctx).queryWordsIn(allocator, words);
}

fn lookupDeletes(ctx: *anyopaque, allocator: std.mem.Allocator, delete_keys: []const []const u8) ![]const Spell.DeleteLookupHit {
    return try asSelf(ctx).queryDeletesIn(allocator, delete_keys);
}

fn prefixSuggestDb(ctx: *anyopaque, allocator: std.mem.Allocator, prefix: []const u8, limit: i64) ![]const Spell.LexiconEntry {
    const self = asSelf(ctx);
    const like = try std.fmt.allocPrint(allocator, "{s}%", .{prefix});
    return try self.db.rows(allocator, Spell.LexiconEntry,
        \\SELECT word, frequency FROM dictionary
        \\WHERE word LIKE ?1
        \\ORDER BY frequency DESC, length(word) ASC
        \\LIMIT ?2
    , .{ like, limit });
}

fn nextWordSuggestDb(ctx: *anyopaque, allocator: std.mem.Allocator, previous_word: []const u8, limit: i64) ![]const Spell.LexiconEntry {
    const self = asSelf(ctx);
    return try self.db.rows(allocator, Spell.LexiconEntry,
        \\SELECT d2.word AS word, b.frequency AS frequency
        \\FROM dictionary d1
        \\JOIN bigrams b ON b.w1_id = d1.id
        \\JOIN dictionary d2 ON d2.id = b.w2_id
        \\WHERE d1.word = ?1
        \\ORDER BY b.frequency DESC
        \\LIMIT ?2
    , .{ previous_word, limit });
}

fn trigramNextWordSuggestDb(ctx: *anyopaque, allocator: std.mem.Allocator, w1: []const u8, w2: []const u8, limit: i64) ![]const Spell.LexiconEntry {
    const self = asSelf(ctx);
    return try self.db.rows(allocator, Spell.LexiconEntry,
        \\SELECT d3.word AS word, t.frequency AS frequency
        \\FROM dictionary d1
        \\JOIN dictionary d2 ON d2.word = ?2
        \\JOIN trigrams t ON t.w1_id = d1.id AND t.w2_id = d2.id
        \\JOIN dictionary d3 ON d3.id = t.w3_id
        \\WHERE d1.word = ?1
        \\ORDER BY t.frequency DESC
        \\LIMIT ?3
    , .{ w1, w2, limit });
}

fn lookupBigrams(ctx: *anyopaque, allocator: std.mem.Allocator, left: []const u8, rights: []const []const u8) ![]const Spell.LexiconEntry {
    if (left.len == 0 or rights.len == 0) return &.{};
    const self = asSelf(ctx);
    return try self.queryBigramsLeft(allocator, left, rights);
}

fn lookupBigramsRight(ctx: *anyopaque, allocator: std.mem.Allocator, lefts: []const []const u8, right: []const u8) ![]const Spell.LexiconEntry {
    if (right.len == 0 or lefts.len == 0) return &.{};
    const self = asSelf(ctx);
    return try self.queryBigramsRight(allocator, lefts, right);
}

fn lookupTrigrams(ctx: *anyopaque, allocator: std.mem.Allocator, w1: []const u8, w2: []const u8, w3s: []const []const u8) ![]const Spell.LexiconEntry {
    if (w1.len == 0 or w2.len == 0 or w3s.len == 0) return &.{};
    const self = asSelf(ctx);
    return try self.queryTrigrams(allocator, w1, w2, w3s);
}

fn loadConfusions(ctx: *anyopaque, allocator: std.mem.Allocator) ![]const Spell.ConfusionRule {
    const self = asSelf(ctx);
    const rows = try self.db.rows(allocator, ConfusionRow,
        \\SELECT from_g, to_g, weight FROM confusions
    , .{});
    var out: std.ArrayList(Spell.ConfusionRule) = .empty;
    for (rows) |row| {
        try out.append(allocator, .{
            .from_g = row.from_g,
            .to_g = row.to_g,
            .weight = row.weight,
        });
    }
    return try out.toOwnedSlice(allocator);
}

/// `WHERE word IN ('a','b',...)` — literals avoid comptime-only bind tuples for dynamic lists.
fn queryWordsIn(self: *Sqlite, allocator: std.mem.Allocator, words: []const []const u8) ![]const Spell.LexiconEntry {
    if (words.len == 0) return &.{};

    const chunk_size = 120;
    var out: std.ArrayList(Spell.LexiconEntry) = .empty;
    var offset: usize = 0;
    while (offset < words.len) {
        const end = @min(offset + chunk_size, words.len);
        const chunk = words[offset..end];
        offset = end;

        var sql: std.ArrayList(u8) = .empty;
        try sql.appendSlice(allocator, "SELECT word, frequency FROM dictionary WHERE word IN (");
        for (chunk, 0..) |w, i| {
            if (i > 0) try sql.append(allocator, ',');
            try appendSqlString(allocator, &sql, w);
        }
        try sql.appendSlice(allocator, ")");
        const rows = try self.db.rows(allocator, Spell.LexiconEntry, sql.items, .{});
        try out.appendSlice(allocator, rows);
    }
    return try out.toOwnedSlice(allocator);
}

fn queryDeletesIn(self: *Sqlite, allocator: std.mem.Allocator, keys: []const []const u8) ![]const Spell.DeleteLookupHit {
    if (keys.len == 0) return &.{};

    const chunk_size = 80;
    var out: std.ArrayList(Spell.DeleteLookupHit) = .empty;
    var offset: usize = 0;
    while (offset < keys.len) {
        const end = @min(offset + chunk_size, keys.len);
        const chunk = keys[offset..end];
        offset = end;

        var sql: std.ArrayList(u8) = .empty;
        try sql.appendSlice(allocator,
            \\SELECT d.delete_key AS delete_key, dict.word AS word, dict.frequency AS frequency
            \\FROM deletes d
            \\JOIN dictionary dict ON dict.id = d.word_id
            \\WHERE d.delete_key IN (
        );
        for (chunk, 0..) |k, i| {
            if (i > 0) try sql.append(allocator, ',');
            try appendSqlString(allocator, &sql, k);
        }
        try sql.appendSlice(allocator, ") ORDER BY dict.frequency DESC");

        const rows = try self.db.rows(allocator, Spell.DeleteLookupHit, sql.items, .{});
        try out.appendSlice(allocator, rows);
    }
    return try out.toOwnedSlice(allocator);
}

fn queryBigramsLeft(self: *Sqlite, allocator: std.mem.Allocator, left: []const u8, rights: []const []const u8) ![]const Spell.LexiconEntry {
    const chunk_size = 80;
    var out: std.ArrayList(Spell.LexiconEntry) = .empty;
    var offset: usize = 0;
    while (offset < rights.len) {
        const end = @min(offset + chunk_size, rights.len);
        const chunk = rights[offset..end];
        offset = end;

        var sql: std.ArrayList(u8) = .empty;
        try sql.appendSlice(allocator,
            \\SELECT d2.word AS word, b.frequency AS frequency
            \\FROM dictionary d1
            \\JOIN bigrams b ON b.w1_id = d1.id
            \\JOIN dictionary d2 ON d2.id = b.w2_id
            \\WHERE d1.word =
        );
        try appendSqlString(allocator, &sql, left);
        try sql.appendSlice(allocator, " AND d2.word IN (");
        for (chunk, 0..) |w, i| {
            if (i > 0) try sql.append(allocator, ',');
            try appendSqlString(allocator, &sql, w);
        }
        try sql.append(allocator, ')');

        const rows = try self.db.rows(allocator, Spell.LexiconEntry, sql.items, .{});
        try out.appendSlice(allocator, rows);
    }
    return try out.toOwnedSlice(allocator);
}

fn queryBigramsRight(self: *Sqlite, allocator: std.mem.Allocator, lefts: []const []const u8, right: []const u8) ![]const Spell.LexiconEntry {
    const chunk_size = 80;
    var out: std.ArrayList(Spell.LexiconEntry) = .empty;
    var offset: usize = 0;
    while (offset < lefts.len) {
        const end = @min(offset + chunk_size, lefts.len);
        const chunk = lefts[offset..end];
        offset = end;

        var sql: std.ArrayList(u8) = .empty;
        try sql.appendSlice(allocator,
            \\SELECT d1.word AS word, b.frequency AS frequency
            \\FROM dictionary d1
            \\JOIN bigrams b ON b.w1_id = d1.id
            \\JOIN dictionary d2 ON d2.id = b.w2_id
            \\WHERE d2.word =
        );
        try appendSqlString(allocator, &sql, right);
        try sql.appendSlice(allocator, " AND d1.word IN (");
        for (chunk, 0..) |w, i| {
            if (i > 0) try sql.append(allocator, ',');
            try appendSqlString(allocator, &sql, w);
        }
        try sql.append(allocator, ')');

        const rows = try self.db.rows(allocator, Spell.LexiconEntry, sql.items, .{});
        try out.appendSlice(allocator, rows);
    }
    return try out.toOwnedSlice(allocator);
}

fn queryTrigrams(self: *Sqlite, allocator: std.mem.Allocator, w1: []const u8, w2: []const u8, w3s: []const []const u8) ![]const Spell.LexiconEntry {
    const chunk_size = 80;
    var out: std.ArrayList(Spell.LexiconEntry) = .empty;
    var offset: usize = 0;
    while (offset < w3s.len) {
        const end = @min(offset + chunk_size, w3s.len);
        const chunk = w3s[offset..end];
        offset = end;

        var sql: std.ArrayList(u8) = .empty;
        try sql.appendSlice(allocator,
            \\SELECT d3.word AS word, t.frequency AS frequency
            \\FROM dictionary d1
            \\JOIN dictionary d2 ON d2.word =
        );
        try appendSqlString(allocator, &sql, w2);
        try sql.appendSlice(allocator,
            \\
            \\JOIN trigrams t ON t.w1_id = d1.id AND t.w2_id = d2.id
            \\JOIN dictionary d3 ON d3.id = t.w3_id
            \\WHERE d1.word =
        );
        try appendSqlString(allocator, &sql, w1);
        try sql.appendSlice(allocator, " AND d3.word IN (");
        for (chunk, 0..) |w, i| {
            if (i > 0) try sql.append(allocator, ',');
            try appendSqlString(allocator, &sql, w);
        }
        try sql.append(allocator, ')');

        const rows = try self.db.rows(allocator, Spell.LexiconEntry, sql.items, .{});
        try out.appendSlice(allocator, rows);
    }
    return try out.toOwnedSlice(allocator);
}

fn appendSqlString(allocator: std.mem.Allocator, sql: *std.ArrayList(u8), s: []const u8) !void {
    try sql.append(allocator, '\'');
    for (s) |c| {
        if (c == '\'') {
            try sql.appendSlice(allocator, "''");
        } else {
            try sql.append(allocator, c);
        }
    }
    try sql.append(allocator, '\'');
}
