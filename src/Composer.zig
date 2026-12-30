//! The Byakaron keyboard: one state machine every platform drives, so Linux,
//! macOS, Windows, Android and the web type exactly alike. A shell turns OS key
//! events into `Key`s, applies the returned `Outcome` (commit text, whether the
//! key was consumed) and draws `preedit` and the candidate page.
//!
//! Behaviour is OmicronLab Avro's (iAvro AvroKeyboardController):
//! - Typed ASCII accumulates in a Latin buffer; Avro's candidates for it
//!   (`AutoComplete.suggest`) are listed, the highlighted one is shown inline.
//! - Space commits the highlighted candidate and a space; Enter commits it
//!   and passes on to the app, which sends or starts a new line (commit only
//!   with `newline_on_enter` off); Tab and other keys commit it and pass
//!   through; Esc drops the word; Backspace edits the buffer.
//! - Arrows move the highlight (wrapping), Page Up/Down move a page, 1–9 pick
//!   on the current page; a pick (or a click) commits the word and a space.
//!   Moving the highlight teaches Avro the choice.
//! - With `suggestions` off (phonetic mode) the word is transliterated exactly,
//!   with no list, unless Windows' show-suggestions setting is enabled.
//! After Avro's list come personal-dictionary words starting with the
//! transliteration and, when Avro found no dictionary word, spelling
//! corrections.
//!
//! Autocorrect (Decoder.zig): when what was typed is no word, Space types the
//! correction every kind of evidence agrees on (a key slip, a Banglish
//! spelling, a missing space, the user's own words, the word before), and
//! Backspace right after puts back what was typed (with a shell that can
//! delete: `can_delete`). English typed as English (by the platform's own
//! dictionary where it has one, `english_dictionary`) is offered as typed, and
//! in the Bangla spelling people write it in (English.zig). What the keyboard
//! learns from the user's typing is kept in `Model`.

const Composer = @This();

const std = @import("std");
const builtin = @import("builtin");
const AutoComplete = @import("autocomplete");
const AutoCompleteMem = @import("autocomplete_mem");
pub const KeySlip = @import("key_slip");
pub const Settings = @import("Composer/Settings.zig");
pub const Update = @import("Update.zig");
pub const Store = @import("Composer/Store.zig");
pub const FileStore = @import("Composer/FileStore.zig");
pub const UserWords = @import("Composer/UserWords.zig");
pub const Corrector = @import("Composer/Corrector.zig");
pub const Layout = @import("Composer/Layout.zig");
pub const Model = @import("Composer/Model.zig");
pub const Phonetic = @import("Composer/Phonetic.zig");
pub const Decoder = @import("Composer/Decoder.zig");
pub const English = @import("Composer/English.zig");

/// Words that most often follow a word in the Wikipedia corpus (up to three
/// each), byte-sorted by `word`; `zig build gen -- next-words` regenerates it.
pub const NextWords = struct { word: []const u8, next: []const []const u8 };
pub const next_words: []const NextWords = @import("ffi/next_words.zon");

/// The words the corpus lists after `previous`, or none.
pub fn nextWords(previous: []const u8) []const []const u8 {
    if (previous.len == 0) return &.{};
    const i = std.sort.binarySearch(NextWords, next_words, previous, struct {
        fn order(w: []const u8, e: NextWords) std.math.Order {
            return std.mem.order(u8, w, e.word);
        }
    }.order) orelse return &.{};
    return next_words[i].next;
}

/// Among the corpus's few thousand commonest words (`next_words`' keys).
fn common(word: []const u8) bool {
    return std.sort.binarySearch(NextWords, next_words, word, struct {
        fn order(w: []const u8, e: NextWords) std.math.Order {
            return std.mem.order(u8, w, e.word);
        }
    }.order) != null;
}

fn follows(previous: []const u8, word: []const u8) bool {
    for (nextWords(previous)) |n| if (std.mem.eql(u8, n, word)) return true;
    return false;
}

/// Personal-dictionary words listed after Avro's.
const user_word_limit = 5;
/// Spelling corrections listed when Avro has no dictionary word.
const correction_limit = 3;
/// Dictionary words that start with what is typed, listed last: `am` also
/// offers আমা and আমি, not just Avro's আম and এম. Desktop Linux only: every other
/// platform's list stays as its owner left it.
const prefix_words = builtin.os.tag == .linux and !builtin.abi.isAndroid();
const prefix_limit = 8;

pub const Key = union(enum) {
    /// A printable ASCII character (0x21–0x7e).
    char: u8,
    space,
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    /// Any other key (Home, Delete, function keys, …).
    other,
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    /// Cmd / Super / Win.
    meta: bool = false,
    _: u4 = 0,

    fn shortcut(self: Modifiers) bool {
        return self.ctrl or self.alt or self.meta;
    }
};

pub const Outcome = struct {
    /// True if the key was consumed; false means the shell lets the
    /// application have the key too (after inserting `commit`).
    handled: bool,
    /// Text to insert before anything else (valid until the next call).
    commit: []const u8 = "",
    /// Text the shell deletes right before the cursor first, then inserts
    /// `commit`: an autocorrection undone by Backspace, the word before fixed.
    /// Only ever set when the shell said it can (`can_delete`); "" for none.
    delete: []const u8 = "",
};

/// Where a candidate came from.
pub const Source = enum {
    avro,
    /// Personal dictionary.
    user,
    /// The spelling corrector (Byakaron.db).
    correction,
    /// A key slip (KeySlip.zig) into Avro's dictionary.
    slip,
    /// A Banglish spelling variant (Phonetic.zig) Avro's dictionary knows.
    phonetic,
    /// Two words typed without the space between them.
    split,
    /// The English word as typed.
    english,
    /// An English word in the Bangla spelling people write.
    loanword,
    /// A longer dictionary word.
    prefix,
};

/// What the composer knows of one candidate.
pub const Meta = struct {
    source: Source,
    /// How far the typing is from it (milli-edits), when a slip, a spelling
    /// rule or a missing space explains it.
    channel: ?i64 = null,
    /// Its place in the corrector's ranked answers.
    rank: ?u8 = null,
    /// The Banglish spelling rules it took (Phonetic.rules indices).
    rules: [2]?u8 = .{ null, null },
};

/// What Backspace right after a commit puts back.
const Undo = struct {
    /// What the commit inserted, the shell deletes.
    inserted: []const u8,
    /// What was typed, inserted instead.
    restore: []const u8,
    latin: []const u8,
    /// The correction, not to be made again.
    word: []const u8,
    /// The word committed before it (learned with it).
    previous: []const u8,
};

/// The last word committed with Space, and what it might have been instead,
/// for `fix_previous_word`.
const Retro = struct {
    word: []const u8,
    /// What its commit inserted (the word and a space).
    committed: []const u8,
    /// It was no word (what was typed, kept for want of a sure correction).
    unknown: bool,
    alts: []const Alt,
    /// The word before it.
    previous: []const u8,

    const Alt = struct { word: []const u8, milli: i64 };
};

gpa: std.mem.Allocator,
mem: *AutoCompleteMem,
store: Store,
corrector: ?Corrector,
settings: Settings = .{},
user_words: UserWords,

latin: std.ArrayList(u8) = .empty,
/// Where on its key each byte of `latin` was tapped, when the shell said
/// (`keyAt`); null for a hardware key.
touches: std.ArrayList(?KeySlip.Touch) = .empty,
avro: ?AutoComplete.Candidates = null,
/// Avro's candidates, then personal-dictionary words, then corrections.
items: std.ArrayList([]const u8) = .empty,
/// Per item: where it came from and what the decoder knows of it.
meta: std.ArrayList(Meta) = .empty,
/// Strings of the non-Avro items.
extras: std.heap.ArenaAllocator,
/// The first `avro_count` items are Avro's (the only ones it can learn).
avro_count: usize = 0,
/// The plain transliteration of `latin`: the word exactly as typed (in
/// `extras`). Phones show it apart from the other candidates.
literal: []const u8 = "",
highlight: usize = 0,
committed: std.ArrayList(u8) = .empty,
selections_dirty: bool = false,
/// Overrides both autocorrect cutoffs, for measuring (src/KeySlipEval.zig).
slip_autocorrect_milli: ?i64 = null,
/// The user moved the highlight in this word (arrows, pages): a key-slip
/// autocorrection no longer moves it.
user_moved: bool = false,
/// Blobs as last read from or written to `store`, to notice outside changes.
seen: [4]?[]u8 = .{ null, null, null, null },
/// Avro's highlight is a choice the user taught it (learn_choices).
remembered: bool = false,
/// The highlight is the decoder's autocorrection, not Avro's or the user's.
autocorrected: bool = false,
/// The word autocorrect typed at the last key (in `gpa`), kept while close.
last_target: ?[]u8 = null,
/// The list after Avro's at the last key (in `gpa`): candidates keep their
/// place as the word grows.
last_tail: std.ArrayList([]u8) = .empty,
/// The last two words committed, newest first ("" at the start of a text).
history: [2]std.ArrayList(u8) = .{ .empty, .empty },
undo: ?Undo = null,
retro: ?Retro = null,
/// Owns `undo` and `retro`.
recent: std.heap.ArenaAllocator,
/// Backs `Outcome.delete`.
deleted: std.ArrayList(u8) = .empty,
/// The shell can delete text right before the cursor (set by the platform):
/// Backspace undoing an autocorrection and previous-word fixes need it.
can_delete: bool = false,
/// What the keyboard learned from this user's typing.
model: Model,
/// Words committed since `model` was saved.
model_unsaved: usize = 0,
/// The platform's own English dictionary (iOS, macOS, Android); null: the
/// built-in list (English.zig).
english_dictionary: ?English.Dictionary = null,
/// The last word asked of `english_dictionary` and its answer: a key asks
/// about the same word more than once.
english_asked: [English.max_len]u8 = undefined,
english_asked_len: usize = 0,
english_answer: bool = false,

pub fn init(gpa: std.mem.Allocator, store: Store, corrector: ?Corrector) !Composer {
    var self: Composer = .{
        .gpa = gpa,
        .mem = try AutoCompleteMem.create(gpa),
        .store = store,
        .corrector = corrector,
        .user_words = .init(gpa),
        .extras = .init(gpa),
        .recent = .init(gpa),
        .model = .init(gpa),
    };
    self.sync();
    return self;
}

pub fn deinit(self: *Composer) void {
    self.saveSelections();
    if (self.model_unsaved > 0) self.saveModel();
    self.clearWord();
    self.items.deinit(self.gpa);
    self.meta.deinit(self.gpa);
    self.last_tail.deinit(self.gpa);
    for (&self.history) |*h| h.deinit(self.gpa);
    self.recent.deinit();
    self.deleted.deinit(self.gpa);
    self.model.deinit();
    self.extras.deinit();
    self.latin.deinit(self.gpa);
    self.touches.deinit(self.gpa);
    self.committed.deinit(self.gpa);
    self.user_words.deinit();
    for (&self.seen) |*s| if (s.*) |b| self.gpa.free(b);
    self.mem.destroy(self.gpa);
}

fn ac(self: *Composer) *AutoComplete {
    return self.mem.autoComplete();
}

// —— State the shell draws ——

pub fn composing(self: Composer) bool {
    return self.latin.items.len > 0;
}

/// The text shown inline while composing: the highlighted candidate.
pub fn preedit(self: Composer) []const u8 {
    if (!self.composing() or self.items.items.len == 0) return "";
    return self.items.items[self.highlight];
}

/// Whether committing now replaces the word as typed (`literal`) with an
/// autocorrection the user did not choose: what a keyboard shows as about to
/// be replaced.
pub fn autocorrecting(self: Composer) bool {
    const word = self.preedit();
    return word.len > 0 and self.autocorrected and !self.user_moved and !std.mem.eql(u8, word, self.literal);
}

fn showSuggestionsWhenAutocorrectOff(self: Composer) bool {
    return builtin.os.tag == .windows and self.settings.show_suggestions_when_autocorrect_off;
}

pub fn panelVisible(self: Composer) bool {
    const show_suggestions = self.settings.suggestions or self.showSuggestionsWhenAutocorrectOff();
    if (self.settings.strip_mode) return self.composing() and show_suggestions and self.items.items.len > 0;
    return self.composing() and show_suggestions and self.items.items.len > 1;
}

