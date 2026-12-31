// translate-c demotes i2c_master_bus_config_t to opaque: the anonymous
// bitfield `flags` struct has no Zig equivalent.  Mirror the IDF layout
// (driver/i2c_master.h) with a bit-packed flags struct.  The clk_source
// union collapses to i2c_clock_source_t — every member is an int-sized enum.
pub const i2c_master_bus_config_flags = bitpack struct(u32) {
    enable_internal_pullup: u1 = 0,
    allow_pd: u1 = 0,
    _padding: u30 = 0,
};

pub const i2c_master_bus_config_t = extern struct {
    i2c_port: i2c_port_num_t,
    sda_io_num: gpio_num_t,
    scl_io_num: gpio_num_t,
    clk_source: i2c_clock_source_t,
    glitch_ignore_cnt: u8,
    intr_priority: c_int,
    trans_queue_depth: usize,
    flags: i2c_master_bus_config_flags,
};
