//! Spelling corrections for a `Composer`, shown after Avro's list when Avro
//! found no dictionary word. Asynchronous: `get` answers from what is ready and
//! otherwise starts work and returns null; when the result arrives the
//! implementation calls the composer's update callback, and the platform asks
//! the composer to `refresh`, which calls `get` again.
//!
//! Implementations: `SpellCorrector` (Byakaron.db on a worker thread) for native
//! keyboards; the web page fetches `/api/spell`, which ranks `slips` too (not
//! `layout_confusions`).

const Corrector = @This();

ctx: *anyopaque,
vtable: *const VTable,
/// Ranks `Query.slips` with its own corrections (SpellCorrector). When false
/// (a corrector over no frequencies), the composer lists the slips in Avro's dictionary
/// first itself, so the corrector's answers cannot crowd them out.
takes_slips: bool = false,

/// A word one key slip (KeySlip.zig) or Banglish spelling (Phonetic.zig) from
/// what was typed, transliterated, and what that costs in milli-edits.
pub const Slip = struct {
    word: []const u8,
    milli: i64,
};

pub const Query = struct {
    /// The word as typed (the plain transliteration).
    word: []const u8,
    /// With `key_slip_corrections`: words one slip away, cheapest first.
    slips: []const Slip = &.{},
    /// With `layout_confusions`: letters whose keys touch are cheap swaps.
    layout_confusions: bool = false,
    /// The word committed before it and the one before that ("" if none
    /// known), for ranking by context.
    previous: []const u8 = "",
    before_previous: []const u8 = "",
};

pub const VTable = struct {
    /// Corrections for `query.word` (not including the word), or null while
    /// they are being looked up. The slice is valid until the next call.
    get: *const fn (ctx: *anyopaque, query: Query) ?[]const []const u8,
};

pub fn get(self: Corrector, query: Query) ?[]const []const u8 {
    return self.vtable.get(self.ctx, query);
}
