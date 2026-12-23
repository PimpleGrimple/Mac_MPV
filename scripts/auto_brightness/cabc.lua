--[[
cabc.lua -- Content-Adaptive Backlight Control.
]]

return function(ctx)
    local mp      = ctx.mp
    local msg     = ctx.msg
    local utils   = ctx.utils
    local opt     = require("mp.options")

    -- ── CABC configuration ────────────────────────────────────────────────
    local options = {
        -- ── Hardware & Panel Limits ───────────────────────────────────────
        min_panel                      = 1.0,  -- Hard floor for backlight dimming.
        backlight_write_threshold      = 0.25,  -- Deadband for hardware writes.

        -- ── HUD & Logging ─────────────────────────────────────────────────
        show_hud                       = true,
        osd_update_interval            = 0.067,

        -- ── Mode Enable & Curve Analysis ──────────────────────────────────
        enable_hdr_cabc                = true,
        disable_on_battery             = true,
        auto_export_hdr_curve          = false,
        analysis_method                = "auto",

        -- ── Highlight & Flash Protection ──────────────────────────────────
        preserve_highlights            = true,
        avg_weight                     = 0.3,
        hdr_despike_window             = 0.15,
        hdr_peak_percentile            = 99.995,

        -- ── HDR Cut Detection ─────────────────────────────────────────────
        scene_threshold_high           = 12.0,

        -- ── Backlight Envelope (Comfort & Speed) ──────────────────────────
        backlight_rise_tau             = 0.15,
        backlight_decay                = 10.0,
        backlight_lead_time            = 0.15,  -- Lookahead time (0.0 = no lookahead).
        cut_confirm_samples            = 2,
        cut_min_interval               = 0.3,   -- Min seconds between auto-detected cuts.

        -- ── Runtime Actuator Synchronizer ─────────────────────────────────
        runtime_smooth_tau             = 0.06,  -- Smoothing of the backlight write (and the matching shader gain).
        runtime_cut_tau_scale          = 0.4,   -- Tau multiplier for large jumps (cuts).
        sync_shader_ramp               = 0.0,   -- Extra lag on the shader gain only (ms, 0 = off).
        -- Delay (seconds) applied to the shader relative to the DisplayServices write
        -- to match physical backlight response (~16 ms on macOS):
        --   shader changes BEFORE the backlight -> increase
        --   shader changes AFTER the backlight  -> decrease
        shader_delay                   = 0.0,
        -- Wall-clock lead (seconds) to compensate for 60 Hz polling + hardware/VO latency
        -- so scene cuts land on the cut frame instead of 1 frame late.
        backlight_sync_lead            = 0.020,
    }
    local M_ref = nil
    opt.read_options(options, "cabc", function(list)
        if M_ref and M_ref.on_options_updated then
            M_ref.on_options_updated(list)
        end
    end)

    local function display_peak_nits()
        return math.max(1.0, tonumber(ctx.get_display_peak_nits()) or 1.0)
    end

    local function static_hdr_linear()
        if ctx.get_static_hdr_linear then
            return ctx.get_static_hdr_linear()
        end
        return 1.0
    end

    -- ── CABC-local state ──────────────────────────────────────────────────
    local active_cabc     = false
    local last_nits       = 500.0
    local last_gain       = -1.0
    local last_linear_target = -1.0
    local raw_series      = nil
    local recompute_timer = nil
    local curve           = nil
    local n_points        = 0
    local gain_enabled    = true
    local frame_timer     = nil
    local in_flight_exports = {}

    local rt_gain_target  = 1.0
    local rt_gain_current = 1.0
    local gain_lin_current = 1.0   -- smoothed (1/gain) for the delayed shader signal
    local rt_linear_target  = 1.0
    local rt_linear_current = 1.0
    local rt_last_step_t = 0.0
    local rt_cut_snap     = false
    local last_sample_idx = 0
    local lin_history     = {}     -- { { t = wall_t, v = rt_linear_current }, ... }

    local hdr_gate_warned = false
    local hdr_cache_t = 0.0
    local hdr_cache_v = false
    local HDR_CACHE_TTL = 0.008
    local HDR_GATE_GIVEUP_S = 2.0
    local hdr_gate_timer = nil

    local show_hud        = options.show_hud

    -- ── HUD overlay ───────────────────────────────────────────────────────
    local overlay = mp.create_osd_overlay("ass-events")
    local last_osd_update_time = 0

    local function make_bar(frac, length, fill_color, track_color)
        length = length or 22
        frac = math.max(0, math.min(1, frac))
        local filled = math.floor(frac * length + 0.5)
        local empty = length - filled
        fill_color = fill_color or "{\\c&H00FF66&}"
        track_color = track_color or "{\\c&H252525&}"
        return fill_color .. string.rep("█", filled) .. track_color .. string.rep("█", empty)
    end

    local function update_osd(nits, gain)
        if not show_hud or not active_cabc then
            overlay:remove()
            return
        end
        local now = mp.get_time()
        if now - last_osd_update_time < (options.osd_update_interval or 0.067) then
            return
        end
        last_osd_update_time = now

        if not nits or nits < 0 then nits = 0 end
        if not gain or gain < 1 then gain = 1 end

        local min_n = math.max(0.1, tonumber(options.min_panel) or 1.0)
        local max_n = display_peak_nits()
        local max_g = max_n / min_n

        local nits_frac = math.max(0, math.min(1, (nits - min_n) / math.max(1.0, max_n - min_n)))
        local bar_nits = make_bar(nits_frac, 22, "{\\c&H00FF66&}", "{\\c&H252525&}")
        local pct = nits_frac * 100

        local gain_frac = math.max(0, math.min(1, (gain - 1.0) / math.max(0.1, max_g - 1.0)))
        local bar_gain = make_bar(gain_frac, 22, "{\\c&H00CCFF&}", "{\\c&H252525&}")

        local db = 20 * math.log10(math.max(gain, 1.0))
        local status_str = gain_enabled and "{\\c&H00FF66&}[Active]" or "{\\c&H0000FF&}[Bypassed]"

        local header = string.format("● HDR Dynamic Backlight [Curve | %d pts | Peak %.0fn]",
            n_points or 0, display_peak_nits())

        local hl_mode = options.preserve_highlights and "Preserve"
            or string.format("Blend %.0f%%avg", (options.avg_weight or 0.3) * 100)

        local ass = {}
        table.insert(ass, "{\\an7\\pos(30,30)\\fnMenlo\\bord2\\shad1\\3c&H000000&\\b1}")
        table.insert(ass, string.format("{\\fs15\\c&H00E5FF&}%s\\N", header))
        table.insert(ass, string.format(
            "{\\fs13\\c&HCCCCCC&}Backlight:  {\\c&HFFFFFF&}%3.0f nits {\\c&H888888&}[%s] {\\c&H00FF66&}%3.0f%%\\N",
            nits, bar_nits, pct))
        table.insert(ass, string.format(
            "{\\fs13\\c&HCCCCCC&}Gain Boost: {\\c&HFFFFFF&}%4.2fx    {\\c&H888888&}(%+4.1fdB)[%s] %s\\N",
            gain, db, bar_gain, status_str))
        table.insert(ass, string.format(
            "{\\fs11\\c&H888888&}Floor %.0fn  Peak %.0fn  Highlights: %s\\N",
            options.min_panel, display_peak_nits(), hl_mode))
        table.insert(ass, string.format(
            "{\\fs11\\c&H888888&}CABC Peak: Pct %.2f  Scene %.0f dB  Rise %.0fms  Lead %.0fms\\N",
            options.hdr_peak_percentile or 100.0,
            options.scene_threshold_high or 12.0,
            (options.backlight_rise_tau or 0.15) * 1000,
            (options.backlight_lead_time or 0.15) * 1000))
        table.insert(ass,
            "{\\fs11\\c&H666666&}[Alt+b HUD] [Ctrl+g Gain] [Alt+h Highlights] [Alt+x Export]")

        overlay.res_x = 1280
        overlay.res_y = 720
        overlay.data = table.concat(ass, "")
        overlay:update()
    end

    -- ── Shader attach/detach ──────────────────────────────────────────────
    local function push_shader_opts(gain)
        mp.commandv("change-list", "glsl-shader-opts", "add",
            string.format("cabc_gain=%.4f", gain or 1.0))
    end

    local function is_shader_present()
        local shaders = mp.get_property_native("glsl-shaders") or {}
        for _, s in ipairs(shaders) do
            if s == ctx.SHADER_PATH then return true end
        end
        return false
    end

    local function attach_shader()
        if not utils.file_info(ctx.SHADER_PATH) then
            msg.error("CABC: shader not found at " .. ctx.SHADER_PATH)
            return false
        end
        if not is_shader_present() then
            mp.commandv("change-list", "glsl-shaders", "append", ctx.SHADER_PATH)
        end
        push_shader_opts(1.0)
        last_gain = 1.0000
        return true
    end

    local function detach_shader()
        if is_shader_present() then
            mp.commandv("change-list", "glsl-shader-opts", "remove", "cabc_gain")
            mp.commandv("change-list", "glsl-shaders", "remove", ctx.SHADER_PATH)
        end
        last_gain = -1
    end

    local function is_on_battery()
        return options.disable_on_battery == true and mp.get_property_bool("user-data/battery", false)
    end

    mp.observe_property("glsl-shaders", "native", function(_, shaders)
        if not active_cabc or not options.enable_hdr_cabc or is_on_battery() then return end
        shaders = shaders or {}
        local found = false
        for _, s in ipairs(shaders) do
            if s == ctx.SHADER_PATH then found = true; break end
        end
        if not found then
            if not utils.file_info(ctx.SHADER_PATH) then return end
            mp.commandv("change-list", "glsl-shaders", "append", ctx.SHADER_PATH)
            if last_gain > 0 then
                push_shader_opts(last_gain)
            end
        end
    end)

    -- ── Forward declarations ──────────────────────────────────────────────
    local update_cabc_curve_playback
    local engage_curve_mode
    local try_load_curve
    local trigger_metadata_export
    local sample_curve
    local full_disengage
    local reconcile_brightness_owner

    -- ── Peak-conditioning helpers ─────────────────────────────────────────
    local function windowed_percentile(vals, times, cuts, window_s, pct)
        local n = #vals
        if n == 0 then return vals end
        if window_s <= 0 then
            local out = {}
            for i = 1, n do out[i] = vals[i] end
            return out
        end

        local out = {}
        -- Fast O(N) sliding maximum (zero per-frame table allocations or sorts)
        if pct >= 99.9 then
            local dq_idx, dq_val = {}, {}
            local head, tail = 1, 0
            for i = 1, n do
                if cuts and cuts[i] then
                    head = tail + 1
                end
                local t = times[i]
                local v = vals[i]
                while tail >= head and dq_val[tail] <= v do
                    tail = tail - 1
                end
                tail = tail + 1
                dq_idx[tail] = i
                dq_val[tail] = v
                while head <= tail and (t - times[dq_idx[head]]) > window_s do
                    head = head + 1
                end
                out[i] = dq_val[head]
            end
            return out
        end

        local win_idx, win_val = {}, {}
        local head, tail = 1, 0
        local sorted = {}
        for i = 1, n do
            if cuts and cuts[i] then
                head = tail + 1
            end
            local t = times[i]
            tail = tail + 1
            win_idx[tail] = i
            win_val[tail] = vals[i]
            while head <= tail and (t - times[win_idx[head]]) > window_s do
                head = head + 1
            end
            local len = tail - head + 1
            for j = 1, len do
                sorted[j] = win_val[head + j - 1]
            end
            for j = len + 1, #sorted do
                sorted[j] = nil
            end
            table.sort(sorted)
            local idx = math.max(1, math.min(len, math.floor(len * pct / 100.0 + 0.5)))
            out[i] = sorted[idx]
        end
        return out
    end

    local function is_confirmed_jump(vals, i, prev_val, threshold_db, confirm_n)
        local n = #vals
        local need = math.min(confirm_n, n - i + 1)
        local hold = 0
        for k = i, math.min(n, i + confirm_n - 1) do
            local v = vals[k]
            if v <= 0 or prev_val <= 0 then break end
            local dk = 20.0 * math.abs(math.log10(v / prev_val))
            if dk >= threshold_db then
                hold = hold + 1
            else
                break
            end
        end
        return hold >= need
    end

    -- ── Curve building ────────────────────────────────────────────────────
    local function build_curve_from_raw_series(series, floor_nits, max_nits)
        local n_pts = #series
        if n_pts == 0 then return {} end

        floor_nits = math.max(0.1, tonumber(floor_nits) or 80.0)
        max_nits = math.max(floor_nits + 10.0, max_nits or 500.0)

        local avg_weight   = options.preserve_highlights and 0.0 or (options.avg_weight or 0.3)
        local lead_time    = options.backlight_lead_time or 0.15
        local rise_tau     = options.backlight_rise_tau or 0.15
        local decay_rate   = math.max(1.0, options.backlight_decay or 10.0)
        local hw_tau       = 0.06
        local high_db      = options.scene_threshold_high or 12.0
        local confirm_n    = math.max(1, options.cut_confirm_samples or 2)
        local pct          = options.hdr_peak_percentile or 100.0
        local window_s     = options.hdr_despike_window or 0.15

        local raw_p, times, raw_cuts = {}, {}, {}
        for i = 1, n_pts do
            local pt = series[i]
            raw_p[i] = pt.p
            times[i] = pt.t
            raw_cuts[i] = pt.cut or false
        end

        -- Step 1: percentile denoise (resetting window on scene cuts)
        local pct_vals = windowed_percentile(raw_p, times, raw_cuts, window_s, pct)

        -- Step 2: cut detection
        local is_cut = {}
        local prev_for_cut = pct_vals[1]
        local min_gap = options.cut_min_interval or 0.3
        local last_cut_t = -1e9
        for i = 1, n_pts do
            local this_cut = series[i].cut or false
            if not this_cut and i > 1 and prev_for_cut > 0 and pct_vals[i] > 0
                and (times[i] - last_cut_t) >= min_gap then
                if is_confirmed_jump(pct_vals, i, prev_for_cut, high_db, confirm_n) then
                    this_cut = true
                end
            end
            if this_cut then last_cut_t = times[i] end
            is_cut[i] = this_cut
            prev_for_cut = pct_vals[i]
        end

        -- Step 3: blend with frame average
        local eff = {}
        for i = 1, n_pts do
            local a = series[i].a
            eff[i] = (1.0 - avg_weight) * pct_vals[i] + avg_weight * a
        end

        -- Step 4: comfort envelope
        local comfort = {}
        local cur = math.max(floor_nits, math.min(max_nits, eff[1]))
        comfort[1] = cur
        for i = 2, n_pts do
            local dt = math.max(0.001, times[i] - times[i - 1])
            local target = math.max(floor_nits, math.min(max_nits, eff[i]))
            if is_cut[i] then
                cur = target
            elseif target > cur then
                local alpha = 1.0 - math.exp(-dt / rise_tau)
                cur = cur + alpha * (target - cur)
            else
                local drop_factor = 10.0 ^ (-(decay_rate * dt) / 20.0)
                cur = math.max(target, cur * drop_factor)
            end
            comfort[i] = cur
        end

        -- Step 5: predictive lookahead (stop at scene cuts so cuts don't fire early)
        local ahead = {}
        for i = 1, n_pts do
            local max_val = comfort[i]
            local k = i
            while k <= n_pts and times[k] <= times[i] + lead_time do
                if k > i and is_cut[k] then break end
                if comfort[k] > max_val then max_val = comfort[k] end
                k = k + 1
            end
            ahead[i] = max_val
        end

        -- Step 6: hardware smoothing
        local hw_cmd = {}
        cur = ahead[1]
        hw_cmd[1] = cur
        for i = 2, n_pts do
            local dt = math.max(0.001, times[i] - times[i - 1])
            local target = ahead[i]
            if is_cut[i] then
                cur = target
            elseif target > cur then
                local alpha = 1.0 - math.exp(-dt / hw_tau)
                cur = cur + alpha * (target - cur)
            else
                local drop_factor = 10.0 ^ (-(decay_rate * dt) / 20.0)
                cur = math.max(target, cur * drop_factor)
            end
            hw_cmd[i] = cur
        end

        local res_curve = {}
        for i = 1, n_pts do
            res_curve[i] = {
                t          = times[i],
                nits       = hw_cmd[i],
                cut        = is_cut[i],
            }
        end
        return res_curve
    end

    local function schedule_curve_recompute()
        if not raw_series or #raw_series == 0 then return end
        if recompute_timer then recompute_timer:kill(); recompute_timer = nil end
        recompute_timer = mp.add_timeout(0.15, function()
            recompute_timer = nil
            if not raw_series or #raw_series == 0 then return end
            local t0 = mp.get_time()
            curve = build_curve_from_raw_series(raw_series, options.min_panel, display_peak_nits())
            n_points = #curve
            msg.info(string.format("CABC curve recomputed (floor=%.0f, peak=%.0f, decay=%.1f dB/s) in %.2f ms",
                options.min_panel, display_peak_nits(), options.backlight_decay,
                (mp.get_time() - t0) * 1000))
            last_nits = -1
            ctx.invalidate_caches()
            local cur_t = mp.get_property_number("time-pos", 0)
            if cur_t then update_cabc_curve_playback(cur_t) end
        end)
    end

    -- ── MD5 of resolved path ──────────────────────────────────────────────
    local function get_path_md5(path)
        if not path or path == "" then return nil end
        local resolved = path
        local buf = ctx.ffi.new("char[4096]")
        local test_path = path
        if test_path:sub(1, 1) ~= "/" then
            local cwd = mp.get_property("working-directory")
            if cwd and cwd ~= "" then
                test_path = utils.join_path(cwd, test_path)
            end
        end
        local ptr = ctx.ffi.C.realpath(test_path, buf)
        if ptr ~= nil then
            resolved = ctx.ffi.string(ptr)
        else
            resolved = test_path
        end
        local digest = ctx.ffi.new("unsigned char[16]")
        ctx.ffi.C.CC_MD5(resolved, #resolved, digest)
        local hex = {}
        for i = 0, 15 do
            hex[#hex + 1] = string.format("%02x", digest[i])
        end
        return table.concat(hex)
    end

    -- ── Curve sampling ────────────────────────────────────────────────────
    sample_curve = function(t)
        if not curve or n_points == 0 then return nil, 0 end
        if t <= curve[1].t then return curve[1].nits, 1 end
        if t >= curve[n_points].t then return curve[n_points].nits, n_points end
        local low, high = 1, n_points
        while low <= high do
            local mid = math.floor((low + high) / 2)
            local pt = curve[mid]
            if pt.t < t then
                low = mid + 1
            elseif pt.t > t then
                high = mid - 1
            else
                return pt.nits, mid
            end
        end
        local idx1 = math.max(1, high)
        local idx2 = math.min(n_points, low)
        local p1 = curve[idx1]
        local p2 = curve[idx2]
        local dt = p2.t - p1.t
        if p2.cut or dt <= 0.0001 then return p1.nits, idx1 end
        local w = (t - p1.t) / dt
        return p1.nits + w * (p2.nits - p1.nits), idx1
    end

    local function is_hdr_cached()
        local now = mp.get_time()
        if now - hdr_cache_t < HDR_CACHE_TTL then return hdr_cache_v end
        hdr_cache_v = ctx.is_hdr_video()
        hdr_cache_t = now
        return hdr_cache_v
    end

    -- ── Application path ──────────────────────────────────────────────────
    local function apply_backlight_and_gain(target_nits)
        if not active_cabc or not options.enable_hdr_cabc then return end
        
        if not is_hdr_cached() then
            if active_cabc and not hdr_gate_warned then
                hdr_gate_warned = true
                msg.warn(string.format("CABC: engaged as %s but is_hdr_video() is false -- backlight paused", "curve"))
            end
            if hdr_gate_timer == nil then
                hdr_gate_timer = mp.add_timeout(HDR_GATE_GIVEUP_S, function()
                    hdr_gate_timer = nil
                    if not active_cabc or is_hdr_cached() then return end
                    msg.warn("CABC: HDR signal did not return -- disengaging")
                    mp.osd_message("CABC: disengaged (no HDR signal)", 3.0)
                    full_disengage(false)
                    if ctx.reset_brightness_state then ctx.reset_brightness_state() end
                end)
            end
            return
        end
        hdr_gate_warned = false
        if hdr_gate_timer then hdr_gate_timer:kill(); hdr_gate_timer = nil end

        local min_nits = math.max(0.1, tonumber(options.min_panel) or 1.0)
        target_nits = math.max(min_nits, math.min(display_peak_nits(), target_nits))

        local target_gain
        local target_linear

        if gain_enabled then
            local max_gain = display_peak_nits() / min_nits
            target_gain = math.max(1.0, math.min(max_gain, display_peak_nits() / math.max(target_nits, 0.1)))
            target_linear = target_nits / display_peak_nits()
        else
            target_gain = 1.0
            target_linear = math.max(0.0005, static_hdr_linear() or 1.0)
        end

        rt_gain_target = target_gain
        rt_linear_target = target_linear
        last_nits = target_nits
    end

    -- ── Runtime actuator step (60 Hz) ─────────────────────────────────────
    -- Backlight: curve at the video position t (already early by the lead), smoothed
    --            and written to DisplayServices.
    -- Shader   : the SAME curve and the SAME smoothing, sampled at
    --            t - (backlight_lead_time + shader_delay). It is therefore an exact
    --            time-shifted copy of the backlight signal, frame-locked to time-pos.
    local function smooth_step(cur, target, dt)
        local gap = target - cur
        if math.abs(gap) <= 1e-6 then return target end
        local base_tau = options.runtime_smooth_tau or 0.04
        local cut_scale = options.runtime_cut_tau_scale or 0.15
        local rel = math.abs(gap) / math.max(math.abs(target), 0.001)
        local tau = (rel > 0.30) and (base_tau * cut_scale) or base_tau
        return cur + (1.0 - math.exp(-dt / math.max(1e-6, tau))) * gap
    end

    local function sample_lin_history(target_t)
        local n = #lin_history
        if n == 0 then return rt_linear_current end
        if target_t <= lin_history[1].t then return lin_history[1].v end
        if target_t >= lin_history[n].t then return lin_history[n].v end
        for i = n, 2, -1 do
            local a = lin_history[i - 1]
            local b = lin_history[i]
            if a.t <= target_t and target_t <= b.t then
                local span = b.t - a.t
                if span <= 1e-6 or math.abs(b.v - a.v) > 0.25 * math.max(a.v, b.v, 0.01) then
                    return b.v
                end
                local w = (target_t - a.t) / span
                return a.v + w * (b.v - a.v)
            end
        end
        return rt_linear_current
    end

    local function step_runtime_smoothing()
        if not is_hdr_cached() then return end

        local now = mp.get_time()
        local dt = now - rt_last_step_t
        if dt <= 0.0 or dt > 0.25 then dt = 1.0 / 60.0 end
        rt_last_step_t = now

        local peak = display_peak_nits()
        local min_nits = math.max(0.1, tonumber(options.min_panel) or 1.0)

        -- backlight: snap immediately on scene cuts, smooth otherwise
        if rt_cut_snap then
            rt_linear_current = rt_linear_target
            rt_cut_snap = false
        else
            rt_linear_current = smooth_step(rt_linear_current, rt_linear_target, dt)
        end

        lin_history[#lin_history + 1] = { t = now, v = rt_linear_current }
        while #lin_history > 2 and (now - lin_history[1].t) > 1.0 do
            table.remove(lin_history, 1)
        end

        local delta_linear = (options.backlight_write_threshold or 0.25) / peak
        if last_linear_target < 0 or math.abs(rt_linear_current - last_linear_target) > delta_linear then
            if ctx.set_linear_brightness(rt_linear_current, true) then
                last_linear_target = rt_linear_current
            end
        end

        -- shader: exact (optionally delayed) copy of rt_linear_current so
        -- backlight * gain == peak without independent smoothing drift.
        local gain = 1.0
        if gain_enabled then
            local sd = options.shader_delay or 0.0
            if sd <= 1e-4 then
                gain_lin_current = rt_linear_current
            else
                gain_lin_current = sample_lin_history(now - sd)
            end
            local desired = math.max(1.0, math.min(peak / min_nits, 1.0 / math.max(gain_lin_current, 0.0001)))
            local ramp = math.max(0.0, tonumber(options.sync_shader_ramp) or 0.0)
            if ramp <= 0.0 then
                gain = desired
            else
                gain = rt_gain_current + (1.0 - math.exp(-dt / (ramp / 1000.0))) * (desired - rt_gain_current)
            end
        end
        rt_gain_current = gain

        if last_gain < 0 or math.abs(gain - last_gain) > 0.0005 * math.max(gain, 1.0) then
            push_shader_opts(gain)
            last_gain = gain
        end

        update_osd(rt_linear_current * peak, gain)
    end

    -- ── Curve playback ────────────────────────────────────────────────────
    update_cabc_curve_playback = function(t)
        if not ctx.is_window_active() then return end
        if not active_cabc or not options.enable_hdr_cabc or not t then return end
        local spd = math.max(0.1, tonumber(mp.get_property_number("speed", 1.0)) or 1.0)
        local lead_s = (options.backlight_sync_lead or 0.020) * spd
        local nits, idx = sample_curve(t + lead_s)
        if not nits then return end

        if last_sample_idx > 0 and idx ~= last_sample_idx then
            if idx > last_sample_idx and (idx - last_sample_idx) <= 10 then
                for k = last_sample_idx + 1, idx do
                    if curve[k] and curve[k].cut then
                        rt_cut_snap = true
                        break
                    end
                end
            elseif math.abs(idx - last_sample_idx) > 10 then
                rt_cut_snap = true
            end
        end
        last_sample_idx = idx

        apply_backlight_and_gain(nits)
    end

    -- ── Engage / disengage ────────────────────────────────────────────────
    engage_curve_mode = function(series_or_curve, curve_path, is_hot_swap)
        if not attach_shader() then return end

        raw_series = series_or_curve
        curve = build_curve_from_raw_series(raw_series, options.min_panel, display_peak_nits())
        n_points = #curve
        active_cabc = true
        last_nits = -1
        last_gain = -1.0
        last_linear_target = -1.0
        hdr_gate_warned = false
        if hdr_gate_timer then hdr_gate_timer:kill(); hdr_gate_timer = nil end
        hdr_cache_t = 0.0

        rt_gain_target  = 1.0
        rt_gain_current = 1.0
        gain_lin_current = 1.0
        rt_linear_target  = 1.0
        rt_linear_current = 1.0
        rt_last_step_t = mp.get_time()
        rt_cut_snap = false
        last_sample_idx = 0
        lin_history = {}

        ctx.invalidate_caches()
        if ctx.on_owner_active_changed then ctx.on_owner_active_changed() end

        msg.info(string.format("CABC engaged: CURVE mode, %d points from %s (floor=%.0f, peak=%.0f)",
            n_points, curve_path or "memory", options.min_panel, display_peak_nits()))

        if is_hot_swap then
            mp.osd_message(string.format("HDR Curve Applied (%d points)", n_points), 3.0)
        end

        local cur_t = mp.get_property_number("time-pos", 0)
        if cur_t then update_cabc_curve_playback(cur_t) end

        if frame_timer then frame_timer:kill(); frame_timer = nil end
        frame_timer = mp.add_periodic_timer(1.0 / 60.0, function()
            if not ctx.is_window_active() or not active_cabc then return end
            local t = mp.get_property_number("time-pos", nil)
            if t then update_cabc_curve_playback(t) end
            step_runtime_smoothing()
        end)
    end

    try_load_curve = function(path, is_hot_swap)
        local finfo = utils.file_info(path)
        local md5 = get_path_md5(path)
        if not md5 then return false end
        local curve_path = ctx.CACHE_DIR .. md5 .. ".curve.json"
        local file = io.open(curve_path, "r")
        if not file then return false end
        local content = file:read("*all")
        file:close()
        local data = utils.parse_json(content)
        if not data then return false end

        if finfo and data.src_size ~= finfo.size then
            msg.warn(string.format("Cached curve invalid (source size changed): %s vs %s", tostring(data.src_size), tostring(finfo.size)))
            os.remove(curve_path)
            return false
        end

        local raw = data.series
        if raw and #raw > 0 then
            local first = raw[1]
            if not (first.t and first.p and first.a) then
                msg.error(string.format("Cached curve has unrecognized schema: %s -- deleting", curve_path))
                os.remove(curve_path)
                return false
            end
            engage_curve_mode(raw, curve_path, is_hot_swap)
            return true
        end
        return false
    end

    -- ── Scan progress (the scan itself runs detached from mpv) ────────────
    local scan_overlay = mp.create_osd_overlay("ass-events")
    local scan_timer = nil
    local scan_info = nil

    local function fmt_dur(s)
        s = math.max(0, math.floor(tonumber(s) or 0))
        if s >= 3600 then
            return string.format("%dh %02dm", math.floor(s / 3600), math.floor((s % 3600) / 60))
        elseif s >= 60 then
            return string.format("%d min", math.ceil(s / 60))
        end
        return string.format("%d s", s)
    end

    local function read_scan_status(md5)
        local f = io.open(ctx.CACHE_DIR .. md5 .. ".progress.json", "r")
        if not f then return nil end
        local txt = f:read("*all")
        f:close()
        return utils.parse_json(txt)
    end

    local function write_fail_marker(marker_path, path, err_txt)
        local mf = io.open(marker_path, "w")
        if mf then
            mf:write(string.format('{"time": %d, "path": %q, "error": %q}\n', os.time(), path,
                (tostring(err_txt):sub(-600):gsub("%c", " "))))
            mf:close()
        end
    end

    local function render_scan_hud(st, stale_age)
        if not show_hud then
            scan_overlay:remove()
            return
        end
        local state = st and st.state or "starting"
        local pct = tonumber(st and st.pct) or 0
        local header = "◐ HDR scan running in the background"
        if stale_age then
            header = string.format("◐ HDR scan: no update for %s (Mac asleep, or scan stopped?)", fmt_dur(stale_age))
        end
        local info
        if state == "finalizing" then
            info = "Finalizing curve..."
        elseif state == "restarting" then
            info = "Worker crashed - restarting and resuming from saved progress..."
        elseif st and st.eta_s then
            info = string.format("ETA %s    %.1fx realtime    slice %d/%d",
                fmt_dur(st.eta_s), tonumber(st.speed) or 0, st.done or 0, st.total or 0)
        elseif st and st.pct then
            info = "Estimating time left..."
        else
            info = "Preparing..."
        end

        local ass = {}
        table.insert(ass, "{\\an7\\pos(30,30)\\fnMenlo\\bord2\\shad1\\3c&H000000&\\b1}")
        table.insert(ass, string.format("{\\fs15\\c&H00E5FF&}%s\\N", header))
        table.insert(ass, string.format("{\\fs13\\c&H888888&}[%s{\\c&H888888&}] {\\c&HFFFFFF&}%5.1f%%\\N",
            make_bar(pct / 100, 30, "{\\c&H00CCFF&}", "{\\c&H252525&}"), pct))
        table.insert(ass, string.format("{\\fs12\\c&HCCCCCC&}%s\\N", info))
        table.insert(ass, "{\\fs11\\c&H666666&}Safe to close mpv: the scan keeps running and resumes if interrupted.")
        scan_overlay.res_x = 1280
        scan_overlay.res_y = 720
        scan_overlay.data = table.concat(ass, "")
        scan_overlay:update()
    end

    local function stop_scan_poll()
        if scan_timer then scan_timer:kill(); scan_timer = nil end
        scan_overlay:remove()
        if scan_info then in_flight_exports[scan_info.md5] = nil end
        scan_info = nil
    end

    local function scan_tick()
        local info = scan_info
        if not info then return end
        if mp.get_property("path") ~= info.path then
            stop_scan_poll()            -- now watching another file; the scan keeps going
            return
        end

        local marker = ctx.CACHE_DIR .. info.md5 .. ".failed"
        local st = read_scan_status(info.md5)
        local state = st and st.state or nil

        if state == "done" then
            local path, is_auto = info.path, info.is_auto
            os.remove(marker)
            stop_scan_poll()
            msg.info("HDR scan finished")
            if ctx.is_hdr_video() and not is_on_battery() then
                local loaded = try_load_curve(path, true)
                if loaded then
                    mp.osd_message("HDR scan finished - dynamic backlight engaged", 4.0)
                elseif not is_auto then
                    mp.osd_message("HDR curve exported!", 2.5)
                end
            end
            return
        elseif state == "failed" then
            local path, err = info.path, (st and st.error) or "Scan failed"
            stop_scan_poll()
            msg.error("HDR scan stopped: " .. tostring(err))
            write_fail_marker(marker, path, err)
            mp.osd_message("HDR scan stopped: " .. tostring(err), 5.0)
            return
        end

        if not st then
            info.misses = (info.misses or 0) + 1
            if info.misses > 10 then
                local path = info.path
                stop_scan_poll()
                msg.error("HDR scan: no status file appeared")
                write_fail_marker(marker, path, "No status from scan process")
                return
            end
        end

        local age = (st and st.time) and (os.time() - st.time) or 0
        if age > 900 then
            stop_scan_poll()
            msg.warn("HDR scan: no heartbeat for 15 min; no longer watching it")
            return
        end
        render_scan_hud(st, age > 90 and age or nil)

        local p10 = math.floor((tonumber(st and st.pct) or 0) / 10)
        if p10 ~= info.last_p10 then
            info.last_p10 = p10
            msg.info(string.format("HDR scan %d%%%s", p10 * 10,
                (st and st.eta_s) and (", ETA " .. fmt_dur(st.eta_s)) or ""))
        end
    end

    local function start_scan_poll(path, md5, is_auto)
        stop_scan_poll()
        scan_info = { path = path, md5 = md5, is_auto = is_auto, misses = 0 }
        in_flight_exports[md5] = true
        scan_timer = mp.add_periodic_timer(2.0, scan_tick)
        scan_tick()
    end

    -- ── Background export ─────────────────────────────────────────────────
    trigger_metadata_export = function(is_auto, force_method)
        local path = mp.get_property("path")
        if not path or path == "" then
            if not is_auto then mp.osd_message("No video playing", 2.0) end
            return
        end
        if not ctx.is_hdr_video() then
            if not is_auto then mp.osd_message("Not an HDR video", 2.0) end
            return
        end

        local md5 = get_path_md5(path)
        if not md5 then return end

        if in_flight_exports[md5] then
            if not is_auto then mp.osd_message("HDR curve export already in progress...", 2.5) end
            return
        end

        local marker_path = ctx.CACHE_DIR .. md5 .. ".failed"

        if is_auto then
            local finfo = utils.file_info(marker_path)
            -- Saved partial progress means a resumable scan: never block it.
            local partial = utils.file_info(ctx.CACHE_DIR .. md5 .. ".partial/state.json")
            if finfo and not partial and (os.time() - finfo.mtime) < 604800 then
                msg.info(string.format("Skipping auto-export for %s: recent failure marker exists", path))
                return
            end
        else
            os.remove(marker_path)
        end

        local method = force_method or options.analysis_method or "auto"
        if method ~= "auto" and method ~= "ffmpeg" and method ~= "dovi" and method ~= "hdr10plus" then
            method = "auto"
        end

        in_flight_exports[md5] = true
        if not is_auto then
            mp.osd_message(method == "ffmpeg" and "Running detailed pixel HDR analysis..." or "Exporting HDR metadata curve...", 3.5)
        end
        msg.info(string.format("%s background HDR curve export for: %s (method: %s)", is_auto and "Auto-triggering" or "Starting", path, method))

        local script_path = ctx.SCRIPT_DIR .. "/hdr_analyse.py"
        -- --detach: the scan runs as its own background process (own session, own
        -- log) and keeps going if mpv is closed. This call only launches it; the
        -- progress poller below follows <md5>.progress.json.
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { "python3", "-B", script_path, path, "--force", "--method", method, "--detach" }
        }, function(success, res, err)
            if success and res and res.status == 0 then
                msg.info("HDR scan running in the background (safe to close mpv)")
                start_scan_poll(path, md5, is_auto)
            else
                in_flight_exports[md5] = nil
                local err_txt = (res and res.stderr) or err or "Export failed"
                msg.error("Could not start HDR scan: " .. tostring(err_txt))
                write_fail_marker(marker_path, path, err_txt)
                if not is_auto then mp.osd_message("HDR export failed (check terminal/logs)", 3.0) end
            end
        end)
    end

    local function force_reapply()
        if not active_cabc or not options.enable_hdr_cabc then return end
        last_nits = -1
        last_linear_target = -1
        last_gain = -1
        local t = mp.get_property_number("time-pos", 0)
        if t then update_cabc_curve_playback(t) end
        rt_linear_current = rt_linear_target
        gain_lin_current = 1.0 / math.max(rt_gain_target, 1.0)
        step_runtime_smoothing()
    end

    -- ── Toggles ───────────────────────────────────────────────────────────
    local function toggle_hud()
        show_hud = not show_hud
        if not show_hud then
            overlay:remove()
            scan_overlay:remove()
            mp.osd_message("HDR Diagnostic HUD: OFF", 1.5)
        else
            update_osd(last_nits, last_gain)
            if scan_info then scan_tick() end
            mp.osd_message("HDR Diagnostic HUD: ON", 1.5)
        end
    end

    local function toggle_gain()
        gain_enabled = not gain_enabled
        local effective = 1.0
        if active_cabc and options.enable_hdr_cabc then
            force_reapply()
            effective = rt_gain_current
        else
            effective = (gain_enabled and last_gain and last_gain >= 1.0) and last_gain or 1.0
            push_shader_opts(effective)
            last_gain = effective
        end
        if not active_cabc or not options.enable_hdr_cabc then
            mp.osd_message(string.format("CABC Gain: %s (applies when CABC engages)", gain_enabled and "ACTIVE" or "BYPASSED"), 2.0)
        elseif gain_enabled then
            mp.osd_message(string.format("CABC Shader Gain: ACTIVE (%.2fx)", effective), 2.0)
        else
            mp.osd_message("CABC Shader Gain: BYPASSED (1.00x)", 2.0)
        end
        if active_cabc then update_osd(last_nits, effective) end
    end

    local function toggle_highlight_mode()
        options.preserve_highlights = not options.preserve_highlights
        if options.preserve_highlights then
            mp.osd_message("Highlights: PRESERVE (100% True Peak)", 2.0)
            msg.info("Highlight Mode: PRESERVE")
        else
            local pct = (options.avg_weight or 0.3) * 100
            mp.osd_message(string.format("Highlights: CONSISTENT (%.0f%% Avg Blended)", pct), 2.0)
            msg.info(string.format("Highlight Mode: CONSISTENT (%.0f%% avg blend)", pct))
        end
        schedule_curve_recompute()
    end

    reconcile_brightness_owner = function()
        if ctx.reset_brightness_state then ctx.reset_brightness_state() end
    end

    -- ── Public module interface ───────────────────────────────────────────
    local M = {}

    full_disengage = function(clear_curve_data)
        if clear_curve_data then stop_scan_poll() end
        if not active_cabc then return end
        if frame_timer then frame_timer:kill(); frame_timer = nil end
        if recompute_timer then recompute_timer:kill(); recompute_timer = nil end
        if hdr_gate_timer then hdr_gate_timer:kill(); hdr_gate_timer = nil end
        active_cabc = false
        if ctx.on_owner_active_changed then ctx.on_owner_active_changed() end
        detach_shader()
        overlay:remove()

        rt_gain_target  = 1.0
        rt_gain_current = 1.0
        gain_lin_current = 1.0
        rt_linear_target  = 1.0
        rt_linear_current = 1.0
        rt_last_step_t = 0.0
        last_gain = -1.0
        last_linear_target    = -1.0
        last_nits             = -1
        hdr_gate_warned       = false
        hdr_cache_t           = 0.0
        if clear_curve_data then
            raw_series = nil
            curve = nil
            n_points = 0
            ctx.invalidate_caches()
        end
    end

    local function try_engage(is_initial_load)
        if active_cabc or not options.enable_hdr_cabc or is_on_battery() then return false end
        if ctx.linear_brightness_available and not ctx.linear_brightness_available() then
            if is_initial_load then msg.warn("CABC: linear DisplayServices API unavailable; dynamic backlight disabled") end
            return false
        end
        local path = mp.get_property("path")
        if not path or path == "" then return false end

        if not ctx.is_hdr_video() then
            if is_initial_load then msg.info(string.format("CABC: engage skipped for %s -- not reported as HDR yet", path)) end
            return false
        end

        local loaded_curve = try_load_curve(path, false)
        if is_initial_load then
            msg.info(string.format("CABC: on_file_loaded path=%s hdr=%s curve_loaded=%s", path, tostring(ctx.is_hdr_video()), tostring(loaded_curve)))
        end

        if loaded_curve then
            reconcile_brightness_owner()
        else
            local md5 = get_path_md5(path)
            local st = md5 and not in_flight_exports[md5] and read_scan_status(md5) or nil
            if st and st.state ~= "done" and st.state ~= "failed"
                and st.time and (os.time() - st.time) <= 900 then
                msg.info("CABC: reattaching HUD to background HDR scan")
                start_scan_poll(path, md5, true)
            elseif is_initial_load and options.auto_export_hdr_curve then
                trigger_metadata_export(true)
            end
        end
        return loaded_curve
    end

    function M.on_file_loaded()
        full_disengage(true)

        local path = mp.get_property("path")
        if not path or path == "" or not options.enable_hdr_cabc or is_on_battery() then
            msg.info("CABC: skipping (no path, disabled, or on battery)")
            return
        end
        try_engage(true)
    end

    function M.is_enabled() return options.enable_hdr_cabc == true and not is_on_battery() end
    function M.is_active() return active_cabc == true end
    function M.uses_linear_write() return true end
    function M.get_panel_peak_nits() return display_peak_nits() end
    function M.get_nits_delta_threshold() return tonumber(options.backlight_write_threshold) or 0.25 end

    function M.on_property_changed()
        if not options.enable_hdr_cabc or is_on_battery() or not ctx.is_window_active() then return end
        if not active_cabc then
            try_engage(false)
            return
        end
        local t = mp.get_property_number("time-pos", 0)
        if t then update_cabc_curve_playback(t) end
    end

    function M.on_session_end()
        full_disengage(true)
    end

    function M.on_options_updated(list)
        if not list then return end

        local enabled_changed = list["enable_hdr_cabc"] ~= nil or list["disable_on_battery"] ~= nil

        if enabled_changed then
            if options.enable_hdr_cabc and not is_on_battery() then
                try_engage(false)
            else
                full_disengage(false)
            end
            reconcile_brightness_owner()
        end

        if list["display_peak_nits"] or list["min_panel"]
            or list["avg_weight"] or list["preserve_highlights"] ~= nil
            or list["hdr_peak_percentile"] ~= nil
            or list["scene_threshold_high"] ~= nil
            or list["backlight_lead_time"] ~= nil
            or list["backlight_rise_tau"] ~= nil
            or list["backlight_decay"] ~= nil
            or list["cut_confirm_samples"] ~= nil
            or list["hdr_despike_window"] ~= nil
            or list["backlight_write_threshold"] ~= nil
            or list["shader_delay"] ~= nil
            or list["backlight_sync_lead"] ~= nil
            or list["runtime_smooth_tau"] ~= nil
            or list["runtime_cut_tau_scale"] ~= nil
            or list["sync_shader_ramp"] ~= nil
            or list["cut_min_interval"] ~= nil
            or list["hdr_brightness"] ~= nil then
            schedule_curve_recompute()
            force_reapply()
            if active_cabc then update_osd(last_nits, last_gain) end
        end

        if list["show_hud"] ~= nil then
            show_hud = options.show_hud
            update_osd(last_nits, last_gain)
        end
    end

    function M.on_shutdown()
        full_disengage(false)
    end

    function M.reapply_current()
        if not active_cabc or not options.enable_hdr_cabc then return end
        ctx.invalidate_caches()
        force_reapply()
    end

    function M.suspend()
        if not active_cabc then return end
        if last_gain ~= 1.0 then
            push_shader_opts(1.0)
            last_gain = 1.0
        end
        rt_gain_target     = 1.0
        rt_gain_current    = 1.0
        gain_lin_current = 1.0
        rt_linear_target   = 1.0
        rt_linear_current  = ctx.get_linear_brightness()
        rt_last_step_t     = mp.get_time()
        last_linear_target = -1.0
        overlay:remove()
    end
    
    function M.get_state()
        return string.format("active=%s gain_enabled=%s nits=%.0f gain=%.3f",
            tostring(active_cabc), tostring(gain_enabled), last_nits, last_gain)
    end

    M.toggle_hud            = toggle_hud
    M.toggle_gain           = toggle_gain
    M.toggle_highlight_mode = toggle_highlight_mode
    M.trigger_export        = trigger_metadata_export

    mp.observe_property("user-data/battery", "bool", function()
        if not options.disable_on_battery then return end
        if is_on_battery() then
            if active_cabc then
                msg.info("CABC: disengaged (on battery)")
                full_disengage(false)
                reconcile_brightness_owner()
            end
        elseif options.enable_hdr_cabc then
            if try_engage(false) then
                reconcile_brightness_owner()
            end
        end
    end)

    M_ref = M
    return M
end