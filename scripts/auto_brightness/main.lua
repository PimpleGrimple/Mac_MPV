--[[
main.lua -- entry point for the auto-brightness script bundle.
]]

local msg   = require("mp.msg")
local opt   = require("mp.options")
local ffi   = require("ffi")

-- ── Options ────────────────────────────────────────────────────────────────
local options = {
    display_peak_nits        = 500.0,
    display_id               = 1,

    hdr_brightness           = "500nits",
    inv_tm_brightness        = "120nits",
    sdr_brightness           = "80nits",
    jump_to_sdr_on_start     = true,
    remember_sdr_adjustments = false,
    fade                     = true,
    fade_duration            = 0.1,
    shutdown_fade            = false,
    shutdown_fade_duration   = 0.1,
    only_when_focused        = true,
}

options.hdr_linear    = 1.0
options.inv_tm_linear = 0.22
options.sdr_linear    = 0.41

local ctx = {}
local brightness = nil

local sync_target_peak
local apply_static_levels
local refresh_window_active

opt.read_options(options, "auto_brightness", function(list)
    if refresh_window_active then refresh_window_active() end
    if list and apply_static_levels then
        for _, k in ipairs({ "display_peak_nits", "hdr_brightness",
                             "inv_tm_brightness", "sdr_brightness" }) do
            if list[k] then
                apply_static_levels()
                list["hdr_linear"], list["inv_tm_linear"], list["sdr_linear"] = true, true, true
                break
            end
        end
    end
    local owner = ctx.hdr_owner
    if owner and owner.on_options_updated then owner.on_options_updated(list) end
    if brightness then brightness.on_options_updated(list) end
    if list and list["display_peak_nits"] and sync_target_peak then
        sync_target_peak()
    end
    if ctx.reset_brightness_state then ctx.reset_brightness_state() end
end)

