-- YouTube captions: uploader's first, then auto-generated (helper: youtube.py)
local mp = require("mp")
local utils = require("mp.utils")
local M, core = { name = "youtube" }, nil

function M.setup(c) core = c end

local function url(path)
    local u = path:gsub("^ytdl://", "")
    if u:match("^https?://[%w%.%-]*youtube%.com/") or u:match("^https?://youtu%.be/") then return u end
    if core.is_stream(path) then return nil end
    local id = path:match("%[([%w_%-]+)%]%.%w+$")
    return id and #id == 11 and ("https://www.youtube.com/watch?v=" .. id) or nil
end

-- the video info mpv already fetched, if it is for the current video
local function mpv_info()
    local u = url(mp.get_property("path") or "")
    local res = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    local info = u and res and res.stdout and utils.parse_json(res.stdout)
    if info and info.id and u:find(info.id, 1, true) then return info, res.stdout end
end

function M.spoken()
    local info = mpv_info()
    if not info then return nil end
    if info.language then return info.language end
    for k in pairs(info.automatic_captions or {}) do
        if k:match("%-orig$") then return k end
    end
end

function M.applicable(ctx) return not ctx.query and url(ctx.path) ~= nil end

local function call(mode, ctx, extra, done)
    local _, json = mpv_info()
    local file
    if json then
        file = os.tmpname()
        local f = io.open(file, "w")
        if f then f:write(json) f:close() else file = nil end
    end
    local req = { mode = mode, url = url(ctx.path), lang = ctx.lang, out_name = ctx.out_name, dirs = ctx.dirs,
        info_file = file, skip_native = core.opts.skip_native_youtube and not ctx.secondary }
    for k, v in pairs(extra) do req[k] = v end
    core.run("youtube.py", req, function(res, err)
        if file then os.remove(file) end
        done(res, err)
    end)
end

function M.auto(ctx, done)
    call("auto", ctx, {}, function(res, err) done(res.path, err, res.native and "native") end)
end
function M.list(ctx, done)
    call("list", ctx, {}, function(res, err)
        local items = {}
        for _, t in ipairs(res.items or {}) do
            items[#items + 1] = { data = t.key, label = ("YouTube %s captions (%s)"):format(t.kind, t.key) }
        end
        done(items, err)
    end)
end
function M.get(ctx, key, done)
    call("get", ctx, { key = key }, function(res, err) done(res.path, err) end)
end
return M
