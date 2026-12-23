-- Normalize "fancy" Unicode text in media-title to standard ASCII so titles
-- render cleanly in mpv's OSD, stats, and OSC without fontconfig fallback hacks.
--
-- Covers:
--   - Mathematical Alphanumeric Symbols (U+1D400-U+1D7FF) + dotless i/j
--   - BMP Letterlike Symbol holes (U+2102-U+2134)
--   - Latin Small Caps (from Unicode fancy-text generators)
--   - Fullwidth ASCII letters and digits (U+FF10-U+FF5A)
--   - Circled, Squared, and Negative Enclosed Latin letters

local mp = require("mp")

local EXTRA_MAP = {
    -- BMP Letterlike Symbol holes in Mathematical Alphanumerics
    [0x2102] = "C", [0x210A] = "g", [0x210B] = "H", [0x210C] = "H",
    [0x210D] = "H", [0x210E] = "h", [0x2110] = "I", [0x2111] = "I",
    [0x2112] = "L", [0x2115] = "N", [0x2119] = "P", [0x211A] = "Q",
    [0x211B] = "R", [0x211C] = "R", [0x211D] = "R", [0x2124] = "Z",
    [0x2128] = "Z", [0x212C] = "B", [0x212D] = "C", [0x212F] = "e",
    [0x2130] = "E", [0x2131] = "F", [0x2133] = "M", [0x2134] = "o",

    -- Mathematical dotless i / j
    [0x1D6A4] = "i", [0x1D6A5] = "j",

    -- Latin Small Caps (commonly used by fancy-text generators)
    [0x1D00] = "a", [0x0299] = "b", [0x1D04] = "c", [0x1D05] = "d",
    [0x1D07] = "e", [0xA730] = "f", [0x0262] = "g", [0x029C] = "h",
    [0x026A] = "i", [0x1D0A] = "j", [0x1D0B] = "k", [0x029F] = "l",
    [0x1D0D] = "m", [0x0274] = "n", [0x1D0F] = "o", [0x1D18] = "p",
    [0xA7AF] = "q", [0x0280] = "r", [0xA731] = "s", [0x1D1B] = "t",
    [0x1D1C] = "u", [0x1D20] = "v", [0x1D21] = "w", [0x028F] = "y",
    [0x1D22] = "z",
}

local function map_codepoint(cp)
    -- Mathematical Alphanumeric letters (Bold, Italic, Script, Fraktur, Sans, Mono, etc.)
    if cp >= 0x1D400 and cp <= 0x1D6A3 then
        local idx = (cp - 0x1D400) % 52
        return string.char((idx < 26 and 65 or 71) + idx)
    -- Mathematical Alphanumeric digits
    elseif cp >= 0x1D7CE and cp <= 0x1D7FF then
        return string.char(48 + ((cp - 0x1D7CE) % 10))
    -- Fullwidth ASCII digits / uppercase / lowercase
    elseif cp >= 0xFF10 and cp <= 0xFF19 then
        return string.char(48 + (cp - 0xFF10))
    elseif cp >= 0xFF21 and cp <= 0xFF3A then
        return string.char(65 + (cp - 0xFF21))
    elseif cp >= 0xFF41 and cp <= 0xFF5A then
        return string.char(97 + (cp - 0xFF41))
    -- Circled Latin uppercase / lowercase (Ⓐ-ⓩ)
    elseif cp >= 0x24B6 and cp <= 0x24CF then
        return string.char(65 + (cp - 0x24B6))
    elseif cp >= 0x24D0 and cp <= 0x24E9 then
        return string.char(97 + (cp - 0x24D0))
    -- Squared / Negative Circled / Negative Squared Latin (🄰-🆉)
    elseif cp >= 0x1F130 and cp <= 0x1F149 then
        return string.char(65 + (cp - 0x1F130))
    elseif cp >= 0x1F150 and cp <= 0x1F169 then
        return string.char(65 + (cp - 0x1F150))
    elseif cp >= 0x1F170 and cp <= 0x1F189 then
        return string.char(65 + (cp - 0x1F170))
    end
    return EXTRA_MAP[cp]
end

local LOG_PATH = mp.command_native({"expand-path", "~~/cache/scripts/unmapped_title_chars.log"})
local logged_cps = {}
local log_loaded = false

