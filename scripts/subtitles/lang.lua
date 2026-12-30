-- One language table for searching and track selection
local mp = require("mp")
local M = {}

local groups = {
    en = { "eng", "english" }, ja = { "jpn", "jap", "japanese" }, zh = { "zho", "chi", "chinese" },
    ko = { "kor", "korean" }, fr = { "fra", "fre", "french" }, de = { "deu", "ger", "german" },
    es = { "spa", "spanish" }, it = { "ita", "italian" }, ru = { "rus", "russian" },
    pt = { "por", "pob", "portuguese" }, ar = { "ara", "arabic" }, tr = { "tur", "turkish" },
    -- no bare "hi" alias: in file names it usually means hearing impaired
    hi = { "hin", "hindi" },
}
local aliases, names = {}, {}
for code, list in pairs(groups) do
    if code ~= "hi" then aliases[code] = code end
    for _, a in ipairs(list) do aliases[a] = code end
    local n = list[#list]
    names[code] = n:sub(1, 1):upper() .. n:sub(2)
end

-- a word from a file name or title -> code, only if it is a known language
function M.alias(word) return aliases[word] end

function M.normalize(lang)
    local clean = lang and lang:lower():match("^%a+")
    if not clean or clean == "und" or clean == "unknown" or clean == "zxx" then return nil end
    return aliases[clean] or clean
end

-- two-letter code or nil
function M.code(lang)
    local n = M.normalize(lang)
    return n and #n == 2 and n or nil
end

function M.name(code) return names[code] or code:upper() end

-- the language to download: first usable slang entry
function M.wanted()
    for _, l in ipairs(mp.get_property_native("slang") or {}) do
        if M.code(l) then return M.code(l) end
    end
    return "en"
end

return M
