-- Fuzzy-searchable picker for active glsl-shader-opts (//!PARAM) and script-opts/*.conf
-- Uses mpv's built-in mp.input.select and mp.input.get (mpv 0.39+).

local mp = require("mp")
local utils = require("mp.utils")
local input = require("mp.input")

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function kv_prop_to_map(prop)
    local map = {}
    if type(prop) ~= "table" then
        return map
    end
    for k, v in pairs(prop) do
        if type(k) == "number" and type(v) == "string" then
            local key, val = v:match("^([^=]+)=(.*)$")
            if key then
                map[key] = val
            end
        elseif type(k) == "string" then
            map[k] = tostring(v)
        end
    end
    return map
end

local function read_file_lines(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local lines = {}
    for line in f:lines() do
        table.insert(lines, line)
    end
    f:close()
    return lines
end

local function parse_shader_params(shader_path, active_opts)
    local expanded = mp.command_native({"expand-path", shader_path})
    local lines = read_file_lines(expanded)
    if not lines then
        return {}
    end

    local basename = shader_path:match("([^/\\]+)$") or shader_path
    local params = {}
    local cur = nil

    local function finish_param(default_val)
        if not cur then
            return
        end
        cur.default = default_val or ""
        cur.current = active_opts[cur.name] or cur.default
        cur.shader = basename
        table.insert(params, cur)
        cur = nil
    end

    for _, raw_line in ipairs(lines) do
        local line = trim(raw_line)
        local param_name = line:match("^//!PARAM%s+(%S+)")
        if param_name then
            if cur then
                finish_param("")
            end
            cur = { name = param_name }
        elseif cur then
            if line:match("^//!DESC%s+") then
                cur.desc = trim(line:sub(8))
            elseif line:match("^//!TYPE%s+") then
                cur.ptype = trim(line:sub(8))
            elseif line:match("^//!MINIMUM%s+") then
                cur.min = trim(line:sub(11))
            elseif line:match("^//!MAXIMUM%s+") then
                cur.max = trim(line:sub(11))
            elseif line:match("^//!") then
                -- other directive inside param block
            elseif line ~= "" and not line:match("^//") then
                finish_param(line)
            end
        end
    end
    if cur then
        finish_param("")
    end

    return params
end

local function open_shader_opts_picker()
    local shaders = mp.get_property_native("glsl-shaders") or {}
    if #shaders == 0 then
        mp.osd_message("No active glsl-shaders loaded", 2)
        return
    end

    local active_opts = kv_prop_to_map(mp.get_property_native("glsl-shader-opts"))
    local entries = {}
    local seen = {}

    for _, shader_path in ipairs(shaders) do
        local params = parse_shader_params(shader_path, active_opts)
        for _, p in ipairs(params) do
            if not seen[p.name] then
                seen[p.name] = true
                table.insert(entries, p)
            end
        end
    end

    if #entries == 0 then
        mp.osd_message("Active shaders have no //!PARAM options", 2)
        return
    end

    local items = {}
    for _, e in ipairs(entries) do
        local meta = {}
        if e.min or e.max then
            table.insert(meta, string.format("[%s..%s]", e.min or "?", e.max or "?"))
        end
        if e.desc and e.desc ~= "" then
            table.insert(meta, e.desc)
        end
        local suffix = #meta > 0 and ("  " .. table.concat(meta, " ")) or ""
        table.insert(items, string.format("%s = %s  (%s)%s", e.name, e.current, e.shader, suffix))
    end

    input.select({
        prompt = "Shader opt: ",
        items = items,
        submit = function(idx)
            local e = entries[idx]
            if not e then
                return
            end
            local hints = {}
            if e.ptype then table.insert(hints, e.ptype) end
            if e.min or e.max then table.insert(hints, (e.min or "?") .. ".." .. (e.max or "?")) end
            if e.default ~= "" then table.insert(hints, "default=" .. e.default) end
            local hint_str = #hints > 0 and (" [" .. table.concat(hints, ", ") .. "]") or ""

            input.get({
                prompt = string.format("%s%s: ", e.name, hint_str),
                default_text = e.current,
                cursor_position = #e.current + 1,
                submit = function(val)
                    input.terminate()
                    val = trim(val)
                    if val == "" then
                        return
                    end
                    mp.commandv("change-list", "glsl-shader-opts", "append", e.name .. "=" .. val)
                    mp.osd_message(string.format("glsl-shader-opts: %s=%s", e.name, val), 2)
                end,
            })
        end,
    })
end

local function open_script_opts_picker()
    local dir = mp.command_native({"expand-path", "~~/script-opts"})
    local files = utils.readdir(dir, "files") or {}
    table.sort(files)

    local active_opts = kv_prop_to_map(mp.get_property_native("script-opts"))
    local entries = {}
    local seen = {}

    for _, fname in ipairs(files) do
        local script_name = fname:match("^(.+)%.conf$")
        if script_name then
            local lines = read_file_lines(utils.join_path(dir, fname))
            if lines then
                local last_comment = nil
                for _, raw_line in ipairs(lines) do
                    local line = trim(raw_line)
                    if line == "" then
                        last_comment = nil
                    elseif line:sub(1, 1) == "#" then
                        last_comment = trim(line:sub(2))
                    else
                        local key, val = line:match("^([^=]+)=(.*)$")
                        if key then
                            key = trim(key)
                            val = trim(val)
                            local full_key = script_name .. "-" .. key
                            local current = active_opts[full_key] or val
                            seen[full_key] = true
                            table.insert(entries, {
                                full_key = full_key,
                                current = current,
                                default = val,
                                desc = last_comment,
                            })
                        end
                        last_comment = nil
                    end
                end
            end
        end
    end

    -- Include any live script-opts not present in script-opts/*.conf
    for k, v in pairs(active_opts) do
        if not seen[k] then
            table.insert(entries, {
                full_key = k,
                current = v,
                default = v,
                desc = "runtime",
            })
        end
    end

    if #entries == 0 then
        mp.osd_message("No script-opts found", 2)
        return
    end

    local items = {}
    for _, e in ipairs(entries) do
        local desc = (e.desc and e.desc ~= "") and ("  # " .. e.desc) or ""
        table.insert(items, string.format("%s = %s%s", e.full_key, e.current, desc))
    end

    input.select({
        prompt = "Script opt: ",
        items = items,
        submit = function(idx)
            local e = entries[idx]
            if not e then
                return
            end
            input.get({
                prompt = string.format("%s (conf=%s): ", e.full_key, e.default),
                default_text = e.current,
                cursor_position = #e.current + 1,
                submit = function(val)
                    input.terminate()
                    val = trim(val)
                    if val == "" then
                        return
                    end
                    mp.commandv("change-list", "script-opts", "append", e.full_key .. "=" .. val)
                    mp.osd_message(string.format("script-opts: %s=%s", e.full_key, val), 2)
                end,
            })
        end,
    })
end

mp.add_key_binding(nil, "shader-opts", open_shader_opts_picker)
mp.add_key_binding(nil, "script-opts", open_script_opts_picker)
