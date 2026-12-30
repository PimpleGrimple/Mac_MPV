--[[
    subtitles / main.lua  (config: script-opts/subtitles.conf)

    Keys are set in input.conf, as script-binding subtitles/<name>:
    smart-dl-primary   first good hit (saved file, then providers in order)
    smart-dl-primary-manual   type the search
    sub-picker         pick from every provider's results
    sub-picker-manual  type, then pick
    debug view: debug_osd=yes in subtitles.conf

    selection.lua picks among the tracks a file already has, using slang and the audio language.

    A provider is a file next to this one returning:
        name                     used in the `providers` option
        setup(core)
        applicable(ctx)          false = skip
        auto(ctx, done)          done(path | nil, error | nil, "native" | nil)
        list(ctx, done)          done({ {label, data}, ... }, error | nil)
        get(ctx, data, done)     done(path | nil, error | nil)
    Add one: drop name.lua here and add the name to `providers`.
]]
local mp = require("mp")
local utils = require("mp.utils")
local dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"
package.path = dir .. "?.lua;" .. package.path

local opts = {
    auto_download       = false,
    download_location   = "media",   -- media | cache | temp
    providers           = "youtube,subliminal",
    skip_native_youtube = false,
    dual_subs           = false,     -- also show the original language (top of screen)
    ask_on_fail         = false,     -- prompt for a title when a search fails
    debug_osd           = false,
    python              = "~/.local/pipx/venvs/subliminal/bin/python",
    -- track selection (selection.lua); needs slang set in mpv.conf
    selection        = true,
    -- Full subtitle matching (when audio language differs from subtitle language).
    -- Earlier keywords have higher priority.
    priority_keywords = "dialogue,full,complete",
    reject_keywords   = "signs,songs,commentary",

    -- Signs / forced subtitle matching (when audio matches subtitle language).
    -- Earlier keywords have higher priority; the track.forced flag takes precedence.
    forced_keywords   = "signs,songs,forced,s&s",
    forced_reject_keywords = "commentary",

    -- Adapt subtitle selection to the active audio language.
    audio_aware = true,

    -- 'no' = turn subs off; 'full' = fall back to full dialogue; 'keep' = leave sid unchanged.
    fallback_on_matching_audio = "no",

    -- Re-select subtitles when the active audio track changes.
    observe_audio_switches = true,

    -- Stop automatic changes after the user manually selects a subtitle.
    -- The protection resets for each newly loaded file. Selecting sid=auto resumes it.
    respect_manual_selection = true,

    -- Infer a language for external subtitle tracks when mpv provides no lang metadata.
    infer_external_lang = true,
}
require("mp.options").read_options(opts)
local lang = require("lang")

local core = { opts = opts, dir = dir }
local generation, job, handles = 0, 0, {}