fn perPage(self: Composer) usize {
    return self.settings.candidates_per_page;
}

pub fn page(self: Composer) usize {
    return self.highlight / self.perPage();
}

pub fn pageCount(self: Composer) usize {
    return std.math.divCeil(usize, self.items.items.len, self.perPage()) catch 1;
}

/// The candidates on the current page.
pub fn pageItems(self: Composer) []const []const u8 {
    if (!self.panelVisible()) return &.{};
    const start = self.page() * self.perPage();
    return self.items.items[start..@min(start + self.perPage(), self.items.items.len)];
}

/// The highlighted candidate's index within `pageItems`.
pub fn pageHighlight(self: Composer) usize {
    return self.highlight % self.perPage();
}

/// The whole candidate list (Avro's, then the extras).
pub fn candidates(self: Composer) []const []const u8 {
    return self.items.items;
}

// —— Input ——

pub fn key(self: *Composer, k: Key, mods: Modifiers) !Outcome {
    return self.keyAt(k, mods, null);
}

/// `key`, from a touch keyboard that knows where on the key the tap landed
/// (see KeySlip.Touch): with `touch_corrections` on, key slips are priced by it.
pub fn keyAt(self: *Composer, k: Key, mods: Modifiers, touch: ?KeySlip.Touch) !Outcome {
    self.committed.clearRetainingCapacity();
    self.deleted.clearRetainingCapacity();
    // Only the key right after a commit may undo it.
    const undo = self.undo;
    self.undo = null;
    if (mods.shortcut()) return self.commitAndPass();

    const word = self.composing();
    switch (k) {
        .char => |c| {
            if (c < 0x21 or c > 0x7e) return self.commitAndPass();
            if (self.panelVisible() and c >= '1' and c <= '9') {
                const i = c - '1';
                if (i < self.pageItems().len) return self.pick(i);
            }
            if (!word) {
                // Sync first: a digit is the first key of a word, so a
                // bangla_digits change saved since the last word applies to it.
                self.sync();
                if (std.ascii.isDigit(c) and !self.settings.bangla_digits) {
                    self.forgetContext();
                    return .{ .handled = false };
                }
            }
            try self.latin.append(self.gpa, c);
            try self.touches.append(self.gpa, touch);
            try self.refresh();
            return .{ .handled = true };
        },
        .space => {
            if (!word) {
                self.retro = null;
                return .{ .handled = false };
            }
            try self.commitWordBy(true, true);
            return self.outcome(true);
        },
        .enter => {
            if (!word) {
                self.forgetContext();
                return .{ .handled = false };
            }
            try self.commitWord(false);
            self.forgetContext();
            return .{ .handled = !self.settings.newline_on_enter, .commit = self.committed.items };
        },
        .backspace => {
            if (!word) {
                if (undo) |u| if (self.can_delete) return self.undoCommit(u);
                self.forgetContext();
                return .{ .handled = false };
            }
            _ = self.latin.pop();
            _ = self.touches.pop();
            if (self.composing()) try self.refresh() else self.clearWord();
            return .{ .handled = true };
        },
        .escape => {
            if (!word) return .{ .handled = false };
            self.clearWord();
            return .{ .handled = true };
        },
        .up, .left, .down, .right => {
            if (!self.panelVisible()) return self.commitAndPass();
            const n = self.items.items.len;
            self.moveHighlight(if (k == .up or k == .left) (self.highlight + n - 1) % n else (self.highlight + 1) % n);
            return .{ .handled = true };
        },
        .page_up, .page_down => {
            if (!self.panelVisible()) return self.commitAndPass();
            const pages = self.pageCount();
            const p = if (k == .page_up) (self.page() + pages - 1) % pages else (self.page() + 1) % pages;
            self.moveHighlight(p * self.perPage());
            return .{ .handled = true };
        },
        .tab, .other => return self.commitAndPass(),
    }
}

fn outcome(self: *Composer, handled: bool) Outcome {
    return .{ .handled = handled, .commit = self.committed.items, .delete = self.deleted.items };
}

/// Choose the `index`th candidate of the current page (a click or 1–9) and
/// commit it and a space, as Space would: a picked word is finished, on
/// every platform, as a phone's suggestion bar does.
pub fn pick(self: *Composer, index: usize) !Outcome {
    self.committed.clearRetainingCapacity();
    self.deleted.clearRetainingCapacity();
    self.undo = null;
    if (!self.panelVisible() or index >= self.pageItems().len) return .{ .handled = false };
    self.moveHighlight(self.page() * self.perPage() + index);
    try self.commitWord(true);
    return self.outcome(true);
}

/// Choose `word` directly (from the candidate list or an external suggestion
/// strip) and commit it and a space, like `pick`, recording the choice when
/// learning is enabled.
pub fn pickWord(self: *Composer, word: []const u8) !Outcome {
    self.committed.clearRetainingCapacity();
    self.deleted.clearRetainingCapacity();
    self.undo = null;
    if (!self.composing() or word.len == 0) return .{ .handled = false };
    for (self.items.items, 0..) |item, i| if (std.mem.eql(u8, item, word)) {
        self.moveHighlight(i);
        try self.commitWord(true);
        return self.outcome(true);
    };
    if (self.settings.learn_choices) {
        const base_cp = std.unicode.utf8CountCodepoints(self.preedit()) catch 0;
        const word_cp = std.unicode.utf8CountCodepoints(word) catch 0;
        if (base_cp >= 2 and word_cp > 0 and word_cp <= base_cp + 2) {
            if (self.ac().select(self.gpa, self.latin.items, word)) |_| {
                self.selections_dirty = true;
            } else |_| {}
        }
    }
    try self.committed.appendSlice(self.gpa, word);
    try self.committed.append(self.gpa, ' ');
    self.retro = null;
    try self.learnWord(word);
    self.clearWord();
    self.saveSelections();
    return self.outcome(true);
}

/// Commit the word being typed, if any (focus leaving, the shell resetting).
/// Returns the text to insert.
pub fn flush(self: *Composer) ![]const u8 {
    self.committed.clearRetainingCapacity();
    self.deleted.clearRetainingCapacity();
    self.undo = null;
    if (self.composing()) try self.commitWord(false);
    self.forgetContext();
    return self.committed.items;
}

/// Drop the word being typed without committing it (the text or the cursor
/// changed under it: what came before is no longer known either).
pub fn reset(self: *Composer) void {
    self.clearWord();
    self.undo = null;
    self.forgetContext();
}

/// The words before the cursor are no longer the ones committed last.
fn forgetContext(self: *Composer) void {
    for (&self.history) |*h| h.clearRetainingCapacity();
    self.retro = null;
}

fn previousWord(self: Composer) []const u8 {
    return self.history[0].items;
}

/// Rebuild the candidate list, e.g. after the corrector reported new results.
pub fn refresh(self: *Composer) !void {
    if (!self.composing()) return;
    // Only a place the user chose: an autocorrection is decided again.
    const keep: ?[]u8 = if (self.user_moved and self.highlight > 0 and self.highlight < self.items.items.len)
        try self.gpa.dupe(u8, self.items.items[self.highlight])
    else
        null;
    defer if (keep) |k| self.gpa.free(k);

    const show_suggestions = self.settings.suggestions or self.showSuggestionsWhenAutocorrectOff();
    var fresh = try self.ac().suggestWith(self.gpa, self.latin.items, .{ .dictionary = show_suggestions });
    errdefer fresh.deinit();
    self.clearList();
    _ = self.extras.reset(.retain_capacity);
    self.literal = "";
    self.avro = fresh;
    try self.items.appendSlice(self.gpa, fresh.items);
    try self.meta.appendNTimes(self.gpa, .{ .source = .avro }, fresh.items.len);
    self.avro_count = fresh.items.len;
    self.highlight = fresh.selected;
    self.remembered = fresh.remembered;
    // A `.` or `:` typed between two digits stays one: ৩.১৪, ১০:৩০. Avro makes
    // every `.` a দাঁড়ি and every `:` a বিসর্গ, which no number has. A দাঁড়ি
    // after a number (২৫।, a space after the dot) is kept.
    for (self.items.items) |*item| {
        if (try numberMarks(self.extras.allocator(), item.*)) |fixed| item.* = fixed;
    }

    if (self.settings.suggestions) {
        // Once per key: the extras below all start from it.
        self.literal = try self.ac().transliterate(self.gpa, self.extras.allocator(), self.latin.items);
        try self.addEnglish();
        try self.addExtras();
        self.contextPick();
        if (prefix_words or self.settings.strip_mode) try self.addPrefixWords();
        try self.stabilize();
    } else if (self.showSuggestionsWhenAutocorrectOff()) {
        self.literal = try self.ac().transliterate(self.gpa, self.extras.allocator(), self.latin.items);
        for (self.items.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, self.literal)) {
                self.highlight = i;
                break;
            }
        }
    } else if (self.items.items.len > 0) {
        // Phonetic mode's one candidate is the transliteration.
        self.literal = self.items.items[0];
    }

    // A refresh that only appended (corrections arriving) keeps the user's place.
    if (keep) |k| for (self.items.items, 0..) |item, i| if (std.mem.eql(u8, item, k)) {
        self.highlight = i;
        break;
    };
}

fn insertItem(self: *Composer, at: usize, word: []const u8, meta: Meta) !void {
    try self.items.insert(self.gpa, at, word);
    try self.meta.insert(self.gpa, at, meta);
    if (at <= self.highlight and self.items.items.len > 1) self.highlight += 1;
}

fn appendItem(self: *Composer, word: []const u8, meta: Meta) !void {
    try self.items.append(self.gpa, word);
    try self.meta.append(self.gpa, meta);
}

/// Avro found no dictionary word for what was typed and it is no word the
/// user keeps either: the only time corrections are offered and autocorrect
/// may type one.
fn unknownWord(self: *Composer) bool {
    const plain = self.literal;
    if (plain.len == 0 or self.avro_count > 1) return false;
    if (hasBanglaDigit(plain)) return false;
    if ((std.unicode.utf8CountCodepoints(plain) catch 0) < 2) return false;
    return !self.user_words.contains(plain) and !self.ac().contains(plain);
}

/// English typed as English: the Bangla spelling people write it in, first
/// and typed by Space unless the user taught Avro another choice
/// (`english_loanwords`), and the word as typed (`english_words`): second when
/// what was typed reads as no Bangla word, else after Avro's list.
/// Use the platform's own English dictionary (null: the built-in list).
pub fn setEnglishDictionary(self: *Composer, d: ?English.Dictionary) void {
    self.english_dictionary = d;
    self.english_asked_len = 0;
}

/// `latin` is an English word, by the platform's dictionary or the built-in
/// list.
pub fn isEnglish(self: *Composer, latin: []const u8) bool {
    var buf: [English.max_len]u8 = undefined;
    const k = English.key(&buf, latin) orelse return false;
    const d = self.english_dictionary orelse return English.rank(k) != null;
    if (self.english_asked_len == k.len and std.mem.eql(u8, self.english_asked[0..k.len], k)) return self.english_answer;
    self.english_answer = d.contains(d.ctx, k) orelse return English.rank(k) != null;
    @memcpy(self.english_asked[0..k.len], k);
    self.english_asked_len = k.len;
    return self.english_answer;
}

fn addEnglish(self: *Composer) !void {
    const latin = self.latin.items;
    if (self.settings.english_loanwords) if (English.loanword(latin)) |bangla| if (!self.listed(bangla)) {
        try self.insertItem(0, bangla, .{ .source = .loanword });
        if (!self.remembered) {
            self.highlight = 0;
            // Typed for the user: Backspace right after puts back Avro's.
            self.autocorrected = true;
        }
    };
    if (self.settings.english_words and self.isEnglish(latin) and !self.listed(latin)) {
        const word = try self.extras.allocator().dupe(u8, latin);
        const bangla = self.ac().contains(self.literal) or self.user_words.contains(self.literal);
        if (bangla or self.items.items.len < 2) {
            try self.appendItem(word, .{ .source = .english });
        } else {
            try self.insertItem(1, word, .{ .source = .english });
        }
    }
}

