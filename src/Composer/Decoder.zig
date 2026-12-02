//! One score for every correction the composer lists, so Space can type the
//! one the user meant when what they typed is no word. A candidate's cost, in
//! milli-edits (lower is likelier), adds what each kind of evidence says:
//!
//!   cost = channel                  how far the typing is from the word: a key
//!                                   slip (KeySlip), a Banglish spelling rule
//!                                   (Phonetic), a missing space
//!        + rank_milli × rank        the spelling corrector's order (Byakaron.db
//!                                   frequency and context), when it answered
//!        − personal                 how often this person commits the word
//!        − pair                     ... right after the word before
//!        − context                  the corpus says it follows the word before
//!        + rejection_milli × undone this correction was undone before
//!
//! `choose` takes the cheapest when it is cheap enough and clearly ahead of
//! the next; otherwise what was typed stays. The cutoffs are the key-slip ones
//! measured with `zig build e2e -- key-slips` (Composer.autocorrect_milli_*),
//! so a slip alone decides exactly as before; the other evidence moves a
//! candidate across them.

const std = @import("std");

pub const Candidate = struct {
    /// Index of the candidate in the composer's list.
    index: usize,
    /// Channel cost; candidates without one are never chosen.
    channel: ?i64,
    /// Place in the spelling corrector's ranked answers.
    rank: ?usize = null,
    /// Faded count of this word in the user's own typing (Model.count).
    personal: f32 = 0,
    /// Faded count after the previous word (Model.pairCount).
    pair: f32 = 0,
    /// The corpus lists it among the words that follow the previous one.
    context: bool = false,
    /// Faded count of the user undoing this correction (Model.rejected).
    rejected: f32 = 0,
};

pub const rank_milli: i64 = 400;
pub const context_milli: i64 = 200;
pub const max_personal_milli: i64 = 300;
pub const max_pair_milli: i64 = 300;
pub const rejection_milli: i64 = 800;
/// Two candidates closer than this are a toss-up: neither is typed.
pub const tie_milli: i64 = 50;
/// The candidate typed at the last key stays while it is no further than this
/// behind the best, so the word inline does not flicker between two.
pub const keep_milli: i64 = 100;

/// A bonus that grows with the logarithm of a count: the first few uses say
/// the most.
fn logBonus(count: f32, per_doubling: f32, max: i64) i64 {
    if (count <= 0) return 0;
    const b: i64 = @intFromFloat(@round(per_doubling * std.math.log2(1 + count)));
    return @min(b, max);
}

pub fn cost(c: Candidate) ?i64 {
    const channel = c.channel orelse return null;
    var m = channel;
    if (c.rank) |r| m += rank_milli * @as(i64, @intCast(@min(r, 8)));
    m -= logBonus(c.personal, 100, max_personal_milli);
    m -= logBonus(c.pair, 150, max_pair_milli);
    if (c.context) m -= context_milli;
    if (c.rejected > 0) m += @as(i64, @intFromFloat(@ceil(c.rejected))) * rejection_milli;
    return m;
}

/// The candidate to type (its `index`), or null to keep what was typed:
/// - the cheapest costs at most `threshold`,
/// - nothing else is within `tie_milli` of it,
/// - but `keep` (the index typed at the last key), if it is still within
///   `keep_milli` of the best and under `threshold`, stays.
pub fn choose(candidates: []const Candidate, threshold: i64, keep: ?usize) ?usize {
    var best: ?usize = null;
    var best_cost: i64 = std.math.maxInt(i64);
    var second_cost: i64 = std.math.maxInt(i64);
    for (candidates, 0..) |c, i| {
        const m = cost(c) orelse continue;
        if (best) |b| if (candidates[b].index == c.index) continue;
        if (m < best_cost) {
            second_cost = best_cost;
            best_cost = m;
            best = i;
        } else if (m < second_cost) second_cost = m;
    }
    const b = best orelse return null;
    if (best_cost > threshold) return null;
    if (keep) |k| for (candidates) |c| if (c.index == k) {
        const m = cost(c) orelse break;
        if (m <= threshold and m <= best_cost + keep_milli) return k;
        break;
    };
    if (second_cost - best_cost < tie_milli) return null;
    return candidates[b].index;
}

// ------------ TESTING ------------
const testing = std.testing;

test "a slip alone decides as the key-slip cutoff did" {
    const cands = [_]Candidate{
        .{ .index = 1, .channel = 583 },
        .{ .index = 2, .channel = 900 },
    };
    try testing.expectEqual(@as(?usize, null), choose(&cands, 450, null));
    try testing.expectEqual(@as(?usize, 1), choose(&cands, 700, null));
}

test "two equally likely corrections are a toss-up" {
    const cands = [_]Candidate{
        .{ .index = 1, .channel = 400 },
        .{ .index = 2, .channel = 420 },
        .{ .index = 3, .channel = null },
    };
    try testing.expectEqual(@as(?usize, null), choose(&cands, 700, null));
}

test "the user's own words, the word before and undos move the choice" {
    var cands = [_]Candidate{
        .{ .index = 1, .channel = 500 },
        .{ .index = 2, .channel = 500, .personal = 6 },
    };
    try testing.expectEqual(@as(?usize, 2), choose(&cands, 450, null));
    cands[0].pair = 3;
    cands[0].context = true;
    try testing.expectEqual(@as(?usize, 1), choose(&cands, 450, null));
    cands[0].rejected = 1;
    try testing.expectEqual(@as(?usize, 2), choose(&cands, 450, null));
}

test "the corrector's order counts, and the last choice is kept when close" {
    const cands = [_]Candidate{
        .{ .index = 4, .channel = 600, .rank = 0 },
        .{ .index = 5, .channel = 300, .rank = 1 },
    };
    // 600 vs 300 + 400.
    try testing.expectEqual(@as(?usize, 4), choose(&cands, 700, null));
    const close = [_]Candidate{
        .{ .index = 4, .channel = 380 },
        .{ .index = 5, .channel = 300 },
    };
    try testing.expectEqual(@as(?usize, 5), choose(&close, 450, null));
    try testing.expectEqual(@as(?usize, 4), choose(&close, 450, 4));
}
