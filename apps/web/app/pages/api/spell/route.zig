const std = @import("std");
const zx = @import("zx");
const spell = @import("../../spell.zig");
const schema = @import("schema.zig");

const max_words = 512;
const max_slips = 128;
const Spell = @import("spell");

pub fn POST(ctx: zx.RouteContext) !void {
    const req = zx.util.zxon.parse(schema.Request, ctx.arena, ctx.request.text() orelse "", .{}) catch {
        ctx.response.setStatus(.bad_request);
        return ctx.response.text("expected a zxon schema.Request");
    };
    if (req.words.len > max_words) {
        ctx.response.setStatus(.payload_too_large);
        return ctx.response.text("too many words");
    }

    if (req.slips.len > max_slips) {
        ctx.response.setStatus(.payload_too_large);
        return ctx.response.text("too many slips");
    }
    // The keyboard's one word with its key slips (src/Composer.zig).
    const results = if (req.slips.len > 0 and req.words.len == 1) blk: {
        const slips = try ctx.arena.alloc(Spell.Slip, req.slips.len);
        for (req.slips, slips) |s, *d| d.* = .{ .word = s.word, .milli = s.milli };
        const ranked = spell.suggestSlips(ctx.arena, req.words[0], slips, 8) catch |err| switch (err) {
            error.NoSpellDb => {
                ctx.response.setStatus(.service_unavailable);
                return ctx.response.text("spell database not loaded");
            },
            else => return err,
        };
        const one = try ctx.arena.alloc(Spell.TokenResult, 1);
        one[0] = .{ .token = req.words[0], .known = false, .suggestions = ranked };
        break :blk one;
    } else spell.checkWords(ctx.arena, req.words) catch |err| switch (err) {
        error.NoSpellDb => {
            ctx.response.setStatus(.service_unavailable);
            return ctx.response.text("spell database not loaded");
        },
        else => return err,
    };
    const out = try ctx.arena.alloc(schema.TokenResult, results.len);
    for (results, out) |r, *o| {
        const suggestions = try ctx.arena.alloc(schema.Suggestion, r.suggestions.len);
        for (r.suggestions, suggestions) |s, *d| d.* = .{ .word = s.word, .frequency = s.frequency, .distance = s.distance, .score = s.score };
        o.* = .{ .token = r.token, .known = r.known, .suggestions = suggestions };
    }

    var w: std.Io.Writer.Allocating = .init(ctx.arena);
    try zx.util.zxon.serialize(schema.Response{ .results = out }, &w.writer, .{});
    ctx.response.headers.set("content-type", schema.content_type);
    ctx.response.text(w.written());
}

pub fn GET(ctx: zx.RouteContext) !void {
    ctx.response.text("POST a zxon schema.Request");
}

pub const options: zx.RouteOptions = .{
    .rendering = .request,
};