fn addExtras(self: *Composer) !void {
    const arena = self.extras.allocator();
    const plain = self.literal;
    if (plain.len == 0) return;

    const words = try self.user_words.prefix(arena, plain, user_word_limit);
    for (words) |w| if (!self.listed(w)) try self.appendItem(w, .{ .source = .user });

    // Corrections only when Avro found no dictionary word: its list is just
    // the plain transliteration.
    const corrections = self.settings.spelling_corrections;
    if (!corrections and !self.settings.autocorrect) return;
    if (!self.unknownWord()) return;
    const slips = if (self.settings.key_slip_corrections) try self.slipWords(arena, plain) else &.{};
    var budget: usize = max_searches;
    const spellings = if (self.settings.autocorrect) try self.phoneticWords(arena, plain, &budget) else &.{};
    // Every word a slip or a spelling explains, cheapest first.
    const explained = try arena.alloc(SlipWord, slips.len + spellings.len);
    @memcpy(explained[0..slips.len], slips);
    @memcpy(explained[slips.len..], spellings);
    std.mem.sort(SlipWord, explained, {}, struct {
        fn less(_: void, a: SlipWord, b: SlipWord) bool {
            return a.milli < b.milli;
        }
    }.less);

    const corrections_start = self.items.items.len;
    // Null: no ranking corrector; false: it has not answered yet.
    var ranked: ?bool = null;
    var added: usize = 0;
    // Words a slip or a spelling explains, in Avro's own dictionary, cheapest
    // first, ahead of a corrector that does not rank them, or with none (iOS).
    const corrector = if (corrections) self.corrector else null;
    const local_first = if (corrector) |c| !c.takes_slips else true;
    // Leave the corrector a place of its own.
    const local_limit: usize = if (corrector != null) correction_limit - 1 else correction_limit;
    if (local_first) for (explained) |sw| {
        if (added == local_limit) break;
        if (!sw.in_dictionary or self.listed(sw.word)) continue;
        try self.appendItem(sw.word, sw.meta());
        added += 1;
    };
    if (corrector) |c| {
        if (c.takes_slips) ranked = false;
        var query_slips = try arena.alloc(Corrector.Slip, explained.len);
        for (explained, query_slips) |sw, *q| q.* = .{ .word = sw.word, .milli = sw.milli };
        if (query_slips.len > max_query_slips) query_slips = query_slips[0..max_query_slips];
        if (c.get(.{
            .word = plain,
            .slips = query_slips,
            .layout_confusions = self.settings.layout_confusions,
            .previous = self.previousWord(),
            .before_previous = self.history[1].items,
        })) |fixes| for (fixes, 0..) |f, fi| {
            if (fi == 0 and ranked != null) ranked = true;
            if (added == correction_limit) break;
            if (self.listed(f)) continue;
            var meta: Meta = .{ .source = .correction, .rank = @intCast(@min(fi, 255)) };
            if (explainedBy(explained, f)) |sw| {
                meta.channel = sw.milli;
                meta.rules = sw.rules;
            }
            try self.appendItem(try arena.dupe(u8, f), meta);
            added += 1;
        };
    }
    // After a corrector that ranks slips: the ones it has not answered yet
    // (the first answer while Byakaron.db is being looked up).
    if (!local_first) for (explained) |sw| {
        if (added == correction_limit) break;
        if (!sw.in_dictionary or self.listed(sw.word)) continue;
        var meta = sw.meta();
        // Behind every answer the corrector ranked.
        if (ranked == true) meta.rank = correction_limit;
        try self.appendItem(sw.word, meta);
        added += 1;
    };
    if (self.settings.autocorrect) try self.addSplits(arena, &budget);
    // An English word typed as English (please) is no misspelling: the
    // corrections are listed, but none is typed for it.
    if (self.isEnglish(self.latin.items) or English.loanword(self.latin.items) != null) return;
    self.autocorrect(corrections_start, ranked);
}

fn explainedBy(explained: []const SlipWord, word: []const u8) ?SlipWord {
    for (explained) |sw| if (std.mem.eql(u8, sw.word, word)) return sw;
    return null;
}

/// How cheap a key slip (milli-edits, KeySlip.zig) must be to type it for the
/// user. Set with `zig build e2e -- key-slips` on 300 common words typed with
/// one slip each, against 578 correctly typed words Avro does not know:
/// - Ranked by Byakaron.db: a neighbouring key, also diagonally on a hardware
///   keyboard (up to 687), an extra key, a swap. Space typed the word for
///   73.8% of typos (24.0% with Avro alone), another word for 21.4% (14.4%);
///   correct words changed: 11.8% (11.6%: Avro's own choices).
/// - Not ranked (iOS, with no Byakaron.db): only a missed Shift (450) and taps the touch
///   position confirms. Cheaper slips to Avro's dictionary, which has few
///   inflected forms, took ইতিহাসে to ইতিহাস: correct words changed 22.0%
///   at 500, 11.9% here.
/// The decoder (Decoder.zig) uses the same cutoffs for every correction.
pub const autocorrect_milli_ranked: i64 = 700;
pub const autocorrect_milli_local: i64 = 450;

/// With the word typed known to no dictionary (Avro listed nothing else, so
/// corrections were asked for), highlight the correction the decoder is sure
/// of, so Space commits it, as a phone's autocorrect does. The word as typed
/// stays in the list. A ranking corrector that has not answered yet is
/// waited for. What was typed is never replaced when it is a real word Avro
/// only spelled out (amaderoO: আমাদেরও): the corrections are listed, not typed.
fn autocorrect(self: *Composer, start: usize, ranked: ?bool) void {
    if (self.user_moved or !self.settings.suggestions) return;
    if (self.ac().isWord(self.literal)) return;
    if (!self.settings.autocorrect and !self.settings.key_slip_corrections) return;
    if (start >= self.items.items.len) return;
    if (ranked == false) return;
    var buf: [16]Decoder.Candidate = undefined;
    var n: usize = 0;
    const previous = self.previousWord();
    for (self.meta.items[start..], start..) |m, i| {
        if (n == buf.len) break;
        // A slip alone decides only with key slips on, a spelling or a split
        // only with autocorrect.
        const allowed = switch (m.source) {
            .slip => self.settings.key_slip_corrections,
            .phonetic, .split => self.settings.autocorrect,
            .correction => true,
            else => false,
        };
        if (!allowed) continue;
        const word = self.items.items[i];
        const first = if (std.mem.indexOfScalar(u8, word, ' ')) |sp| word[0..sp] else word;
        const second = if (std.mem.indexOfScalar(u8, word, ' ')) |sp| word[sp + 1 ..] else "";
        buf[n] = .{
            .index = i,
            .channel = m.channel,
            .rank = if (ranked == true) if (m.rank) |r| r else null else null,
            .personal = if (self.settings.autocorrect) self.model.count(word) else 0,
            .pair = if (!self.settings.autocorrect) 0 else if (second.len > 0) self.model.pairCount(first, second) else self.model.pairCount(previous, word),
            .context = self.settings.autocorrect and (if (second.len > 0) follows(first, second) else follows(previous, word)),
            .rejected = self.model.rejected(self.latin.items, word),
        };
        n += 1;
    }
    const threshold = if (self.slip_autocorrect_milli) |m| m else if (ranked == true) autocorrect_milli_ranked else autocorrect_milli_local;
    var keep: ?usize = null;
    if (self.last_target) |t| for (self.items.items[start..], start..) |w, i| if (std.mem.eql(u8, w, t)) {
        keep = i;
        break;
    };
    const chosen = Decoder.choose(buf[0..n], threshold, keep) orelse return;
    // Not `moveHighlight`: nothing to learn, and the user did not move it.
    self.highlight = chosen;
    self.autocorrected = true;
}

/// Without a correction to type, Avro's highlight is its own first guess,
/// blind to what came before. Move it to another of Avro's first words when
/// the user's own typing, or the corpus, says that one follows the word
/// before (or is the one they always type). Never over a choice the user
/// taught Avro (`learn_choices`).
fn contextPick(self: *Composer) void {
    if (!self.settings.autocorrect or self.remembered or self.autocorrected or self.user_moved) return;
    if (self.highlight >= self.items.items.len or self.meta.items[self.highlight].source != .avro) return;
    if (self.avro_count < 2) return;
    const previous = self.previousWord();
    const current = self.items.items[self.highlight];
    const cur_pair = self.model.pairCount(previous, current);
    const cur_count = self.model.count(current);
    const cur_context = follows(previous, current);
    var seen: usize = 0;
    for (self.items.items, self.meta.items, 0..) |w, m, i| {
        if (m.source != .avro) continue;
        seen += 1;
        if (seen > 3) break;
        if (i == self.highlight) continue;
        const better = (self.model.pairCount(previous, w) >= 1.5 and cur_pair < 0.5) or
            (self.model.count(w) >= 2.5 and cur_count < 0.5 and cur_pair < 0.5) or
            (follows(previous, w) and !cur_context and cur_count < 0.5 and cur_pair < 0.5);
        if (better) {
            self.highlight = i;
            return;
        }
    }
}

/// Keep candidates after Avro's list where they were at the last key, so the
/// bar does not reshuffle under the finger as the word grows: each old place
/// goes to its old word if that is still listed; new words fill the rest in
/// their own order.
fn stabilize(self: *Composer) !void {
    var start: usize = 0;
    for (self.meta.items, 0..) |m, i| if (m.source == .avro) {
        start = i + 1;
    };
    const tail = self.items.items[start..];
    defer self.saveTail(start);
    if (tail.len < 2 or self.last_tail.items.len == 0) return;
    const arena = self.extras.allocator();
    const words = try arena.dupe([]const u8, tail);
    const metas = try arena.dupe(Meta, self.meta.items[start..]);
    const placed = try arena.alloc(bool, tail.len);
    @memset(placed, false);
    const highlighted: ?[]const u8 = if (self.highlight >= start) self.items.items[self.highlight] else null;
    var next: usize = 0;
    for (0..tail.len) |slot| {
        var from: ?usize = null;
        if (slot < self.last_tail.items.len) {
            for (words, 0..) |w, i| if (!placed[i] and std.mem.eql(u8, w, self.last_tail.items[slot])) {
                from = i;
                break;
            };
        }
        if (from == null) {
            // The next new word: one not on the old list (an old word left
            // over waits for its own place, or the end).
            while (next < words.len and (placed[next] or self.wasListed(words[next]))) next += 1;
            if (next < words.len) from = next;
        }
        if (from == null) {
            for (placed, 0..) |p, i| if (!p) {
                from = i;
                break;
            };
        }
        const f = from.?;
        placed[f] = true;
        self.items.items[start + slot] = words[f];
        self.meta.items[start + slot] = metas[f];
    }
    if (highlighted) |h| for (self.items.items[start..], start..) |w, i| if (std.mem.eql(u8, w, h)) {
        self.highlight = i;
        break;
    };
}

fn wasListed(self: Composer, word: []const u8) bool {
    for (self.last_tail.items) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn saveTail(self: *Composer, start: usize) void {
    for (self.last_tail.items) |w| self.gpa.free(w);
    self.last_tail.clearRetainingCapacity();
    for (self.items.items[start..]) |w| {
        const copy = self.gpa.dupe(u8, w) catch return;
        self.last_tail.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return;
        };
    }
    if (self.last_target) |t| self.gpa.free(t);
    self.last_target = if (self.autocorrected) self.gpa.dupe(u8, self.items.items[self.highlight]) catch null else null;
}

fn slipMilli(slips: []const SlipWord, word: []const u8) ?i64 {
    for (slips) |sw| if (std.mem.eql(u8, sw.word, word)) return sw.milli;
    return null;
}

/// Slips sent to the corrector at most: the cheapest.
const max_query_slips = 96;
/// Avro dictionary searches a key may run for spellings and splits: about
/// 85 µs each on a laptop (ReleaseFast).
const max_searches = 32;

const SlipWord = struct {
    word: []const u8,
    milli: i64,
    /// In Avro's dictionary.
    in_dictionary: bool,
    source: Source = .slip,
    rules: [2]?u8 = .{ null, null },

    fn meta(sw: SlipWord) Meta {
        return .{ .source = sw.source, .channel = sw.milli, .rules = sw.rules };
    }
};

