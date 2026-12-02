//! Proofreading a whole text, as the apps' spell check screens do (Android's
//! spell check home, iOS's Try page), so they only draw what this returns:
//!
//! - `issues`: the misspelled Bangla words, where they are and their
//!   suggestions, minus the words the person accepted (their personal
//!   dictionary and the words they chose to ignore).
//! - `fix` / `fixAll`: the text with one issue, or every issue that has a
//!   suggestion, replaced, and the issues of the new text.
//! - `countWords` / `countCharacters`: the counts the screens show.
//!
//! Offsets are UTF-16 code units, which is how Kotlin's String and NSString
//! (UITextView) index text. Text from JNI is "modified UTF-8", which writes a
//! character outside the BMP as two 3-byte surrogates: counted the same way,
//! its offsets come out right too.

const std = @import("std");
const Spell = @import("spell");
const tokenization = @import("tokenization");
const Tokenizer = tokenization.Tokenizer;
const UserWords = @import("composer").UserWords;

pub const Issue = struct {
    /// UTF-16 offsets into the text.
    start: usize,
    end: usize,
    /// UTF-8 byte offsets into the text.
    byte_start: usize,
    byte_end: usize,
    /// As written in the text.
    word: []const u8,
    /// Best first, without the word itself.
    suggestions: []const []const u8,
};

/// Words taken as correct, compared in canonical form (`UserWords.normalize`):
/// the personal dictionary's words and the ones ignored on the screen.
pub const Accepted = struct {
    words: std.StringHashMapUnmanaged(void) = .empty,

    /// From `list`, one word per line.
    pub fn init(allocator: std.mem.Allocator, list: []const u8) !Accepted {
        var self: Accepted = .{};
        var it = std.mem.splitAny(u8, list, "\r\n");
        while (it.next()) |line| {
            const word = (try UserWords.normalize(allocator, line)) orelse continue;
            try self.words.put(allocator, word, {});
        }
        return self;
    }

    pub fn contains(self: Accepted, allocator: std.mem.Allocator, word: []const u8) !bool {
        if (self.words.count() == 0) return false;
        const canonical = (try UserWords.normalize(allocator, word)) orelse return false;
        return self.words.contains(canonical);
    }
};

/// The misspelled words of `text`, in order. Allocated in `allocator`
/// (an arena: nothing is freed on its own).
pub fn issues(allocator: std.mem.Allocator, spell: *Spell, text: []const u8, accepted: Accepted) ![]const Issue {
    const spans = try Tokenizer.wordSpans(allocator, text);
    var words: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(Tokenizer.WordSpan) = .empty;
    for (spans) |span| {
        const word = try tokenization.normalizeWord(allocator, span.value);
        if (word.len == 0) continue;
        try words.append(allocator, word);
        try kept.append(allocator, span);
    }
    if (words.items.len == 0) return &.{};
    const results = try spell.checkWordsInContext(allocator, words.items);
    std.debug.assert(results.len == kept.items.len);

    var out: std.ArrayList(Issue) = .empty;
    var utf16: Utf16Cursor = .{ .text = text };
    for (results, kept.items) |result, span| {
        if (result.known or try accepted.contains(allocator, span.value)) continue;
        var suggestions: std.ArrayList([]const u8) = .empty;
        for (result.suggestions) |s| {
            if (std.mem.eql(u8, s.word, span.value) or std.mem.eql(u8, s.word, result.token)) continue;
            for (suggestions.items) |seen| {
                if (std.mem.eql(u8, seen, s.word)) break;
            } else try suggestions.append(allocator, s.word);
        }
        try out.append(allocator, .{
            .start = utf16.at(span.start),
            .end = utf16.at(span.end()),
            .byte_start = span.start,
            .byte_end = span.end(),
            .word = span.value,
            .suggestions = suggestions.items,
        });
    }
    return out.items;
}

