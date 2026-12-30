-- limitation can't have shaders outside profiles that revaluate with and not get("user-data/battery", false) or else it won't be restored

local check_interval = 30

local reset_shaders_on_restore = true
local reset_vf_on_restore      = true

-- vf naming:  vf-add=@LABEL:NAME=param=val:param2=val2
--   entry.label  = "LABEL"   (the @name, without @)
--   entry.name   = "NAME"
--   entry.params = { param="val", param2="val2" }
-- Example: vf-add=@bt601:format=colormatrix=bt.601:primaries=bt.601-525
-- A `format` filter WITHOUT `fmt=` only overrides metadata (free, safe to keep).
-- A `format` filter WITH `fmt=` converts pixels (drop on battery).
local vf_keep_labels = {
    ["bt709"] = true,
    ["bt601"] = true,
}
local keep_metadata_only_format = true

-- macOS
local check_cmd = {"pmset", "-g", "batt"}
local battery_match_pattern = "Battery Power"
-- Linux
-- local check_cmd = {"upower", "-i", "/org/freedesktop/UPower/devices/battery_BAT0"}
-- local battery_match_pattern = "state:%s+discharging"
-- Windows
-- local check_cmd = {"powershell", "-NoProfile", "-Command",
--                    "(Get-CimInstance -ClassName Win32_Battery).BatteryStatus"}
-- local battery_match_pattern = "^1"

local on_battery      = nil
local battery_applied = false
local enabled         = true
local initialized     = false
local checking        = false

mp.set_property_bool("user-data/battery", false)

local function vf_should_keep(e)
    return (e.label and vf_keep_labels[e.label])
        or (keep_metadata_only_format and e.name == "format" and not (e.params or {}).fmt)
end

local vf_keep = nil   -- keyed by label/name -> entry

local function enforce_vf()
    if not vf_keep then return end
    local cur = mp.get_property_native("vf") or {}
    local have = {}
    for _, c in ipairs(cur) do have[c.label or c.name] = true end
    local out = {}
    for k, e in pairs(vf_keep) do
        if not have[k] then out[#out + 1] = e end
    end
    if #out == 0 then return end
    for _, c in ipairs(cur) do out[#out + 1] = c end
    mp.set_property_native("vf", out)
end

mp.observe_property("vf", "native", function(_, val)
    if not val then return end
    for _, e in ipairs(val) do
        if vf_should_keep(e) then
            vf_keep = vf_keep or {}
            vf_keep[e.label or e.name] = e
        end
    end
    if battery_applied then enforce_vf() end
end)

local function reconcile(want_battery)
    if want_battery then
        if battery_applied then return true end
        mp.set_property_bool("user-data/battery", true)
        if mp.command("apply-profile battery") then
            battery_applied = true
            enforce_vf()
            return true
        end
    else
        if not battery_applied then return true end
        if mp.command("apply-profile battery restore") then
            battery_applied = false
            if reset_shaders_on_restore then
                mp.commandv("change-list", "glsl-shaders", "clr", "")
            end
            if reset_vf_on_restore then
                local cur, kept = mp.get_property_native("vf") or {}, {}
                for _, e in ipairs(cur) do
                    if vf_should_keep(e) then kept[#kept + 1] = e end
                end
                mp.set_property_native("vf", kept)
            end
            mp.set_property_bool("user-data/battery", false)
            return true
        end
    end
    return false
end

local function check()
    if not enabled or checking then return end
    checking = true
    mp.command_native_async({
        name = "subprocess", args = check_cmd, capture_stdout = true,
    }, function(success, result)
        checking = false
        if not enabled or not success or not result
           or result.status ~= 0 or not result.stdout then return end
        local now = result.stdout:find(battery_match_pattern) ~= nil
        if not reconcile(now) then return end
        if now == on_battery then return end
        local is_startup = not initialized
        initialized = true
        on_battery  = now
        if not is_startup then
            mp.osd_message(now and "Battery profile" or "HQ profile")
        end
    end)
end

local function toggle()
    enabled = not enabled
    if enabled then
        on_battery = nil
        check()
    else
        reconcile(false)
        mp.osd_message("HQ profile")
    end
end

local battery_opts = {}
local drift_pending = nil

local function load_battery_opts()
    for _, p in ipairs(mp.get_property_native("profile-list") or {}) do
        if p.name == "battery" then
            for _, o in ipairs(p.options or {}) do
                if not o.key:find("^profile") then battery_opts[o.key] = o.value end
            end
        end
    end
end

local function drifted(key, want)
    local cur = mp.get_property_native(key)
    if type(cur) == "table" then
        if want ~= "" then return false end
        if key == "vf" then
            for _, e in ipairs(cur) do
                if not vf_should_keep(e) then return true end
            end
            return false
        end
        return #cur > 0
    end
    local cs = mp.get_property(key)
    if cs == nil then return false end
    local a, b = tonumber(cs), tonumber(want)
    if a and b then return math.abs(a - b) > 1e-9 end
    return cs ~= want
end

local function enforce()
    drift_pending = nil
    if not (battery_applied and enabled) then return end
    for key, want in pairs(battery_opts) do
        if drifted(key, want) then
            mp.command("apply-profile battery")
            enforce_vf()
            return
        end
    end
end

local function on_option_change()
    if drift_pending or not (battery_applied and enabled) then return end
    drift_pending = mp.add_timeout(0.1, enforce)
end

-- on_playback_restart: only re-apply battery if drift was actually detected.
-- Blind re-apply cleared vf on every seek and the observer re-added it,
-- which looked like the vf was constantly being removed and reapplied.
local function on_playback_restart()
    if battery_applied and enabled then
        for key, want in pairs(battery_opts) do
            if drifted(key, want) then
                mp.command("apply-profile battery")
                enforce_vf()
                break
            end
        end
    end
    check()
end

load_battery_opts()
-- Exclude `vf` from drift triggers: our own enforce_vf() writes vf, which
-- would otherwise re-trigger this observer and (if anything else drifted)
-- cause an apply-battery → vf-clear → vf-readd loop. `vf` is still checked
-- inside enforce() via drifted(), so non-whitelisted entries are still caught.
for key in pairs(battery_opts) do
    if key ~= "vf" then
        mp.observe_property(key, "none", on_option_change)
    end
end

mp.register_event("playback-restart", on_playback_restart)
if check_interval > 0 then mp.add_periodic_timer(check_interval, check) end
mp.add_key_binding("B", "toggle-battery", toggle)
check()