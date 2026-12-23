-- limitation can't have shaders outside profiles that revaluate with and not get("user-data/battery", false) or else it won't be restored

local check_interval = 30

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

local on_battery      = nil    -- last successfully reconciled state
local battery_applied = false  -- profile currently applied?
local enabled         = true
local initialized     = false  -- suppress OSD on first successful check
local checking        = false  -- overlap guard for the async subprocess

-- Default to "not on battery" so shader profiles apply normally before
-- the first detection completes.
mp.set_property_bool("user-data/battery", false)

local function reconcile(want_battery)
    if want_battery then
        if battery_applied then return true end
        -- Flip the flag BEFORE applying the profile so any auto-profile
        -- that depends on it (e.g. shader/vf profiles) unapplies first. That
        -- way the battery profile's restore-point backup captures an
        -- already-clean shader and vf list, not the current file's.
        mp.set_property_bool("user-data/battery", true)
        if mp.command("apply-profile battery") then
            battery_applied = true
            return true
        end
        -- Apply failed: leave the flag as true so shaders/vf stay off while
        -- we retry on the next tick (we're physically on battery either way).
    else
        if not battery_applied then return true end
        if mp.command("apply-profile battery restore") then
            battery_applied = false
            -- Restore may bring back stale shaders or filters captured in an older
            -- backup. Clear them, then flip the flag so auto-profiles
            -- re-apply with the correct set for the current file/resolution.
            mp.commandv("change-list", "glsl-shaders", "clr", "")
            mp.commandv("change-list", "vf", "clr", "")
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
        name = "subprocess",
        args = check_cmd,
        capture_stdout = true,
    }, function(success, result)
        checking = false
        if not enabled or not success or not result
           or result.status ~= 0 or not result.stdout then
            return
        end

        local now = result.stdout:find(battery_match_pattern) ~= nil

        -- Always reconcile (retries a previous failure); only announce when
        -- the reconciled state actually changes.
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
        on_battery = nil  -- force the next check to fire an OSD
        check()
    else
        reconcile(false)
        mp.osd_message("HQ profile")
    end
end

local function on_playback_restart()
    if battery_applied and enabled then
        mp.command("apply-profile battery")
    end
    check()
end

-- Drift guard: auto-profiles (tempo-sync, HDR, smooth-motion, ...) can set an
-- option the battery profile also sets, after battery was applied. Whatever
-- the battery profile contains is read live from `profile-list`, so editing
-- [battery] in mpv.conf needs no change here. When any of its options drifts
-- while on battery, re-apply it (profile-restore=copy keeps the original
-- backup, so the later restore is still clean).
local battery_opts = {}   -- option -> value the battery profile wants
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
    if type(cur) == "table" then            -- list options (glsl-shaders, vf)
        return want == "" and #cur > 0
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
            return
        end
    end
end

local function on_option_change()
    if drift_pending or not (battery_applied and enabled) then return end
    drift_pending = mp.add_timeout(0.1, enforce)   -- debounce profile bursts
end

load_battery_opts()
for key in pairs(battery_opts) do
    mp.observe_property(key, "none", on_option_change)
end

mp.register_event("playback-restart", on_playback_restart)

if check_interval > 0 then
    mp.add_periodic_timer(check_interval, check)
end

mp.add_key_binding("B", "toggle-battery", toggle)

check()