pub const Fixed = struct {
    text: []const u8,
    /// How many words were replaced.
    fixed: usize,
    issues: []const Issue,
};

/// `text` with the word at UTF-16 `start..end` replaced by `replacement`, if
/// that is still a misspelled word there; else `text` as it is (`fixed` 0).
pub fn fix(allocator: std.mem.Allocator, spell: *Spell, text: []const u8, accepted: Accepted, start: usize, end: usize, replacement: []const u8) !Fixed {
    const current = try issues(allocator, spell, text, accepted);
    for (current) |issue| {
        if (issue.start != start or issue.end != end) continue;
        const new = try std.mem.concat(allocator, u8, &.{ text[0..issue.byte_start], replacement, text[issue.byte_end..] });
        return .{ .text = new, .fixed = 1, .issues = try issues(allocator, spell, new, accepted) };
    }
    return .{ .text = text, .fixed = 0, .issues = current };
}

/// `text` with every misspelled word that has a suggestion replaced by its
/// first one.
pub fn fixAll(allocator: std.mem.Allocator, spell: *Spell, text: []const u8, accepted: Accepted) !Fixed {
    const current = try issues(allocator, spell, text, accepted);
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var fixed: usize = 0;
    for (current) |issue| {
        if (issue.suggestions.len == 0) continue;
        try out.appendSlice(allocator, text[from..issue.byte_start]);
        try out.appendSlice(allocator, issue.suggestions[0]);
        from = issue.byte_end;
        fixed += 1;
    }
    if (fixed == 0) return .{ .text = text, .fixed = 0, .issues = current };
    try out.appendSlice(allocator, text[from..]);
    return .{ .text = out.items, .fixed = fixed, .issues = try issues(allocator, spell, out.items, accepted) };
}

/// Words in `text`: runs of letters, digits and marks in any script, held
/// together across a ZWJ/ZWNJ or a hyphen between two such characters.
pub fn countWords(text: []const u8) usize {
    var count: usize = 0;
    var in_word = false;
    var it: CodepointIterator = .{ .text = text };
    while (it.next()) |cp| {
        if (isWordCodepoint(cp)) {
            if (!in_word) count += 1;
            in_word = true;
        } else if (in_word and (cp == 0x200C or cp == 0x200D or cp == '-')) {
            in_word = if (it.peek()) |next| isWordCodepoint(next) else false;
        } else {
            in_word = false;
        }
    }
    return count;
}

/// Characters (Unicode code points) in `text`.
pub fn countCharacters(text: []const u8) usize {
    var count: usize = 0;
    var it: CodepointIterator = .{ .text = text };
    while (it.next()) |_| count += 1;
    return count;
}

/// Letters, digits and combining marks, without Unicode's category tables:
/// ASCII letters and digits, and every script block from Latin-1's letters
/// to Hangul except punctuation, symbols and spaces in them.
fn isWordCodepoint(cp: u21) bool {
    return switch (cp) {
        '0'...'9', 'A'...'Z', 'a'...'z' => true,
        0x00C0...0x024F => cp != 0x00D7 and cp != 0x00F7, // Latin-1, Latin Extended (not × ÷)
        0x0250...0x02AF, 0x0300...0x036F => true, // IPA, combining marks
        0x0370...0x1FFF => !isScriptPunctuation(cp),
        0x200C, 0x200D => false, // joiners: see countWords
        0x2C00...0x2DFF, 0xA640...0xA8FF => true,
        0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF => true,
        else => false,
    };
}