------------------------------------------------------------------
-- Messages: normal OSD, or a running log when debug_osd is on
------------------------------------------------------------------
local lines, t0 = {}, mp.get_time()
function core.detail(msg)
    mp.msg.verbose(msg)
    if not opts.debug_osd then return end
    mp.msg.info("[debug] " .. msg)
    lines[#lines + 1] = ("[%5.1fs] %s"):format(mp.get_time() - t0, msg:sub(1, 110))
    while #lines > 16 do table.remove(lines, 1) end
    mp.osd_message(table.concat(lines, "\n"), 20)
end
function core.status(msg, dur)
    mp.msg.info("[subs] " .. msg)
    if opts.debug_osd then core.detail(msg) else mp.osd_message(msg, dur or 3) end
end

------------------------------------------------------------------
-- Paths and languages
------------------------------------------------------------------
core.lang2 = lang.code
local lang_name = lang.name

function core.nonempty(s) return (type(s) == "string" and s:match("%S")) and s or nil end
function core.sanitize(name)
    local s = (name or ""):gsub('[\\/:%*%?"<>|]', " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    if #s > 200 then s = s:sub(1, 190) .. "_" .. tostring(os.time()):sub(-6) end
    return s
end
function core.is_stream(path)
    if not path or path == "" or path == "fd://0" or path:find("^pipe:") then return true end
    return path:match("^%a[%w+.-]*://") ~= nil and not path:match("^file://")
end
function core.exists(path) return utils.file_info(path) ~= nil end
function core.ensure_dir(path)
    local i = utils.file_info(path)
    if i and i.is_dir then return true end
    return utils.subprocess({ args = { "mkdir", "-p", path }, playback_only = false }).status == 0
end

local tmp_dir = "/tmp/mpv-subs-" .. utils.getpid()
function core.storage_dir()
    if opts.download_location == "temp" then return tmp_dir .. "/kept" end
    return mp.command_native({ "expand-path", "~~/cache/scripts/subtitles" })
end
function core.generation() return generation end

local video_exts = { mkv = 1, mp4 = 1, avi = 1, mov = 1, webm = 1, m4v = 1, ts = 1, m2ts = 1, mpg = 1, wmv = 1, flv = 1 }

local function context(query, lang)
    local path = mp.get_property("path") or ""
    local stream = core.is_stream(path)
    local title = core.sanitize(mp.get_property("media-title") or "stream_video") .. ".mkv"
    local ctx = { path = path, query = query, lang = lang, out_name = title, dirs = { core.storage_dir() },
        is_file = not query and not stream, source = stream and title or path }
    if query then
        local s = core.sanitize(query)
        local ext = s:match("%.(%w+)$")
        ctx.source = (ext and video_exts[ext:lower()]) and s or (s .. ".mkv")
    end
    if not stream then
        local media_dir, fname = utils.split_path(path)
        ctx.out_name = fname
        if opts.download_location == "media" then table.insert(ctx.dirs, 1, media_dir) end
    end
    return ctx
end

-- newest saved file wins, so a later pick is never shadowed by an older format
local function saved_sub(ctx)
    local stem = ctx.out_name:match("(.+)%.%w+$") or ctx.out_name
    local best, when
    for _, d in ipairs(ctx.dirs) do
        for _, ext in ipairs({ "ass", "ssa", "srt", "vtt" }) do
            local p = utils.join_path(d, stem .. "." .. ctx.lang .. "." .. ext)
            local i = utils.file_info(p)
            if i and (not when or i.mtime > when) then best, when = p, i.mtime end
        end
    end
    return best
end

------------------------------------------------------------------
-- Jobs
------------------------------------------------------------------
function core.abort()
    job = job + 1
    for _, h in pairs(handles) do mp.abort_async_command(h) end
    handles = {}
    if core.lyrics then core.lyrics.abort() end
end

-- runs one of the python helpers: JSON request in, JSON result on the last stdout line
function core.run(script, req, done)
    local my_job, my_gen = job, generation
    local key = {}
    core.detail("run " .. script .. " " .. req.mode .. " lang=" .. req.lang)
    handles[key] = mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { mp.command_native({ "expand-path", opts.python }), dir .. script, utils.format_json(req) },
    }, function(ok, res)
        handles[key] = nil
        if my_job ~= job or my_gen ~= generation then return end
        local out = ok and res and res.stdout and res.stdout:match("([^\n]*)%s*$")
        local data = out and utils.parse_json(out)
        if not data then
            local err = (res and res.stderr or ""):match("([^\n]+)%s*$") or "helper failed to start"
            mp.msg.error(res and res.stderr or err)
            return done({}, err)
        end
        for _, l in ipairs(data.log or {}) do core.detail(l) end
        done(data, data.error)
    end)
end