/// Phones type on a touch keyboard's rows, everything else on a hardware one.
const slip_geometry: KeySlip.Geometry = if (builtin.os.tag == .ios or builtin.abi.isAndroid()) .touch else .hardware;

/// The touches as this user's taps usually land (Model.adjustTouch), or none
/// without `touch_corrections`.
fn readTouches(self: *Composer, arena: std.mem.Allocator) ![]const ?KeySlip.Touch {
    if (!self.settings.touch_corrections) return &.{};
    const out = try arena.alloc(?KeySlip.Touch, self.touches.items.len);
    for (self.touches.items, self.latin.items[0..out.len], out) |t, c, *o| o.* = if (t) |tt| self.model.adjustTouch(c, tt) else null;
    return out;
}

/// The words one key slip from `latin` (KeySlip.slips), transliterated,
/// cheapest per word first, without `plain` itself (in `arena`). With touches,
/// also two slips in a longer word: the whole word's taps read together.
fn slipWords(self: *Composer, arena: std.mem.Allocator, plain: []const u8) ![]const SlipWord {
    const touches = try self.readTouches(arena);
    const slips = try KeySlip.slips(arena, self.latin.items, .{ .geometry = slip_geometry, .touches = touches });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(SlipWord) = .empty;
    for (slips) |sl| {
        const word = try self.ac().transliterate(self.gpa, arena, sl.latin);
        if (word.len == 0 or std.mem.eql(u8, word, plain)) continue;
        const gop = try seen.getOrPut(arena, word);
        if (gop.found_existing) continue; // cheapest first: the first is best
        try out.append(arena, .{ .word = word, .milli = sl.milli, .in_dictionary = self.ac().contains(word) });
    }
    if (touches.len > 0 and self.latin.items.len >= double_slip_len) {
        // A second slip on the cheapest first ones, where the touch confirms
        // both enough to stay under KeySlip's cutoff.
        var tried: usize = 0;
        for (slips) |first| {
            if (tried == 8) break;
            if (first.milli > double_slip_first_milli) break;
            tried += 1;
            const same_len = first.latin.len == self.latin.items.len;
            const seconds = try KeySlip.slips(arena, first.latin, .{ .geometry = slip_geometry, .touches = if (same_len) touches else &.{} });
            for (seconds) |second| {
                const milli = first.milli + second.milli + double_slip_extra_milli;
                if (milli > KeySlip.max_slip_milli) break;
                const word = try self.ac().transliterate(self.gpa, arena, second.latin);
                if (word.len == 0 or std.mem.eql(u8, word, plain)) continue;
                if (!self.ac().contains(word)) continue;
                const gop = try seen.getOrPut(arena, word);
                if (gop.found_existing) continue;
                try out.append(arena, .{ .word = word, .milli = milli, .in_dictionary = true });
            }
        }
        std.mem.sort(SlipWord, out.items, {}, struct {
            fn less(_: void, a: SlipWord, b: SlipWord) bool {
                return a.milli < b.milli;
            }
        }.less);
    }
    return out.items;
}
/// Two slips are looked for in words this long or longer, after a first slip
/// at most this dear, at this much over the two together.
const double_slip_len = 5;
const double_slip_first_milli: i64 = 350;
const double_slip_extra_milli: i64 = 100;

/// Avro's best dictionary word for `latin`, or null when it has none.
fn bestWord(self: *Composer, arena: std.mem.Allocator, latin: []const u8, budget: *usize) !?[]const u8 {
    if (budget.* == 0) return null;
    budget.* -= 1;
    var c = try self.ac().suggest(self.gpa, latin);
    defer c.deinit();
    // Avro's list of a word it knows has more than the transliteration.
    if (c.items.len < 2) return null;
    return try arena.dupe(u8, c.items[c.selected]);
}

/// Dictionary words Banglish spelling variants of what was typed lead to
/// (Phonetic.zig), cheapest first, without `plain`.
fn phoneticWords(self: *Composer, arena: std.mem.Allocator, plain: []const u8, budget: *usize) ![]const SlipWord {
    if (self.latin.items.len < 3) return &.{};
    const variants = try Phonetic.variants(arena, self.latin.items, &self.model.rule_counts, max_spellings);
    var out: std.ArrayList(SlipWord) = .empty;
    for (variants) |v| {
        const word = try self.bestWord(arena, v.latin, budget) orelse continue;
        // A dictionary word, not a suffix form Avro built for the variant.
        if (std.mem.eql(u8, word, plain) or !self.ac().contains(word)) continue;
        if (slipMilli(out.items, word) != null) continue;
        // A rare word a spelling leads to is likelier a name or a word Avro
        // does not know than what was meant.
        const milli = if (common(word)) v.milli else v.milli + rare_spelling_milli;
        try out.append(arena, .{ .word = word, .milli = milli, .in_dictionary = true, .source = .phonetic, .rules = v.applied });
    }
    return out.items;
}
/// Spelling variants searched at most per key.
const max_spellings = 20;
/// Over a spelling's cost when the word it leads to is not a common one.
const rare_spelling_milli: i64 = 150;

/// Two words typed with the space between them left out (amibhalo), or hit
/// as a letter just above the space bar (amivbhalo): both halves words in
/// Avro's dictionary, listed as the two with a space. Many unknown words also
/// split into two rare ones (itibas: ইতি বাস), so a split is cheap enough to
/// type only when both halves are common words, or the user's own typing or
/// the corpus says the second follows the first (Decoder).
fn addSplits(self: *Composer, arena: std.mem.Allocator, budget: *usize) !void {
    const latin = self.latin.items;
    if (latin.len < min_split_len) return;
    var memo: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    var found: std.ArrayList(SlipWord) = .empty;
    var i: usize = min_half;
    while (i + min_half <= latin.len) : (i += 1) {
        const left = latin[0..i];
        // The space left out.
        if (try self.splitAt(arena, &memo, left, latin[i..], budget)) |w|
            try found.append(arena, .{ .word = w, .milli = splitMilli(w, split_milli), .in_dictionary = true, .source = .split });
        // The space typed as the letter above it.
        if (std.mem.indexOfScalar(u8, space_row, std.ascii.toLower(latin[i])) != null and i + 1 + min_half <= latin.len) {
            const t: ?KeySlip.Touch = if (i < self.touches.items.len) self.touches.items[i] else null;
            // A tap on the key's lower half, towards the space bar, is likelier one.
            const milli: i64 = if (t != null and t.?.dy > 0.2) space_slip_touched_milli else space_slip_milli;
            if (try self.splitAt(arena, &memo, left, latin[i + 1 ..], budget)) |w|
                try found.append(arena, .{ .word = w, .milli = splitMilli(w, milli), .in_dictionary = true, .source = .split });
        }
    }
    std.mem.sort(SlipWord, found.items, {}, struct {
        fn less(_: void, a: SlipWord, b: SlipWord) bool {
            return a.milli < b.milli;
        }
    }.less);
    var added: usize = 0;
    for (found.items) |sw| {
        if (added == split_limit) break;
        if (self.listed(sw.word)) continue;
        try self.appendItem(sw.word, sw.meta());
        added += 1;
    }
}

/// A split's cost: `base` when both words are common, more otherwise.
fn splitMilli(words: []const u8, base: i64) i64 {
    const sp = std.mem.indexOfScalar(u8, words, ' ') orelse return base;
    if (common(words[0..sp]) and common(words[sp + 1 ..])) return base;
    return base + rare_split_milli;
}

fn splitAt(
    self: *Composer,
    arena: std.mem.Allocator,
    memo: *std.StringHashMapUnmanaged(?[]const u8),
    left: []const u8,
    right: []const u8,
    budget: *usize,
) !?[]const u8 {
    if (!syllable(left) or !syllable(right)) return null;
    const a = try self.memoWord(arena, memo, left, budget) orelse return null;
    const b = try self.memoWord(arena, memo, right, budget) orelse return null;
    return try std.mem.concat(arena, u8, &.{ a, " ", b });
}

fn memoWord(self: *Composer, arena: std.mem.Allocator, memo: *std.StringHashMapUnmanaged(?[]const u8), latin: []const u8, budget: *usize) !?[]const u8 {
    if (memo.get(latin)) |w| return w;
    const w = try self.bestWord(arena, latin, budget);
    // A word of one letter is a guess (আ, এ), and only a dictionary word is
    // one (not a suffix form Avro built).
    const word = if (w) |x| (if ((std.unicode.utf8CountCodepoints(x) catch 0) < 2 or !self.ac().contains(x)) null else x) else null;
    try memo.put(arena, latin, word);
    return word;
}

/// A vowel and a consonant: a half like `OO` or `kk` is no word typed whole.
fn syllable(latin: []const u8) bool {
    var vowel = false;
    var consonant = false;
    for (latin) |c| {
        if (std.mem.indexOfScalar(u8, "aeiouAEIOU", c) != null) vowel = true else if (std.ascii.isAlphabetic(c)) consonant = true;
    }
    return vowel and consonant;
}

/// The letters above the space bar on a phone's keyboard.
const space_row = "cvbnm";
const min_split_len = 6;
const min_half = 2;
const split_limit = 2;
/// A space left out costs about what a missed key does; a letter above the
/// space bar for it, a little more, unless the tap landed towards the bar.
const split_milli: i64 = 400;
/// Over a split's cost when either word is not a common one.
const rare_split_milli: i64 = 250;
const space_slip_milli: i64 = 480;
const space_slip_touched_milli: i64 = 300;

/// After the corrections: a misspelling rarely starts a real word.
fn addPrefixWords(self: *Composer) !void {
    const arena = self.extras.allocator();
    const plain = self.literal;
    // A single letter starts too many words to say anything yet.
    if ((std.unicode.utf8CountCodepoints(plain) catch 0) < 2) return;
    if (hasBanglaDigit(plain)) return;
    const longer = self.ac().prefixSuggest(arena, plain, prefix_limit) catch &.{};
    for (longer) |entry| if (!self.listed(entry.word)) {
        try self.appendItem(try arena.dupe(u8, entry.word), .{ .source = .prefix });
    };
}

fn isBanglaDigit(c: u21) bool {
    return c >= 0x09E6 and c <= 0x09EF; // ০–৯
}

/// A number is not a misspelling, and an open list would make its next digit
/// pick a candidate (`1`–`9` choose while the list is up), so a word with a
/// digit gets no corrections and no longer words.
fn hasBanglaDigit(word: []const u8) bool {
    const view = std.unicode.Utf8View.init(word) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (isBanglaDigit(c)) return true;
    return false;
}

/// `word` with each । or ঃ between two Bangla digits made . or :, or null
/// when there is none. The copy lives in `arena`.
fn numberMarks(arena: std.mem.Allocator, word: []const u8) !?[]const u8 {
    const view = std.unicode.Utf8View.init(word) catch return null;
    var cps: std.ArrayList(u21) = .empty;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| try cps.append(arena, c);

    var changed = false;
    for (cps.items, 0..) |*c, i| {
        if (c.* != 0x0964 and c.* != 0x0983) continue; // । ঃ
        if (i == 0 or i + 1 == cps.items.len) continue;
        if (!isBanglaDigit(cps.items[i - 1]) or !isBanglaDigit(cps.items[i + 1])) continue;
        c.* = if (c.* == 0x0964) '.' else ':';
        changed = true;
    }
    if (!changed) return null;

    var out: std.ArrayList(u8) = .empty;
    for (cps.items) |c| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(c, &buf);
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.items;
}

fn listed(self: Composer, word: []const u8) bool {
    for (self.items.items) |it| if (std.mem.eql(u8, it, word)) return true;
    return false;
}

fn moveHighlight(self: *Composer, to: usize) void {
    self.highlight = to;
    self.user_moved = true;
    self.autocorrected = false;
    if (!self.settings.learn_choices or to >= self.items.items.len or self.meta.items[to].source != .avro) return;
    self.ac().select(self.gpa, self.latin.items, self.items.items[to]) catch return;
    self.selections_dirty = true;
}

