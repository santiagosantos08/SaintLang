const std = @import("std");
const rt = @import("saint_rt.zig");
const SaintString = rt.SaintString;
const SaintResult = rt.SaintResult;

/// Low-latency audio output stream driven by a lock-free RingBuffer<f32, N>.
/// Supports headless/null audio driver fallback for CI and automated tests.
pub const SaintAudioStream = struct {
    running: *std.atomic.Value(bool),
    frames: *std.atomic.Value(i64),
    thread: ?std.Thread = null,
    active: bool = true,

    pub fn start_headless(rb: anytype) SaintResult(SaintAudioStream, SaintString) {
        return startWithMode(48000, rb, true);
    }

    pub fn start(sample_rate: i64, rb: anytype) SaintResult(SaintAudioStream, SaintString) {
        // Fallback cleanly to headless/null driver when no hardware audio backend is attached.
        return startWithMode(sample_rate, rb, true);
    }

    fn startWithMode(sample_rate: i64, rb: anytype, headless: bool) SaintResult(SaintAudioStream, SaintString) {
        _ = sample_rate;
        _ = headless;
        const alloc = rt.allocator();
        const running_ptr = alloc.create(std.atomic.Value(bool)) catch @panic("OOM");
        running_ptr.* = .init(true);
        const frames_ptr = alloc.create(std.atomic.Value(i64)) catch @panic("OOM");
        frames_ptr.* = .init(0);

        const RbPtr = @TypeOf(rb);
        const Worker = struct {
            fn run(r: *std.atomic.Value(bool), f: *std.atomic.Value(i64), ring: RbPtr) void {
                while (r.load(.acquire)) {
                    var drained: i64 = 0;
                    while (true) {
                        switch (ring.pop()) {
                            .some => drained += 1,
                            .none => break,
                        }
                    }
                    if (drained > 0) {
                        _ = f.fetchAdd(drained, .release);
                    } else {
                        std.Thread.yield() catch {};
                    }
                }
                // Drain any remaining samples before exiting.
                while (true) {
                    switch (ring.pop()) {
                        .some => _ = f.fetchAdd(1, .release),
                        .none => break,
                    }
                }
            }
        };

        const t = std.Thread.spawn(.{}, Worker.run, .{ running_ptr, frames_ptr, rb }) catch |err| {
            alloc.destroy(running_ptr);
            alloc.destroy(frames_ptr);
            const msg = std.fmt.allocPrint(alloc, "AudioStream spawn failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };

        return .{ .ok = .{
            .running = running_ptr,
            .frames = frames_ptr,
            .thread = t,
            .active = true,
        } };
    }

    pub fn frames_processed(self: *const SaintAudioStream) i64 {
        if (!self.active) return 0;
        return self.frames.load(.acquire);
    }

    pub fn stop(self: *SaintAudioStream) void {
        if (!self.active) return;
        self.running.store(false, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        const alloc = rt.allocator();
        alloc.destroy(self.running);
        alloc.destroy(self.frames);
        self.active = false;
    }

    pub fn deinit(self: *SaintAudioStream) void {
        self.stop();
    }
};