fn isScriptPunctuation(cp: u21) bool {
    return switch (cp) {
        0x037E, 0x0387, 0x055A...0x055F, 0x0589, 0x05BE, 0x05C0, 0x05C3, 0x05C6, 0x05F3, 0x05F4 => true,
        0x0600...0x060F, 0x061B...0x061F, 0x066A...0x066D, 0x06D4 => true,
        0x0964, 0x0965, 0x0970, 0x09F2...0x09FB, 0x0E3F, 0x0E4F, 0x0E5A, 0x0E5B => true, // dandas, Bangla currency and marks
        0x1680, 0x1800...0x180A => true,
        0x1FBD, 0x1FBF...0x1FC1, 0x1FCD...0x1FCF, 0x1FDD...0x1FDF, 0x1FED...0x1FEF, 0x1FFD, 0x1FFE => true,
        else => false,
    };
}

/// Code points of UTF-8, or of JNI's modified UTF-8, where a surrogate pair is
/// two 3-byte sequences (one character). Bytes that are not UTF-8 count one each.
const CodepointIterator = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *CodepointIterator) ?u21 {
        const cp, const len = self.decode(self.i) orelse return null;
        self.i += len;
        return cp;
    }

    fn peek(self: *CodepointIterator) ?u21 {
        const cp, _ = self.decode(self.i) orelse return null;
        return cp;
    }

    fn decode(self: *CodepointIterator, i: usize) ?struct { u21, usize } {
        if (i >= self.text.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(self.text[i]) catch return .{ 0xFFFD, 1 };
        if (i + len > self.text.len) return .{ 0xFFFD, 1 };
        const bytes = self.text[i..][0..len];
        if (len == 3 and bytes[0] == 0xED and bytes[1] >= 0xA0) {
            // A surrogate (modified UTF-8): a high one and its low one are one character.
            const high = std.unicode.utf8Decode3AllowSurrogateHalf(bytes[0..3].*) catch return .{ 0xFFFD, 3 };
            if (high < 0xDC00 and i + 6 <= self.text.len and self.text[i + 3] == 0xED and self.text[i + 4] >= 0xB0) {
                const low = std.unicode.utf8Decode3AllowSurrogateHalf(self.text[i + 3 ..][0..3].*) catch return .{ 0xFFFD, 3 };
                return .{ 0x10000 + ((@as(u21, high) - 0xD800) << 10) + (low - 0xDC00), 6 };
            }
            return .{ 0xFFFD, 3 };
        }
        const cp = std.unicode.utf8Decode(bytes) catch return .{ 0xFFFD, 1 };
        return .{ cp, len };
    }
};

