local utils = require 'mp.utils'

local constant_saving = false -- Periodically save position during playback
local save_interval   = 30    -- Seconds between saves
local save_on_pause   = true  -- Save immediately when paused
local reset_at_end    = true  -- Reset resume position when media finishes
local reset_type      = "strip" -- "strip" (keep watchlater options) or "delete" (remove file)
local percent_pos     = 90    -- Threshold percentage (0-100) to consider finished
-- Files whose names match any of these are treated as series episodes:
-- the position is never reset. Lua patterns (not regex), matched
-- case-insensitively against the filename only. Add new ones as you go.
local keep_patterns = {
    "s%d+[%s%._%-]*e%d+",     -- S01E03, S01-E03, S01 E03, s1.e3
    "%f[%w]e%d+%f[%W]",       -- standalone E01 (not inside a word)
    "%f[%w]ep%d+%f[%W]",      -- EP01
    "episode[%s%._%-]*%d+",   -- Episode 3
}

-- Force required config
mp.set_property_bool("write-filename-in-watch-later-config", true)
mp.set_property_bool("ignore-path-in-watch-later-config", false)

local original_save_position = nil
local can_delete = true
local current_path = nil
local timer = nil

local function find_watch_later_file(file_path)
    local dir = mp.get_property("current-watch-later-dir")
    if not dir or dir == "" or not file_path then return nil end

    local files = utils.readdir(dir, "files")
    if not files then return nil end

    local expected = "# " .. file_path
    for _, name in ipairs(files) do
        local candidate = utils.join_path(dir, name)
        local f = io.open(candidate, "r")
        if f then
            local first_line = f:read("*l")
            f:close()
            if first_line == expected then return candidate end
        end
    end
end

local function strip_start_from_watch_later(file_path)
    local wl_file = find_watch_later_file(file_path)
    if not wl_file then return false end

    local f = io.open(wl_file, "r")
    if not f then return false end

    local lines, has_options = {}, false
    for line in f:lines() do
        if not line:match("^start%s*=") then
            lines[#lines + 1] = line
            if line:match("%S") and not line:match("^%s*#") then has_options = true end
        end
    end
    f:close()

    if has_options then
        local fw = io.open(wl_file, "w")
        if not fw then return false end
        fw:write(table.concat(lines, "\n"), "\n")
        fw:close()
    else
        os.remove(wl_file)
    end
    return true
end

local function save()
    if current_path and mp.get_property_bool("save-position-on-quit") then
        mp.command("write-watch-later-config")
    end
end

local function handle_pause(_, pause)
    if not (constant_saving and save_on_pause and current_path) then return end
    if pause then
        if timer then timer:stop() end
        save()
    elseif timer then
        timer:resume()
    end
end

local function update_timer()
    if constant_saving and save_interval > 0 and current_path then
        if timer then timer:resume() else timer = mp.add_periodic_timer(save_interval, save) end
    elseif timer then
        timer:kill()
        timer = nil
    end
end

local function init()
    current_path = mp.get_property("path")
    can_delete = true
    if original_save_position == nil then
        original_save_position = mp.get_property_bool("save-position-on-quit")
    else
        mp.set_property_bool("save-position-on-quit", original_save_position)
    end
    update_timer()
end

local function perform_reset(file_path)
    if not file_path then return end
    if reset_type == "delete" then
        mp.command("delete-watch-later-config")
    else
        save()
        if not strip_start_from_watch_later(file_path) then
            mp.command("delete-watch-later-config")
        end
    end
    mp.set_property_bool("save-position-on-quit", false)
end

local function keep_progress(file_path)
    if not file_path then return false end
    local _, name = utils.split_path(file_path)
    name = (name or file_path):lower()
    for _, pat in ipairs(keep_patterns) do
        if name:find(pat) then return true end
    end
    return false
end

local function save_or_delete()
    if not current_path then return end

    local eof = mp.get_property_bool("eof-reached")
    local percent = mp.get_property_number("percent-pos")
    local keep = keep_progress(current_path)
    local finished = reset_at_end and not keep
                 and (eof or (percent and percent >= percent_pos and percent > 0))

    mp.msg.info(string.format("auto_save: keep=%s eof=%s pct=%s finished=%s",
        tostring(keep), tostring(eof), tostring(percent), tostring(finished)))

    if finished and can_delete then
        perform_reset(current_path)
    elseif constant_saving or keep then
        save()
    end

    if timer then timer:stop() end
    current_path = nil
end

mp.register_script_message("skip-watchlater-delete", function() can_delete = false end)
mp.register_script_message("reset-watchlater", function()
    if current_path then
        perform_reset(current_path)
        mp.osd_message("Watch-later position reset")
    end
end)

mp.observe_property("pause", "bool", handle_pause)
mp.register_event("file-loaded", init)
mp.add_hook("on_unload", 50, save_or_delete)