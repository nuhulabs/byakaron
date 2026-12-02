//! What the data pipelines admit as a dictionary word: Avro's lexicon from
//! iAvro's database (src/build/lexicon.zig) and Byakaron.db's words from the
//! Wikipedia corpus (src/data/main.zig). One rule for both, so a fragment is
//! kept out of every list the keyboards suggest from, at the source.

const std = @import("std");

/// A Bangla word starts with a letter: never with a vowel sign (া ি … ৗ),
/// hasanta (্), nukta (়) or ঁ ং ঃ, which only follow one. iAvro's database
/// has each vowel's sign alone as a "word" in that vowel's table (া, ে, …),
/// so typing `a` offered া; the corpus has fragments of split words (ে, ের).
/// Words not in Bangla script are left to the caller.
pub fn startsWithLetter(word: []const u8) bool {
    const view = std.unicode.Utf8View.init(word) catch return false;
    var it = view.iterator();
    const first = it.nextCodepoint() orelse return false;
    return !isMark(first);
}

/// A Bangla combining mark: it only follows a letter.
pub fn isMark(cp: u21) bool {
    return switch (cp) {
        0x0981...0x0983, // ঁ ং ঃ
        0x09BC, // nukta
        0x09BE...0x09C4, 0x09C7, 0x09C8, 0x09CB, 0x09CC, // vowel signs
        0x09CD, // hasanta
        0x09D7, // ৗ (au length mark)
        0x09E2, 0x09E3, // vocalic l / ll signs
        0x09FE, // sandhi mark
        => true,
        else => false,
    };
}

test startsWithLetter {
    for ([_][]const u8{ "া", "ে", "ের", "ঃ", "ং", "্", "ি", "ৌ", "ঁ" }) |w| try std.testing.expect(!startsWithLetter(w));
    for ([_][]const u8{ "আ", "আঃ", "আঁ", "অ্যা", "এ", "ক", "কে", "ঢ়" }) |w| try std.testing.expect(startsWithLetter(w));
    try std.testing.expect(!startsWithLetter(""));
}