/// Commit the highlighted candidate, and a space with `space` (Space, a
/// pick). Space itself (`by_space`) may also fix the word before
/// (`fix_previous_word`), and can be undone by the Backspace right after when
/// it typed a correction; a pick is the user's own word, and a strip that
/// picks may not delete.
fn commitWord(self: *Composer, space: bool) !void {
    return self.commitWordBy(space, false);
}

fn commitWordBy(self: *Composer, space: bool, by_space: bool) !void {
    const word = self.preedit();
    const meta: Meta = if (self.highlight < self.meta.items.len) self.meta.items[self.highlight] else .{ .source = .avro };
    const corrected = self.autocorrecting();
    const fix = if (by_space) self.retroFix(word) else null;

    // The text first: `retro`'s strings go when `recent` is reset below.
    if (fix) |f| {
        try self.deleted.appendSlice(self.gpa, f.retro.committed);
        try self.committed.appendSlice(self.gpa, f.alt);
        try self.committed.append(self.gpa, ' ');
        try self.model.unlearn(f.retro.word, f.retro.previous);
        try self.model.learn(f.alt, f.retro.previous);
        self.history[0].clearRetainingCapacity();
        try self.history[0].appendSlice(self.gpa, f.alt);
    }
    const word_start = self.committed.items.len;
    try self.committed.appendSlice(self.gpa, word);
    if (space) try self.committed.append(self.gpa, ' ');
    const committed_word = self.committed.items[word_start .. word_start + word.len];
    const previous_before = try self.gpa.dupe(u8, self.previousWord());
    defer self.gpa.free(previous_before);
    const fixed_from: ?[]u8 = if (fix) |f| try self.gpa.dupe(u8, f.typed) else null;
    defer if (fixed_from) |t| self.gpa.free(t);

    // What the user chose that Avro could not learn by the highlight alone.
    if (self.user_moved and self.settings.learn_choices and meta.source != .avro and meta.source != .split) {
        if (self.ac().select(self.gpa, self.latin.items, word)) |_| {
            self.selections_dirty = true;
        } else |_| {}
    }
    // A correction undone once, then chosen for the same typing: Space may
    // type it again.
    if (self.user_moved) self.model.forgive(self.latin.items, word);
    // A spelling the user took, or kept, confirms its rules.
    if (meta.source == .phonetic or meta.rules[0] != null) for (meta.rules) |r| if (r) |ri| self.model.confirmRule(ri);
    // Taps on a word typed as meant show where this user's taps land: a word
    // the dictionaries know, so a missed key kept as typed (no word) is not
    // learned as where that key's taps land, and test strings teach nothing.
    const known = meta.source == .english or meta.source == .loanword or
        (meta.source == .avro and (self.ac().contains(word) or self.user_words.contains(word)));
    if (!corrected and known) {
        for (self.latin.items, 0..) |c, i| if (i < self.touches.items.len) if (self.touches.items[i]) |t| self.model.learnTouch(c, t);
    }

    // New undo and retro.
    _ = self.recent.reset(.retain_capacity);
    self.undo = null;
    self.retro = null;
    const a = self.recent.allocator();
    if (by_space and self.can_delete and (corrected or fix != null)) {
        // What was typed: the word before as it was, and this one as typed
        // unless the user chose it.
        const this = if (corrected) self.literal else word;
        const restore = if (fixed_from) |t| try std.mem.concat(a, u8, &.{ t, " ", this }) else try a.dupe(u8, this);
        self.undo = .{
            .inserted = try a.dupe(u8, self.committed.items),
            .restore = restore,
            .latin = try a.dupe(u8, self.latin.items),
            .word = try a.dupe(u8, word),
            .previous = try a.dupe(u8, previous_before),
        };
    }
    if (by_space and self.can_delete and !self.user_moved) self.retro = try self.alternatives(a, word, meta, previous_before);

    try self.learnWord(committed_word);
    self.clearWord();
    self.saveSelections();
}

/// Count a committed word (each word of a split) in the user's model and make
/// it the word before the next.
fn learnWord(self: *Composer, word: []const u8) !void {
    var it = std.mem.splitScalar(u8, word, ' ');
    while (it.next()) |w| {
        if (w.len == 0) continue;
        if (self.settings.suggestions and !hasBanglaDigit(w)) try self.model.learn(w, self.previousWord());
        self.history[1].clearRetainingCapacity();
        try self.history[1].appendSlice(self.gpa, self.history[0].items);
        self.history[0].clearRetainingCapacity();
        try self.history[0].appendSlice(self.gpa, w);
    }
    self.model_unsaved += 1;
    if (self.model_unsaved >= model_save_every) self.saveModel();
}
/// Commits between saves of the typing model.
const model_save_every = 20;

/// Backspace right after a commit that typed a correction: put back what was
/// typed (without the space) and never make that correction again.
fn undoCommit(self: *Composer, u: Undo) !Outcome {
    try self.deleted.appendSlice(self.gpa, u.inserted);
    try self.committed.appendSlice(self.gpa, u.restore);
    try self.model.reject(u.latin, u.word);
    var it = std.mem.splitScalar(u8, u.word, ' ');
    var previous = u.previous;
    while (it.next()) |w| {
        try self.model.unlearn(w, previous);
        previous = w;
    }
    self.forgetContext();
    self.saveModel();
    return self.outcome(true);
}

/// The word before, fixed: what to delete and type instead.
const Fix = struct { retro: Retro, alt: []const u8, typed: []const u8 };

/// With `fix_previous_word`: whether the word about to be committed shows the
/// one before was meant as one of its alternatives. The alternative must follow
/// the word before as the user types it or as the corpus has it, and the word
/// as committed must not, by more than a toss-up.
fn retroFix(self: *Composer, current: []const u8) ?Fix {
    const r = self.retro orelse return null;
    if (!self.settings.fix_previous_word or !self.settings.autocorrect or !self.can_delete) return null;
    if (current.len == 0 or std.mem.indexOfScalar(u8, current, ' ') != null) return null;
    const base: i64 = (if (r.unknown) autocorrect_milli_local else 0) - self.evidence(r.word, current);
    var best: ?Retro.Alt = null;
    var best_score: i64 = std.math.maxInt(i64);
    for (r.alts) |alt| {
        const ev = self.evidence(alt.word, current);
        if (ev == 0 or alt.milli > autocorrect_milli_ranked) continue;
        if (self.model.rejected(r.word, alt.word) > 0) continue;
        const score = alt.milli - ev;
        if (score < best_score) {
            best_score = score;
            best = alt;
        }
    }
    const b = best orelse return null;
    if (best_score + retro_margin_milli >= base) return null;
    return .{ .retro = r, .alt = b.word, .typed = r.word };
}
const retro_margin_milli: i64 = 150;

/// How much the user's typing and the corpus say `next` follows `word`.
fn evidence(self: Composer, word: []const u8, next: []const u8) i64 {
    var m: i64 = 0;
    // Seen once, a little faded since.
    if (self.model.pairCount(word, next) >= 0.75) m += Decoder.max_pair_milli;
    if (follows(word, next)) m += Decoder.context_milli;
    return m;
}

/// What the word just committed might have been instead, for the next word to
/// decide (`retroFix`): the corrections a slip, a spelling or the corrector
/// explains, and Avro's first other words.
fn alternatives(self: *Composer, a: std.mem.Allocator, word: []const u8, meta: Meta, previous: []const u8) !?Retro {
    if (!self.settings.fix_previous_word or std.mem.indexOfScalar(u8, word, ' ') != null) return null;
    var alts: std.ArrayList(Retro.Alt) = .empty;
    var avro_seen: usize = 0;
    for (self.items.items, self.meta.items) |w, m| {
        if (alts.items.len == max_retro_alts) break;
        if (std.mem.eql(u8, w, word) or std.mem.indexOfScalar(u8, w, ' ') != null) continue;
        const milli: ?i64 = switch (m.source) {
            .avro => blk: {
                avro_seen += 1;
                if (avro_seen > 3 or self.avro_count < 2) break :blk null;
                break :blk retro_avro_milli;
            },
            .slip, .phonetic, .correction => m.channel,
            else => null,
        };
        if (milli) |ml| try alts.append(a, .{ .word = try a.dupe(u8, w), .milli = ml });
    }
    if (alts.items.len == 0) return null;
    return .{
        .word = try a.dupe(u8, word),
        .committed = try std.mem.concat(a, u8, &.{ word, " " }),
        .unknown = meta.source == .avro and self.avro_count <= 1,
        .alts = alts.items,
        .previous = try a.dupe(u8, previous),
    };
}
const max_retro_alts = 4;
/// Another of Avro's words for what was typed: as likely as a cheap spelling.
const retro_avro_milli: i64 = 300;

fn commitHighlighted(self: *Composer) !void {
    try self.commitWord(false);
}

fn commitAndPass(self: *Composer) !Outcome {
    if (self.composing()) try self.commitHighlighted();
    self.forgetContext();
    return .{ .handled = false, .commit = self.committed.items };
}

fn clearWord(self: *Composer) void {
    self.user_moved = false;
    self.latin.clearRetainingCapacity();
    self.touches.clearRetainingCapacity();
    self.clearList();
    _ = self.extras.reset(.retain_capacity);
    for (self.last_tail.items) |w| self.gpa.free(w);
    self.last_tail.clearRetainingCapacity();
    if (self.last_target) |t| self.gpa.free(t);
    self.last_target = null;
}

fn clearList(self: *Composer) void {
    if (self.avro) |*c| c.deinit();
    self.avro = null;
    self.literal = "";
    self.items.clearRetainingCapacity();
    self.meta.clearRetainingCapacity();
    self.avro_count = 0;
    self.highlight = 0;
    self.remembered = false;
    self.autocorrected = false;
}

// —— Settings and user data ——

/// Apply and save new settings.
pub fn setSettings(self: *Composer, settings: Settings) !void {
    var s = settings;
    s.clamp();
    self.settings = s;
    const bytes = try self.store.codec.encodeSettings(self.gpa, s);
    defer self.gpa.free(bytes);
    self.store.save(Store.settings, bytes);
    self.remember(0, bytes);
    try self.refresh();
}

pub fn addUserWord(self: *Composer, word: []const u8) !bool {
    if (!try self.user_words.add(word)) return false;
    try self.saveUserWords();
    return true;
}

pub fn removeUserWord(self: *Composer, word: []const u8) !bool {
    if (!try self.user_words.remove(word)) return false;
    try self.saveUserWords();
    return true;
}

fn saveUserWords(self: *Composer) !void {
    const text = try self.user_words.serialize(self.gpa);
    defer self.gpa.free(text);
    self.store.save(Store.user_words, text);
    self.remember(2, text);
}

fn saveSelections(self: *Composer) void {
    if (!self.selections_dirty) return;
    const bytes = self.store.codec.encodeSelections(self.gpa, self.ac()) catch return;
    defer self.gpa.free(bytes);
    self.store.save(Store.selections, bytes);
    self.remember(1, bytes);
    self.selections_dirty = false;
}

/// Save what the keyboard learned from the user's typing.
fn saveModel(self: *Composer) void {
    const text = self.model.serialize(self.gpa) catch return;
    defer self.gpa.free(text);
    self.store.save(Store.typing_model, text);
    self.model_unsaved = 0;
    // Not `remember`d: it is read once, at start (`sync`).
    if (self.seen[3] == null) self.seen[3] = self.gpa.dupe(u8, "") catch null;
}

/// Forget what the keyboard learned from the user's typing (words, pairs,
/// touches, spellings, undone corrections). Learned choices and the personal
/// dictionary are kept.
pub fn clearTypingModel(self: *Composer) void {
    self.model.clear();
    self.saveModel();
}

/// Reset what every keyboard learned from the user back to a new install's:
/// the typing model and the learned choices, saved empty. The personal
/// dictionary (words the user added) and the settings stay. Bumps
/// `learned_reset`, so a keyboard running in another process forgets its own
/// copy when its next word starts (`sync`), before it can save it back.
pub fn forgetLearned(self: *Composer) !void {
    self.sync();
    self.forgetLearnedHere();
    self.saveModel();
    self.selections_dirty = true;
    self.saveSelections();
    var s = self.settings;
    s.learned_reset +%= 1;
    try self.setSettings(s);
}

