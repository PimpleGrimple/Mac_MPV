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

local function wanted()
    local fs = mp.get_property_bool("fullscreen", false)
    local focused = mp.get_property_bool("focused", true)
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
    if want == applied then return end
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
        else
            mp.msg.error("displayplacer failed: " .. tostring(err) .. " " ..
                         tostring(res and res.stderr))
        end
    end)
end

mp.observe_property("fullscreen", "bool", pump)
mp.observe_property("focused", "bool", pump)

-- On quit, restore the normal mode synchronously (only if we changed it).
mp.register_event("shutdown", function()
    if applied ~= NORMAL then
        mp.command_native({name = "subprocess", playback_only = false,
                           args = {DP, "id:" .. ID .. " " .. NORMAL}})
    end
end)
