const std = @import("std");
const zx = @import("zx");
const spell = @import("../../spell.zig");
const schema = @import("schema.zig");

const max_words = 512;
const max_slips = 128;
const Spell = @import("spell");

pub fn POST(route: zx.Route) !void {
    const req = zx.util.zxon.parse(schema.Request, route.arena, route.request.text() orelse "", .{}) catch {
        route.response.setStatus(.bad_request);
        return route.response.text("expected a zxon schema.Request");
    };
    if (req.words.len > max_words) {
        route.response.setStatus(.payload_too_large);
        return route.response.text("too many words");
    }

    if (req.slips.len > max_slips) {
        route.response.setStatus(.payload_too_large);
        return route.response.text("too many slips");
    }
    // The keyboard's one word with its key slips (src/Composer.zig).
    const results = if (req.slips.len > 0 and req.words.len == 1) blk: {
        const slips = try route.arena.alloc(Spell.Slip, req.slips.len);
        for (req.slips, slips) |s, *d| d.* = .{ .word = s.word, .milli = s.milli };
        const ranked = spell.suggestSlips(route.arena, req.words[0], slips, 8) catch |err| switch (err) {
            error.NoSpellDb => {
                route.response.setStatus(.service_unavailable);
                return route.response.text("spell database not loaded");
            },
            else => return err,
        };
        const one = try route.arena.alloc(Spell.TokenResult, 1);
        one[0] = .{ .token = req.words[0], .known = false, .suggestions = ranked };
        break :blk one;
    } else spell.checkWords(route.arena, req.words) catch |err| switch (err) {
        error.NoSpellDb => {
            route.response.setStatus(.service_unavailable);
            return route.response.text("spell database not loaded");
        },
        else => return err,
    };
    const out = try route.arena.alloc(schema.TokenResult, results.len);
    for (results, out) |r, *o| {
        const suggestions = try route.arena.alloc(schema.Suggestion, r.suggestions.len);
        for (r.suggestions, suggestions) |s, *d| d.* = .{ .word = s.word, .frequency = s.frequency, .distance = s.distance, .score = s.score };
        o.* = .{ .token = r.token, .known = r.known, .suggestions = suggestions };
    }

    var w: std.Io.Writer.Allocating = .init(route.arena);
    try zx.util.zxon.serialize(schema.Response{ .results = out }, &w.writer, .{});
    route.response.headers.set("content-type", schema.content_type);
    route.response.text(w.written());
}

pub fn GET(route: zx.Route) !void {
    route.response.text("POST a zxon schema.Request");
}

pub const options: zx.Route.Options = .{
    .rendering = .request,
};