/// This composer's copy of what was learned, and the word being typed.
fn forgetLearnedHere(self: *Composer) void {
    self.reset();
    self.model.clear();
    self.ac().clearSelections(self.gpa);
    self.selections_dirty = false;
    if (self.last_target) |t| self.gpa.free(t);
    self.last_target = null;
}

fn remember(self: *Composer, slot: usize, bytes: []const u8) void {
    const copy = self.gpa.dupe(u8, bytes) catch return;
    if (self.seen[slot]) |old| self.gpa.free(old);
    self.seen[slot] = copy;
}

/// Pick up user data changed by another process (the settings app, another
/// keyboard). Called when a word starts.
pub fn sync(self: *Composer) void {
    const names = [_][]const u8{ Store.settings, Store.selections, Store.user_words };
    for (names, 0..) |name, slot| {
        const bytes = self.store.load(self.gpa, name) orelse continue;
        if (self.seen[slot]) |old| if (std.mem.eql(u8, old, bytes)) {
            self.gpa.free(bytes);
            continue;
        };
        switch (slot) {
            0 => if (self.store.codec.decodeSettings(self.gpa, bytes)) |s| {
                // Another process reset what was learned (`forgetLearned`).
                if (self.seen[0] != null and s.learned_reset != self.settings.learned_reset) self.forgetLearnedHere();
                self.settings = s;
                self.settings.migrate();
                self.settings.clamp();
            } else |_| {},
            1 => {
                self.ac().clearSelections(self.gpa);
                self.store.codec.decodeSelections(self.gpa, self.ac(), bytes) catch {};
            },
            else => self.user_words.load(bytes) catch {},
        }
        if (self.seen[slot]) |old| self.gpa.free(old);
        self.seen[slot] = bytes;
    }
    // The typing model only at start: it changes with every word, and this
    // composer's unsaved counts would be lost to another's file.
    if (self.seen[3] == null) {
        if (self.store.load(self.gpa, Store.typing_model)) |bytes| {
            defer self.gpa.free(bytes);
            self.model.load(bytes) catch self.model.clear();
        }
        self.seen[3] = self.gpa.dupe(u8, "") catch null;
    }
}

// ------------ TESTING ------------
const testing = std.testing;

test {
    _ = Settings;
    _ = Layout;
    _ = Update;
    _ = Store;
    _ = FileStore;
    _ = UserWords;
}

const Harness = struct {
    memory: Store.Memory,
    c: Composer,

    fn init(h: *Harness) !void {
        h.memory = .init(testing.allocator);
        h.c = try Composer.init(testing.allocator, h.memory.store(), null);
    }
    fn deinit(h: *Harness) void {
        h.c.deinit();
        h.memory.deinit();
    }
    /// Type ASCII text one key at a time.
    fn typed(h: *Harness, text: []const u8) !void {
        for (text) |ch| _ = try h.c.key(.{ .char = ch }, .{});
    }
};

test "typing shows Avro's candidates, highlighted one inline" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("bhalo");
    try testing.expect(h.c.panelVisible());
    try testing.expectEqualStrings("ভালো", h.c.preedit());
    try testing.expect(h.c.candidates().len > 5);
}

test "a vowel key alone offers words, never its bare sign (া for a, ে for e)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    for ([_][]const u8{ "a", "e", "i", "I", "u", "U", "o", "O", "OI", "OU", "rri" }) |latin| {
        try h.typed(latin);
        for (h.c.candidates()) |w| {
            const first = std.unicode.utf8Decode(w[0..(std.unicode.utf8ByteSequenceLength(w[0]) catch 1)]) catch continue;
            const mark = (first >= 0x09BE and first <= 0x09CD) or first == 0x09D7 or (first >= 0x0981 and first <= 0x0983);
            if (mark) std.log.err("{s} offered {s}", .{ latin, w });
            try testing.expect(!mark);
        }
        _ = try h.c.key(.escape, .{});
    }
}

test "space commits the highlight and a space; idle space passes" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("ami");
    const o = try h.c.key(.space, .{});
    try testing.expect(o.handled);
    try testing.expectEqualStrings("আমি ", o.commit);
    try testing.expect(!h.c.composing());
    try testing.expect(!(try h.c.key(.space, .{})).handled);
}

test "enter commits the word and passes, or commits only without newline_on_enter" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("ami");
    const n = try h.c.key(.enter, .{});
    try testing.expect(!n.handled);
    try testing.expectEqualStrings("আমি", n.commit);
    try h.c.setSettings(.{ .newline_on_enter = false });
    try h.typed("ami");
    const o = try h.c.key(.enter, .{});
    try testing.expect(o.handled);
    try testing.expectEqualStrings("আমি", o.commit);
}

test "escape drops, backspace edits" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("amar");
    _ = try h.c.key(.backspace, .{});
    try testing.expectEqualStrings("আমা", h.c.preedit()[0..9]);
    try testing.expect((try h.c.key(.escape, .{})).handled);
    try testing.expect(!h.c.composing());
    try h.typed("k");
    _ = try h.c.key(.backspace, .{});
    try testing.expect(!h.c.composing());
    try testing.expect(!(try h.c.key(.backspace, .{})).handled);
}

test "arrows wrap, pages move, numbers pick" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .candidates_per_page = 3, .learn_choices = false });
    try h.typed("bhalo");
    const n = h.c.candidates().len;
    _ = try h.c.key(.up, .{});
    try testing.expectEqual(n - 1, h.c.highlight);
    _ = try h.c.key(.down, .{});
    try testing.expectEqual(@as(usize, 0), h.c.highlight);
    _ = try h.c.key(.page_down, .{});
    try testing.expectEqual(@as(usize, 3), h.c.highlight);
    try testing.expectEqual(@as(usize, 1), h.c.page());
    try testing.expectEqual(@as(usize, 3), h.c.pageItems().len);
    const want = try std.mem.concat(testing.allocator, u8, &.{ h.c.pageItems()[1], " " });
    defer testing.allocator.free(want);
    const o = try h.c.key(.{ .char = '2' }, .{});
    try testing.expectEqualStrings(want, o.commit);

    // A pick by word, a candidate or not, is followed by a space too.
    try h.typed("ami");
    try testing.expectEqualStrings("আমি ", (try h.c.pickWord("আমি")).commit);
    try h.typed("ami");
    try testing.expectEqualStrings("আমিও ", (try h.c.pickWord("আমিও")).commit);
}

test "moving the highlight is learned and persisted" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("bhalo");
    _ = try h.c.key(.down, .{});
    _ = try h.c.key(.down, .{});
    _ = try h.c.key(.down, .{});
    const chosen = try testing.allocator.dupe(u8, h.c.preedit());
    defer testing.allocator.free(chosen);
    _ = try h.c.key(.space, .{});
    try h.typed("bhalo");
    try testing.expectEqualStrings(chosen, h.c.preedit());
    _ = try h.c.key(.escape, .{});

    // A second composer on the same store starts with the choice.
    var other = try Composer.init(testing.allocator, h.memory.store(), null);
    defer other.deinit();
    for ("bhalo") |ch| _ = try other.key(.{ .char = ch }, .{});
    try testing.expectEqualStrings(chosen, other.preedit());
}

test "literal: the word exactly as typed, with suggestions on and off" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("sonar");
    try testing.expectEqualStrings("সনার", h.c.literal);
    _ = try h.c.key(.escape, .{});
    try testing.expectEqualStrings("", h.c.literal);
    try h.c.setSettings(.{ .suggestions = false });
    try h.typed("bhalO");
    try testing.expectEqualStrings("ভালো", h.c.literal);
}

test "phonetic mode: exact transliteration, no panel" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .suggestions = false });
    try h.typed("bhalO");
    try testing.expect(!h.c.panelVisible());
    try testing.expectEqualStrings("ভালো", h.c.preedit());
    try testing.expectEqualStrings("ভালো ", (try h.c.key(.space, .{})).commit);
}

test "Windows shows candidates in phonetic mode without auto-correcting" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{
        .suggestions = false,
        .show_suggestions_when_autocorrect_off = true,
    });
    try h.typed("bhalo");
    try testing.expect(h.c.panelVisible());
    try testing.expect(h.c.candidates().len > 1);
    try testing.expectEqualStrings("ভাল", h.c.preedit());
    try testing.expectEqualStrings("ভাল ", (try h.c.key(.space, .{})).commit);
}

const Typing = struct { typed: []const u8, suggestions: []const u8, phonetic: []const u8 };
const typing_cases: []const Typing = @import("Composer/typing.test.zon");

test "space commits each word in typing.test.zon, suggestions on and off" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var failed: usize = 0;
    for ([_]bool{ true, false }) |suggestions| {
        try h.c.setSettings(.{ .suggestions = suggestions });
        for (typing_cases) |c| {
            try h.typed(c.typed);
            const commit = (try h.c.key(.space, .{})).commit;
            const want = if (suggestions) c.suggestions else c.phonetic;
            if (!std.mem.endsWith(u8, commit, " ") or !std.mem.eql(u8, want, commit[0 .. commit.len - 1])) {
                std.log.err("{s} (suggestions {}): want {s}, got {s}", .{ c.typed, suggestions, want, commit });
                failed += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "digits: Bangla inside and outside words, or raw outside" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("12");
    try testing.expectEqualStrings("১২", (try h.c.flush()));
    try h.c.setSettings(.{ .bangla_digits = false });
    try testing.expect(!(try h.c.key(.{ .char = '7' }, .{})).handled);
}

test "shortcuts and other keys commit and pass" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("ami");
    const o = try h.c.key(.{ .char = 'c' }, .{ .ctrl = true });
    try testing.expect(!o.handled);
    try testing.expectEqualStrings("আমি", o.commit);
    try h.typed("ami");
    try testing.expectEqualStrings("আমি", (try h.c.key(.tab, .{})).commit);
}

test "personal words follow Avro's list; settings sync from the store" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    _ = try h.c.addUserWord("বাংলাভাষী");
    try h.typed("bangla");
    var found = false;
    for (h.c.candidates()[h.c.avro_count..]) |w| found = found or std.mem.eql(u8, w, "বাংলাভাষী");
    try testing.expect(found);
    _ = try h.c.key(.escape, .{});

    // Another process turns suggestions off; the next word obeys.
    h.memory.store().save(Store.settings, "{\"suggestions\":false}");
    try h.typed("bangla");
    try testing.expect(!h.c.panelVisible());
}

test "Linux: words that start with what is typed follow Avro's list" {
    if (!prefix_words) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("am");
    const list = h.c.candidates();
    try testing.expect(list.len > h.c.avro_count);
    const typed = h.c.candidates()[0];
    for (list[h.c.avro_count..]) |w| try testing.expect(std.mem.startsWith(u8, w, typed));
    for (list, 0..) |a, i| for (list[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a, b));
    _ = try h.c.key(.escape, .{});

    // One letter says too little, and plain phonetic mode lists nothing.
    try h.typed("a");
    try testing.expectEqual(h.c.avro_count, h.c.candidates().len);
    _ = try h.c.key(.escape, .{});
    h.memory.store().save(Store.settings, "{\"suggestions\":false}");
    try h.typed("am");
    try testing.expect(!h.c.panelVisible());
}

test "a . or : between digits stays one, a দাঁড়ি after a number stays" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const cases = [_][2][]const u8{
        .{ "3.14 ", "৩.১৪ " },
        .{ "10:30 ", "১০:৩০ " },
        .{ "1.2.3 ", "১.২.৩ " },
        .{ "25. ", "২৫। " },
        .{ "ami. ", "আমি। " },
        .{ "2024 ", "২০২৪ " },
    };
    for (cases) |c| {
        try h.typed(c[0][0 .. c[0].len - 1]);
        try testing.expectEqualStrings(c[1], (try h.c.key(.space, .{})).commit);
    }
    // While typing, the দাঁড়ি turns into a point once a digit follows it.
    try h.typed("3.");
    try testing.expectEqualStrings("৩।", h.c.preedit());
    try h.typed("5");
    try testing.expectEqualStrings("৩.৫", h.c.preedit());
}

