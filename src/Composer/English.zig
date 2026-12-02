//! English typed in a Bangla keyboard.
//! - Whether a word is English: the platform's own dictionary when it has one
//!   (`Dictionary`: UITextChecker on iOS, NSSpellChecker on macOS, the Android
//!   keyboard's English dictionary), else the built-in list below.
//! - `english.zon`: the 8000 commonest English words, the built-in list for
//!   the web, Linux and Windows. Regenerate from the
//!   Android keyboard's list with:
//!     python3: the first 8000 rows of english_dictionary.tsv whose word is
//!     all-lowercase ASCII letters, two or more, byte-sorted, with their rank.
//! - `loanwords.zon`: the Bangla spelling people write an English word in
//!   (`sorry` সরি), for words iAvro's own autocorrect table lacks
//!   (`english_loanwords`).

const std = @import("std");

pub const Word = struct { word: []const u8, rank: u16 };
pub const Loanword = struct { english: []const u8, bangla: []const u8 };

const words: []const Word = @import("english.zon");
const loanwords: []const Loanword = @import("loanwords.zon");

/// Words shorter than this are not offered: two letters (am, to, na) are
/// Banglish far more often than English, and Avro's table has ok.
pub const min_len = 3;
/// Longer words are not looked up.
pub const max_len = 32;

/// A platform's own English dictionary (byakaron_composer_set_english_dictionary).
/// `contains` gets a lowercase word of `min_len` to `max_len` ASCII letters
/// and answers whether it is English, or null when it cannot tell yet (still
/// loading): the built-in list answers then.
pub const Dictionary = struct {
    ctx: ?*anyopaque,
    contains: *const fn (ctx: ?*anyopaque, word: []const u8) ?bool,
};

/// `latin` as a dictionary looks it up (lowercase, `min_len` to `max_len`
/// letters), in `buf`, or null if it cannot be an English word.
pub fn key(buf: *[max_len]u8, latin: []const u8) ?[]const u8 {
    if (latin.len < min_len) return null;
    return lower(buf, latin);
}

/// `latin` lowercased into `buf`, or null if it is not all letters.
fn lower(buf: []u8, latin: []const u8) ?[]const u8 {
    if (latin.len == 0 or latin.len > buf.len) return null;
    for (latin, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c)) return null;
        buf[i] = std.ascii.toLower(c);
    }
    return buf[0..latin.len];
}

/// The rank of `latin` (any case) among the common English words (1 is the
/// commonest), or null if it is not one.
pub fn rank(latin: []const u8) ?u16 {
    var buf: [max_len]u8 = undefined;
    const typed = key(&buf, latin) orelse return null;
    const i = std.sort.binarySearch(Word, words, typed, struct {
        fn order(k: []const u8, w: Word) std.math.Order {
            return std.mem.order(u8, k, w.word);
        }
    }.order) orelse return null;
    return words[i].rank;
}

/// The Bangla spelling of English `latin` (any case), or null.
pub fn loanword(latin: []const u8) ?[]const u8 {
    var buf: [max_len]u8 = undefined;
    const typed = lower(&buf, latin) orelse return null;
    const i = std.sort.binarySearch(Loanword, loanwords, typed, struct {
        fn order(k: []const u8, l: Loanword) std.math.Order {
            return std.mem.order(u8, k, l.english);
        }
    }.order) orelse return null;
    return loanwords[i].bangla;
}

// ------------ TESTING ------------
const testing = std.testing;

test "tables are byte-sorted, so lookups are binary searches" {
    for (words[1..], words[0 .. words.len - 1]) |b, a| try testing.expect(std.mem.order(u8, a.word, b.word) == .lt);
    for (loanwords[1..], loanwords[0 .. loanwords.len - 1]) |b, a| try testing.expect(std.mem.order(u8, a.english, b.english) == .lt);
}

test "English words and their Bangla spelling" {
    try testing.expect(rank("the").? < 10);
    try testing.expect(rank("Please") != null);
    try testing.expect(rank("bhalo") == null);
    try testing.expect(rank("to") == null); // too short to offer
    try testing.expect(rank("can't") == null);
    try testing.expectEqualStrings("সরি", loanword("sorry").?);
    try testing.expectEqualStrings("প্লিজ", loanword("PLEASE").?);
    try testing.expect(loanword("bad") == null); // বাদ in Banglish
}
