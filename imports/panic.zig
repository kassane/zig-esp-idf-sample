const std = @import("std");
const sys = @import("sys");
const hw_support = @import("hw_support");

const builtin = @import("builtin");

pub const panic = std.debug.FullPanic(panicFn);

/// Overrides for std's debug hooks (see `std.debug.SelfInfo`). ESP targets cannot
/// read their own ELF debug info or unwind their frames, so `SelfInfo` is `void`.
/// Paired with `std_options_debug_io` below, this lets a root module set
/// `std_options.allow_stack_tracing = true` without pulling in `std.Io.Threaded`
/// (which needs futex/getrandom). Traces capture nothing; rely on
/// `@errorReturnTrace()` or ESP-IDF's own backtrace.
pub const debug = struct {
    pub const SelfInfo = void;
};

/// std.debug's own `Io` instance defaults to `Io.Threaded.global_single_threaded`.
/// `std.Io.failing` simulates a system with no I/O: `std.debug.print` silently
/// discards output. Use ESP-IDF logging (`idf.log`) instead.
pub const std_options_debug_io = std.Io.failing;

/// panic handler for esp-idf
fn panicFn(msg: []const u8, first_trace_addr: ?usize) noreturn {
    // Safety-check panics will provide first_trace_addr to the code that triggered them,
    // whereas @panic("msg") is inlined to this function, so we can use @returnAddress()
    const trace_addr: u32 = first_trace_addr orelse @returnAddress();
    const addr: u32 = hw_support.cpu.pcToAddr(trace_addr - 3);

    var buf: [200:0]u8 = undefined;

    var writer = std.Io.Writer.fixed(&buf);
    const terminal: std.Io.Terminal = .{
        .writer = &writer,
        .mode = .escape_codes,
        .style = .{},
    };

    message: {
        terminal.writer.print(
            "core {d} PC 0x{x} panic: {s}",
            .{ hw_support.cpu.getCoreId(), addr, msg },
        ) catch break :message;

        if (@errorReturnTrace()) |et| if (et.index > 0) {
            terminal.writer.print("\n\nError trace: ", .{}) catch break :message;
            writeErrorReturnTrace(terminal, et) catch break :message;
        };
    }

    writer.writeByte(0) catch {}; // Ensure null-terminated

    // This will print out the string, stack trace, and then restart the chip
    sys.esp_system_abort(&buf);
    unreachable;
}

/// Print error, error-return-trace, stack trace of this call, then restart.
///
/// If an uncaught error bubbles-up to `app_main` (or a different task)
/// then you should pass it to this function.
///
/// This will print the error name, error trace (in `debug` mode)
/// and then call `esp_system_abort()`, which prints the stack trace
/// to show where this was called from.
pub fn printErrorAbort(err: anyerror) noreturn {
    var buf: [200:0]u8 = undefined;

    var writer = std.Io.Writer.fixed(&buf);
    const terminal: std.Io.Terminal = .{
        .writer = &writer,
        .mode = .escape_codes,
        .style = .{},
    };

    message: {
        terminal.writer.print("error: {t}", .{err}) catch break :message;
        if (@errorReturnTrace()) |et| if (et.index > 0) {
            terminal.writer.writeByte('\n') catch break :message;
            writeErrorReturnTrace(terminal, et) catch break :message;
        };
    }

    writer.writeByte(0) catch {}; // Ensure null-terminated

    // This will print out the string, stack trace, and then restart the chip
    sys.esp_system_abort(&buf);
    unreachable;
}

/// Print a stack trace obtained with e.g. `@errorReturnTrace()`
///
/// Output looks like: "0x42012cc3 0x42012b75\n"
///
/// `idf.py monitor` will automatically decode this into file:line of source code
/// and show it in the terminal.
pub fn writeErrorReturnTrace(
    terminal: std.Io.Terminal,
    et: *std.lang.StackTrace,
) std.Io.Writer.Error!void {
    if (!builtin.have_error_return_tracing) return;

    const len = @min(et.instruction_addresses.len, et.index);
    const skipped = et.index - len;
    const instruction_addresses = et.instruction_addresses[0..len];
    try writeStackTraceAddrs(
        terminal,
        instruction_addresses,
        @fromBackingInt(@intCast(skipped)),
    );
}

// Based on code from `std.debug.writeTrace`
// Output looks like: "0x42012cc3 0x42012b75"
// An additional line is printed if (skipped > 0)
fn writeStackTraceAddrs(
    t: std.Io.Terminal,
    addresses: []const usize,
    skipped: std.debug.SkippedAddresses,
) std.Io.Writer.Error!void {
    // try t.writer.print("\n\nError trace ({} entries): ", .{addresses.len});
    for (addresses) |addr| {
        try t.writer.print("0x{x} ", .{hw_support.cpu.pcToAddr(addr - 3)});
    }

    switch (skipped) {
        .none => {},
        .unknown => {
            t.setColor(.bold) catch {};
            try t.writer.writeAll("\n(additional stack frames may have been skipped...)");
            t.setColor(.reset) catch {};
        },
        else => |n| {
            t.setColor(.bold) catch {};
            try t.writer.print("\n({d} additional stack frames skipped due to buffer size limitations...)", .{n});
            t.setColor(.reset) catch {};
        },
    }
}