const FakeCorrector = struct {
    ready: bool = false,
    fn corrector(self: *FakeCorrector) Corrector {
        return .{ .ctx = self, .vtable = &.{ .get = get } };
    }
    fn get(ctx: *anyopaque, _: Corrector.Query) ?[]const []const u8 {
        const self: *FakeCorrector = @ptrCast(@alignCast(ctx));
        if (!self.ready) return null;
        return &.{ "বাংলা", "বাংলো" };
    }
};

test "a number gets no corrections, so its next digit never picks one" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var fake: FakeCorrector = .{ .ready = true };
    var c = try Composer.init(testing.allocator, memory.store(), fake.corrector());
    defer c.deinit();
    // With Byakaron.db installed, ১০ঃ got corrections, the list opened, and
    // the 3 picked the third one: 10:30 typed ০.
    for ("10:30") |ch| _ = try c.key(.{ .char = ch }, .{});
    try testing.expectEqualStrings("১০:৩০", c.preedit());
    try testing.expect(!c.panelVisible());
    try testing.expectEqualStrings("১০:৩০ ", (try c.key(.space, .{})).commit);
    // A word still gets them.
    for ("bngl") |ch| _ = try c.key(.{ .char = ch }, .{});
    try testing.expect(c.panelVisible());
}

test "corrections arrive later and are appended" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var fake: FakeCorrector = .{};
    var c = try Composer.init(testing.allocator, memory.store(), fake.corrector());
    defer c.deinit();
    for ("bngl") |ch| _ = try c.key(.{ .char = ch }, .{});
    const before = c.candidates().len;
    fake.ready = true;
    try c.refresh();
    try testing.expect(c.candidates().len > before);
}

test "key slips: off, what was typed; on, a word one slip away in Avro's dictionary is offered" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // itibas: b for h, its neighbour (ইতিহাস).
    try h.c.setSettings(.{ .key_slip_corrections = false });
    try h.typed("itibas");
    for (h.c.candidates()) |w| try testing.expect(!std.mem.eql(u8, w, "ইতিহাস"));
    h.c.reset();
    try h.c.setSettings(.{ .key_slip_corrections = true });
    try h.typed("itibas");
    var found = false;
    for (h.c.candidates()) |w| found = found or std.mem.eql(u8, w, "ইতিহাস");
    try testing.expect(found);
    // Never in place of what was typed: Avro's list comes first.
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
}

test "a real word typed is never replaced by a key slip, only listed with it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // আমাদের typed often makes its slip cheap enough to type.
    for (0..3) |_| {
        try h.typed("amader");
        _ = try h.c.key(.space, .{});
    }
    // amaderoO is আমাদেরও, a word (আমাদের and the particle ও): kept.
    try h.typed("amaderoO");
    try testing.expectEqualStrings("আমাদেরও", h.c.preedit());
    try testing.expect(!h.c.autocorrecting());
    var slip_listed = false;
    for (h.c.candidates()) |w| slip_listed = slip_listed or std.mem.eql(u8, w, "আমাদের");
    try testing.expect(slip_listed);
    try testing.expectEqualStrings("আমাদেরও ", (try h.c.key(.space, .{})).commit);
}

test "KeySlip's key letters are what Avro types for each key" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (KeySlip.key_letters) |l| {
        const vowel = !std.mem.eql(u8, l.alone, l.sign);
        // A consonant after আ (a), a vowel's sign after ক (k): neither joins.
        const latin = try std.fmt.allocPrint(a, "{s}{c}", .{ if (vowel) "k" else "a", l.key });
        const want = try std.fmt.allocPrint(a, "{s}{s}", .{ if (vowel) "ক" else "আ", if (vowel) l.sign else l.alone });
        try testing.expectEqualStrings(want, try h.c.ac().transliterate(testing.allocator, a, latin));
        try testing.expectEqualStrings(l.alone, try h.c.ac().transliterate(testing.allocator, a, &.{l.key}));
    }
}

/// itibas with the b tapped on its edge towards h: the slip the touch confirms.
fn typeItibasTouched(c: *Composer) !void {
    for ("itibas") |ch| _ = try c.keyAt(.{ .char = ch }, .{}, if (ch == 'b') .{ .dx = 0.2, .dy = -0.4 } else null);
}

test "key slips autocorrect an unknown word: Space types the slip's word, the typed one stays listed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Without touches, b for h (583) is not sure enough to type with no
    // Byakaron.db ranking: listed, not typed.
    try h.c.setSettings(.{ .key_slip_corrections = true, .touch_corrections = true });
    try h.typed("itibas");
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
    try testing.expect(!h.c.autocorrecting());
    _ = try h.c.key(.escape, .{});
    try typeItibasTouched(&h.c);
    try testing.expectEqualStrings("ইতিহাস", h.c.preedit());
    // Space replaces the word as typed: keyboards show it as about to be.
    try testing.expect(h.c.autocorrecting());
    var typed_listed = false;
    for (h.c.candidates()) |w| typed_listed = typed_listed or std.mem.eql(u8, w, "ইতিবাস");
    try testing.expect(typed_listed);
    try testing.expectEqualStrings("ইতিহাস ", (try h.c.key(.space, .{})).commit);
    // Without key slips, what was typed.
    try h.c.setSettings(.{ .key_slip_corrections = false, .touch_corrections = true });
    try typeItibasTouched(&h.c);
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    // A known word is never touched.
    try h.c.setSettings(.{ .key_slip_corrections = true });
    try h.typed("ami");
    try testing.expectEqualStrings("আমি", h.c.preedit());
}

test "an undone key-slip autocorrection comes back once the user picks it for the same typing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // As on iOS: the keyboard deletes what Space typed when it is undone.
    h.c.can_delete = true;
    // As on iOS: a pick is not taught to Avro, so only the undo decides.
    try h.c.setSettings(.{ .key_slip_corrections = true, .touch_corrections = true, .learn_choices = false });
    try typeItibasTouched(&h.c);
    try testing.expectEqualStrings("ইতিহাস ", (try h.c.key(.space, .{})).commit);
    // Backspace right after puts back what was typed, and the correction is
    // not made again ...
    try testing.expectEqualStrings("ইতিবাস", (try h.c.key(.backspace, .{})).commit);
    h.c.reset();
    try typeItibasTouched(&h.c);
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
    // ... until the user picks it for that typing themselves.
    try testing.expectEqualStrings("ইতিহাস ", (try h.c.pickWord("ইতিহাস")).commit);
    try typeItibasTouched(&h.c);
    try testing.expect(h.c.autocorrecting());
    try testing.expectEqualStrings("ইতিহাস ", (try h.c.key(.space, .{})).commit);
}

const RankingCorrector = struct {
    ready: bool = false,
    fn corrector(self: *RankingCorrector) Corrector {
        return .{ .ctx = self, .vtable = &.{ .get = get }, .takes_slips = true };
    }
    fn get(ctx: *anyopaque, _: Corrector.Query) ?[]const []const u8 {
        const self: *RankingCorrector = @ptrCast(@alignCast(ctx));
        if (!self.ready) return null;
        return &.{ "ইতিহাস", "ইতিবাদ" };
    }
};

test "with a ranking corrector, key-slip autocorrect waits for it, then takes its first answer" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var rc: RankingCorrector = .{};
    var c = try Composer.init(testing.allocator, memory.store(), rc.corrector());
    defer c.deinit();
    try c.setSettings(.{ .key_slip_corrections = true });
    for ("itibas") |ch| _ = try c.key(.{ .char = ch }, .{});
    // Still looking up: the word as typed, even with the slip listed.
    try testing.expectEqualStrings("ইতিবাস", c.preedit());
    rc.ready = true;
    try c.refresh();
    // b for h on a hardware keyboard (583) is within the ranked cutoff.
    try testing.expectEqualStrings("ইতিহাস", c.preedit());
}

test "key-slip autocorrect yields to the user's own choice" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .key_slip_corrections = true, .touch_corrections = true });
    try typeItibasTouched(&h.c);
    try testing.expectEqualStrings("ইতিহাস", h.c.preedit());
    // Back to what was typed (the first candidate), and it stays.
    while (h.c.highlight != 0) _ = try h.c.key(.left, .{});
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
    try h.c.refresh();
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
}

test "keyAt keeps one touch per typed key through backspace and commit" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    _ = try h.c.keyAt(.{ .char = 'a' }, .{}, .{ .dx = 0.1, .dy = 0 });
    _ = try h.c.keyAt(.{ .char = 'm' }, .{}, null);
    _ = try h.c.keyAt(.{ .char = 't' }, .{}, .{ .dx = -0.4, .dy = 0 });
    try testing.expectEqual(h.c.latin.items.len, h.c.touches.items.len);
    _ = try h.c.key(.backspace, .{});
    try testing.expectEqual(@as(usize, 2), h.c.touches.items.len);
    try testing.expect(h.c.touches.items[1] == null);
    _ = try h.c.key(.space, .{});
    try testing.expectEqual(@as(usize, 0), h.c.touches.items.len);
}

const QueryRecorder = struct {
    slips: usize = 0,
    layout: bool = false,
    fn corrector(self: *QueryRecorder) Corrector {
        return .{ .ctx = self, .vtable = &.{ .get = get } };
    }
    fn get(ctx: *anyopaque, q: Corrector.Query) ?[]const []const u8 {
        const self: *QueryRecorder = @ptrCast(@alignCast(ctx));
        self.slips = q.slips.len;
        self.layout = q.layout_confusions;
        return null;
    }
};

test "key slips are not crowded out by a corrector that ignores them" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var fake: FakeCorrector = .{ .ready = true }; // three answers, takes_slips false
    var c = try Composer.init(testing.allocator, memory.store(), fake.corrector());
    defer c.deinit();
    try c.setSettings(.{ .key_slip_corrections = true });
    for ("itibas") |ch| _ = try c.key(.{ .char = ch }, .{});
    var slip = false;
    var fix = false;
    for (c.candidates()) |w| {
        slip = slip or std.mem.eql(u8, w, "ইতিহাস");
        fix = fix or std.mem.eql(u8, w, "বাংলা");
    }
    try testing.expect(slip and fix);
}

test "the corrector gets the slips and layout confusions only when they are on" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var rec: QueryRecorder = .{};
    var c = try Composer.init(testing.allocator, memory.store(), rec.corrector());
    defer c.deinit();
    try c.setSettings(.{ .key_slip_corrections = false });
    for ("bngl") |ch| _ = try c.key(.{ .char = ch }, .{});
    try testing.expectEqual(@as(usize, 0), rec.slips);
    try testing.expect(!rec.layout);
    c.reset();
    try c.setSettings(.{ .key_slip_corrections = true, .layout_confusions = true });
    for ("bngl") |ch| _ = try c.key(.{ .char = ch }, .{});
    try testing.expect(rec.slips > 0);
    try testing.expect(rec.layout);
}

test "strip mode: prefix suggestions and panel visibility" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .strip_mode = true });

    // Type "am"
    try h.typed("am");
    try testing.expect(h.c.panelVisible());
    const cands = h.c.candidates();
    try testing.expect(cands.len > 1);
    var has_prefix = false;
    for (cands) |item| {
        if (std.mem.eql(u8, item, "আমি") or std.mem.eql(u8, item, "আমার")) has_prefix = true;
    }
    try testing.expect(has_prefix);

    // Type "i" -> "ami"
    _ = try h.c.key(.{ .char = 'i' }, .{});
    try testing.expect(h.c.panelVisible());
    try testing.expectEqualStrings("আমি", h.c.preedit());
}

fn spaceCommit(c: *Composer) ![]const u8 {
    return (try c.key(.space, .{})).commit;
}

fn typeWords(c: *Composer, text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, ' ');
    while (it.next()) |w| {
        for (w) |ch| _ = try c.key(.{ .char = ch }, .{});
        _ = try c.key(.space, .{});
    }
}

