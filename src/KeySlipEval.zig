//! `zig build e2e -- key-slips [words] [seed]`: how well the composer's
//! corrections recover words typed with key slips, with each key-slip setting
//! off and on (KeySlip.zig).
//!
//! Common words of Avro's dictionary (by Byakaron.db frequency) are turned
//! back into the Latin that types them (orva, kept only when Avro types it
//! back), then mistyped once: a neighbouring key, a missed Shift, an extra key
//! brushed next to a letter, two keys swapped; and, so nothing older gets
//! worse, the phonetic slips the ranking was tuned on (a vowel left out, i/I,
//! u/U). Neighbour slips also carry a simulated tap: on the wrong key, on the
//! side towards the right one; other taps scatter round the key's centre.
//!
//! Each typo is typed into a real `Composer` whose corrector is Byakaron.db
//! (synchronously, as SpellCorrector would answer), and the list read back:
//! - `avro`: Avro already lists the word (corrections are not asked for).
//! - `first`: the first correction is the word.
//! - `shown`: the word is among the corrections.
//! - `gated`: Avro found other dictionary words, so no corrections were asked
//!   for and the word is not listed.
//! - `auto✓` / `auto✗`: with key slips on (and Auto-correction), what Space
//!   would type is the word / some other correction (key-slip autocorrect).
//! Only typos whose transliteration is not itself a dictionary word count.
//!
//! Autocorrect must also leave words alone: `false auto` is how often a
//! correctly typed word that Avro does not know but Byakaron.db does (names,
//! rarer words) is changed by it. `local` configs have no Byakaron.db
//! corrector, as on iOS and the web. `t=<milli>` sets the autocorrect cutoff
//! (Composer.autocorrect_milli).

const std = @import("std");
const Composer = @import("composer");
const KeySlip = @import("key_slip");
const Spell = @import("spell");
const SpellSqlite = @import("Spell/Sqlite.zig");
const Transliteration = @import("transliteration");
const Mem = @import("autocomplete_mem");

const Kind = enum { neighbour, shift, extra_key, swap, phonetic };

const Typo = struct {
    target: []const u8,
    latin: []const u8,
    touches: []const ?KeySlip.Touch,
    kind: Kind,
};

const Config = struct {
    name: []const u8,
    layout: bool = false,
    slips: bool = false,
    touch: bool = false,
    /// No Byakaron.db corrector (iOS, the web).
    local: bool = false,
};

const configs = [_]Config{
    .{ .name = "baseline" },
    .{ .name = "B layout", .layout = true },
    .{ .name = "A slips", .slips = true },
    .{ .name = "A+B", .layout = true, .slips = true },
    .{ .name = "A+C touch", .slips = true, .touch = true },
    .{ .name = "A+B+C", .layout = true, .slips = true, .touch = true },
    .{ .name = "local", .local = true },
    .{ .name = "A local", .slips = true, .local = true },
    .{ .name = "A+C local", .slips = true, .touch = true, .local = true },
};

const Tally = struct {
    n: usize = 0,
    avro: usize = 0,
    first: usize = 0,
    shown: usize = 0,
    gated: usize = 0,
    auto_ok: usize = 0,
    auto_bad: usize = 0,
};

