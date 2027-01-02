const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;

pub const os = idf.heap.os;
pub const panic = idf.esp_panic.panic;

// std's stack-tracing machinery needs a full `Io` implementation (std.Io.Threaded:
// futex, getrandom) and readable ELF/DWARF debug info, neither of which ESP targets
// provide. `imports/panic.zig` exposes the overrides std looks for on the root
// module, so enabling tracing here compiles instead of pulling in Threaded.
pub const debug = idf.esp_panic.debug;
pub const std_options_debug_io = idf.esp_panic.std_options_debug_io;

pub const std_options: std.Options = .{
    .allow_stack_tracing = true,
};

comptime {
    // Issue #88: the bindings patch turned `esp_https_ota_config_t.partition` into
    // an opaque alias, losing the nested struct. Verify what C actually lays out.
    var cfg = std.mem.zeroes(sys.esp_https_ota_config_t);
    if (@sizeOf(@TypeOf(cfg.partition)) != 12) {
        @compileError("nested partition struct is not 12 bytes");
    }
    cfg.partition.staging = null;
    cfg.partition.final = null;
    cfg.partition.finalize_with_copy = true;
    if (!cfg.partition.finalize_with_copy) @compileError("partition fields are not addressable");

    // Anonymous unions must stay unions (esp_bt_uuid_t.uuid).
    var uuid = std.mem.zeroes(sys.esp_bt_uuid_t);
    if (@sizeOf(@TypeOf(uuid.uuid)) != 16) @compileError("esp_bt_uuid_t.uuid is not 16 bytes");
    uuid.uuid.uuid16 = 0x1234;
    if (uuid.uuid.uuid16 != 0x1234) @compileError("uuid16 is not addressable");
}

export fn app_main() callconv(.c) void {
    var cfg = std.mem.zeroes(sys.esp_https_ota_config_t);
    cfg.partition.finalize_with_copy = false;
    if (sys.esp_https_ota(&cfg) != sys.ESP_OK) {}

    // With tracing enabled the capture machinery compiles; unwinding is a no-op
    // on ESP, so the trace is always empty. Use `@errorReturnTrace()` or the
    // ESP-IDF backtrace printed by `esp_system_abort()` instead.
    var addr_buf: [32]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{}, &addr_buf);
    if (trace.return_addresses.len != 0) unreachable;
}
