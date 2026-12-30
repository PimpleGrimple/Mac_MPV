-- native_res.lua
-- Switches the macOS display mode to 1280x832 (HiDPI) while mpv is fullscreen
-- AND focused, and back to 1470x956 otherwise. In 1280x832 macOS gives mpv a
-- 2560x1664 buffer (the panel's real size), so there is no final downscale and
-- ArtCNN's 2560x1440 output matches the window exactly.
-- Requires displayplacer (brew install displayplacer).

local DP     = "/opt/homebrew/bin/displayplacer"
local ID     = "37D8832A-2D66-02CA-B9F7-8F30A301B230"  -- persistent screen id
--local NORMAL = "res:1470x956 hz:60 color_depth:8 scaling:on"
local NORMAL = "res:1710x1112 hz:60 color_depth:8 scaling:on"
local NATIVE = "res:1280x832 hz:60 color_depth:8 scaling:on"

-- State (added): `applied` is the mode displayplacer last CONFIRMED, not the
-- mode we merely requested. `busy` is true while a displayplacer call runs.
-- The old version recorded the mode before the call finished and launched a
-- new process on every change, so a focus bounce during a switch could leave
-- several processes racing and the display in a mode the script didn't expect.
local applied = NORMAL
local busy = false

local held = false        -- forced NORMAL while leaving fullscreen / entering PiP
local entering = false    -- fullscreen animation still running: do not switch yet
local started = false     -- first video frame is up: a stream may load for a while
local waiting = {}        -- callbacks to run once NORMAL is confirmed

local function flush(switched)
    if busy or applied ~= NORMAL or #waiting == 0 then return end
    local list = waiting
    waiting = {}
    -- after a real switch, give macOS a moment to re-lay out the windows
    mp.add_timeout(switched and 0.5 or 0, function()
        for _, fn in ipairs(list) do fn() end
    end)
end

local function wanted()
    if held then return NORMAL end
    -- A non-native fullscreen window keeps its old size through a mode change
    -- and ends up larger than the screen, so never switch for it.
    if not mp.get_property_bool("native-fs", true) then return NORMAL end
    local fs = mp.get_property_bool("fullscreen", false)
    local focused = mp.get_property_bool("focused", true)
    if fs and (entering or not started) then return applied end
    return (fs and focused) and NATIVE or NORMAL
end

-- pump() (added): runs at most one displayplacer call at a time. When a call
-- finishes it re-reads what is wanted *now* and switches again only if that
-- differs, so brief focus flaps during a switch are absorbed instead of
-- causing extra switches. No fixed delay, so it stays as fast as the mode
-- change itself.
-- After a successful switch back to NORMAL while windowed, it sends
-- "reapply-geometry" (handled in pip.lua) so the window is re-placed in the
-- new point space instead of drifting or staying clipped.
-- On failure it logs and stops, so a bad path or id cannot loop forever.
local function pump()
    if busy then return end
    local want = wanted()
    if want == applied then return flush(false) end
    busy = true
    mp.msg.info("display mode -> " .. want)
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stderr = true,
        args = {DP, "id:" .. ID .. " " .. want},
    }, function(ok, res, err)
        busy = false
        if ok and res and res.status == 0 then
            applied = want
            if want == NORMAL and not mp.get_property_bool("fullscreen", false) then
                mp.commandv("script-message", "reapply-geometry")
            end
            pump()
            flush(true)
        else
            mp.msg.error("displayplacer failed: " .. tostring(err) .. " " ..
                         tostring(res and res.stderr))
        end
    end)
end

local function release(fn)
    held = true
    waiting[#waiting + 1] = fn
    pump()
end

-- Switch to NATIVE only after mpv has finished entering fullscreen. mpv saves
-- the screen and window frame for the way back at entry, so they must be taken
-- in the same mode the window will later leave fullscreen in.
local enter_timer = mp.add_timeout(1.2, function() entering = false; pump() end)
enter_timer:kill()

mp.observe_property("fullscreen", "bool", function(_, fs)
    enter_timer:kill()
    entering = fs == true
    if entering then enter_timer:resume() else held = false; pump() end
end)

mp.observe_property("focused", "bool", pump)
mp.observe_property("native-fs", "bool", pump)

-- Only the first start matters; between playlist files the mode stays put.
mp.register_event("playback-restart", function()
    if started then return end
    started = true
    -- A stream's window may only now be going fullscreen: wait for that too.
    entering = mp.get_property_bool("fullscreen", false)
    enter_timer:kill()
    if entering then enter_timer:resume() else pump() end
end)

-- pip.lua asks for NORMAL first and continues when told it is in place.
mp.set_property_native("user-data/native-res", true)
mp.register_script_message("native-res-release", function(target, reply)
    release(function() mp.commandv("script-message-to", target, reply) end)
end)

-- Used instead of "cycle fullscreen": switch first, then leave fullscreen.
local function fs_toggle()
    if not mp.get_property_bool("fullscreen") then
        return mp.set_property_bool("fullscreen", true)
    end
    release(function() mp.set_property_bool("fullscreen", false) end)
end
mp.register_script_message("native-res-fs-toggle", fs_toggle)
-- Taken over here, not in input.conf, so removing this script restores mpv's
-- normal behaviour.
mp.add_forced_key_binding("f", "native-res-f", fs_toggle)
mp.add_forced_key_binding("MBTN_LEFT_DBL", "native-res-dbl", fs_toggle)

-- On quit, restore the normal mode synchronously (only if we changed it).
mp.register_event("shutdown", function()
    if applied ~= NORMAL then
        mp.command_native({name = "subprocess", playback_only = false,
                           args = {DP, "id:" .. ID .. " " .. NORMAL}})
    end
end)