/// A synchronous `Composer.Corrector` over Byakaron.db, answering as
/// SpellCorrector's worker would.
const SyncCorrector = struct {
    spell: *Spell,
    arena: std.heap.ArenaAllocator,

    fn corrector(self: *SyncCorrector) Composer.Corrector {
        return .{ .ctx = self, .vtable = &.{ .get = get }, .takes_slips = true };
    }

    fn get(ctx: *anyopaque, q: Composer.Corrector.Query) ?[]const []const u8 {
        const self: *SyncCorrector = @ptrCast(@alignCast(ctx));
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const slips = a.alloc(Spell.Slip, q.slips.len) catch return null;
        for (q.slips, slips) |s, *d| d.* = .{ .word = s.word, .milli = s.milli };
        self.spell.setLayoutConfusions(q.layout_confusions);
        const ranked = self.spell.suggestWordSlips(a, q.word, q.before_previous, q.previous, "", slips, 4) catch return null;
        var out: std.ArrayList([]const u8) = .empty;
        for (ranked) |s| {
            if (std.mem.eql(u8, s.word, q.word)) continue;
            out.append(a, s.word) catch break;
        }
        return out.items;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const io = init.io;
    const all_args = try init.minimal.args.toSlice(arena);
    var cutoff: ?i64 = null;
    var freq_weight: ?i64 = null;
    var args_list: std.ArrayList([:0]const u8) = .empty;
    for (all_args) |a| {
        if (std.mem.startsWith(u8, a, "t=")) cutoff = try std.fmt.parseInt(i64, a[2..], 10) else if (std.mem.startsWith(u8, a, "f=")) freq_weight = try std.fmt.parseInt(i64, a[2..], 10) else try args_list.append(arena, a);
    }
    const args = args_list.items;
    if (args.len < 2) {
        std.debug.print("usage: key-slip-eval <Byakaron.db> [words=1500] [seed=1]\n", .{});
        std.process.exit(2);
    }
    const word_count = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 1500;
    const seed = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1;
    // Optional: which configs to run ("0,1"; default all), and "diff" to list
    // the typos the baseline puts first and a config does not.
    var run_config: [configs.len]bool = @splat(args.len <= 4);
    if (args.len > 4) {
        var it = std.mem.splitScalar(u8, args[4], ',');
        while (it.next()) |n| run_config[try std.fmt.parseInt(usize, n, 10)] = true;
    }
    const diff = args.len > 5 and std.mem.eql(u8, args[5], "diff");

    const backend = try SpellSqlite.init(gpa, io, args[1]);
    defer backend.deinit();
    const spell = backend.engine();
    if (freq_weight) |f| spell.slip_frequency_weight = f;

    const words = try commonWords(arena, spell, word_count);
    std.debug.print("{d} common words that round-trip through orva and Avro\n", .{words.len});

    var prng: std.Random.DefaultPrng = .init(seed);
    const typos = try makeTypos(arena, prng.random(), words);

    var memory = Composer.Store.Memory.init(gpa);
    defer memory.deinit();
    var sync: SyncCorrector = .{ .spell = spell, .arena = .init(gpa) };
    defer sync.arena.deinit();
    var c = try Composer.init(gpa, memory.store(), sync.corrector());
    defer c.deinit();
    if (cutoff) |m| c.slip_autocorrect_milli = m;
    const mem = try Mem.create(gpa);
    defer mem.destroy(gpa);
    const ac = mem.autoComplete();

    // Keep only typos whose transliteration is not a word already: those are
    // mistakes no corrector can see.
    var kept: std.ArrayList(Typo) = .empty;
    {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (typos) |t| {
            _ = scratch.reset(.retain_capacity);
            const plain = try ac.transliterate(gpa, scratch.allocator(), t.latin);
            if (std.mem.eql(u8, plain, t.target)) continue;
            if (ac.contains(plain)) continue;
            const known = try spell.vtable.lookup_words(spell.ctx, scratch.allocator(), &.{plain});
            if (known.len > 0 and known[0].frequency >= 50) continue;
            try kept.append(arena, t);
        }
    }

    const clean = try cleanUnknownWords(arena, spell, ac, 600);
    var false_auto: [configs.len]usize = @splat(0);

    var results: [configs.len][std.enums.values(Kind).len]Tally = @splat(@splat(.{}));
    const firsts = try arena.alloc([]bool, configs.len);
    for (firsts) |*f| f.* = try arena.alloc(bool, kept.items.len);
    for (configs, 0..) |cfg, ci| {
        @memset(firsts[ci], false);
        if (!run_config[ci]) continue;
        c.corrector = if (cfg.local) null else sync.corrector();
        try c.setSettings(.{
            .spelling_corrections = true,
            .layout_confusions = cfg.layout,
            .key_slip_corrections = cfg.slips,
            .touch_corrections = cfg.touch,
            .learn_choices = false,
        });
        for (kept.items, 0..) |t, ti| {
            const tally = &results[ci][@intFromEnum(t.kind)];
            tally.n += 1;
            c.reset();
            for (t.latin, 0..) |ch, i| _ = try c.keyAt(.{ .char = ch }, .{}, t.touches[i]);
            const typed_as = c.preedit();
            if (!std.mem.eql(u8, typed_as, c.literal)) {
                if (std.mem.eql(u8, typed_as, t.target)) tally.auto_ok += 1 else tally.auto_bad += 1;
            }
            const items = c.items.items;
            const avro_n = c.avro_count;
            var in_avro = false;
            for (items[0..avro_n]) |w| in_avro = in_avro or std.mem.eql(u8, w, t.target);
            if (in_avro) {
                tally.avro += 1;
                continue;
            }
            if (avro_n > 1) {
                tally.gated += 1;
                continue;
            }
            // Corrections follow Avro's list and personal words (none here).
            const fixes = items[avro_n..];
            for (fixes, 0..) |w, i| if (std.mem.eql(u8, w, t.target)) {
                tally.shown += 1;
                if (i == 0) {
                    tally.first += 1;
                    firsts[ci][ti] = true;
                } else if (diff and ci > 0 and firsts[0][ti]) {
                    std.debug.print("{s}: {s} {s} -> {s}:", .{ cfg.name, @tagName(t.kind), t.latin, t.target });
                    for (fixes) |f| std.debug.print(" {s}", .{f});
                    std.debug.print("\n", .{});
                }
                break;
            };
        }
        c.reset();
        for (clean) |word| {
            c.reset();
            for (word.latin) |ch| _ = try c.keyAt(.{ .char = ch }, .{}, null);
            if (!std.mem.eql(u8, c.preedit(), c.literal)) {
                false_auto[ci] += 1;
                if (diff) std.debug.print("{s}: false auto {s} {s} -> {s}\n", .{ cfg.name, word.latin, c.literal, c.preedit() });
            }
        }
        c.reset();
    }

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    const w = &out.interface;
    try w.print("\n{d} typos kept (transliteration not a dictionary word), seed {d}\n", .{ kept.items.len, seed });
    for (std.enums.values(Kind)) |kind| {
        const k = @intFromEnum(kind);
        try w.print("\n{s} ({d})\n", .{ @tagName(kind), results[0][k].n });
        try w.print("  {s:<12} {s:>7} {s:>7} {s:>7} {s:>7} {s:>8} {s:>9} {s:>9}\n", .{ "config", "avro", "first", "shown", "found", "gated", "auto✓", "auto✗" });
        for (configs, 0..) |cfg, ci| try row(w, cfg.name, results[ci][k]);
    }
    try w.print("\nall kinds\n", .{});
    try w.print("  {s:<12} {s:>7} {s:>7} {s:>7} {s:>7} {s:>8} {s:>9} {s:>9}\n", .{ "config", "avro", "first", "shown", "found", "gated", "auto✓", "auto✗" });
    for (configs, 0..) |cfg, ci| {
        var all: Tally = .{};
        for (results[ci]) |t| {
            all.n += t.n;
            all.avro += t.avro;
            all.first += t.first;
            all.shown += t.shown;
            all.gated += t.gated;
            all.auto_ok += t.auto_ok;
            all.auto_bad += t.auto_bad;
        }
        try row(w, cfg.name, all);
    }
    try w.print("\nfalse auto: {d} correctly typed words Avro does not know (Byakaron.db does)\n", .{clean.len});
    for (configs, 0..) |cfg, ci| if (run_config[ci]) try w.print("  {s:<12} {d:>6.1}%\n", .{ cfg.name, pct(false_auto[ci], clean.len) });
    try w.print("\nfound = avro + shown (the word is somewhere in the list). first = first correction.\n", .{});
    try w.print("auto = what Space types is the word (✓) or another correction (✗). cutoff {?d} (null: Composer's own)\n", .{c.slip_autocorrect_milli});
    try w.flush();
}

fn pct(a: usize, n: usize) f64 {
    return if (n == 0) 0 else 100.0 * @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(n));
}

