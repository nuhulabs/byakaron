/*
 * libbyakaron - C FFI header
 *
 * Transliteration + spell-check engine exports for non-Zig callers (e.g. the
 * macOS Swift app / input method). Implemented in src/ffi/ffi.zig.
 *
 * Memory: every string returned by byakaron_transliterate / byakaron_spell_* is
 * heap-allocated and NUL-terminated; the caller owns it and must release it
 * with byakaron_string_free. A NULL return means failure (unknown mode, missing
 * DB, or OOM).
 */
#ifndef BYAKARON_H
#define BYAKARON_H

#include <stddef.h> /* size_t */

#ifdef __cplusplus
extern "C" {
#endif

/* Transliteration modes (keep in sync with src/ffi/ffi.zig). */
#define BYAKARON_MODE_AVRO 0 /* Latin -> Bangla (Avro Phonetic) */
#define BYAKARON_MODE_ORVA 1 /* Bangla -> Latin (reverse) */

/*
 * Transliterate a NUL-terminated UTF-8 string using the given mode.
 * Returns a newly allocated NUL-terminated UTF-8 string (free with
 * byakaron_string_free), or NULL on failure.
 */
char *byakaron_transliterate(int mode, const char *text);

/* Free a string returned by byakaron_transliterate / byakaron_spell_*. NULL is ignored. */
void byakaron_string_free(char *ptr);

/*
 * Persistent engine handle.
 *
 * byakaron_transliterate() rebuilds its internal matching trie on every call.
 * For repeated use (e.g. an input method firing on each keystroke), create one
 * engine and reuse it: build once, transliterate many times, destroy at the end.
 */
typedef struct ByakaronEngine ByakaronEngine;

/* Create a reusable engine for the given mode, or NULL on failure. */
ByakaronEngine *byakaron_engine_create(int mode);

/*
 * Transliterate with a pre-built engine. Returns a newly allocated
 * NUL-terminated string (free with byakaron_string_free), or NULL.
 */
char *byakaron_engine_transliterate(ByakaronEngine *engine, const char *text);

/* Destroy an engine from byakaron_engine_create. NULL is ignored. */
void byakaron_engine_destroy(ByakaronEngine *engine);

/*
 * Persistent Bangla spell-check engine backed by Byakaron.db (SymSpell + confusions).
 */
typedef struct ByakaronSpell ByakaronSpell;

/* Open Byakaron.db at db_path. Returns NULL on failure. */
ByakaronSpell *byakaron_spell_create(const char *db_path);

/* Destroy a spell engine from byakaron_spell_create. NULL is ignored. */
void byakaron_spell_destroy(ByakaronSpell *spell);

/*
 * Check text. Returns a newly allocated JSON array of
 * { "token", "known", "suggestions":[{"word","frequency","distance","score"}, ...] }
 * (free with byakaron_string_free), or NULL on failure.
 */
char *byakaron_spell_check(ByakaronSpell *spell, const char *text);

/*
 * Ranked suggestions for a single (presumed misspelled) word.
 * Returns a newly allocated JSON string array (free with byakaron_string_free),
 * or NULL on failure.
 */
char *byakaron_spell_suggest(ByakaronSpell *spell, const char *word, int limit);

/*
 * Like byakaron_spell_suggest, but ranks with trigram/bigram context:
 *   prev2 prev1 [word] next
 * Pass empty strings for unused neighbors.
 */
char *byakaron_spell_suggest_ctx(
    ByakaronSpell *spell,
    const char *word,
    const char *prev2,
    const char *prev1,
    const char *next,
    int limit
);

/*
 * Populates out_ptrs with up to max_out ranked suggestion C-strings.
 * Caller must free each returned string with byakaron_string_free.
 * Returns the count of suggestions written.
 */
size_t byakaron_spell_suggest_list(
    ByakaronSpell *spell,
    const char *word,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Context-aware list variant of suggest: ranks with trigram/bigram context
 *   prev2 prev1 [word] next
 * Pass "" for unused neighbors. Fills out_ptrs (free each with
 * byakaron_string_free). Returns count written.
 */
size_t byakaron_spell_suggest_ctx_list(
    ByakaronSpell *spell,
    const char *word,
    const char *prev2,
    const char *prev1,
    const char *next,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Prefix completions from Byakaron.db dictionary. JSON string array.
 */
char *byakaron_spell_prefix(ByakaronSpell *spell, const char *prefix, int limit);

size_t byakaron_spell_prefix_list(
    ByakaronSpell *spell,
    const char *prefix,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Next-word predictions from Byakaron.db bigrams. JSON string array.
 */
char *byakaron_spell_next_word(ByakaronSpell *spell, const char *previous_word, int limit);

size_t byakaron_spell_next_word_list(
    ByakaronSpell *spell,
    const char *previous_word,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Trigram next-word predictions from Byakaron.db trigrams. JSON string array.
 */
char *byakaron_spell_trigram_next_word(
    ByakaronSpell *spell,
    const char *w1,
    const char *w2,
    int limit
);

size_t byakaron_spell_trigram_next_word_list(
    ByakaronSpell *spell,
    const char *w1,
    const char *w2,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Tokenize Bangla text into nukta-normalized words. JSON string array.
 * No handle needed.
 */
char *byakaron_tokenize_words(const char *text);

size_t byakaron_tokenize_list(
    const char *text,
    char **out_ptrs,
    size_t max_out
);

/*
 * 1 if the word is in the lexicon, 0 if unknown, -1 on error.
 */
int byakaron_spell_is_correct(ByakaronSpell *spell, const char *word);

/*
 * Proofreading a text, for the apps' spell check screens (src/Spell/Proofread.zig).
 * Offsets are UTF-16 code units. `accepted` (may be NULL) is the words taken as
 * correct, one per line: the personal dictionary's and the ignored ones,
 * compared in canonical form. Results are JSON (free with byakaron_string_free),
 * NULL on failure.
 *
 * byakaron_spell_issues: [{"start":16,"end":19,"word":"আমর","suggestions":["আমার",...]},...]
 * byakaron_spell_fix:    the word at start..end replaced (if it is still a
 *                        misspelled word there): {"text":...,"fixed":1,"issues":[...]}
 * byakaron_spell_fix_all: every misspelled word that has a suggestion replaced by
 *                        its first one: {"text":...,"fixed":2,"issues":[...]}
 */
char *byakaron_spell_issues(ByakaronSpell *spell, const char *text, const char *accepted);
char *byakaron_spell_fix(ByakaronSpell *spell, const char *text, const char *accepted,
                         size_t start, size_t end, const char *replacement);
char *byakaron_spell_fix_all(ByakaronSpell *spell, const char *text, const char *accepted);

/* Words in `text` (any script; a hyphen or ZWJ/ZWNJ inside a word keeps it one). */
size_t byakaron_count_words(const char *text);
/* Characters (code points) in `text`. */
size_t byakaron_count_characters(const char *text);

/*
 * In-memory Bangla autocomplete (embedded Avro lexicon, no DB).
 */
typedef struct ByakaronAutoComplete ByakaronAutoComplete;

/* Create the embedded Mem autocomplete engine, or NULL on failure. */
ByakaronAutoComplete *byakaron_ac_create(void);

/* Destroy an engine from byakaron_ac_create. NULL is ignored. */
void byakaron_ac_destroy(ByakaronAutoComplete *ac);

/*
 * Prefix completions for a Bangla prefix. Returns a newly allocated JSON
 * string array (free with byakaron_string_free), or NULL on failure.
 */
char *byakaron_ac_prefix(ByakaronAutoComplete *ac, const char *prefix, int limit);

/*
 * 1 if word is in the lexicon, 0 otherwise, -1 on error.
 */
int byakaron_ac_contains(ByakaronAutoComplete *ac, const char *word);

/*
 * List variant of byakaron_ac_prefix. Fills out_ptrs (free each with
 * byakaron_string_free). Returns count written.
 */
size_t byakaron_ac_prefix_list(
    ByakaronAutoComplete *ac,
    const char *prefix,
    int limit,
    char **out_ptrs,
    size_t max_out
);

/*
 * Avro suggestions: OmicronLab Avro's while-typing candidate list for the
 * composed Latin buffer (e.g. "bhalo"), in Avro's order: autocorrect, dictionary
 * words by closeness to the plain transliteration, suffix forms, then the plain
 * transliteration; punctuation around the word is kept on every candidate.
 *
 * Returns JSON {"candidates":["..."],"selected":N} where N is the candidate to
 * highlight (the one last chosen for this input, else 0). Free with
 * byakaron_string_free. NULL on failure.
 */
char *byakaron_ac_suggest(ByakaronAutoComplete *ac, const char *latin);

/*
 * List variant of byakaron_ac_suggest. Fills out_ptrs (free each with
 * byakaron_string_free), sets *selected (if non-NULL) to the index to
 * highlight, and returns the count written.
 */
size_t byakaron_ac_suggest_list(
    ByakaronAutoComplete *ac,
    const char *latin,
    char **out_ptrs,
    size_t max_out,
    int *selected
);

/*
 * Remember candidate (exactly as returned) as the user's choice for latin, so
 * it is highlighted next time. Call when the highlighted candidate changes, as
 * Avro does. Returns 0, or -1 on failure.
 */
int byakaron_ac_select(ByakaronAutoComplete *ac, const char *latin, const char *candidate);

/*
 * Learned choices as a JSON object {"<latin>":"<bangla>"} to persist (free with
 * byakaron_string_free), or NULL on failure. Restore with
 * byakaron_ac_import_selections.
 */
char *byakaron_ac_export_selections(ByakaronAutoComplete *ac);
int byakaron_ac_import_selections(ByakaronAutoComplete *ac, const char *json);

/*
 * Composer: the whole keyboard behind one handle, identical on every platform
 * (OmicronLab Avro behaviour; see src/Composer.zig). A keyboard maps OS key
 * events to byakaron_composer_key, applies the result (insert `commit`, and let
 * the application have the key too when `handled` is 0) and draws
 * byakaron_composer_state. The composer is not thread-safe: use it from one
 * thread.
 */
typedef struct ByakaronComposer ByakaronComposer;

enum {
    BYAKARON_KEY_CHAR = 0,  /* printable ASCII in `ch` */
    BYAKARON_KEY_SPACE = 1,
    BYAKARON_KEY_ENTER = 2,
    BYAKARON_KEY_TAB = 3,
    BYAKARON_KEY_BACKSPACE = 4,
    BYAKARON_KEY_ESCAPE = 5,
    BYAKARON_KEY_UP = 6,
    BYAKARON_KEY_DOWN = 7,
    BYAKARON_KEY_LEFT = 8,
    BYAKARON_KEY_RIGHT = 9,
    BYAKARON_KEY_PAGE_UP = 10,
    BYAKARON_KEY_PAGE_DOWN = 11,
    BYAKARON_KEY_OTHER = 12 /* Home, Delete, function keys, ... */
};

enum {
    BYAKARON_MOD_SHIFT = 1,
    BYAKARON_MOD_CTRL = 2,
    BYAKARON_MOD_ALT = 4,
    BYAKARON_MOD_META = 8 /* Cmd / Super / Win */
};

typedef struct {
    int handled;        /* 1: key consumed; 0: pass it on (after inserting commit) */
    const char *commit; /* text to insert, "" if none; valid until the next call */
} ByakaronKeyResult;

typedef struct {
    int composing;                  /* a word is being typed */
    const char *preedit;            /* inline text: the highlighted candidate */
    int panel_visible;              /* show the candidate panel */
    int vertical;                   /* candidate_orientation setting */
    const char *const *candidates;  /* the current page */
    size_t candidate_count;
    size_t highlight;               /* index within the page */
    size_t page;
    size_t page_count;
    const char *latin;              /* the Latin being composed, "" when idle */
    const char *literal;            /* the word exactly as typed (plain Avro), "" when idle */
    int autocorrected;              /* 1: the highlight is an autocorrection of literal (Space replaces it) */
} ByakaronComposerState;

typedef void (*ByakaronUpdateFn)(void *userdata);

/*
 * Create a composer keeping settings, learned choices and personal words in
 * data_dir (created on first save). With spell_db (may be NULL), spelling
 * corrections are looked up on a worker thread and on_update(userdata) is
 * called from that thread when they arrive: then call
 * byakaron_composer_refresh on the composer's thread and redraw.
 */
/*
 * Next-word predictions without a database (embedded from the Wikipedia
 * corpus): up to max_out words that most often follow `previous`, most likely
 * first, into out. The strings are static: do not free them. Returns how many.
 */
size_t byakaron_next_words(const char *previous, const char **out, size_t max_out);

ByakaronComposer *byakaron_composer_create(const char *data_dir, const char *spell_db,
                                           ByakaronUpdateFn on_update, void *userdata);
void byakaron_composer_destroy(ByakaronComposer *composer);

ByakaronKeyResult byakaron_composer_key(ByakaronComposer *composer, int kind,
                                        unsigned int ch, unsigned int modifiers);
/*
 * byakaron_composer_key from a touch keyboard: dx and dy are where the tap
 * landed on its key, as an offset from the key's centre in key widths and key
 * heights (right and down positive; 0.5 is the edge). With the
 * "touch_corrections" setting on, key-slip corrections are priced by it.
 */
ByakaronKeyResult byakaron_composer_key_at(ByakaronComposer *composer, int kind,
                                           unsigned int ch, unsigned int modifiers,
                                           float dx, float dy);
/* Choose the index-th candidate of the current page (a click) and commit it. */
ByakaronKeyResult byakaron_composer_pick(ByakaronComposer *composer, size_t index);
/* Choose a candidate word directly (from the panel or an external strip) and commit it. */
ByakaronKeyResult byakaron_composer_pick_word(ByakaronComposer *composer, const char *word);
/*
 * Text to delete right before the cursor, before inserting `commit`, for the
 * last key or pick result: an autocorrection undone by Backspace, or the word
 * before fixed ("fix_previous_word"). "" for none. Only ever set after
 * byakaron_composer_set_can_delete(composer, 1). Valid until the next call.
 */
const char *byakaron_composer_last_delete(ByakaronComposer *composer);
/*
 * The keyboard can delete text right before the cursor (and applies
 * byakaron_composer_last_delete): Backspace right after an autocorrection then
 * puts back what was typed. Off by default.
 */
void byakaron_composer_set_can_delete(ByakaronComposer *composer, int can);
/*
 * Whether `word` (`len` bytes of lowercase ASCII letters, not NUL-terminated)
 * is an English word: 1 for yes, 0 for no, -1 when the dictionary cannot tell
 * yet (still loading): the built-in list answers then.
 */
typedef int (*ByakaronEnglishContains)(void *userdata, const char *word, size_t len);
/*
 * Use the platform's own English dictionary (UITextChecker, NSSpellChecker, the
 * Android keyboard's) to tell English typed as English ("english_words", and no
 * autocorrection for it). Called on the thread driving the composer, during
 * its calls. NULL `contains`: the built-in list of common English words.
 */
void byakaron_composer_set_english_dictionary(ByakaronComposer *composer, ByakaronEnglishContains contains, void *userdata);
/* Commit the word being typed (focus out); returns the text, valid until the next call. */
const char *byakaron_composer_flush(ByakaronComposer *composer);
/* Drop the word being typed. */
void byakaron_composer_reset(ByakaronComposer *composer);
/*
 * Forget what the keyboards learned from the user's typing (the typing model
 * and learned choices; settings and the personal dictionary stay), for a
 * settings screen's reset button. A keyboard running in another process on
 * the same data directory forgets its copy as its next word starts.
 * Returns 0, or -1 on failure.
 */
int byakaron_composer_forget_learned(ByakaronComposer *composer);
/* Rebuild the candidates after on_update. */
void byakaron_composer_refresh(ByakaronComposer *composer);
/* What to draw; pointers valid until the next call on the composer. */
void byakaron_composer_state(ByakaronComposer *composer, ByakaronComposerState *out);

/*
 * Shared settings as JSON: {"suggestions","spelling_corrections",
 * "layout_confusions","key_slip_corrections","touch_corrections",
 * "autocorrect","fix_previous_word","english_words","english_loanwords",
 * "learn_choices","bangla_digits","newline_on_enter",
 * "candidate_orientation":"horizontal"|"vertical","candidates_per_page":3..9}.
 * get: free with byakaron_string_free. set: missing fields take defaults;
 * returns 0, or -1 on invalid JSON. Saved to data_dir and picked up by every
 * composer on that directory at its next word.
 */
char *byakaron_settings_get(ByakaronComposer *composer);
int byakaron_settings_set(ByakaronComposer *composer, const char *json);

/*
 * One setting by its key (a ByakaronSettingsField's `key`), as a number: 0 or 1
 * for a toggle, the option's index for a choice, else the number. get returns
 * 0 and sets *value, or -1 for an unknown key. set clamps to the field's range,
 * saves, and returns 0, or -1 for an unknown key.
 */
int byakaron_setting_get(ByakaronComposer *composer, const char *key, int *value);
int byakaron_setting_set(ByakaronComposer *composer, const char *key, int value);

/* Personal dictionary: get = JSON array (free it); add/remove return 1, 0 or -1. */
char *byakaron_userdict_get(ByakaronComposer *composer);
int byakaron_userdict_add(ByakaronComposer *composer, const char *word);
int byakaron_userdict_remove(ByakaronComposer *composer, const char *word);
/*
 * The personal dictionary without JSON: count re-reads it (another process may
 * have changed it) and returns how many words; word returns the index-th,
 * byte-sorted (NULL past the end). Strings stay valid until the next call on
 * the composer other than byakaron_userdict_word.
 */
size_t byakaron_userdict_count(ByakaronComposer *composer);
const char *byakaron_userdict_word(ByakaronComposer *composer, size_t index);

/*
 * The settings manifest (src/Composer/Settings.zig): the sections and fields
 * every settings screen shows, in order, with their text in `lang` ("bn",
 * "bn_BD.UTF-8", ...; English when there is no locale for it). Draw a field
 * only when `platforms` has your BYAKARON_PLATFORM_* bit, and read and write
 * it with byakaron_setting_get / byakaron_setting_set. Every string is static.
 */
enum {
    BYAKARON_PLATFORM_MACOS = 1,
    BYAKARON_PLATFORM_IOS = 2,
    BYAKARON_PLATFORM_LINUX = 4,
    BYAKARON_PLATFORM_WINDOWS = 8,
    BYAKARON_PLATFORM_ANDROID = 16,
    BYAKARON_PLATFORM_WEB = 32
};

enum {
    BYAKARON_CONTROL_TOGGLE = 0, /* on/off: 0 or 1 */
    BYAKARON_CONTROL_CHOICE = 1, /* one of options: its index */
    BYAKARON_CONTROL_NUMBER = 2  /* min..max */
};

typedef struct {
    const char *id;    /* "typing", "candidates" */
    const char *title;
    const char *hint;  /* a footer under the section, or NULL */
} ByakaronSettingsSection;

typedef struct {
    const char *key;   /* for byakaron_setting_get/set, and the JSON field */
    size_t section;    /* index of its ByakaronSettingsSection */
    int control;       /* BYAKARON_CONTROL_* */
    const char *title;
    const char *hint;  /* one short line under the title, or NULL */
    int min, max;
    size_t option_count;
    const char *const *option_values; /* as stored in the JSON */
    const char *const *option_labels;
    unsigned int platforms;           /* BYAKARON_PLATFORM_* bits */
} ByakaronSettingsField;

size_t byakaron_settings_section_count(void);
/* 0, or -1 past the end. */
int byakaron_settings_section_info(size_t index, const char *lang, ByakaronSettingsSection *out);
size_t byakaron_settings_field_count(void);
/* 0, or -1 past the end. */
int byakaron_settings_field_info(size_t index, const char *lang, ByakaronSettingsField *out);

/*
 * The Avro Phonetic key map (src/Composer/Layout.zig) every Layout tab shows:
 * sections in order, each with its entries. Every string is static.
 */
typedef struct {
    const char *bangla; /* "ক", "আ / কা" */
    const char *keys;   /* "k", or several: "ph, f" */
} ByakaronLayoutEntry;

size_t byakaron_layout_section_count(void);
/* The title and number of entries (either may be NULL). 0, or -1 past the end. */
int byakaron_layout_section_info(size_t index, const char **title, size_t *entry_count);
/* 0, or -1 past the end. */
int byakaron_layout_entry(size_t section, size_t index, ByakaronLayoutEntry *out);

/*
 * Updates (macOS, Windows, Linux; src/Update.zig).
 *
 * The app fetches byakaron_update_feed_url() (GitHub's release list: send a
 * User-Agent), and byakaron_update_pick says which release to install for
 * the channel in the `update_channel` setting (byakaron_setting_get). The app
 * downloads `url`, checks it against `sha256`, and installs it.
 *
 * A channel takes its own releases and those of every steadier channel, and
 * never one older than the installed version.
 */
enum {
    BYAKARON_CHANNEL_PRODUCTION = 0,
    BYAKARON_CHANNEL_BETA = 1,
    BYAKARON_CHANNEL_ALPHA = 2,
    BYAKARON_CHANNEL_INTERNAL = 3
};

typedef struct ByakaronRelease {
    char *tag;                  /* "v27.1.0-beta.2" */
    char *version;              /* "27.1.0-beta.2" */
    char *url;                  /* the asset's download URL */
    char *sha256;               /* lowercase hex, or NULL: check SHA256SUMS */
    char *page;                 /* the release's page */
    unsigned long long size;    /* bytes */
    int channel;                /* BYAKARON_CHANNEL_* of the release */
} ByakaronRelease;

/* The version this library was built as: "27.0.0", "27.0.0-beta.3", or a
 * local build's "27.0.0-dev". Static. */
const char *byakaron_version(void);

/* This build's BYAKARON_CHANNEL_*, or -1 for a local build (not a release:
 * it does not check for updates by itself). */
int byakaron_update_build_channel(void);

/* The feed to fetch: $BYAKARON_UPDATE_FEED when set, else
 * https://api.github.com/repos/nuhulabs/Byakaron-Assets/releases. Static. */
const char *byakaron_update_feed_url(void);

/* The release `current_version` (NULL: this build's) should update to on
 * `channel`, one that has a file named `asset` ("Byakaron.dmg",
 * "Byakaron-Setup.exe", "byakaron_amd64.deb"). 1 with `out` filled (free
 * with byakaron_update_free), 0 when there is nothing newer, -1 when the
 * feed (e.g. a rate-limit error) or the version is not understood. */
int byakaron_update_pick(const char *feed_json, const char *current_version, int channel,
                         const char *asset, ByakaronRelease *out);

/* Free and clear what byakaron_update_pick filled in. NULL is ignored. */
void byakaron_update_free(ByakaronRelease *release);

#ifdef __cplusplus
}
#endif

#endif /* BYAKARON_H */
