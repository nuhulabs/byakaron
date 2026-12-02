pub const content_type = "application/json";

pub const Request = struct {
    words: []const []const u8 = &.{},
    /// The keyboard's key slips for its one word (`words.len == 1`): words
    /// one slip from what was typed and their cost (src/KeySlip.zig), ranked
    /// with the word's corrections.
    slips: []const Slip = &.{},
};

pub const Slip = struct {
    word: []const u8 = "",
    milli: i64 = 0,
};

pub const Suggestion = struct {
    word: []const u8 = "",
    frequency: i64 = 0,
    distance: usize = 0,
    score: i64 = 0,
};

pub const TokenResult = struct {
    token: []const u8 = "",
    known: bool = true,
    suggestions: []const Suggestion = &.{},
};

pub const Response = struct {
    results: []const TokenResult = &.{},
};