fn row(w: *std.Io.Writer, name: []const u8, t: Tally) !void {
    try w.print("  {s:<12} {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>6.1}% {d:>7.1}% {d:>8.1}% {d:>8.1}%\n", .{
        name,
        pct(t.avro, t.n),
        pct(t.first, t.n),
        pct(t.shown, t.n),
        pct(t.avro + t.shown, t.n),
        pct(t.gated, t.n),
        pct(t.auto_ok, t.n),
        pct(t.auto_bad, t.n),
    });
}

const Word = struct { bangla: []const u8, latin: []const u8, freq: i64 };

/// Up to `limit` words Byakaron.db knows (seen 500+ times) and Avro's
/// dictionary does not, typed correctly: names and rarer words, which
/// autocorrect must leave alone. Whole words whose orva Latin Avro types back.
fn cleanUnknownWords(arena: std.mem.Allocator, spell: *Spell, ac: anytype, limit: usize) ![]const Word {
    const starts = [_][]const u8{ "অ", "আ", "ই", "উ", "এ", "ও", "ক", "খ", "গ", "ঘ", "চ", "ছ", "জ", "ঝ", "ট", "ঠ", "ড", "ঢ", "ত", "থ", "দ", "ধ", "ন", "প", "ফ", "ব", "ভ", "ম", "য", "র", "ল", "শ", "ষ", "স", "হ" };
    var orva = Transliteration.init(arena, .orva);
    var avro = Transliteration.init(arena, .avro);
    var out: std.ArrayList(Word) = .empty;
    for (starts) |p| {
        const rows = try spell.prefixSuggest(arena, p, 400);
        var taken: usize = 0;
        for (rows) |r| {
            if (out.items.len >= limit or taken >= limit / starts.len + 1) break;
            if (r.frequency < 500 or ac.contains(r.word)) continue;
            const n = std.unicode.utf8CountCodepoints(r.word) catch continue;
            if (n < 3 or n > 9) continue;
            const latin = orva.transliterate(r.word);
            var letters = true;
            for (latin) |ch| letters = letters and std.ascii.isAlphabetic(ch);
            if (!letters or latin.len < 3) continue;
            if (!std.mem.eql(u8, avro.transliterate(latin), r.word)) continue;
            try out.append(arena, .{ .bangla = r.word, .latin = latin, .freq = r.frequency });
            taken += 1;
        }
    }
    return out.items;
}

