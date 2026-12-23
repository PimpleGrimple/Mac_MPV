local mp = require("mp")
local options = require("mp.options")

local opts = {
    sync_dither = true,
    restore_on_shutdown = true,
    show_osd = true,
}
options.read_options(opts, "frc")

local script_dir = mp.get_script_directory()
    or debug.getinfo(1, "S").source:match("^@(.*/)")
    or mp.command_native({"expand-path", "~~/archive/deprecated/frc"})
local ctl_bin = script_dir:gsub("/$", "") .. "/frc-ctl"
local initial_state = nil
local current_state = nil
local manual_override = false

local function trim(s)
    return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function run_sync(action)
    local res = mp.command_native({
        name = "subprocess",
        args = { ctl_bin, action },
        capture_stdout = true,
        capture_stderr = true,
    })
    if res and res.status == 0 then
        local state = trim(res.stdout)
        if state == "enabled" or state == "disabled" then
            current_state = state
        end
        return true, state
    end
    return false, res and trim(res.stderr) or "unknown error"
end

local function run_async(action, cb)
    mp.command_native_async({
        name = "subprocess",
        args = { ctl_bin, action },
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, res)
        if success and res and res.status == 0 then
            local state = trim(res.stdout)
            if state == "enabled" or state == "disabled" then
                current_state = state
            end
            if cb then cb(true, state) end
        else
            if cb then cb(false, res and trim(res.stderr) or "failed") end
        end
    end)
end

local function set_frc(enable, is_manual)
    local action = enable and "on" or "off"
    if is_manual then
        manual_override = true
    end
    run_async(action, function(ok, msg)
        if ok then
            if is_manual and opts.show_osd then
                mp.osd_message("Apple FRC: " .. (msg == "enabled" and "ON" or "OFF"))
            end
        elseif is_manual and opts.show_osd then
            mp.osd_message("Apple FRC error: " .. msg)
        end
    end)
end

local function toggle_frc()
    manual_override = true
    run_async("toggle", function(ok, msg)
        if ok and opts.show_osd then
            mp.osd_message("Apple FRC: " .. (msg == "enabled" and "ON" or "OFF"))
        elseif not ok and opts.show_osd then
            mp.osd_message("Apple FRC error: " .. msg)
        end
    end)
end

local function status_frc()
    run_async("status", function(ok, msg)
        if opts.show_osd then
            mp.osd_message(ok and ("Apple FRC: " .. (msg == "enabled" and "ON" or "OFF"))
                              or ("Apple FRC error: " .. msg))
        end
    end)
end

local function on_dither_change(_, dither_val)
    if not opts.sync_dither or manual_override or not dither_val then
        return
    end
    -- Disable Apple FRC whenever mpv dithers (dither != "no");
    -- re-enable Apple FRC when mpv dithering is off (dither == "no").
    set_frc(dither_val == "no", false)
end

local ok, state = run_sync("status")
if ok then
    initial_state = state
end

if opts.sync_dither then
    mp.observe_property("dither", "string", on_dither_change)
end

mp.register_event("shutdown", function()
    if opts.restore_on_shutdown and initial_state and current_state ~= initial_state then
        run_sync(initial_state == "enabled" and "on" or "off")
    end
end)

mp.add_key_binding(nil, "toggle-frc", toggle_frc)
mp.add_key_binding(nil, "enable-frc", function() set_frc(true, true) end)
mp.add_key_binding(nil, "disable-frc", function() set_frc(false, true) end)
mp.add_key_binding(nil, "status-frc", status_frc)

mp.register_script_message("frc-toggle", toggle_frc)
mp.register_script_message("frc-enable", function() set_frc(true, true) end)
mp.register_script_message("frc-disable", function() set_frc(false, true) end)
mp.register_script_message("frc-status", status_frc)