------------------------------------------------------------------
-- Providers
------------------------------------------------------------------
local providers = {}
for name in opts.providers:gmatch("[%w_]+") do
    local ok, p = pcall(require, name)
    if ok then p.setup(core) providers[#providers + 1] = p
    else mp.msg.error("provider '" .. name .. "' failed to load: " .. tostring(p)) end
end
core.lyrics = require("lyrics")
core.lyrics.setup(core)
local selection = require("selection")
selection.setup(core)

local function load_sub(path, label, lang, flag)
    for _, t in ipairs(mp.get_property_native("track-list", {})) do
        if t.type == "sub" and t["external-filename"] == path then mp.commandv("sub-remove", t.id) end
    end
    mp.commandv("sub-add", path, flag or "select", label .. " • " .. lang_name(lang), lang)
end

local function chain(i, ctx, errors, done)
    local p = providers[i]
    if not p then return done(nil, errors) end
    if not p.applicable(ctx) then return chain(i + 1, ctx, errors, done) end
    core.detail("trying " .. p.name)
    p.auto(ctx, function(path, err, flag)
        if path then core.detail(p.name .. " got " .. path) return done(path, errors) end
        if flag == "native" then return done(nil, errors, "native") end
        core.detail(p.name .. (err and (" failed: " .. err) or ": nothing"))
        if err then errors[#errors + 1] = p.name .. ": " .. err end
        chain(i + 1, ctx, errors, done)
    end)
end

------------------------------------------------------------------
-- Dual subtitles: original language on top, wanted language below
------------------------------------------------------------------
local function original_language()
    local yt = package.loaded.youtube
    local lang = yt and core.lang2(yt.spoken())
    if lang then return lang end
    for _, t in ipairs(mp.get_property_native("track-list", {})) do
        if t.type == "audio" and t.selected then return core.lang2(t.lang) end
    end
end

local function add_secondary(ctx)
    if not opts.dual_subs then return end
    local orig = original_language()
    if not orig or orig == ctx.lang then
        return core.detail("dual subs: " .. (orig and "audio is already " .. orig or "original language unknown"))
    end
    local function use(path)
        if path then load_sub(path, "Original", orig, "auto") end
        for _, t in ipairs(mp.get_property_native("track-list", {})) do
            if t.type == "sub" and not t.selected
                and ((path and t["external-filename"] == path) or (not path and core.lang2(t.lang) == orig)) then
                mp.set_property_number("secondary-sid", t.id)
                core.detail("dual subs: secondary = " .. orig)
                return true
            end
        end
    end
    if use() then return end
    local second = context(ctx.query, orig)
    second.secondary = true
    local saved = saved_sub(second)
    if saved then return use(saved) end
    chain(1, second, {}, function(path)
        if path then use(path) else core.status("No " .. lang_name(orig) .. " subtitles for the second line") end
    end)
end

------------------------------------------------------------------
-- Search flows
------------------------------------------------------------------
local run_query

local function prompt(default, submit)
    local ok, input = pcall(require, "mp.input")
    if not ok then return core.status("This mpv build has no mp.input") end
    input.get({
        prompt = "Search (title ;xx for language): ", default_text = default or "",
        cursor_position = #(default or "") + 1,
        submit = function(text)
            input.terminate()
            if core.nonempty(text) then mp.add_timeout(0.1, function() submit(text) end) end
        end,
    })
end

local function failed(msg, query, picking, interactive)
    core.status(msg, 6)
    if opts.ask_on_fail and interactive then
        mp.add_timeout(1, function()
            prompt(query or mp.get_property("media-title"), function(text) run_query(text, picking) end)
        end)
    end
end

local function fetch(query, lang, interactive)
    core.abort()
    local ctx = context(query, lang)
    local saved = not query and saved_sub(ctx)
    if saved then
        mp.commandv("sub-add", saved, "cached", "Saved • " .. lang_name(lang), lang)
        core.status(lang_name(lang) .. " subtitle loaded from storage", 2)
        for _, t in ipairs(mp.get_property_native("track-list", {})) do
            if t["external-filename"] == saved then mp.set_property_number("sid", t.id) end
        end
        return add_secondary(ctx)
    end
    core.status("Searching " .. lang_name(lang) .. " subtitles...", 60)
    chain(1, ctx, {}, function(path, errors, flag)
        if flag == "native" then return core.status("Video is already in " .. lang_name(lang)) end
        if path then
            load_sub(path, "Downloaded", lang)
            core.status(lang_name(lang) .. " subtitle ready!", 2)
            return add_secondary(ctx)
        end
        local why = #errors > 0 and ("\n" .. table.concat(errors, "\n")) or ""
        failed("No " .. lang_name(lang) .. " subtitles" .. why, query, false, interactive)
    end)
end

local function pick(query, lang)
    core.abort()
    local ctx, items, errors = context(query, lang), {}, {}
    core.status("Listing " .. lang_name(lang) .. " subtitles...", 60)
    local function step(i)
        local p = providers[i]
        if p and not p.applicable(ctx) then return step(i + 1) end
        if p then
            return p.list(ctx, function(found, err)
                core.detail(p.name .. ": " .. #found .. " results")
                if err then errors[#errors + 1] = p.name .. ": " .. err end
                for _, it in ipairs(found) do it.provider = p items[#items + 1] = it end
                step(i + 1)
            end)
        end
        if #items == 0 then
            return failed("No results\n" .. table.concat(errors, "\n"), query, true, true)
        end
        local labels = {}
        for n, it in ipairs(items) do labels[n] = it.label end
        if not opts.debug_osd then mp.osd_message("", 0) end
        require("mp.input").select({
            prompt = "Subtitle: ", items = labels,
            submit = function(n)
                local it = items[n]
                core.status("Downloading...", 60)
                it.provider.get(ctx, it.data, function(path, err)
                    if not path then return failed("Download failed: " .. (err or "no file"), query, true, true) end
                    load_sub(path, "Picked", lang)
                    core.status(lang_name(lang) .. " subtitle ready!", 2)
                    add_secondary(ctx)
                end)
            end,
        })
    end
    step(1)
end

local function has_video()
    for _, t in ipairs(mp.get_property_native("track-list", {})) do
        if t.type == "video" and not t.image and not t.albumart then return true end
    end
    return false
end

-- "Title;fr" searches in French; ";es" alone re-searches the current file in Spanish
local function split_lang(query)
    if not query then return nil, lang.wanted() end
    local q, code = query:match("^(.-)%s*;%s*(%a+)%s*$")
    local picked = code and core.lang2(code)
    if not picked then return query, lang.wanted() end
    return core.nonempty(q), picked
end

run_query = function(text, picking)
    t0, lines = mp.get_time(), {}
    local query, lang = split_lang(text)
    if not has_video() then core.abort() return core.lyrics.download(query) end
    if picking then pick(query, lang) else fetch(query, lang, true) end
end

------------------------------------------------------------------
-- Events and keys
------------------------------------------------------------------
local auto_timer
mp.register_event("file-loaded", function()
    generation = generation + 1
    core.abort()
    if auto_timer then auto_timer:kill() end
    if not opts.auto_download then return end
    auto_timer = mp.add_timeout(0, function()
        if not has_video() then return end
        local want = lang.wanted()
        if not selection.satisfied(want) then fetch(nil, want, false) end
    end)
end)
mp.register_event("shutdown", function()
    core.abort()
    utils.subprocess({ args = { "rm", "-rf", tmp_dir }, playback_only = false })
end)

mp.add_key_binding(nil, "smart-dl-primary", function() run_query(nil, false) end)
mp.add_key_binding(nil, "smart-dl-primary-manual", function()
    prompt(mp.get_property("filename"), function(text) run_query(text, false) end)
end)
mp.add_key_binding(nil, "sub-picker", function() run_query(nil, true) end)
mp.add_key_binding(nil, "sub-picker-manual", function()
    prompt(mp.get_property("filename"), function(text) run_query(text, true) end)
end)