/// The `limit` commonest words of Avro's dictionary (3 to 9 letters) whose
/// orva Latin Avro types back exactly.
fn commonWords(arena: std.mem.Allocator, spell: *Spell, limit: usize) ![]const Word {
    var all: std.ArrayList([]const u8) = .empty;
    for (Mem.lexicon.tables) |t| for (t.words) |w| {
        const n = std.unicode.utf8CountCodepoints(w) catch continue;
        if (n >= 3 and n <= 9) try all.append(arena, w);
    };
    var freqs: std.ArrayList(Spell.LexiconEntry) = .empty;
    var i: usize = 0;
    while (i < all.items.len) : (i += 500) {
        const chunk = all.items[i..@min(i + 500, all.items.len)];
        try freqs.appendSlice(arena, try spell.vtable.lookup_words(spell.ctx, arena, chunk));
    }
    std.mem.sort(Spell.LexiconEntry, freqs.items, {}, struct {
        fn more(_: void, a: Spell.LexiconEntry, b: Spell.LexiconEntry) bool {
            return a.frequency > b.frequency;
        }
    }.more);

    var orva = Transliteration.init(arena, .orva);
    var avro = Transliteration.init(arena, .avro);
    var out: std.ArrayList(Word) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (freqs.items) |e| {
        if (out.items.len >= limit) break;
        if ((try seen.getOrPut(arena, e.word)).found_existing) continue;
        const latin = orva.transliterate(e.word);
        if (latin.len < 3) continue;
        var letters = true;
        for (latin) |ch| letters = letters and std.ascii.isAlphabetic(ch);
        if (!letters) continue;
        if (!std.mem.eql(u8, avro.transliterate(latin), e.word)) continue;
        try out.append(arena, .{ .bangla = e.word, .latin = latin, .freq = e.frequency });
    }
    return out.items;
}

fn gauss(r: std.Random, sd: f32) f32 {
    return @as(f32, @floatCast(r.floatNorm(f64))) * sd;
}

/// A tap on the key meant: scattered round its centre.
fn cleanTouch(r: std.Random) ?KeySlip.Touch {
    return .{ .dx = std.math.clamp(gauss(r, 0.18), -0.49, 0.49), .dy = std.math.clamp(gauss(r, 0.18), -0.49, 0.49) };
}