-- ── DisplayServices FFI ────────────────────────────────────────────────────
ffi.cdef[[
    int DisplayServicesGetBrightness(uint32_t display, float *brightness);
    int DisplayServicesSetBrightness(uint32_t display, float brightness);
    int DisplayServicesGetLinearBrightness(uint32_t display, float *brightness);
    int DisplayServicesSetLinearBrightness(uint32_t display, float brightness);
    char *realpath(const char *path, char *resolved_path);
    unsigned char *CC_MD5(const void *data, uint32_t len, unsigned char *md);
    struct timespec {
        long tv_sec;
        long tv_nsec;
    };
    int nanosleep(const struct timespec *req, struct timespec *rem);
]]
local ds_ok, ds = pcall(ffi.load,
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices")
local b_buf   = ffi.new("float[1]")
local lin_buf = ffi.new("float[1]")

local function resolve_ds_symbol(name)
    if not ds_ok then return nil end
    local ok, fn = pcall(function() return ds[name] end)
    return ok and fn or nil
end

local ds_get_brightness = resolve_ds_symbol("DisplayServicesGetBrightness")
local ds_set_brightness = resolve_ds_symbol("DisplayServicesSetBrightness")
local ds_get_linear_brightness = resolve_ds_symbol("DisplayServicesGetLinearBrightness")
local ds_set_linear_brightness = resolve_ds_symbol("DisplayServicesSetLinearBrightness")
local ds_slider_ok = ds_get_brightness ~= nil and ds_set_brightness ~= nil
local ds_linear_ok = ds_get_linear_brightness ~= nil and ds_set_linear_brightness ~= nil
local ds_warned = false

local function warn_ds_unavailable()
    if ds_warned then return end
    ds_warned = true
    if not ds_ok then
        msg.warn("auto-brightness: DisplayServices.framework could not be loaded")
    elseif not ds_slider_ok then
        msg.warn("auto-brightness: DisplayServices slider brightness API is unavailable")
    elseif not ds_linear_ok then
        msg.warn("auto-brightness: DisplayServices linear brightness API is unavailable")
    end
end

local function get_display_id()
    local id = tonumber(options.display_id)
    if not id or id < 0 then return 1 end
    return math.floor(id)
end

-- ── Shared state ──────────────────────────────────────────────────────────
local orig_target_peak = nil

local function get_display_peak_nits()
    local peak = tonumber(options.display_peak_nits)
    if peak and peak > 0 then return peak end
    return 0
end

local function hdr_owner_enabled()
    local owner = ctx.hdr_owner
    if not owner or not owner.is_enabled or not owner.is_enabled() then
        return false
    end
    if owner.is_active then
        return owner.is_active() == true
    end
    return true
end
local last_applied_linear = -1
local last_applied_slider = -1

local function invalidate_caches()
    last_applied_linear = -1
    last_applied_slider = -1
end

local function get_slider_brightness()
    if ds_slider_ok then
        local rc = ds_get_brightness(get_display_id(), b_buf)
        if rc == 0 then return tonumber(b_buf[0]) end
    end
    warn_ds_unavailable()
    return nil
end

local function get_linear_brightness()
    if ds_linear_ok then
        local rc = ds_get_linear_brightness(get_display_id(), lin_buf)
        if rc == 0 then return tonumber(lin_buf[0]) end
    end
    warn_ds_unavailable()
    return nil
end

local function set_linear_brightness(lin, force)
    if not ds_linear_ok then
        warn_ds_unavailable()
        return false
    end
    lin = math.max(0.0005, math.min(1.0, lin))
    if force or math.abs(lin - last_applied_linear) > 0.002 then
        last_applied_linear = lin
        return ds_set_linear_brightness(get_display_id(), lin) == 0
    end
    return true
end

local function set_slider_brightness(slider, force)
    if not ds_slider_ok then
        warn_ds_unavailable()
        return false
    end
    slider = math.max(0.0, math.min(1.0, slider))
    if force or math.abs(slider - last_applied_slider) > 0.002 then
        last_applied_slider = slider
        return ds_set_brightness(get_display_id(), slider) == 0
    end
    return true
end

local function sleep_us(us)
    if us <= 0 then return end
    local sec = math.floor(us / 1000000)
    local nsec = (us - sec * 1000000) * 1000
    local req = ffi.new("struct timespec")
    req.tv_sec = sec
    req.tv_nsec = nsec
    pcall(function() ffi.C.nanosleep(req, nil) end)
end

-- ── Static levels -> linear register ──────────────────────────────────────
local STEPS = 16

local function parse_level(v)
    if type(v) ~= "string" then return nil end
    v = v:lower():gsub("%s+", "")
    local n = v:match("^([%d%.]+)n[a-z]*$")
    if n and tonumber(n) and tonumber(n) > 0 then return "nits", tonumber(n) end
    local st = v:match("^([%d%.]+)/" .. STEPS .. "$")
    if st and tonumber(st) and tonumber(st) > 0 then return "step", tonumber(st) end
    return nil
end

apply_static_levels = function()
    local peak = get_display_peak_nits()
    local levels = {}
    local need_query = false
    for _, key in ipairs({ "sdr", "inv_tm", "hdr" }) do
        local kind, value = parse_level(options[key .. "_brightness"])
        levels[#levels + 1] = { key, kind, value }
        if kind == "step" then need_query = true end
    end

    local id = get_display_id()
    local orig = ffi.new("float[1]")
    local can_query = need_query and ds_slider_ok and ds_linear_ok
        and ds_get_brightness(id, orig) == 0
    if need_query and not can_query then
        warn_ds_unavailable()
        msg.warn("auto-brightness: cannot query macOS for 16-step levels; using a gamma 2.2 estimate")
    end

    local buf = ffi.new("float[1]")
    local info_parts = {}
    local ok, err = pcall(function()
        for _, l in ipairs(levels) do
            local key, kind, value = l[1], l[2], l[3]
            local name = key .. "_brightness"
            local lin
            if kind == "step" then
                local slider = math.max(0.0, math.min(1.0, value / STEPS))
                if can_query and ds_set_brightness(id, slider) == 0
                    and ds_get_linear_brightness(id, buf) == 0 then
                    lin = tonumber(buf[0])
                else
                    lin = slider ^ 2.2
                    msg.warn("auto-brightness: " .. name .. ": step query failed; gamma estimate used")
                end
            elseif kind == "nits" and peak > 0 then
                lin = value / peak
            end
            if lin then
                options[key .. "_linear"] = math.max(0.0005, math.min(1.0, lin))
                info_parts[#info_parts + 1] = string.format("%s=%.0f nits", key, options[key .. "_linear"] * peak)
            else
                msg.warn(string.format("auto-brightness: %s = %q is not a valid level", name, tostring(options[name])))
            end
        end
    end)

    if can_query and ds_set_brightness(id, orig[0]) ~= 0 then
        msg.warn("auto-brightness: failed to restore original brightness after step query")
    end
    if not ok then
        msg.error("auto-brightness: level calculation error: " .. tostring(err))
    elseif #info_parts > 0 then
        msg.info("auto-brightness: configured " .. table.concat(info_parts, ", "))
    end
end

apply_static_levels()

-- ── Shared detection helpers ──────────────────────────────────────────────
local function pq_to_nits(pq)
    if not pq or pq <= 0 then return 0.0 end
    local m1 = 0.1593017578125
    local m2 = 78.84375
    local c1 = 0.8359375
    local c2 = 18.8515625
    local c3 = 18.6875
    local pq_m2 = pq ^ (1.0 / m2)
    local num = math.max(pq_m2 - c1, 0.0)
    local den = c2 - c3 * pq_m2
    if den <= 0 then return 10000.0 end
    return 10000.0 * (num / den) ^ (1.0 / m1)
end

local function is_hdr_video(vparams)
    vparams = vparams or mp.get_property_native("video-params")
    if not vparams then return false end
    if (vparams["sig-peak"] or 100.0) > 101.0 then return true end
    if vparams["gamma"] == "pq" or vparams["gamma"] == "hlg" then return true end
    if vparams["colormatrix"] == "dolbyvision" then return true end
    local vo = mp.get_property_native("video-out-params")
    if vo and (vo["scene-max-r"] or 0) > 0 then return true end
    local path = mp.get_property("path", ""):lower()
    if path:find("dovi") or path:find("dolbyvision") or path:find("dolby.vision")
        or path:match("[%.%-_]dv[%.%-_]") then
        return true
    end
    return false
end

local window_active = false

refresh_window_active = function()
    local vo_conf = mp.get_property_native("vo-configured")
    if vo_conf ~= nil and not vo_conf then
        window_active = false
    elseif mp.get_property_bool("idle-active", false) then
        window_active = false
    elseif options.only_when_focused ~= false then
        window_active = mp.get_property_bool("focused", false)
    else
        window_active = true
    end
end
refresh_window_active()

local function is_window_active() return window_active end

-- ── target-peak sync (shared concern) ─────────────────────────────────────
local forced_target_peak = nil

sync_target_peak = function()
    if not is_hdr_video() then return end
    if orig_target_peak == nil then
        orig_target_peak = mp.get_property("target-peak")
    end
    forced_target_peak = get_display_peak_nits()
    if forced_target_peak > 0 then
        mp.set_property_number("target-peak", forced_target_peak)
    end
end

local function restore_target_peak()
    if orig_target_peak == nil then return end
    local current = mp.get_property_number("target-peak")
    local same_forced_value = current and forced_target_peak
        and math.abs(current - forced_target_peak) < 0.01
    if same_forced_value then
        mp.set_property("target-peak", orig_target_peak)
    else
        msg.info("auto-brightness: not restoring target-peak (current value differs or is unreadable)")
    end
    orig_target_peak = nil
    forced_target_peak = nil
end

-- ── Baseline brightness controller ───────────────────────────────────────
local function create_brightness_controller()
    local bl_state         = nil
    local bl_current_sdr   = options.sdr_linear
    local bl_current_invtm = options.inv_tm_linear
    local bl_fade_timer    = nil
    local bl_last_use_linear = false
    local bl_reentering = false
    local bl_desktop_captured = false
    local bl_capture_attempts = 0
    local BL_CAPTURE_MAX_ATTEMPTS = 3

    local bl_desktop = nil
    local bl_desktop_lin = nil

    local function capture_desktop_brightness()
        if bl_desktop_captured or bl_capture_attempts >= BL_CAPTURE_MAX_ATTEMPTS then
            return bl_desktop_captured
        end
        bl_capture_attempts = bl_capture_attempts + 1

        local slider = get_slider_brightness()
        if slider and slider <= 0.999 then
            bl_desktop = slider
            bl_capture_attempts = 0
            bl_desktop_captured = true
        end
        local linear = get_linear_brightness()
        if linear and linear > 0.0 then
            bl_desktop_lin = linear
        end
        if not bl_desktop_captured and bl_capture_attempts == BL_CAPTURE_MAX_ATTEMPTS then
            msg.warn("auto-brightness: could not capture desktop slider brightness after 3 attempts; will restore via the linear register instead")
            bl_desktop_captured = true
        end
        return bl_desktop_captured
    end

    capture_desktop_brightness()

    local function kill_fade()
        if bl_fade_timer then bl_fade_timer:kill(); bl_fade_timer = nil end
    end

    local function bl_write(v, use_linear)
        if use_linear then
            set_linear_brightness(v, false)
        else
            set_slider_brightness(v, false)
        end
    end

    local function panel_start_value(use_linear)
        if use_linear then
            return get_linear_brightness()
        end
        return get_slider_brightness()
    end

    local function bl_set(target, do_fade, use_linear)
        kill_fade()
        if not do_fade or not options.fade then
            bl_write(target, use_linear)
            return
        end
        local start = panel_start_value(use_linear)
        if start == nil then
            bl_write(target, use_linear)
            return
        end
        local steps = 12
        local i = 0
        bl_fade_timer = mp.add_periodic_timer((options.fade_duration or 0.15) / steps, function()
            i = i + 1
            bl_write(start + (target - start) * (i / steps), use_linear)
            if i >= steps then kill_fade() end
        end)
    end

    local function bl_set_blocking(target, use_linear)
        local duration = options.shutdown_fade_duration or 0.15
        kill_fade()

        if duration <= 0 then
            bl_write(target, use_linear)
            return
        end

        local start = panel_start_value(use_linear)
        if start == nil then
            bl_write(target, use_linear)
            return
        end
        local steps = 8
        local step_us = math.max(1, math.floor(duration * 1000000 / (steps - 1)))
        for i = 1, steps do
            bl_write(start + (target - start) * (i / steps), use_linear)
            if i < steps then sleep_us(step_us) end
        end
    end

    local function bl_get_target()
        if is_hdr_video() then
            if hdr_owner_enabled() then
                return true, "hdr"
            end
            return options.hdr_linear, "hdr"
        elseif mp.get_property_bool("inverse-tone-mapping", false) then
            return bl_current_invtm, "inv_tm"
        elseif options.jump_to_sdr_on_start then
            return bl_current_sdr, "sdr"
        end
        return nil, "desktop"
    end

    local function notify_hdr_owner_leave()
        local owner = ctx.hdr_owner
        if owner and owner.suspend then owner.suspend() end
    end

    local function owner_uses_linear()
        local owner = ctx.hdr_owner
        if owner and owner.uses_linear_write then
            return owner.uses_linear_write() == true
        end
        return ds_linear_ok
    end

    local function apply_hdr_target(target, fade)
        if target == true then
            kill_fade()
            bl_last_use_linear = owner_uses_linear()
            invalidate_caches()
            local owner = ctx.hdr_owner
            if owner and owner.reapply_current then owner.reapply_current() end
        else
            if bl_last_use_linear then
                notify_hdr_owner_leave()
            end
            bl_last_use_linear = false
            bl_set(target, fade, true)
        end
    end

    local function bl_restore(mode)
        local from = bl_state
        if from == "sdr" and options.remember_sdr_adjustments then
            bl_current_sdr = get_linear_brightness() or bl_current_sdr
        end
        if from == "hdr" and bl_last_use_linear then
            notify_hdr_owner_leave()
        end

        local use_linear = (from == "hdr" and bl_last_use_linear
            and ds_linear_ok and bl_desktop_lin ~= nil)
        local target = use_linear and bl_desktop_lin or bl_desktop
        if target == nil then
            use_linear = bl_desktop_lin ~= nil and ds_linear_ok
            target = use_linear and bl_desktop_lin or nil
        end

        if target then
            if mode == "blocking_fade" then
                bl_set_blocking(target, use_linear)
            else
                bl_set(target, mode == "async_fade", use_linear)
            end
        end
        bl_last_use_linear = false
        bl_state = nil
    end

    local function enter_state(target, state)
        if state == "hdr" then
            apply_hdr_target(target, false)
        else
            bl_set(target, false, true)
            bl_last_use_linear = false
        end
        bl_state = state
    end

    local function update()
        local target, target_state = bl_get_target()
        if not is_window_active() then
            target, target_state = nil, "desktop"
        end

        if not target then
            if bl_state then bl_restore(options.fade and "async_fade" or "instant") end
            return
        end

        if not bl_state then
            invalidate_caches()
            local owner = ctx.hdr_owner
            local owner_active = owner and owner.is_active and owner.is_active() or false
            if not bl_desktop_captured and not owner_active then
                capture_desktop_brightness()
            end
            if target_state ~= "hdr" and not bl_reentering then
                local captured = get_slider_brightness()
                if captured and captured <= 0.999 then
                    bl_desktop = captured
                end
            end
            enter_state(target, target_state)
        elseif bl_state ~= target_state then
            if bl_state == "sdr" and options.remember_sdr_adjustments then
                bl_current_sdr = get_linear_brightness() or bl_current_sdr
            end
            if bl_state == "hdr" and bl_last_use_linear then
                notify_hdr_owner_leave()
            end
            enter_state(target, target_state)
        elseif target_state == "hdr" and target ~= true then
            apply_hdr_target(target, false)
        end
    end

    local M = {}
    M.update = update

    function M.reset_state()
        bl_reentering = bl_state ~= nil
        bl_state = nil
        bl_last_use_linear = false
        update()
        bl_reentering = false
    end

    function M.on_file_loaded()
        if not bl_desktop_captured then
            capture_desktop_brightness()
        end
        update()
    end

    function M.on_options_updated(list)
        if not list then return end
        if list["sdr_linear"] then
            bl_current_sdr = options.sdr_linear
            if bl_state == "sdr" and not options.remember_sdr_adjustments then
                bl_set(bl_current_sdr, false, true)
            end
        end
        if list["inv_tm_linear"] then
            bl_current_invtm = options.inv_tm_linear
            if bl_state == "inv_tm" then
                bl_set(bl_current_invtm, false, true)
            end
        end
        if list["hdr_linear"] and not hdr_owner_enabled() then
            if bl_state == "hdr" then
                bl_set(options.hdr_linear, false, true)
            end
        end
    end

    function M.on_shutdown()
        bl_restore(options.shutdown_fade and "blocking_fade" or "instant")
    end

    function M.get_state()
        return string.format(
            "state=%s desktop_saved=%s desktop=%.3f desktop_lin=%.3f sdr=%.3f invtm=%.3f hdr=%.3f owner=%s",
            tostring(bl_state),
            tostring(bl_desktop ~= nil),
            bl_desktop or 0.0, bl_desktop_lin or 0.0,
            bl_current_sdr, bl_current_invtm, options.hdr_linear,
            tostring(hdr_owner_enabled()))
    end

    return M
end

-- ── Build ctx (the surface cabc.lua sees) ─────────────────────────────────
ctx.mp                          = mp
ctx.msg                         = msg
ctx.ffi                         = ffi
ctx.get_display_peak_nits       = get_display_peak_nits
ctx.get_static_hdr_linear       = function() return options.hdr_linear end
ctx.pq_to_nits                  = pq_to_nits
ctx.is_hdr_video                = is_hdr_video
ctx.is_window_active            = is_window_active
ctx.get_linear_brightness       = get_linear_brightness
ctx.set_linear_brightness       = set_linear_brightness
ctx.invalidate_caches           = invalidate_caches
ctx.linear_brightness_available = function() return ds_linear_ok end

brightness = create_brightness_controller()
ctx.reset_brightness_state = brightness.reset_state

ctx.on_owner_active_changed = function()
    ctx.reset_brightness_state()
end

-- ── Core wiring ───────────────────────────────────────────────────────────
local function fan_out()
    local owner = ctx.hdr_owner
    if owner and owner.on_property_changed then owner.on_property_changed() end
    brightness.update()
end

local function window_changed()
    refresh_window_active()
    fan_out()
end

mp.observe_property("video-params",         "native", fan_out)
mp.observe_property("inverse-tone-mapping", "bool",   fan_out)
mp.observe_property("vo-configured",        "bool",   window_changed)
mp.observe_property("focused",              "bool",   window_changed)
mp.observe_property("idle-active",          "bool",   function(_, v)
    if v then restore_target_peak() end
    window_changed()
end)

mp.register_event("file-loaded", function()
    refresh_window_active()
    restore_target_peak()
    sync_target_peak()

    local owner = ctx.hdr_owner
    if owner and owner.on_file_loaded then owner.on_file_loaded() end
    if not hdr_owner_enabled() then
        brightness.on_file_loaded()
    end
end)

mp.register_event("end-file", function()
    local owner = ctx.hdr_owner
    if owner and owner.on_session_end then owner.on_session_end() end
    brightness.update()
end)

mp.register_event("shutdown", function()
    local owner = ctx.hdr_owner
    if owner and owner.on_shutdown then owner.on_shutdown() end
    brightness.on_shutdown()
    restore_target_peak()
end)

mp.register_script_message("auto-brightness-debug", function()
    local lines = {
        string.format(
            "focused=%s vo-configured=%s idle=%s is_hdr=%s target-peak=%s hdr-compute-peak=%s",
            tostring(mp.get_property_native("focused")),
            tostring(mp.get_property_native("vo-configured")),
            tostring(mp.get_property_native("idle-active")),
            tostring(is_hdr_video()),
            tostring(mp.get_property_native("target-peak")),
            tostring(mp.get_property_native("hdr-compute-peak"))),
        "brightness: " .. brightness.get_state(),
    }
    local owner = ctx.hdr_owner
    if owner and owner.get_state then lines[#lines+1] = "dynamic: " .. owner.get_state() end
    local s = table.concat(lines, "  |  ")
    msg.info("auto-brightness: " .. s)
    mp.osd_message("auto-brightness: " .. s, 6.0)
end)

msg.info("auto-brightness: loaded")

-- ============================================================================
-- OPTIONAL CABC INTEGRATION
-- ============================================================================

local utils = require("mp.utils")
local HOME = os.getenv("HOME") or ""
local SCRIPT_DIR = mp.get_script_directory()
    or (HOME .. "/.config/mpv/scripts/auto_brightness")
local CACHE_DIR = mp.command_native({"expand-path", "~~/cache/scripts/hdr_analysis/"})
if type(CACHE_DIR) ~= "string" or CACHE_DIR == "" then
    CACHE_DIR = HOME .. "/.config/mpv/cache/scripts/hdr_analysis/"
end
local SHADER_PATH = SCRIPT_DIR .. "/cabc_gain.hook"

local function load_cabc()
    local chunk, err = loadfile(SCRIPT_DIR .. "/cabc.lua")
    if not chunk then
        msg.error(string.format("auto-brightness: failed to load cabc.lua: %s", tostring(err)))
        return nil
    end
    local ok, factory = pcall(chunk)
    if not ok then
        msg.error(string.format("auto-brightness: error running cabc.lua: %s", tostring(factory)))
        return nil
    end
    if type(factory) ~= "function" then
        msg.error("auto-brightness: cabc.lua did not return a factory function")
        return nil
    end
    ctx.utils = utils
    ctx.SCRIPT_DIR = SCRIPT_DIR
    ctx.CACHE_DIR = CACHE_DIR
    ctx.SHADER_PATH = SHADER_PATH
    local ok2, mod = pcall(factory, ctx)
    if not ok2 then
        msg.error(string.format("auto-brightness: error constructing cabc.lua: %s", tostring(mod)))
        return nil
    end
    return mod
end

local cabc = load_cabc()
ctx.hdr_owner = cabc

if cabc then
    ctx.on_owner_active_changed()

    local bindings = {
        { "toggle-cabc-hud",           "Alt+b", cabc.toggle_hud },
        { "toggle-cabc-gain",          "Ctrl+g", cabc.toggle_gain },
        { "cabc-toggle-highlights",    "Alt+h", cabc.toggle_highlight_mode },
        { "cabc-export-metadata",      "Alt+x", function() cabc.trigger_export(false) end },
        { "cabc-export-detailed",      "Alt+X", function() cabc.trigger_export(false, "ffmpeg") end },
    }
    for _, b in ipairs(bindings) do
        local name, key, fn = b[1], b[2], b[3]
        if type(fn) == "function" then
            mp.add_key_binding(key, name, fn)
            mp.register_script_message(name, fn)
        else
            msg.warn("auto-brightness: CABC binding '" .. name .. "' unavailable")
        end
    end
    if type(cabc.toggle_highlight_mode) == "function" then
        mp.add_key_binding("Alt+H", "cabc-toggle-highlights-upper", cabc.toggle_highlight_mode)
    end

    mp.register_script_message("auto-brightness-cabc-debug", function()
        local shaders = mp.get_property_native("glsl-shaders") or {}
        local s = table.concat({
            string.format("cabc_shader_path=%s", SHADER_PATH),
            "cabc: " .. (cabc.get_state and cabc.get_state() or "unknown"),
            "glsl-shaders=[" .. table.concat(shaders, ", ") .. "]",
        }, "  |  ")
        msg.info("auto-brightness: " .. s)
        mp.osd_message("auto-brightness: " .. s, 6.0)
    end)
else
    msg.error("auto-brightness: cabc.lua not loaded -- dynamic backlight disabled")
end