-- Lyrics from LRCLIB for audio-only files (moved unchanged from subtitles.lua)
local mp = require("mp")
local utils = require("mp.utils")
local M = {}
local core, opts, log_info, log_warn, nonempty, sanitize_filename, is_stream_path, file_exists, ensure_dir, selected_storage_dir
local lyrics_request_counter, active_lyrics_request_id, active_lyrics_async_handle = 0, nil, nil

function M.setup(c)
    core, opts = c, c.opts
    nonempty, sanitize_filename, is_stream_path = c.nonempty, c.sanitize, c.is_stream
    file_exists, ensure_dir, selected_storage_dir = c.exists, c.ensure_dir, c.storage_dir
    log_info = c.status
    log_warn = c.status
end

function M.abort()
    if active_lyrics_async_handle then mp.abort_async_command(active_lyrics_async_handle) end
    active_lyrics_async_handle, active_lyrics_request_id = nil, nil
end

local function finish_lyrics_request(req_id)
    if active_lyrics_request_id == req_id then
        active_lyrics_request_id, active_lyrics_async_handle = nil, nil
    end
end

------------------------------------------------------------------
-- Async HTTP
------------------------------------------------------------------
local function fetch_json_async(url, extra_args, headers, req_gen, req_id, callback)
    local args = {
        "curl", "-fsS",
        "-A", "Mozilla/5.0 (mpv-subtitles/1.0)",
        "--connect-timeout", "5",
        "--max-time", "12",
        "--retry", "2", "--retry-delay", "1",
        "--get", url,
    }
    for _, h in ipairs(headers or {}) do
        table.insert(args, "-H"); table.insert(args, h)
    end
    for _, v in ipairs(extra_args or {}) do table.insert(args, v) end

    active_lyrics_async_handle = mp.command_native_async({
        name = "subprocess", args = args, capture_stdout = true
    }, function(success, res)
        local is_current = (active_lyrics_request_id == req_id)
        if is_current then active_lyrics_async_handle = nil end
        if req_gen ~= core.generation() or not is_current then return end
        if not success or not res or res.status ~= 0 or not nonempty(res.stdout) then
            return callback(nil)
        end
        local data, parse_err = utils.parse_json(res.stdout)
        callback(not parse_err and data or nil)
    end)
end

------------------------------------------------------------------
-- Lyrics engine
------------------------------------------------------------------
local function get_metadata(manual_query)
    local m = mp.get_property_native("metadata") or {}
    local raw_media_title = mp.get_property("media-title") or ""

    local title  = nonempty(m.title) or nonempty(m.TITLE) or nonempty(m.Title)
                   or nonempty(raw_media_title:gsub("%b[]", ""))
                   or "Unknown Title"
    local artist = nonempty(mp.get_property("filtered-metadata/by-key/Artist"))
                   or nonempty(mp.get_property("filtered-metadata/by-key/Uploader"))
                   or nonempty(m.artist) or " "
    local album  = nonempty(m.album) or nonempty(m.ALBUM) or nonempty(m.Album) or ""
    local dur    = mp.get_property_number("duration") or 0

    if manual_query then title = manual_query end
    return title, artist, album, dur
end

-- Strips CJK lyric credit prefixes (作词: lyricist, 作曲: composer) that some
-- synced lyric files carry. No-op for non-CJK lyrics.
local function strip_lyric_meta(lyrics)
    lyrics = lyrics:gsub("’", "'")
    for _, p in ipairs({ '作词','作詞','作曲','制作人','编曲','編曲','詞','曲' }) do
        lyrics = lyrics:gsub('%[[%d:%.]*] ?' .. p .. ' ?[:：] ?.-\\n', '')
    end
    return lyrics
end

local function save_lyrics(lyrics, is_stream, path, req_gen, type_label, cache_filename)
    if req_gen ~= core.generation() then return false end
    if not lyrics or #lyrics:gsub("%s", "") < 8 then return false end
    type_label = type_label or "Lyrics"
    lyrics = strip_lyric_meta(lyrics)

    -- In media mode, use a sidecar for local files. Streams and read-only media
    -- fall back to the persistent cache so downloads remain usable.
    local lrc_path, f, err
    if opts.download_location == "media" and not is_stream then
        lrc_path = path:gsub("%?", "") .. ".lrc"
        f = io.open(lrc_path, "w")
    end
    if not f then
        lrc_path = utils.join_path(selected_storage_dir(), cache_filename)
        local dir = lrc_path:match("(.+[\\/])")
        if dir then ensure_dir(dir) end
        f, err = io.open(lrc_path, "w")
    end
    if not f then
        log_warn("Failed to write lyrics: " .. tostring(err), 2)
        return false
    end
    f:write(lyrics); f:close()

    mp.commandv("sub-add", lrc_path, "select", type_label)
    mp.osd_message("", 0)
    log_info(type_label .. " downloaded", 2)
    return true
end

local function download_lyrics(manual_query)
    core.abort()

    lyrics_request_counter = lyrics_request_counter + 1
    local req_id = lyrics_request_counter
    active_lyrics_request_id = req_id

    local req_gen = core.generation()
    local title, artist, album, dur = get_metadata(manual_query)
    if not title then return log_warn("Metadata missing", 2) end

    local path = mp.get_property("path") or ""
    local is_stream = is_stream_path(path)

    local dur_sec = math.floor(dur + 0.5)
    local album_tag = nonempty(album) and (" - " .. album) or ""
    local cache_file_name = sanitize_filename(artist .. " - " .. title .. album_tag .. " - " .. dur_sec .. "s") .. ".lrc"
    local sidecar_lrc = path:gsub("%?", "") .. ".lrc"
    local stored_lrc = utils.join_path(selected_storage_dir(), cache_file_name)
    local cached_lrc = nil
    if opts.download_location == "media" and not is_stream and file_exists(sidecar_lrc) then
        cached_lrc = sidecar_lrc
    elseif file_exists(stored_lrc) then
        cached_lrc = stored_lrc
    end

    if not manual_query and cached_lrc then
        mp.commandv("sub-add", cached_lrc, "cached", "Cached Lyrics")
        finish_lyrics_request(req_id)
        return log_info("Loaded lyrics from local cache", 2)
    end

    log_info("Searching lyrics...", 30)

    fetch_json_async("https://lrclib.net/api/get", {
        "--data-urlencode", "track_name=" .. title,
        "--data-urlencode", "artist_name=" .. artist,
        "--data-urlencode", "album_name=" .. album,
        "--data-urlencode", "duration=" .. dur,
    }, { "Lrclib-Client: mpv-subtitles/1.0" }, req_gen, req_id, function(lrc)
        if req_gen ~= core.generation() then return end
        if lrc then
            if lrc.instrumental then
                finish_lyrics_request(req_id)
                return log_info("LRCLIB: track is instrumental", 2)
            end
            local lyrics = lrc.syncedLyrics or lrc.plainLyrics
            local label = lrc.syncedLyrics and "LRCLIB (Synced)" or "LRCLIB (Plain)"
            if lyrics and save_lyrics(lyrics, is_stream, path, req_gen, label, cache_file_name) then
                finish_lyrics_request(req_id); return
            end
        end
        finish_lyrics_request(req_id)
        log_warn("Lyrics not found", 2)
    end)
end

M.download = download_lyrics
return M