/// UTF-16 offsets of increasing byte offsets in one text.
const Utf16Cursor = struct {
    text: []const u8,
    byte: usize = 0,
    units: usize = 0,

    fn at(self: *Utf16Cursor, byte: usize) usize {
        // Asked to go back (words out of order): count again from the start
        // rather than read past the text, which crashed release builds.
        if (byte < self.byte) {
            self.byte = 0;
            self.units = 0;
        }
        for (self.text[self.byte..byte]) |b| {
            // One unit per character's first byte, two for a 4-byte (non-BMP) one;
            // modified UTF-8's 3-byte surrogates count one each, as they should.
            if (b & 0xC0 != 0x80) self.units += 1;
            if (b >= 0xF0) self.units += 1;
        }
        self.byte = byte;
        return self.units;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

/// A `Spell` over a few words: every other word is unknown, with the known
/// words one edit away as suggestions (the engine's ranking on a tiny lexicon).
const TestLexicon = struct {
    /// য় as one code point (U+09DF), as Byakaron.db spells it.
    const words = [_][]const u8{ "আমি", "আমার", "আমরা", "সোনার", "বাংলা", "বাংলা\u{09DF}", "গান", "গাই", "তোমা\u{09DF}", "ভালোবাসি", "বাংলাদেশ", "আর" };

    const vtable: Spell.VTable = .{
        .lookup_words = lookupWords,
        .lookup_deletes = lookupDeletes,
        .prefix_suggest = noEntries3,
        .next_word_suggest = noEntries3,
        .trigram_next_word_suggest = noEntries4,
        .lookup_bigrams = noBigrams,
        .lookup_bigrams_right = noBigramsRight,
        .lookup_trigrams = noTrigrams,
        .load_confusions = noConfusions,
    };

    fn lookupWords(_: *anyopaque, allocator: std.mem.Allocator, query: []const []const u8) anyerror![]const Spell.LexiconEntry {
        var out: std.ArrayList(Spell.LexiconEntry) = .empty;
        for (query) |q| for (words, 0..) |w, i| if (std.mem.eql(u8, q, w)) try out.append(allocator, .{ .word = w, .frequency = @intCast(1000 - i) });
        return out.items;
    }

    fn lookupDeletes(_: *anyopaque, allocator: std.mem.Allocator, keys: []const []const u8) anyerror![]const Spell.DeleteLookupHit {
        var out: std.ArrayList(Spell.DeleteLookupHit) = .empty;
        for (keys) |key| for (words, 0..) |w, i| {
            if (std.mem.eql(u8, key, w) or isDelete(key, w)) try out.append(allocator, .{ .delete_key = key, .word = w, .frequency = @intCast(1000 - i) });
        };
        return out.items;
    }

    /// `key` is `word` less one code point.
    fn isDelete(key: []const u8, word: []const u8) bool {
        var i: usize = 0;
        while (i < word.len) {
            const len = std.unicode.utf8ByteSequenceLength(word[i]) catch return false;
            if (key.len + len == word.len and std.mem.eql(u8, key[0..i], word[0..i]) and std.mem.eql(u8, key[i..], word[i + len ..])) return true;
            i += len;
        }
        return false;
    }

    fn noEntries3(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: i64) anyerror![]const Spell.LexiconEntry {
        return &.{};
    }
    fn noEntries4(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: i64) anyerror![]const Spell.LexiconEntry {
        return &.{};
    }
    fn noBigrams(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const []const u8) anyerror![]const Spell.LexiconEntry {
        return &.{};
    }
    fn noBigramsRight(_: *anyopaque, _: std.mem.Allocator, _: []const []const u8, _: []const u8) anyerror![]const Spell.LexiconEntry {
        return &.{};
    }
    fn noTrigrams(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const []const u8) anyerror![]const Spell.LexiconEntry {
        return &.{};
    }
    fn noConfusions(_: *anyopaque, _: std.mem.Allocator) anyerror![]const Spell.ConfusionRule {
        return &.{};
    }
};

fn testSpell() Spell {
    return Spell.init(&TestLexicon.vtable, @ptrFromInt(@alignOf(usize)));
}

test "issues: unknown words with UTF-16 offsets and suggestions, accepted words left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spell = testSpell();

    const text = "😀 আমি গান গাই। আমর সোনর বাংলা";
    const found = try issues(a, &spell, text, .{});
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("আমর", found[0].word);
    // "😀 " is 3 UTF-16 units, "আমি গান গাই। " 13 more.
    try std.testing.expectEqual(@as(usize, 16), found[0].start);
    try std.testing.expectEqual(@as(usize, 19), found[0].end);
    try std.testing.expectEqualStrings("আমার", found[0].suggestions[0]);
    try std.testing.expectEqualStrings("সোনর", found[1].word);
    try std.testing.expectEqualStrings("সোনার", found[1].suggestions[0]);

    // সোনর ignored; আমর in the personal dictionary.
    const accepted = try Accepted.init(a, "সোনর\nআমর\n");
    try std.testing.expectEqual(@as(usize, 0), (try issues(a, &spell, text, accepted)).len);
}

test "issues: a word with a decomposed nukta is checked in canonical form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var spell = testSpell();
    // বাংলায় with য + nukta (U+09AF U+09BC), as some keyboards type it.
    try std.testing.expectEqual(@as(usize, 0), (try issues(arena.allocator(), &spell, "বাংলা\u{09AF}\u{09BC}", .{})).len);
}