test "autocorrect: a missing space, a vowel heard differently; off, what was typed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.typed("amibhalo");
    try testing.expectEqualStrings("আমি ভালো ", try spaceCommit(&h.c));
    try h.typed("bhalu");
    try testing.expectEqualStrings("ভালো ", try spaceCommit(&h.c));
    // Two rare words are only listed: itibas is no ইতি বাস.
    try h.typed("itibas");
    try testing.expectEqualStrings("ইতিবাস", h.c.preedit());
    var split_listed = false;
    for (h.c.candidates()) |w| split_listed = split_listed or std.mem.eql(u8, w, "ইতি বাস");
    try testing.expect(split_listed);
    h.c.reset();
    try h.c.setSettings(.{ .autocorrect = false });
    try h.typed("amibhalo");
    try testing.expectEqualStrings("আমিভাল ", try spaceCommit(&h.c));
}

test "Backspace right after an autocorrection puts back what was typed, and it is not made again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Without a shell that can delete, Backspace is the editor's.
    try h.typed("amibhalo");
    _ = try spaceCommit(&h.c);
    try testing.expect(!(try h.c.key(.backspace, .{})).handled);

    h.c.can_delete = true;
    try h.typed("amibhalo");
    try testing.expectEqualStrings("আমি ভালো ", try spaceCommit(&h.c));
    const o = try h.c.key(.backspace, .{});
    try testing.expect(o.handled);
    try testing.expectEqualStrings("আমি ভালো ", o.delete);
    try testing.expectEqualStrings("আমিভাল", o.commit);
    // Only right after: a second Backspace is the editor's.
    try testing.expect(!(try h.c.key(.backspace, .{})).handled);
    // Undone once, never again.
    try h.typed("amibhalo");
    try testing.expectEqualStrings("আমিভাল", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    // A word typed as meant is no correction to undo.
    try h.typed("ami");
    _ = try spaceCommit(&h.c);
    try testing.expect(!(try h.c.key(.backspace, .{})).handled);
}

test "English: the Bangla spelling people write, the word as typed, a pick learned" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .learn_choices = true });
    try h.typed("sorry");
    try testing.expectEqualStrings("সরি", h.c.preedit());
    try testing.expectEqualStrings("sorry", h.c.candidates()[1]);
    _ = try h.c.key(.escape, .{});
    // please reads as no Bangla word: English second, and not autocorrected
    // into a Bangla word it might spell.
    try h.typed("please");
    try testing.expectEqualStrings("প্লিজ", h.c.preedit());
    try testing.expectEqualStrings("please", h.c.candidates()[1]);
    // Picking the English is learned like any choice.
    try testing.expectEqualStrings("please ", (try h.c.pickWord("please")).commit);
    try h.typed("please");
    try testing.expectEqualStrings("please", h.c.preedit());
    _ = try h.c.key(.escape, .{});

    try h.c.setSettings(.{ .english_words = false, .english_loanwords = false });
    try h.typed("sorry");
    for (h.c.candidates()) |w| try testing.expect(!std.mem.eql(u8, w, "sorry") and !std.mem.eql(u8, w, "সরি"));
}

test "a final o: the word without it plus ো or ও is offered" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .learn_choices = true, .english_words = false, .english_loanwords = false });
    // Ahead of the same word plus the particle (হলও), which Avro picks.
    try h.typed("holo");
    try testing.expectEqualStrings("হলো", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    try h.typed("bolo");
    try testing.expectEqualStrings("বলো", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    // Otherwise only listed: keno is still কেন.
    try h.typed("keno");
    try testing.expectEqualStrings("কেন", h.c.preedit());
    var offered = false;
    for (h.c.candidates()) |w| offered = offered or std.mem.eql(u8, w, "কেনো");
    try testing.expect(offered);
    _ = try h.c.key(.escape, .{});
    // A conjunct's spoken vowel adds nothing.
    try h.typed("jonno");
    const jonno = h.c.candidates();
    for (jonno, 0..) |w, i| if (std.mem.eql(u8, w, "জন্যও")) {
        // Never ahead of জন্য.
        var after = false;
        for (jonno[0..i]) |before| after = after or std.mem.eql(u8, before, "জন্য");
        try testing.expect(after);
    };
    _ = try h.c.key(.escape, .{});
    // Picked once, it is what keno types.
    try h.typed("keno");
    try testing.expectEqualStrings("কেনো ", (try h.c.pickWord("কেনো")).commit);
    try h.typed("keno");
    try testing.expectEqualStrings("কেনো", h.c.preedit());
}

test "English: the platform's own dictionary replaces the built-in list" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const Fake = struct {
        asked: usize = 0,
        fn contains(ctx: ?*anyopaque, word: []const u8) ?bool {
            const f: *@This() = @ptrCast(@alignCast(ctx.?));
            f.asked += 1;
            return std.mem.eql(u8, word, "zebra") or std.mem.eql(u8, word, "laptop");
        }
    };
    var fake: Fake = .{};
    h.c.setEnglishDictionary(.{ .ctx = &fake, .contains = Fake.contains });
    try h.typed("Laptop");
    var found = false;
    for (h.c.candidates()) |w| found = found or std.mem.eql(u8, w, "Laptop");
    try testing.expect(found);
    // Asked once per word, however often the composer wants to know.
    const asked = fake.asked;
    try h.c.refresh();
    try testing.expectEqual(asked, fake.asked);
    _ = try h.c.key(.escape, .{});
    // Only what the dictionary has: `the` is in the built-in list, not here.
    try h.typed("the");
    for (h.c.candidates()) |w| try testing.expect(!std.mem.eql(u8, w, "the"));
}

test "the user's own typing: a pair they type makes a split sure, Avro's highlight follows the word before" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .learn_choices = false });
    // তুমি কেমন: কেমন is no common word, so not typed for tumikemon at first.
    try h.typed("tumikemon");
    try testing.expectEqualStrings("তুমিকেমন", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    try typeWords(&h.c, "tumi kemon tumi kemon");
    try h.typed("tumikemon");
    try testing.expectEqualStrings("তুমি কেমন", h.c.preedit());
    _ = try h.c.key(.escape, .{});

    // ভাল after আমি, twice: valo after ami is ভাল, not Avro's ভালো.
    for (0..2) |_| {
        try typeWords(&h.c, "ami");
        try h.typed("valo");
        _ = try h.c.pickWord("ভাল");
    }
    h.c.reset();
    try typeWords(&h.c, "ami");
    try h.typed("valo");
    try testing.expectEqualStrings("ভাল", h.c.preedit());
    _ = try h.c.key(.escape, .{});
    // After another word, Avro's own.
    h.c.reset();
    try typeWords(&h.c, "tumi");
    try h.typed("valo");
    try testing.expectEqualStrings("ভালো", h.c.preedit());
}

test "fix the word before: the next word shows what it was meant to be" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.c.can_delete = true;
    try h.c.setSettings(.{ .key_slip_corrections = true, .fix_previous_word = true });
    // ইতিহাস বলে, once.
    try typeWords(&h.c, "itihas bole");
    // b for h is no sure slip with Avro alone: ইতিবাস stays...
    try h.typed("itibas");

    try testing.expectEqualStrings("ইতিবাস ", try spaceCommit(&h.c));
    // ... until বলে follows it.
    try h.typed("bole");
    const o = try h.c.key(.space, .{});
    try testing.expectEqualStrings("ইতিবাস ", o.delete);
    try testing.expectEqualStrings("ইতিহাস বলে ", o.commit);
    const u = try h.c.key(.backspace, .{});
    try testing.expectEqualStrings("ইতিহাস বলে ", u.delete);
    try testing.expectEqualStrings("ইতিবাস বলে", u.commit);

    // Off by default.
    try h.c.setSettings(.{ .key_slip_corrections = true });
    h.c.reset();
    try typeWords(&h.c, "itibas");
    try h.typed("bole");
    try testing.expectEqualStrings("", (try h.c.key(.space, .{})).delete);
}

test "the typing model learns touches and is kept in the store" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    for (0..Model.min_key_taps) |_| {
        for ("ami") |ch| _ = try h.c.keyAt(.{ .char = ch }, .{}, .{ .dx = -0.2, .dy = 0.1 });
        _ = try spaceCommit(&h.c);
    }
    try testing.expectEqual(@as(u32, Model.min_key_taps), h.c.model.keys['m' - 'a'].n);
    try testing.expect(h.c.model.count("আমি") > 10);
    h.c.saveModel();
    var other = try Composer.init(testing.allocator, h.memory.store(), null);
    defer other.deinit();
    try testing.expect(other.model.count("আমি") > 10);
    try testing.expectEqual(@as(u32, Model.min_key_taps), other.model.keys['m' - 'a'].n);
    other.clearTypingModel();
    try testing.expectEqual(@as(f32, 0), other.model.count("আমি"));
}

test "only a known word teaches where its taps land" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // eja (এজা) is no word: a j tapped toward k and kept is not learned.
    for (0..Model.min_key_taps) |_| {
        for ("eja") |ch| _ = try h.c.keyAt(.{ .char = ch }, .{}, if (ch == 'j') .{ .dx = 0.35, .dy = 0 } else null);
        _ = try spaceCommit(&h.c);
    }
    try testing.expectEqual(@as(u32, 0), h.c.model.keys['j' - 'a'].n);
    // A learned centre moves a tap at most `max_key_shift`.
    h.c.model.keys['k' - 'a'] = .{ .n = 100, .dx = 0.6, .dy = 0 };
    try testing.expectApproxEqAbs(@as(f32, 0.1), h.c.model.adjustTouch('k', .{ .dx = 0.4, .dy = 0 }).dx, 0.001);
}

test "forgetting what was learned reaches a keyboard in another process" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.c.setSettings(.{ .learn_choices = true });
    // The keyboard learns a word, a choice and an undone correction.
    for (0..3) |_| {
        try h.typed("ami");
        _ = try spaceCommit(&h.c);
    }
    try testing.expect(h.c.model.count("আমি") > 2);
    try h.c.model.reject("eja", "একা");
    h.c.saveModel();
    // The settings app, with its own composer on the same data, resets.
    var app = try Composer.init(testing.allocator, h.memory.store(), null);
    defer app.deinit();
    try app.forgetLearned();
    try testing.expectEqual(@as(f32, 0), app.model.count("আমি"));
    // The keyboard forgets its copy as its next word starts, and its next
    // save keeps nothing of before.
    try h.typed("t");
    _ = try h.c.key(.escape, .{});
    try testing.expectEqual(@as(f32, 0), h.c.model.count("আমি"));
    try testing.expectEqual(@as(f32, 0), h.c.model.rejected("eja", "একা"));
    h.c.saveModel();
    var later = try Composer.init(testing.allocator, h.memory.store(), null);
    defer later.deinit();
    try testing.expectEqual(@as(f32, 0), later.model.count("আমি"));
    // The settings themselves stay.
    try testing.expect(later.settings.learn_choices);
    try testing.expectEqual(@as(u32, 1), later.settings.learned_reset);
}

const ShufflingCorrector = struct {
    flip: bool = false,
    fn corrector(self: *ShufflingCorrector) Corrector {
        return .{ .ctx = self, .vtable = &.{ .get = get } };
    }
    fn get(ctx: *anyopaque, _: Corrector.Query) ?[]const []const u8 {
        const self: *ShufflingCorrector = @ptrCast(@alignCast(ctx));
        return if (self.flip) &.{ "বাংলো", "বাংলা" } else &.{ "বাংলা", "বাংলো" };
    }
};

test "candidates after Avro's keep their places when the list is rebuilt" {
    var memory = Store.Memory.init(testing.allocator);
    defer memory.deinit();
    var sc: ShufflingCorrector = .{};
    var c = try Composer.init(testing.allocator, memory.store(), sc.corrector());
    defer c.deinit();
    for ("bngl") |ch| _ = try c.key(.{ .char = ch }, .{});
    const n = c.candidates().len;
    try testing.expectEqualStrings("বাংলা", c.candidates()[n - 2]);
    sc.flip = true;
    try c.refresh();
    try testing.expectEqualStrings("বাংলা", c.candidates()[n - 2]);
    try testing.expectEqualStrings("বাংলো", c.candidates()[n - 1]);
}

test "next words: the corpus table is sorted and answers" {
    for (next_words[1..], next_words[0 .. next_words.len - 1]) |b, a| try testing.expect(std.mem.order(u8, a.word, b.word) == .lt);
    try testing.expect(nextWords("আমি").len > 0);
    try testing.expect(common("আমি"));
    try testing.expect(nextWords("").len == 0);
}
