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

        -- ── Mode Enable ───────────────────────────────────────────────────
        hdr_cabc                       = true,
        sdr_cabc                       = false,
        disable_on_battery             = true,
        auto_export_hdr_curve          = false,
        live_buffer                    = false, -- Throttled buffered scan from current playback pos (HDR + SDR).
        live_buffer_secs               = 20.0,  -- Seconds to buffer ahead of playback before sleeping.
        force_gpu_peak_detect          = false, -- Force libplacebo hdr-compute-peak (maxRGB+avg) on DV/HDR10+ too.

        -- ── Highlight & Flash Protection ──────────────────────────────────
        preserve_highlights            = true,
        avg_weight                     = 0.3,
        hdr_despike_window             = 0.15,
        hdr_peak_percentile            = 99.995,

        -- ── Cut Detection Fallback ────────────────────────────────────────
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
        -- Offset (seconds, scaled by speed) for shader relative to backlight write (0.0 = exact 1:1 lock)
        shader_delay                   = 0.0,
        -- Media-time lead (seconds, scaled by speed) so 60 Hz polling + ~16ms pipeline latency
        -- lands right on the cut frame.
        backlight_sync_lead            = 0.016,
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

    local function static_sdr_linear()
        if ctx.get_static_sdr_linear then
            return ctx.get_static_sdr_linear()
        end
        return 0.2
    end

    local function cabc_eligible()
        local is_hdr = ctx.is_hdr_video()
        return (is_hdr and options.hdr_cabc) or ((not is_hdr) and options.sdr_cabc)
    end

    local function cabc_peak_nits()
        if ctx.is_hdr_video() then
            return display_peak_nits()
        end
        return math.max(1.0, static_sdr_linear() * display_peak_nits())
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
    local live_mode       = false
    local live_bytes      = 0
    local live_series     = nil
    local live_buf_mode   = false
    local live_buf_proc   = nil
    local live_buf_timer  = nil
    local live_buf_path   = nil
    local live_buf_md5    = nil
    local live_buf_dir    = nil
    local live_buf_bytes  = 0
    local live_buf_series = nil
    local live_buf_start  = 0.0
    local live_vo_mode    = false
    local live_vo_label   = "Live GPU"
    local last_vo_nits    = -1.0
    local saved_hdr_peak  = nil
    local saved_lp_opts   = nil

    local rt_gain_current = 1.0
    local gain_lin_current = 1.0
    local sh_linear_target = 1.0
    local rt_linear_target  = 1.0
    local rt_linear_current = 1.0
    local rt_last_step_t = 0.0
    local rt_cut_snap     = false
    local sh_cut_snap     = false
    local last_sample_idx = 0
    local last_sh_idx     = 0

    local show_hud        = options.show_hud

    -- ── HUD overlay ───────────────────────────────────────────────────────
    local overlay = mp.create_osd_overlay("ass-events")
    local last_osd_update_time = 0
    local scan_hud_state = nil

    local function fmt_dur(s)
        s = math.max(0, math.floor(tonumber(s) or 0))
        if s >= 3600 then
            return string.format("%dh %02dm", math.floor(s / 3600), math.floor((s % 3600) / 60))
        elseif s >= 60 then
            return string.format("%d min", math.ceil(s / 60))
        end
        return string.format("%d s", s)
    end

    local function make_bar(frac, length, fill_color, track_color)
        length = length or 22
        frac = math.max(0, math.min(1, frac))
        local filled = math.floor(frac * length + 0.5)
        local empty = length - filled
        fill_color = fill_color or "{\\c&H00FF66&}"
        track_color = track_color or "{\\c&H252525&}"
        return fill_color .. string.rep("█", filled) .. track_color .. string.rep("█", empty)
    end

    local function append_scan_lines(ass, compact)
        if not scan_hud_state then return end
        local st = scan_hud_state.st
        local stale_age = scan_hud_state.stale_age
        local state = st and st.state or "starting"
        local pct = tonumber(st and st.pct) or 0
        local header = "◐ Scan running in background"
        if stale_age then
            header = string.format("◐ Scan: no update for %s (Mac asleep, or stopped?)", fmt_dur(stale_age))
        end
        local info
        if state == "finalizing" then
            info = "Finalizing curve..."
        elseif st and st.eta_s then
            local spd = tonumber(st.speed) or 0
            if (st.total or 0) > 0 then
                info = string.format("ETA %s    %.1fx realtime    slice %d/%d",
                    fmt_dur(st.eta_s), spd, st.done or 0, st.total)
            else
                info = string.format("ETA %s    %.1fx realtime", fmt_dur(st.eta_s), spd)
            end
        elseif st and st.pct then
            info = "Estimating time left..."
        else
            info = "Preparing..."
        end

        if compact then
            table.insert(ass, string.format("\\N{\\fs12\\c&H00E5FF&}%s: {\\c&H888888&}[%s{\\c&H888888&}] {\\c&HFFFFFF&}%5.1f%%  {\\c&HCCCCCC&}%s",
                header, make_bar(pct / 100, 18, "{\\c&H00CCFF&}", "{\\c&H252525&}"), pct, info))
        else
            table.insert(ass, string.format("{\\fs15\\c&H00E5FF&}%s\\N", header))
            table.insert(ass, string.format("{\\fs13\\c&H888888&}[%s{\\c&H888888&}] {\\c&HFFFFFF&}%5.1f%%\\N",
                make_bar(pct / 100, 30, "{\\c&H00CCFF&}", "{\\c&H252525&}"), pct))
            table.insert(ass, string.format("{\\fs12\\c&HCCCCCC&}%s\\N", info))
            table.insert(ass, "{\\fs11\\c&H666666&}Safe to close mpv: the scan keeps running and resumes if interrupted.")
        end
    end

    local function update_osd(nits, gain, force)
        if not show_hud or (not active_cabc and not scan_hud_state) then
            overlay:remove()
            return
        end
        local now = mp.get_time()
        if not force and (now - last_osd_update_time < (options.osd_update_interval or 0.067)) then
            return
        end
        last_osd_update_time = now

        local ass = {}
        table.insert(ass, "{\\an7\\pos(30,30)\\fnMenlo\\bord2\\shad1\\3c&H000000&\\b1}")

        if active_cabc then
            if not nits or nits < 0 then nits = 0 end
            if not gain or gain < 1 then gain = 1 end

            local min_n = math.max(0.1, tonumber(options.min_panel) or 1.0)
            local max_n = ctx.is_hdr_video() and display_peak_nits() or cabc_peak_nits()
            local max_g = max_n / min_n

            local nits_frac = math.max(0, math.min(1, (nits - min_n) / math.max(1.0, max_n - min_n)))
            local bar_nits = make_bar(nits_frac, 22, "{\\c&H00FF66&}", "{\\c&H252525&}")
            local pct = nits_frac * 100

            local gain_frac = math.max(0, math.min(1, (gain - 1.0) / math.max(0.1, max_g - 1.0)))
            local bar_gain = make_bar(gain_frac, 22, "{\\c&H00CCFF&}", "{\\c&H252525&}")

            local db = 20 * math.log10(math.max(gain, 1.0))
            local status_str = gain_enabled and "{\\c&H00FF66&}[Active]" or "{\\c&H0000FF&}[Bypassed]"

            local mode_label = ctx.is_hdr_video() and "HDR" or "SDR"
            local source_tag = live_vo_mode and live_vo_label
                or (live_buf_mode and string.format("Live Buffer | %d pts", n_points or 0)
                or (live_mode and string.format("Live Scan | %d pts", n_points or 0)
                or string.format("Curve | %d pts", n_points or 0)))
            local header = string.format("● %s Dynamic Backlight [%s | Peak %.0fn]",
                mode_label, source_tag, cabc_peak_nits())

            local hl_mode = options.preserve_highlights and "Preserve"
                or string.format("Blend %.0f%%avg", (options.avg_weight or 0.3) * 100)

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
            append_scan_lines(ass, true)
        else
            append_scan_lines(ass, false)
        end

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

    local function is_on_battery()
        return options.disable_on_battery == true and mp.get_property_bool("user-data/battery", false)
    end

    local function attach_shader()
        if is_on_battery() or not cabc_eligible() then return false end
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
        -- Always clear cabc_gain even if another profile (e.g. [battery]) already
        -- removed the hook from glsl-shaders, so profile-restore=copy can never
        -- resurrect the hook with a stale boosted gain.
        mp.commandv("change-list", "glsl-shader-opts", "remove", "cabc_gain")
        if is_shader_present() then
            mp.commandv("change-list", "glsl-shaders", "remove", ctx.SHADER_PATH)
        end
        last_gain = -1
    end

    mp.observe_property("glsl-shaders", "native", function(_, shaders)
        shaders = shaders or {}
        local found = false
        for _, s in ipairs(shaders) do
            if s == ctx.SHADER_PATH then found = true; break end
        end
        if not active_cabc or not cabc_eligible() or is_on_battery() then
            if found then
                mp.commandv("change-list", "glsl-shader-opts", "remove", "cabc_gain")
                mp.commandv("change-list", "glsl-shaders", "remove", ctx.SHADER_PATH)
            end
            return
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
    local stop_live_buffer
    local start_live_buffer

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
            local v = math.max(1.0, vals[k])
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

        -- Step 2: cut detection (0 disables fallback jump detection; floor at 1.0 nit)
        local is_cut = {}
        local prev_for_cut = math.max(1.0, pct_vals[1])
        local min_gap = options.cut_min_interval or 0.3
        local last_cut_t = -1e9
        for i = 1, n_pts do
            local this_cut = series[i].cut or false
            local cur_v = math.max(1.0, pct_vals[i])
            if not this_cut and high_db > 0 and i > 1 and (times[i] - last_cut_t) >= min_gap then
                if is_confirmed_jump(pct_vals, i, prev_for_cut, high_db, confirm_n) then
                    this_cut = true
                end
            end
            if this_cut then last_cut_t = times[i] end
            is_cut[i] = this_cut
            prev_for_cut = cur_v
        end

        -- Step 3: blend with frame average
        local eff = {}
        for i = 1, n_pts do
            local a = series[i].a
            eff[i] = (1.0 - avg_weight) * pct_vals[i] + avg_weight * a
        end

        -- Step 4: comfort envelope -> Step 5: predictive lookahead -> Step 6: hardware smoothing
        local function run_envelope(src, tau)
            local out = {}
            local cur = math.max(floor_nits, math.min(max_nits, src[1]))
            out[1] = cur
            for i = 2, n_pts do
                local dt = math.max(0.001, times[i] - times[i - 1])
                local target = math.max(floor_nits, math.min(max_nits, src[i]))
                if is_cut[i] then
                    cur = target
                elseif target > cur then
                    cur = cur + (1.0 - math.exp(-dt / tau)) * (target - cur)
                else
                    cur = math.max(target, cur * (10.0 ^ (-(decay_rate * dt) / 20.0)))
                end
                out[i] = cur
            end
            return out
        end

        local comfort = run_envelope(eff, rise_tau)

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

        local hw_cmd = run_envelope(ahead, hw_tau)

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
            curve = build_curve_from_raw_series(raw_series, options.min_panel, cabc_peak_nits())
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

    local function resolve_path(path)
        if not path or path == "" then return nil end
        local test_path = path
        if test_path:sub(1, 1) ~= "/" then
            local cwd = mp.get_property("working-directory")
            if cwd and cwd ~= "" then
                test_path = utils.join_path(cwd, test_path)
            end
        end
        local buf = ctx.ffi.new("char[4096]")
        local ptr = ctx.ffi.C.realpath(test_path, buf)
        return ptr ~= nil and ctx.ffi.string(ptr) or test_path
    end

    -- ── MD5 of resolved path ──────────────────────────────────────────────
    local function get_path_md5(path)
        local resolved = resolve_path(path)
        if not resolved then return nil end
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

    -- ── Application path ──────────────────────────────────────────────────
    local function clamp_mode_nits(nits)
        local min_nits = math.max(0.1, tonumber(options.min_panel) or 1.0)
        local hw_peak = display_peak_nits()
        local mode_peak = cabc_peak_nits()
        return math.max(min_nits, math.min(mode_peak, nits)), hw_peak, mode_peak
    end

    local function apply_backlight_and_gain(target_nits, shader_nits)
        if not active_cabc or not cabc_eligible() then return end

        local bl_nits, hw_peak, mode_peak = clamp_mode_nits(target_nits)
        local sh_nits = shader_nits and clamp_mode_nits(shader_nits) or bl_nits

        if gain_enabled then
            rt_linear_target = bl_nits / hw_peak
            sh_linear_target = sh_nits / hw_peak
        else
            rt_linear_target = math.max(0.0005, mode_peak / hw_peak)
            sh_linear_target = rt_linear_target
        end

        last_nits = bl_nits
    end

    -- ── Runtime actuator step (60 Hz) ─────────────────────────────────────
    -- Backlight: sampled at t + backlight_sync_lead * speed (slightly early so
    --            DisplayServices/panel settling lands on the cut frame).
    -- Shader   : sampled at t - shader_delay * speed (default 0.0 = exact video
    --            sync) using the same smooth_step and cut snap.
    local function smooth_step(cur, target, dt)
        local gap = target - cur
        if math.abs(gap) <= 1e-6 then return target end
        local base_tau = options.runtime_smooth_tau or 0.04
        local cut_scale = options.runtime_cut_tau_scale or 0.15
        local rel = math.abs(gap) / math.max(math.abs(target), 0.001)
        local tau = (rel > 0.30) and (base_tau * cut_scale) or base_tau
        return cur + (1.0 - math.exp(-dt / math.max(1e-6, tau))) * gap
    end

    local function step_runtime_smoothing()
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

        local delta_linear = (options.backlight_write_threshold or 0.25) / peak
        if last_linear_target < 0 or math.abs(rt_linear_current - last_linear_target) > delta_linear then
            if ctx.set_linear_brightness(rt_linear_current, true) then
                last_linear_target = rt_linear_current
            end
        end

        -- shader: locked 1:1 to rt_linear_current when shader_delay == 0 so backlight * gain == peak
        local gain = 1.0
        if gain_enabled then
            if math.abs(options.shader_delay or 0.0) < 1e-4 then
                gain_lin_current = rt_linear_current
            elseif sh_cut_snap then
                gain_lin_current = sh_linear_target
                sh_cut_snap = false
            else
                gain_lin_current = smooth_step(gain_lin_current, sh_linear_target, dt)
            end
            local mode_peak = cabc_peak_nits()
            local desired = math.max(1.0, math.min(mode_peak / min_nits, (mode_peak / peak) / math.max(gain_lin_current, 0.0001)))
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

    local function crossed_cut(prev_idx, idx)
        if prev_idx <= 0 or idx == prev_idx then return false end
        if idx > prev_idx and (idx - prev_idx) <= 10 then
            for k = prev_idx + 1, idx do
                if curve[k] and curve[k].cut then return true end
            end
            return false
        end
        return math.abs(idx - prev_idx) > 10
    end

    local function pq_to_nits(pq)
        pq = math.max(0.0, math.min(1.0, tonumber(pq) or 0.0))
        if pq <= 0.0 then return 0.0 end
        local m1 = 0.1593017578125
        local m2 = 78.84375
        local c1 = 0.8359375
        local c2 = 18.8515625
        local c3 = 18.6875
        local p = pq ^ (1.0 / m2)
        local num = math.max(0.0, p - c1)
        local den = c2 - c3 * p
        if den <= 1e-9 then return 10000.0 end
        return 10000.0 * ((num / den) ^ (1.0 / m1))
    end

    local function restore_hdr_compute_peak()
        if saved_hdr_peak ~= nil then
            mp.set_property("hdr-compute-peak", saved_hdr_peak)
            saved_hdr_peak = nil
        end
        if saved_lp_opts ~= nil then
            mp.set_property("libplacebo-opts", saved_lp_opts)
            saved_lp_opts = nil
        end
    end

    local function read_live_vo_stats()
        local peak = mp.get_property_number("gpu-next-frame-peak", -1)
        local avg  = mp.get_property_number("gpu-next-frame-avg", -1)
        if peak and peak > 0 and avg and avg >= 0 then
            return peak, avg, "Live GPU"
        end

        local vo = mp.get_property_native("video-out-params")
        local vp = mp.get_property_native("video-params")

        if options.force_gpu_peak_detect then
            local vo_sr = vo and vo["scene-max-r"]
            if vo_sr and vo_sr > 0 then
                local p = math.max(vo_sr, vo["scene-max-g"] or 0, vo["scene-max-b"] or 0)
                local a = (vo["scene-avg"] and vo["scene-avg"] >= 0) and vo["scene-avg"] or p
                return p, a, "HDR10 Live (maxRGB)"
            end
        end

        -- 1. Dolby Vision RPU L1 (maxRGB-domain; prefer decoder-side video-params)
        local is_dv = (vo and vo["colormatrix"] == "dolbyvision")
            or (vp and vp["colormatrix"] == "dolbyvision")
        if is_dv then
            local max_pq = (vp and vp["max-pq-y"]) or (vo and vo["max-pq-y"])
            local avg_pq = (vp and vp["avg-pq-y"]) or (vo and vo["avg-pq-y"])
            if max_pq and max_pq > 0 then
                local p = pq_to_nits(max_pq)
                local a = (avg_pq and avg_pq >= 0) and pq_to_nits(avg_pq) or p
                return p, a, "Dolby Vision Live"
            end
        end

        -- 2. True maxRGB in nits: HDR10+ (video-params) or libplacebo hdr-compute-peak (video-out-params)
        local vp_sr = vp and vp["scene-max-r"]
        if vp_sr and vp_sr > 0 then
            local p = math.max(vp_sr, vp["scene-max-g"] or 0, vp["scene-max-b"] or 0)
            local a = (vp["scene-avg"] and vp["scene-avg"] >= 0) and vp["scene-avg"] or p
            return p, a, "HDR10+ Live"
        end

        local vo_sr = vo and vo["scene-max-r"]
        if vo_sr and vo_sr > 0 then
            local p = math.max(vo_sr, vo["scene-max-g"] or 0, vo["scene-max-b"] or 0)
            local a = (vo["scene-avg"] and vo["scene-avg"] >= 0) and vo["scene-avg"] or p
            return p, a, "HDR10 Live (maxRGB)"
        end

        return nil, nil, nil
    end

    local function update_cabc_live_vo()
        local peak, avg, label = read_live_vo_stats()
        if not peak then return false end
        if label then live_vo_label = label end
        local floor_nits = math.max(0.1, tonumber(options.min_panel) or 1.0)
        local max_nits = cabc_peak_nits()
        local avg_w = options.preserve_highlights and 0.0 or (options.avg_weight or 0.3)
        local raw = (1.0 - avg_w) * peak + avg_w * avg
        local nits = math.max(floor_nits, math.min(max_nits, raw))

        local high_db = options.scene_threshold_high or 12.0
        if high_db > 0 and last_vo_nits > 0 then
            local ratio = math.max(nits, 1.0) / math.max(last_vo_nits, 1.0)
            local db = 20.0 * math.log10(math.max(ratio, 1.0 / ratio))
            if db >= high_db then
                rt_cut_snap = true
                sh_cut_snap = true
            end
        end
        last_vo_nits = nits
        apply_backlight_and_gain(nits, nits)
        return true
    end

    -- ── Curve playback ────────────────────────────────────────────────────
    update_cabc_curve_playback = function(t)
        if not ctx.is_window_active() then return end
        if not active_cabc or not cabc_eligible() then return end
        if live_vo_mode then
            update_cabc_live_vo()
            return
        end
        if not t then return end
        if live_mode and curve and #curve > 0 and t > (curve[#curve].t + 0.5) then
            if not update_cabc_live_vo() then
                local fallback = cabc_peak_nits()
                apply_backlight_and_gain(fallback, fallback)
            end
            return
        end
        if live_buf_mode and curve and #curve > 0 and t > (curve[#curve].t + 0.5) then
            return
        end
        local paused = mp.get_property_bool("pause", false)
        local spd = math.max(0.1, tonumber(mp.get_property_number("speed", 1.0)) or 1.0)
        local lead_s = paused and 0.0 or ((options.backlight_sync_lead or 0.020) * spd)
        local sd_s = paused and 0.0 or ((options.shader_delay or 0.0) * spd)

        local bl_nits, bl_idx = sample_curve(t + lead_s)
        if not bl_nits then return end
        local sh_nits, sh_idx = sample_curve(t - sd_s)

        if crossed_cut(last_sample_idx, bl_idx) then rt_cut_snap = true end
        if sh_idx and crossed_cut(last_sh_idx, sh_idx) then sh_cut_snap = true end
        last_sample_idx = bl_idx
        if sh_idx then last_sh_idx = sh_idx end

        apply_backlight_and_gain(bl_nits, sh_nits)
    end

    local function ensure_frame_timer()
        if frame_timer then frame_timer:kill(); frame_timer = nil end
        frame_timer = mp.add_periodic_timer(1.0 / 60.0, function()
            if not ctx.is_window_active() or not active_cabc then return end
            local t = mp.get_property_number("time-pos", nil)
            if t or live_vo_mode then update_cabc_curve_playback(t) end
            step_runtime_smoothing()
        end)
    end

    local function reset_runtime_state(step_t)
        last_nits = -1
        last_gain = -1.0
        last_linear_target = -1.0
        last_vo_nits = -1.0
        rt_gain_current = 1.0
        gain_lin_current = 1.0
        sh_linear_target = 1.0
        rt_linear_target = 1.0
        rt_linear_current = 1.0
        rt_last_step_t = step_t
        rt_cut_snap = false
        sh_cut_snap = false
        last_sample_idx = 0
        last_sh_idx = 0
    end

    local function engage_live_vo_mode()
        if ctx.is_hdr_video() and (options.force_gpu_peak_detect or not read_live_vo_stats()) then
            local cur = mp.get_property("hdr-compute-peak", "auto")
            if cur == "no" then
                saved_hdr_peak = cur
                mp.set_property("hdr-compute-peak", "yes")
            end
            if options.force_gpu_peak_detect and saved_lp_opts == nil then
                saved_lp_opts = mp.get_property("libplacebo-opts", "")
                mp.commandv("change-list", "libplacebo-opts", "append", "tone_map_metadata=cie_y")
            end
        end
        if not attach_shader() then
            restore_hdr_compute_peak()
            return false
        end

        live_vo_mode = true
        live_vo_label = "Live GPU"
        live_mode = false
        active_cabc = true
        reset_runtime_state(mp.get_time())

        ctx.invalidate_caches()
        if ctx.on_owner_active_changed then ctx.on_owner_active_changed() end
        msg.info(string.format("CABC engaged: LIVE GPU mode (floor=%.0f, peak=%.0f)",
            options.min_panel, display_peak_nits()))
        update_cabc_live_vo()
        ensure_frame_timer()
        return true
    end

    -- ── Engage / disengage ────────────────────────────────────────────────
    engage_curve_mode = function(series_or_curve, curve_path, is_hot_swap)
        if not attach_shader() then return end

        live_vo_mode = false
        restore_hdr_compute_peak()
        raw_series = series_or_curve
        curve = build_curve_from_raw_series(raw_series, options.min_panel, cabc_peak_nits())
        n_points = #curve
        active_cabc = true
        reset_runtime_state(mp.get_time())

        ctx.invalidate_caches()
        if ctx.on_owner_active_changed then ctx.on_owner_active_changed() end

        msg.info(string.format("CABC engaged: %s mode, %d points from %s (floor=%.0f, peak=%.0f)",
            live_buf_mode and "LIVE BUFFER" or (live_mode and "LIVE SCAN" or "CURVE"),
            n_points, curve_path or "memory", options.min_panel, display_peak_nits()))

        if is_hot_swap then
            mp.osd_message(string.format("HDR Curve Applied (%d points)", n_points), 3.0)
        end

        local cur_t = mp.get_property_number("time-pos", 0)
        if cur_t then update_cabc_curve_playback(cur_t) end

        ensure_frame_timer()
    end

    local function cache_dir()
        return ctx.is_hdr_video() and ctx.CACHE_DIR or (ctx.CACHE_DIR .. "sdr/")
    end

    local function find_moved_curve(path, finfo, target_curve_path)
        local dir = cache_dir()
        local entries = utils.readdir(dir, "files")
        if not entries then return nil end
        local resolved = resolve_path(path)
        local _, bname = utils.split_path(path)
        for _, name in ipairs(entries) do
            if name:sub(-11) == ".curve.json" then
                local cand = dir .. name
                local f = io.open(cand, "r")
                if f then
                    local head = f:read(1024) or ""
                    f:close()
                    local h_path = head:match('"path"%s*:%s*"([^"]*)"')
                    local h_file = head:match('"file"%s*:%s*"([^"]*)"')
                    local h_size = tonumber(head:match('"src_size"%s*:%s*(%d+)'))
                    local path_match = resolved and h_path and h_path == resolved
                    local file_match = finfo and h_file == bname and h_size == finfo.size
                    if path_match or file_match then
                        if os.rename(cand, target_curve_path) then
                            msg.info("Relinked moved HDR curve: " .. name .. " -> " .. target_curve_path)
                            return io.open(target_curve_path, "r")
                        end
                        return io.open(cand, "r")
                    end
                end
            end
        end
        return nil
    end

    try_load_curve = function(path, is_hot_swap)
        local finfo = utils.file_info(path)
        local md5 = get_path_md5(path)
        if not md5 then return false end
        local dir = cache_dir()
        local curve_path = dir .. md5 .. ".curve.json"
        local file = io.open(curve_path, "r") or find_moved_curve(path, finfo, curve_path)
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

        if ctx.is_hdr_video() and type(data.source) == "string" then
            local baked_peak = tonumber(data.source:match("vs_placebo.-%((%d+)n%)"))
            local cur_peak = math.floor(display_peak_nits() + 0.5)
            if baked_peak and math.abs(baked_peak - cur_peak) >= 5 then
                msg.warn(string.format("CABC: cached curve was tone-mapped for %dn, current display_peak_nits is %dn (re-export with Alt+x to match)",
                    baked_peak, cur_peak))
            end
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
    local scan_timer = nil
    local scan_info = nil

    local function read_scan_status(md5)
        local f = io.open(cache_dir() .. md5 .. ".progress.json", "r")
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
        scan_hud_state = { st = st, stale_age = stale_age }
        if not active_cabc then
            update_osd(nil, nil, true)
        end
    end

    local function stop_scan_poll()
        if scan_timer then scan_timer:kill(); scan_timer = nil end
        scan_hud_state = nil
        if not active_cabc then overlay:remove() end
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

        local dir = cache_dir()
        local marker = dir .. info.md5 .. ".failed"
        local live_path = dir .. info.md5 .. ".live.jsonl"
        local lf = io.open(live_path, "r")
        if lf then
            local sz = lf:seek("end") or 0
            if sz < live_bytes then
                live_bytes = 0
                live_series = nil
            end
            if sz > live_bytes then
                lf:seek("set", live_bytes)
                local chunk = lf:read("*all")
                lf:close()
                if chunk and #chunk > 0 then
                    local last_nl = chunk:match(".*()\n")
                    if last_nl then
                        live_bytes = live_bytes + last_nl
                        live_series = live_series or {}
                        local added = 0
                        for line in chunk:sub(1, last_nl):gmatch("[^\r\n]+") do
                            local pt = utils.parse_json(line)
                            if pt and pt.t and pt.p and pt.a then
                                live_series[#live_series + 1] = pt
                                added = added + 1
                            end
                        end
                        if added > 0 and #live_series >= 8 and cabc_eligible() and not is_on_battery() then
                            stop_live_buffer()
                            if not active_cabc or live_vo_mode then
                                live_mode = true
                                engage_curve_mode(live_series, live_path, false)
                                reconcile_brightness_owner()
                            elseif live_mode then
                                raw_series = live_series
                                curve = build_curve_from_raw_series(raw_series, options.min_panel, cabc_peak_nits())
                                n_points = #curve
                            end
                        end
                    end
                end
            else
                lf:close()
            end
        end

        local st = read_scan_status(info.md5)
        local state = st and st.state or nil

        if state == "done" then
            local path, is_auto = info.path, info.is_auto
            os.remove(marker)
            stop_scan_poll()
            stop_live_buffer()
            live_mode = false
            live_bytes = 0
            live_series = nil
            msg.info("HDR scan finished")
            if cabc_eligible() and not is_on_battery() then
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
            live_mode = false
            live_bytes = 0
            live_series = nil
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

    -- ── Live Buffer (throttled lookahead from current pos, HDR + SDR) ───
    local function write_buffer_pos(dir, md5, t)
        if not dir or not md5 or not t then return end
        local f = io.open(dir .. md5 .. ".buffer.pos", "w")
        if f then
            f:write(string.format("%.3f\n", t))
            f:close()
        end
    end

    stop_live_buffer = function()
        if live_buf_timer then live_buf_timer:kill(); live_buf_timer = nil end
        if live_buf_proc then
            mp.abort_async_command(live_buf_proc)
            live_buf_proc = nil
        end
        if live_buf_dir and live_buf_md5 then
            os.remove(live_buf_dir .. live_buf_md5 .. ".buffer.jsonl")
            os.remove(live_buf_dir .. live_buf_md5 .. ".buffer.pos")
        end
        live_buf_mode = false
        live_buf_path = nil
        live_buf_md5 = nil
        live_buf_dir = nil
        live_buf_bytes = 0
        live_buf_series = nil
        live_buf_start = 0.0
    end

    local function live_buffer_tick()
        if not live_buf_path or mp.get_property("path") ~= live_buf_path then
            stop_live_buffer()
            return
        end
        local cur_t = mp.get_property_number("time-pos", nil)
        if cur_t then
            write_buffer_pos(live_buf_dir, live_buf_md5, cur_t)
            if cur_t < (live_buf_start - 2.0) then
                start_live_buffer(live_buf_path, cur_t)
                return
            end
        end

        local buf_file = live_buf_dir .. live_buf_md5 .. ".buffer.jsonl"
        local lf = io.open(buf_file, "r")
        if not lf then return end
        local sz = lf:seek("end") or 0
        if sz < live_buf_bytes then
            live_buf_bytes = 0
            live_buf_series = nil
        end
        if sz <= live_buf_bytes then
            lf:close()
            return
        end
        lf:seek("set", live_buf_bytes)
        local chunk = lf:read("*all")
        lf:close()
        if not chunk or #chunk == 0 then return end
        local last_nl = chunk:match(".*()\n")
        if not last_nl then return end

        live_buf_bytes = live_buf_bytes + last_nl
        live_buf_series = live_buf_series or {}
        local added = 0
        for line in chunk:sub(1, last_nl):gmatch("[^\r\n]+") do
            local pt = utils.parse_json(line)
            if pt and pt.t and pt.p and pt.a then
                live_buf_series[#live_buf_series + 1] = pt
                added = added + 1
            end
        end
        -- Trim samples far behind playback so curve rebuild stays O(1)
        if cur_t and #live_buf_series > 600 then
            local cutoff = cur_t - 30.0
            local keep_from = 1
            while keep_from < #live_buf_series and live_buf_series[keep_from].t < cutoff do
                keep_from = keep_from + 1
            end
            if keep_from > 1 then
                local trimmed = {}
                for i = keep_from, #live_buf_series do trimmed[#trimmed + 1] = live_buf_series[i] end
                live_buf_series = trimmed
            end
        end
        if added > 0 and #live_buf_series >= 6 and cabc_eligible() and not is_on_battery() then
            if not active_cabc or live_vo_mode then
                live_buf_mode = true
                engage_curve_mode(live_buf_series, buf_file, false)
                reconcile_brightness_owner()
            elseif live_buf_mode then
                raw_series = live_buf_series
                curve = build_curve_from_raw_series(raw_series, options.min_panel, cabc_peak_nits())
                n_points = #curve
            end
        end
    end

    start_live_buffer = function(path, start_pos)
        stop_live_buffer()
        if not path or path == "" or not cabc_eligible() or is_on_battery() then return false end
        local md5 = get_path_md5(path)
        if not md5 then return false end
        local dir = cache_dir()
        local pos = math.max(0.0, tonumber(start_pos) or mp.get_property_number("time-pos", 0) or 0.0)
        live_buf_path = path
        live_buf_md5 = md5
        live_buf_dir = dir
        live_buf_start = pos
        live_buf_bytes = 0
        live_buf_series = nil
        live_buf_mode = true
        write_buffer_pos(dir, md5, pos)

        local script_path = ctx.SCRIPT_DIR .. "/hdr_analyse.py"
        local target_peak_arg = tostring(math.floor(display_peak_nits() + 0.5))
        local buf_secs = tostring(math.max(5.0, tonumber(options.live_buffer_secs) or 20.0))
        local args = {
            "python3", "-B", script_path, path, "--live-stream",
            "--start", string.format("%.3f", pos),
            "--buffer-ahead", buf_secs,
            "--method", "auto",
            "--target-peak", target_peak_arg,
        }
        if not ctx.is_hdr_video() then args[#args + 1] = "--sdr" end

        local my_md5 = md5
        live_buf_proc = mp.command_native_async({
            name = "subprocess",
            playback_only = true,
            capture_stdout = false,
            capture_stderr = true,
            args = args,
        }, function(success, res, err)
            if live_buf_md5 == my_md5 then
                live_buf_proc = nil
                if not success or (res and res.status ~= 0 and not res.killed_by_us) then
                    msg.warn("CABC Live Buffer stopped: " .. tostring((res and res.stderr) or err or "unknown"))
                end
            end
        end)

        live_buf_timer = mp.add_periodic_timer(0.4, live_buffer_tick)
        msg.info(string.format("CABC: Live Buffer started at %.1fs (buffer=%.0fs)", pos, tonumber(buf_secs)))
        return true
    end

    -- ── Background export ─────────────────────────────────────────────────
    trigger_metadata_export = function(is_auto)
        local path = mp.get_property("path")
        if not path or path == "" then
            if not is_auto then mp.osd_message("No video playing", 2.0) end
            return
        end
        if (not ctx.is_hdr_video()) and not options.sdr_cabc then
            if not is_auto then mp.osd_message("SDR CABC disabled", 2.0) end
            return
        end

        local md5 = get_path_md5(path)
        if not md5 then return end

        if in_flight_exports[md5] then
            if not is_auto then mp.osd_message("HDR curve export already in progress...", 2.5) end
            return
        end

        local dir = cache_dir()
        local marker_path = dir .. md5 .. ".failed"

        if is_auto then
            local finfo = utils.file_info(marker_path)
            -- Saved partial progress means a resumable scan: never block it.
            local partial = utils.file_info(dir .. md5 .. ".partial/state.json")
            if finfo and not partial and (os.time() - finfo.mtime) < 604800 then
                msg.info(string.format("Skipping auto-export for %s: recent failure marker exists", path))
                return
            end
        else
            os.remove(marker_path)
        end

        in_flight_exports[md5] = true
        if not is_auto then
            mp.osd_message(ctx.is_hdr_video() and "Running vs_placebo HDR analysis..." or "Running SDR luminance analysis...", 3.5)
        end
        msg.info(string.format("%s background curve export for: %s", is_auto and "Auto-triggering" or "Starting", path))

        local script_path = ctx.SCRIPT_DIR .. "/hdr_analyse.py"
        local target_peak_arg = tostring(math.floor(display_peak_nits() + 0.5))
        -- --detach: the scan runs as its own background process (own session, own
        -- log) and keeps going if mpv is closed. This call only launches it; the
        -- progress poller below follows <md5>.progress.json.
        local args = { "python3", "-B", script_path, path, "--force", "--method", "auto",
                       "--target-peak", target_peak_arg, "--detach" }
        if not ctx.is_hdr_video() then args[#args + 1] = "--sdr" end
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = args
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
        if not active_cabc or not cabc_eligible() then return end
        last_nits = -1
        last_linear_target = -1
        last_gain = -1
        local t = mp.get_property_number("time-pos", 0)
        if t then update_cabc_curve_playback(t) end
        rt_linear_current = rt_linear_target
        gain_lin_current = sh_linear_target
        step_runtime_smoothing()
    end

    -- ── Toggles ───────────────────────────────────────────────────────────
    local function toggle_hud()
        show_hud = not show_hud
        if not show_hud then
            overlay:remove()
            mp.osd_message("HDR Diagnostic HUD: OFF", 1.5)
        else
            update_osd(last_nits, last_gain, true)
            mp.osd_message("HDR Diagnostic HUD: ON", 1.5)
        end
    end

    local function toggle_gain()
        gain_enabled = not gain_enabled
        local effective = 1.0
        if active_cabc and cabc_eligible() then
            force_reapply()
            effective = rt_gain_current
        else
            effective = (gain_enabled and last_gain and last_gain >= 1.0) and last_gain or 1.0
            push_shader_opts(effective)
            last_gain = effective
        end
        if not active_cabc or not cabc_eligible() then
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

    local function toggle_live_buffer()
        options.live_buffer = not options.live_buffer
        if options.live_buffer then
            local path = mp.get_property("path")
            if path and path ~= "" and cabc_eligible() and not is_on_battery() and (not active_cabc or live_vo_mode) then
                start_live_buffer(path)
                mp.osd_message("CABC Live Buffer: ON", 2.0)
            else
                mp.osd_message("CABC Live Buffer: Enabled", 2.0)
            end
        else
            local was_buf = live_buf_mode
            stop_live_buffer()
            if was_buf then
                full_disengage(false)
                try_engage(false)
            end
            mp.osd_message("CABC Live Buffer: OFF", 2.0)
        end
    end

    reconcile_brightness_owner = function()
        if ctx.reset_brightness_state then ctx.reset_brightness_state() end
    end

    -- ── Public module interface ───────────────────────────────────────────
    local M = {}

    full_disengage = function(clear_curve_data)
        if clear_curve_data then
            stop_scan_poll()
            stop_live_buffer()
        end
        if not active_cabc then return end
        if frame_timer then frame_timer:kill(); frame_timer = nil end
        if recompute_timer then recompute_timer:kill(); recompute_timer = nil end
        active_cabc = false
        restore_hdr_compute_peak()
        if ctx.on_owner_active_changed then ctx.on_owner_active_changed() end
        detach_shader()
        overlay:remove()

        reset_runtime_state(0.0)
        if clear_curve_data then
            raw_series = nil
            curve = nil
            n_points = 0
            live_mode = false
            live_bytes = 0
            live_series = nil
            live_vo_mode = false
            ctx.invalidate_caches()
        end
    end

    local function try_engage(is_initial_load)
        if active_cabc or not cabc_eligible() or is_on_battery() then return false end
        if ctx.linear_brightness_available and not ctx.linear_brightness_available() then
            if is_initial_load then msg.warn("CABC: linear DisplayServices API unavailable; dynamic backlight disabled") end
            return false
        end
        local path = mp.get_property("path")
        if not path or path == "" then return false end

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
            if not active_cabc and options.live_buffer and not (st and st.state ~= "done" and st.state ~= "failed") then
                start_live_buffer(path)
            end
            if not active_cabc and ctx.is_hdr_video() and engage_live_vo_mode() then
                reconcile_brightness_owner()
            end
        end
        return loaded_curve
    end

    function M.on_file_loaded()
        full_disengage(true)

        local path = mp.get_property("path")
        if not path or path == "" or not cabc_eligible() or is_on_battery() then
            msg.info("CABC: skipping (no path, disabled, or on battery)")
            return
        end
        try_engage(true)
    end

    function M.is_enabled() return cabc_eligible() and not is_on_battery() end
    function M.is_active() return active_cabc == true end
    function M.uses_linear_write() return true end

    function M.on_property_changed()
        if not cabc_eligible() or is_on_battery() or not ctx.is_window_active() then return end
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

        local enabled_changed = list["hdr_cabc"] ~= nil or list["sdr_cabc"] ~= nil or list["disable_on_battery"] ~= nil

        if enabled_changed then
            if cabc_eligible() and not is_on_battery() then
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

        if list["force_gpu_peak_detect"] ~= nil and live_vo_mode then
            restore_hdr_compute_peak()
            engage_live_vo_mode()
        end

        if list["show_hud"] ~= nil then
            show_hud = options.show_hud
            update_osd(last_nits, last_gain, true)
        end
    end

    function M.on_shutdown()
        full_disengage(false)
    end

    function M.reapply_current()
        if not active_cabc or not cabc_eligible() then return end
        ctx.invalidate_caches()
        force_reapply()
    end

    function M.suspend()
        if not active_cabc then return end
        if last_gain ~= 1.0 then
            push_shader_opts(1.0)
            last_gain = 1.0
        end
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
    M.toggle_live_buffer    = toggle_live_buffer
    M.trigger_export        = trigger_metadata_export

    mp.observe_property("user-data/battery", "bool", function()
        if not options.disable_on_battery then return end
        if is_on_battery() then
            if active_cabc then
                msg.info("CABC: disengaged (on battery)")
                full_disengage(false)
                reconcile_brightness_owner()
            end
        elseif cabc_eligible() then
            if try_engage(false) then
                reconcile_brightness_owner()
            end
        end
    end)

    mp.register_event("seek", function()
        if live_buf_mode and live_buf_path then
            local t = mp.get_property_number("time-pos", nil)
            if t and (t < live_buf_start - 1.0 or not curve or #curve == 0 or t > curve[#curve].t + 2.0) then
                start_live_buffer(live_buf_path, t)
                return
            end
        end
        if active_cabc and cabc_eligible() and ctx.is_window_active() then
            force_reapply()
        end
    end)

    mp.observe_property("time-pos", "number", function(_, t)
        if t and active_cabc and cabc_eligible() and ctx.is_window_active()
            and mp.get_property_bool("pause", false) then
            force_reapply()
        end
    end)

    M_ref = M
    return M
end