test "issues: offsets past an emoji, a decomposed nukta and a repeated word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var spell = testSpell();
    // 😀 is 2 UTF-16 units; সময় is written স ম য + nukta (4 units).
    const text = "😀 সম\u{09AF}\u{09BC} বালাদেশ আর বালাদেশ।";
    const found = try issues(arena.allocator(), &spell, text, .{});
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("সম\u{09AF}\u{09BC}", found[0].word);
    try std.testing.expectEqual([2]usize{ 3, 7 }, [2]usize{ found[0].start, found[0].end });
    try std.testing.expectEqualStrings("বালাদেশ", found[1].word);
    try std.testing.expectEqual([2]usize{ 8, 15 }, [2]usize{ found[1].start, found[1].end });
    try std.testing.expectEqualStrings("বাংলাদেশ", found[1].suggestions[0]);
    try std.testing.expectEqual([2]usize{ 19, 26 }, [2]usize{ found[2].start, found[2].end });
}

test "issues: accepted words match in any spelling of nukta letters and two-part vowel signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spell = testSpell();
    // In the text: সময় with য + nukta, বাড়ি with ড + nukta, কোন with ে + া.
    const text = "সম\u{09AF}\u{09BC} বা\u{09A1}\u{09BC}ি ক\u{09C7}\u{09BE}ন ঘর।";
    // Accepted: সময় and বাড়ি precomposed, কোন with ো.
    const accepted = try Accepted.init(a, "সম\u{09DF}\nবা\u{09DC}ি\nক\u{09CB}ন");
    const found = try issues(a, &spell, text, accepted);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("ঘর", found[0].word);
}

test "fix and fixAll replace the words and check the new text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spell = testSpell();
    const text = "আমর সোনর বাংলা";

    const one = try fix(a, &spell, text, .{}, 0, 3, "আমার");
    try std.testing.expectEqualStrings("আমার সোনর বাংলা", one.text);
    try std.testing.expectEqual(@as(usize, 1), one.fixed);
    try std.testing.expectEqual(@as(usize, 1), one.issues.len);
    try std.testing.expectEqual(@as(usize, 5), one.issues[0].start);

    // A range that is no longer an issue leaves the text alone.
    const stale = try fix(a, &spell, one.text, .{}, 0, 4, "আমরা");
    try std.testing.expectEqualStrings(one.text, stale.text);
    try std.testing.expectEqual(@as(usize, 0), stale.fixed);

    const all = try fixAll(a, &spell, text, .{});
    try std.testing.expectEqualStrings("আমার সোনার বাংলা", all.text);
    try std.testing.expectEqual(@as(usize, 2), all.fixed);
    try std.testing.expectEqual(@as(usize, 0), all.issues.len);
}

test "countWords and countCharacters" {
    try std.testing.expectEqual(@as(usize, 0), countWords(""));
    try std.testing.expectEqual(@as(usize, 4), countWords("আমি বাংলায় গান গাই।"));
    try std.testing.expectEqual(@as(usize, 3), countWords("ঘর-বাড়ি, hello 42"));
    try std.testing.expectEqual(@as(usize, 2), countWords("র\u{200D}্য ok"));
    try std.testing.expectEqual(@as(usize, 1), countWords("end- "));
    try std.testing.expectEqual(@as(usize, 0), countWords("   । , ! "));
    try std.testing.expectEqual(@as(usize, 4), countWords("আমি বাংলা ১২৩ hello 😀"));
    try std.testing.expectEqual(@as(usize, 21), countCharacters("আমি বাংলা ১২৩ hello 😀"));
    try std.testing.expectEqual(@as(usize, 2), countCharacters("আম"));
    try std.testing.expectEqual(@as(usize, 2), countCharacters("😀a"));
    // Modified UTF-8 (JNI): 😀 as two 3-byte surrogates is one character.
    try std.testing.expectEqual(@as(usize, 2), countCharacters("\xED\xA0\xBD\xED\xB8\x80a"));
}