local function load_logged_cps()
    if log_loaded then
        return
    end
    log_loaded = true
    local f = io.open(LOG_PATH, "r")
    if not f then
        return
    end
    for line in f:lines() do
        local hex = line:match("^U%+(%x+)")
        if hex then
            logged_cps[tonumber(hex, 16)] = true
        end
    end
    f:close()
end

local function is_suspect_unmapped(cp)
    if (cp >= 0x0250 and cp <= 0x02AF)
        or (cp >= 0x1D00 and cp <= 0x1DBF)
        or (cp >= 0x2070 and cp <= 0x209F)
        or (cp >= 0x2100 and cp <= 0x218F)
        or (cp >= 0x2460 and cp <= 0x24FF)
        or (cp >= 0xA720 and cp <= 0xA7FF)
        or (cp >= 0xFF00 and cp <= 0xFFEF)
        or (cp >= 0x1D400 and cp <= 0x1D7FF)
        or (cp >= 0x1F100 and cp <= 0x1F1E5) then
        return true
    end
    if cp >= 0x10000 then
        local is_emoji = (cp >= 0x1F1E6 and cp <= 0x1F1FF) or (cp >= 0x1F300 and cp <= 0x1FAFF)
        local is_cjk_ext = (cp >= 0x20000 and cp <= 0x3FFFF)
        return not is_emoji and not is_cjk_ext
    end
    return false
end

local function log_unmapped_chars(suspects, title)
    if #suspects == 0 then
        return
    end
    load_logged_cps()
    local new_entries = {}
    for _, item in ipairs(suspects) do
        if not logged_cps[item.cp] then
            logged_cps[item.cp] = true
            new_entries[#new_entries + 1] = item
        end
    end
    if #new_entries == 0 then
        return
    end
    local f = io.open(LOG_PATH, "a")
    if not f then
        return
    end
    local path = mp.get_property("path", "")
    local clean_title = title:gsub("[\r\n\t]", " ")
    for _, item in ipairs(new_entries) do
        f:write(string.format("U+%04X\t%s\ttitle=%q\tfile=%q\n", item.cp, item.ch, clean_title, path))
    end
    f:close()
end

local function normalize_math_text(str)
    if not str or str == "" then
        return str, false, {}
    end

    local out = {}
    local suspects = {}
    local changed = false
    local i = 1
    local len = #str

    while i <= len do
        local b1 = string.byte(str, i)
        local char_len = 1
        local cp = b1

        if b1 < 0x80 then
            char_len = 1
        elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
            local b2 = string.byte(str, i + 1)
            char_len = 2
            cp = (b1 - 0xC0) * 64 + (b2 - 0x80)
        elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
            local b2, b3 = string.byte(str, i + 1, i + 2)
            char_len = 3
            cp = ((b1 - 0xE0) * 4096) + ((b2 - 0x80) * 64) + (b3 - 0x80)
        elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
            local b2, b3, b4 = string.byte(str, i + 1, i + 3)
            char_len = 4
            cp = ((b1 - 0xF0) * 262144) + ((b2 - 0x80) * 4096) + ((b3 - 0x80) * 64) + (b4 - 0x80)
        end

        local ch = string.sub(str, i, i + char_len - 1)
        local mapped = map_codepoint(cp)
        if mapped then
            out[#out + 1] = mapped
            changed = true
        else
            out[#out + 1] = ch
            if is_suspect_unmapped(cp) then
                suspects[#suspects + 1] = { cp = cp, ch = ch }
            end
        end

        i = i + char_len
    end

    if not changed then
        return str, false, suspects
    end
    return table.concat(out), true, suspects
end

local last_forced_title = nil

local function normalize_title(title)
    if not title or title == "" then
        return
    end

    local forced = mp.get_property("force-media-title", "")
    if forced ~= "" and forced ~= last_forced_title then
        return
    end

    local clean, changed, suspects = normalize_math_text(title)
    log_unmapped_chars(suspects, title)
    if changed and clean ~= forced then
        last_forced_title = clean
        mp.set_property("force-media-title", clean)
    end
end

mp.register_event("start-file", function()
    if last_forced_title ~= nil and mp.get_property("force-media-title") == last_forced_title then
        mp.set_property("force-media-title", "")
    end
    last_forced_title = nil
end)

mp.add_hook("on_preloaded", 50, function()
    normalize_title(mp.get_property("media-title", ""))
end)

mp.register_event("file-loaded", function()
    normalize_title(mp.get_property("media-title", ""))
end)

mp.observe_property("media-title", "string", function(_, value)
    normalize_title(value)
end)