/// A tap that landed on `hit` meaning `meant`: on `hit`'s side towards it.
fn slipTouch(r: std.Random, hit: u8, meant: u8) ?KeySlip.Touch {
    const h = KeySlip.center(.touch, hit) orelse return cleanTouch(r);
    const m = KeySlip.center(.touch, meant) orelse return cleanTouch(r);
    const len = @sqrt((m.x - h.x) * (m.x - h.x) + (m.y - h.y) * (m.y - h.y));
    const depth = 0.2 + 0.3 * r.float(f32); // 0.2..0.5 of the way to the edge
    return .{
        .dx = std.math.clamp((m.x - h.x) / len * depth + gauss(r, 0.08), -0.49, 0.49),
        .dy = std.math.clamp((m.y - h.y) / len * depth + gauss(r, 0.08), -0.49, 0.49),
    };
}

fn makeTypos(arena: std.mem.Allocator, r: std.Random, words: []const Word) ![]const Typo {
    var out: std.ArrayList(Typo) = .empty;
    for (words) |w| for (std.enums.values(Kind)) |kind| {
        if (try makeTypo(arena, r, w, kind)) |t| try out.append(arena, t);
    };
    return out.items;
}

fn makeTypo(arena: std.mem.Allocator, r: std.Random, w: Word, kind: Kind) !?Typo {
    const src = w.latin;
    var latin: std.ArrayList(u8) = .empty;
    var touches: std.ArrayList(?KeySlip.Touch) = .empty;
    for (src) |_| try touches.append(arena, cleanTouch(r));
    try latin.appendSlice(arena, src);
    switch (kind) {
        .neighbour => {
            const i = r.uintLessThan(usize, src.len);
            var buf: [8]u8 = undefined;
            const ns = KeySlip.neighbours(.touch, src[i], &buf);
            if (ns.len == 0) return null;
            const n = ns[r.uintLessThan(usize, ns.len)];
            latin.items[i] = if (std.ascii.isUpper(src[i])) std.ascii.toUpper(n) else n;
            touches.items[i] = slipTouch(r, n, src[i]);
        },
        .shift => {
            var spots: std.ArrayList(usize) = .empty;
            for (src, 0..) |ch, i| if (KeySlip.isCaseSensitive(ch)) try spots.append(arena, i);
            if (spots.items.len == 0) return null;
            const i = spots.items[r.uintLessThan(usize, spots.items.len)];
            const ch = src[i];
            latin.items[i] = if (std.ascii.isUpper(ch)) std.ascii.toLower(ch) else std.ascii.toUpper(ch);
        },
        .extra_key => {
            // A neighbour of letter i brushed just before or after it.
            const i = r.uintLessThan(usize, src.len);
            var buf: [8]u8 = undefined;
            const ns = KeySlip.neighbours(.touch, src[i], &buf);
            if (ns.len == 0) return null;
            const n = ns[r.uintLessThan(usize, ns.len)];
            const at = if (r.boolean()) i else i + 1;
            try latin.insert(arena, at, n);
            try touches.insert(arena, at, slipTouch(r, n, src[i]));
        },
        .swap => {
            if (src.len < 2) return null;
            const i = r.uintLessThan(usize, src.len - 1);
            if (src[i] == src[i + 1]) return null;
            std.mem.swap(u8, &latin.items[i], &latin.items[i + 1]);
        },
        .phonetic => {
            // A vowel left out (not the first letter), or i/I, u/U.
            var spots: std.ArrayList(usize) = .empty;
            for (src, 0..) |ch, i| if (std.mem.indexOfScalar(u8, "aeiouIUO", ch) != null and i > 0) try spots.append(arena, i);
            if (spots.items.len == 0) return null;
            const i = spots.items[r.uintLessThan(usize, spots.items.len)];
            switch (src[i]) {
                'i' => latin.items[i] = 'I',
                'I' => latin.items[i] = 'i',
                'u' => latin.items[i] = 'U',
                'U' => latin.items[i] = 'u',
                else => {
                    _ = latin.orderedRemove(i);
                    _ = touches.orderedRemove(i);
                },
            }
        },
    }
    if (std.mem.eql(u8, latin.items, src)) return null;
    return .{ .target = w.bangla, .latin = latin.items, .touches = touches.items, .kind = kind };
}
