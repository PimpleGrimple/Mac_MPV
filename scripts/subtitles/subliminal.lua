-- Subtitle sites through the Subliminal library (helper: subliminal_search.py)
local M, core = { name = "subliminal" }, nil

function M.setup(c) core = c end
function M.applicable() return true end

local function call(mode, ctx, extra, done)
    local req = { mode = mode, source = ctx.source, is_file = ctx.is_file, lang = ctx.lang,
        out_name = ctx.out_name, dirs = ctx.dirs, primary = "opensubtitles", min_score = 60 }
    for k, v in pairs(extra) do req[k] = v end
    core.run("subliminal_search.py", req, done)
end

function M.auto(ctx, done)
    call("auto", ctx, {}, function(res, err) done(res.path, err) end)
end
function M.list(ctx, done)
    call("list", ctx, {}, function(res, err)
        local items = {}
        for _, r in ipairs(res.items or {}) do
            items[#items + 1] = { data = r,
                label = ("%3d%%  %s%s  [%s]"):format(r.score, r.name, r.hi and "  (SDH)" or "", r.provider) }
        end
        done(items, err)
    end)
end
function M.get(ctx, r, done)
    call("get", ctx, { id = r.id, provider = r.provider }, function(res, err) done(res.path, err) end)
end
return M
