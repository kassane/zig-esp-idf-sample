# ============================================================================
# Zig Bindings Patcher
# Removes and replaces problematic structs/functions from ESP-IDF bindings
# ============================================================================

message(STATUS "Patching Zig bindings: ${TARGET_FILE}")

# ============================================================================
# Read file content
# ============================================================================
file(READ "${TARGET_FILE}" FILE_CONTENT)

# ============================================================================
# Determine WiFi support based on target
# ============================================================================
if(IDF_TARGET MATCHES "^esp32(p4|h21|h2|h4)$")
    set(WIFI_SUPPORTED FALSE)
else()
    set(WIFI_SUPPORTED TRUE)
endif()

# ============================================================================
# Component status (passed from zig-config.cmake)
# ============================================================================
if(NOT DEFINED HAS_LED_STRIP)
    set(HAS_LED_STRIP 0)
endif()
if(NOT DEFINED HAS_ESP_DSP)
    set(HAS_ESP_DSP 0)
endif()

# message(STATUS "Component detection:")
# message(STATUS "  HAS_LED_STRIP: ${HAS_LED_STRIP}")
# message(STATUS "  HAS_ESP_DSP: ${HAS_ESP_DSP}")

# ============================================================================
# Remove problematic definitions
# ============================================================================

# WiFi patches (only for WiFi-enabled targets)
if(WIFI_SUPPORTED)
    string(REGEX REPLACE "pub const wifi_sta_config_t[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const wifi_ap_config_t[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const wifi_config_t = opaque \\{[^}]*\\};" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const g_wifi_osi_funcs = @compileError\\(\"[^\"]*\"\\)[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    # Ensure wifi_bss_max_idle_config_t exists (added in IDF v5.5+, missing on older versions)
    string(FIND "${FILE_CONTENT}" "wifi_bss_max_idle_config_t" _BSS_MAX_IDLE_POS)
    if(_BSS_MAX_IDLE_POS EQUAL -1)
        string(APPEND FILE_CONTENT "\npub const wifi_bss_max_idle_config_t = extern struct { period: u16 = 0, protected_keep_alive: bool = false };")
    endif()
endif()

# Remove portTICK_PERIOD_MS (will be replaced with custom version)
string(REGEX REPLACE "pub const portTICK_PERIOD_MS[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")

# Remove uart_config_t (will be replaced with custom version)
string(REGEX REPLACE "pub const uart_config_t = opaque[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")

# Remove i2c_master_bus_config_t (bitfield flags demotes it to opaque;
# replaced with a bit-packed mirror)
string(REGEX REPLACE "pub const i2c_master_bus_config_t = opaque \\{[^}]*\\};" "" FILE_CONTENT "${FILE_CONTENT}")

# ============================================================================
# Handle bitfield-related opaque types and unions
# ============================================================================
# translate-c demotes structs/unions that contain bitfields, emitting private
# `struct_unnamed_N`/`union_unnamed_N` aliases marked opaque.  Their C payload
# is a u32, so alias them to u32 instead of deleting the definition: every
# reference (struct fields, __helpers.zeroes calls) keeps resolving.  Genuine
# anonymous unions (e.g. esp_bt_uuid_t) are left alone.  Whole structs that got
# demoted because of such a field are replaced by hand-written patches below.
string(REGEX REPLACE "const (struct|union)_unnamed_([0-9]+) = opaque \\{\\};" "const \\1_unnamed_\\2 = u32;" FILE_CONTENT "${FILE_CONTENT}")

# ============================================================================
# Fix peripheral register structs (lp_*, gpio_dev_t, i2c_dev_t, etc.)
# ============================================================================
# 1. Aggressively remove ALL gpio_dev_t and lp_* declarations (including opaque and aliases)
string(REGEX REPLACE "pub const (struct_)?gpio_dev_t = [^;]+;" "" FILE_CONTENT "${FILE_CONTENT}")
string(REGEX REPLACE "pub const (struct_)?lp_[a-z0-9_]*_dev_t = [^;]+;" "" FILE_CONTENT "${FILE_CONTENT}")
string(REGEX REPLACE "pub const (struct_)?i2c_dev_t = [^;]+;" "" FILE_CONTENT "${FILE_CONTENT}")
# 2. Also remove any remaining aliases that point to struct_ versions
string(REGEX REPLACE "pub const (lp_[a-z0-9_]+_dev_t|gpio_dev_t|i2c_dev_t) = struct_[^;]+;" "" FILE_CONTENT "${FILE_CONTENT}")
# 3. Append clean definitions with correct sizes
string(APPEND FILE_CONTENT "
pub const lp_io_dev_t        = extern struct { reserved: [1024]u8 };
pub const lp_clkrst_dev_t    = extern struct { reserved: [1024]u8 };
pub const lp_i2c_dev_t       = extern struct { reserved: [0x184]u8 };
pub const lp_timer_dev_t     = extern struct { reserved: [1024]u8 };
pub const lp_uart_dev_t      = extern struct { reserved: [0xa0]u8 };
pub const lp_wdt_dev_t       = extern struct { reserved: [1024]u8 };
pub const lp_io_mux_dev_t    = extern struct { reserved: [512]u8 };
pub const lp_iomux_dev_t     = extern struct { reserved: [84]u8 };
pub const lp_aonclkrst_dev_t = extern struct { reserved: [1024]u8 };
pub const i2c_dev_t          = extern struct { reserved: [388]u8 };
")
# 4. Add gpio_dev_t with target-specific size (this must come AFTER the general remove)
if(IDF_TARGET MATCHES "^esp32(c61|c5|h4)$")
    string(APPEND FILE_CONTENT "\npub const gpio_dev_t = extern struct { reserved: [3584]u8 };")
elseif(IDF_TARGET STREQUAL "esp32p4")
    string(APPEND FILE_CONTENT "\npub const gpio_dev_t    = extern struct { reserved: [2048]u8 };")
elseif(IDF_TARGET MATCHES "^esp32(c2|c6|h2)$")
    string(APPEND FILE_CONTENT "\npub const gpio_dev_t = extern struct { reserved: [1792]u8 };")
else()
    # Fallback (esp32 / esp32c3 / esp32s2 / esp32s3): gpio_dev_t removed above, still referenced by `extern var GPIO`
    string(APPEND FILE_CONTENT "\npub const gpio_dev_t = extern struct { reserved: [4096]u8 };")
endif()
if(IDF_TARGET STREQUAL "esp32p4")
    string(APPEND FILE_CONTENT "\npub const lp_gpio_dev_t = extern struct { reserved: [308]u8 };")
else()
    string(APPEND FILE_CONTENT "\npub const lp_gpio_dev_t = extern struct { reserved: [1024]u8 };")
endif()

# ESP32-P4 specific: Remove xPortCanYield function
if(IDF_TARGET STREQUAL "esp32p4")
    string(REGEX REPLACE "pub fn xPortCanYield\\([^)]*\\) callconv\\(\\.c\\) bool \\{([^{}]|\\{[^{}]*\\})*\\}" "" FILE_CONTENT "${FILE_CONTENT}")
endif()

# LED Strip component patches (if enabled)
if(HAS_LED_STRIP EQUAL 1)
    message(STATUS "  Applying LED Strip patches")
    string(REGEX REPLACE "pub const struct_led_strip_rmt_extra_config_20[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const struct_format_layout_15[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const led_strip_rmt_config_t[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const led_color_component_format_t[^;]*;" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const led_strip_config_t = extern struct \\{[^}]*\\};" "" FILE_CONTENT "${FILE_CONTENT}")
    string(REGEX REPLACE "pub const led_strip_config_t = opaque \\{[^}]*\\};" "" FILE_CONTENT "${FILE_CONTENT}")
endif()

# ============================================================================
# Append custom patch files
# ============================================================================
set(PATCH_DIR "${CMAKE_CURRENT_LIST_DIR}/../patches")

# Define patches to apply
set(PATCH_FILES
    "porttick_period_ms.zig"
)

# Add target-specific patches
if(IDF_TARGET STREQUAL "esp32p4")
    list(APPEND PATCH_FILES "xport_can_yield.zig")
endif()

# Add WiFi patches
if(WIFI_SUPPORTED)
    list(APPEND PATCH_FILES
        "wifi/wifi_sta_config_t.zig"
        "wifi/wifi_ap_config_t.zig"
        "wifi/wifi_config_t.zig"
    )
endif()

# Add LED Strip patches
if(HAS_LED_STRIP EQUAL 1)
    list(APPEND PATCH_FILES
        "led_strip/led_strip_rmt_extra_config_20.zig"
        "led_strip/led_strip_struct_format_layout_15.zig"
        "led_strip/led_color_component_format_t.zig"
        "led_strip/led_strip_rmt_config_t.zig"
        "led_strip/led_strip_config_t.zig"
    )
endif()

# Add UART patches
list(APPEND PATCH_FILES
        "uart/uart_config_t.zig"
)

# Add I2C patches
list(APPEND PATCH_FILES
        "i2c/i2c_master_bus_config_t.zig"
)

# Apply each patch file
foreach(PATCH_FILE IN LISTS PATCH_FILES)
    set(PATCH_PATH "${PATCH_DIR}/${PATCH_FILE}")
    if(EXISTS "${PATCH_PATH}")
        message(STATUS "  Applying patch: ${PATCH_FILE}")
        file(READ "${PATCH_PATH}" PATCH_CONTENT)
        string(APPEND FILE_CONTENT "\n${PATCH_CONTENT}")
    else()
        message(WARNING "  Patch file not found: ${PATCH_FILE}")
    endif()
endforeach()

# ============================================================================
# Write patched content
# ============================================================================
file(WRITE "${TARGET_FILE}" "${FILE_CONTENT}")
message(STATUS "Patching completed: ${TARGET_FILE}")
