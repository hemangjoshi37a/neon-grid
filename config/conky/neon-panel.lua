-- Neon-Grid command panel (laptop screen): header, one sentence that says whether the machine is
-- fine (assess()), then a 4-column grid: processor, memory, graphics, temperature / apps, network,
-- storage / Claude usage, cooling, power. Colour: CYAN = the main series, MAGENTA = a second one,
-- AMBER and RED only for things that need attention.
-- Hover opens a card, a click pins it, buttons act through neon-act. Data comes from
-- neon-deck.txt and neon-apps.json, written by neon-deck.py.
--
-- Everything is drawn into a cached surface that is redrawn only when the data or the clock
-- changes or something moves; pointer effects are painted on top at full speed.
require 'cairo'
pcall(require, 'cairo_xlib')

local RUN = os.getenv('XDG_RUNTIME_DIR') or '/run/user/1000'
local PATH = RUN .. '/neon-deck.txt'
local HISTORY = 150
local SAMPLE_S = 2          -- seconds between collector samples
local FAST, IDLE = 1 / 120, 1 / 25  -- seconds per frame while something moves / while the pointer is on the panel
local REST = 1                       -- pointer elsewhere: one frame a second (each frame is a full-window repaint that
                                     -- screen sharing such as RustDesk has to send); a pointer event switches to FAST at once
local MOVE_S = 0.40         -- seconds for cards to open and close

local CYAN    = {0.00, 0.94, 1.00}
local MAGENTA = {1.00, 0.17, 0.84}
local GREEN   = {0.16, 1.00, 0.64}
local YELLOW  = {0.98, 0.97, 0.44}
local RED     = {1.00, 0.38, 0.33}
local ORANGE  = {1.00, 0.55, 0.26}
local TEXT    = {0.84, 0.96, 1.00}
local DIM     = {0.48, 0.53, 0.66}
local BG      = {0.031, 0.039, 0.078}
local WHITE   = {1, 1, 1}
local AMBER   = {1.00, 0.74, 0.20}   -- needs attention; RED: needs it now (neither follows the wallpaper)
local SOFT    = {0.66, 0.70, 0.80}   -- quiet text on the cards: DIM lifted further
local SANS, MONO = 'Neon Sans', 'JetBrains Mono'
-- one shared object: conky never frees these, so making one per text draw leaks GiBs a day
local EXT = cairo_text_extents_t:create()

-- wallpaper colours (neon-palette); without it the colours above are used
local ok_pal, make_pal = pcall(dofile, os.getenv('HOME') .. '/.config/conky/neon-palette.lua')
local refresh_palette = ok_pal and make_pal({CYAN = CYAN, MAGENTA = MAGENTA, TEXT = TEXT, DIM = DIM, BG = BG,
    GREEN = GREEN, YELLOW = YELLOW, ORANGE = ORANGE})
    or function() end
do  -- the glass lets bright wallpaper through: quiet text is lifted towards the normal text colour
    local plain = refresh_palette
    refresh_palette = function()
        plain()
        for i = 1, 3 do DIM[i] = DIM[i] + (TEXT[i] - DIM[i]) * 0.45; SOFT[i] = DIM[i] + (TEXT[i] - DIM[i]) * 0.35 end
    end
end
refresh_palette()

local mx, my = -1, -1       -- pointer position inside the panel, or -1
local inside_panel = false
local last_move = 0         -- time of the latest pointer event
local GA = 1                -- global alpha, used for fades
local dirty = true
local frame_dt = 0.01
local OTHER_BUTTON = {right = true, middle = true, back = true, forward = true, ['2'] = true, ['3'] = true,
    ['273'] = true, ['274'] = true}

local function inside(x, y, w, h) return mx >= x and mx <= x + w and my >= y and my <= y + h end
local function col(cr, c, a) cairo_set_source_rgba(cr, c[1], c[2], c[3], (a or 1) * GA) end
local function mix(a, b, t) return a + (b - a) * t end
local function clamp(v, a, b) return v < a and a or (v > b and b or v) end

-- ===== movement: cubic bezier curves (x1, y1, x2, y2 as in CSS) =====
local function bezier_table(x1, y1, x2, y2)
    local function at(a, b, u) return 3 * a * u * (1 - u) ^ 2 + 3 * b * u * u * (1 - u) + u ^ 3 end
    local out = {}
    for i = 0, 256 do
        local lo, hi = 0, 1
        for _ = 1, 22 do
            local m = (lo + hi) / 2
            if at(x1, x2, m) < i / 256 then lo = m else hi = m end
        end
        out[i] = at(y1, y2, (lo + hi) / 2)
    end
    return out
end
local OPENING = bezier_table(0.10, 0.80, 0.15, 1.00)   -- quick start, long soft landing
local BETWEEN = bezier_table(0.30, 0.00, 0.10, 1.00)   -- from one place to another
local SWEEP = bezier_table(0.45, 0.00, 0.25, 1.00)
local function curve(tbl, t)
    t = clamp(t, 0, 1) * 256
    local i = math.min(255, math.floor(t))
    return tbl[i] + (tbl[i + 1] - tbl[i]) * (t - i)
end
local function smooth(t) return curve(BETWEEN, t) end

-- moves o.x to a target along a curve; a new target starts from where it is now
local moving = false
local function tween(o, target, dt, secs, tbl)
    if o.x == nil then o.x, o.goal = target == 0 and 0 or 0, 0 end
    if target ~= o.goal then o.from, o.goal, o.t = o.x, target, 0 end
    if o.x == o.goal then return o.x end
    o.t = (o.t or 0) + dt / (secs or MOVE_S)
    if o.t >= 1 then o.x = o.goal else
        o.x = o.from + (o.goal - o.from) * curve(tbl or OPENING, o.t)
        moving = true
    end
    return o.x
end
-- follows the pointer (critically damped, so it never jumps when the aim changes mid-way)
local function follow(o, target, dt, w)
    o.x, o.v = o.x or 0, o.v or 0
    if o.x == target and o.v == 0 then return o.x end
    local d, ex = o.x - target, math.exp(-w * dt)
    local tmp = (o.v + w * d) * dt
    o.x, o.v = target + (d + tmp) * ex, (o.v - w * tmp) * ex
    if math.abs(o.x - target) < 0.0015 and math.abs(o.v) < 0.02 then o.x, o.v = target, 0
    else moving = true end
    return o.x
end

-- ===== clock: smooth seconds from /proc/uptime (10 ms steps) =====
local T, T_step = nil, IDLE
local function uptime()
    local f = io.open('/proc/uptime')
    if not f then return os.time() end
    local v = tonumber((f:read('l') or ''):match('%S+')) or 0
    f:close()
    return v
end
-- /proc/uptime only knows 10 ms steps, so the length of a frame is the average of the last ones; the clock
-- follows the real frame rate, whatever it is, and never jumps.
local tick
do
local ring, ring_n, ring_step = {}, 0, nil
function tick()
    local up = uptime()
    if not T or up - T > 0.25 or T - up > 0.12 or ring_step ~= T_step then
        local dt = T and clamp(up - T, 0.001, 0.02) or FAST
        if not T or math.abs(up - T) > 0.25 then T = up else T = T + dt end
        ring, ring_n, ring_step = {up}, 1, T_step
        return dt
    end
    ring_n = ring_n + 1
    ring[ring_n] = up
    local from = math.max(1, ring_n - 14)
    local est = ring_n > 6 and (up - ring[from]) / (ring_n - from) or T_step
    if ring_n > 400 then
        local keep = {}
        for i = ring_n - 15, ring_n do keep[#keep + 1] = ring[i] end
        ring, ring_n = keep, #keep
    end
    est = clamp(est, 0.003, 0.06)
    local dt = clamp(est + clamp((up - T) * 0.08, -0.25 * est, 0.25 * est), 0.001, 0.06)
    T = T + dt
    return dt
end
end

-- ===== text (sizes are remembered: measuring is the slow part) =====
local widths, fits, n_memo = {}, {}, 0
local function width_of(cr, s, face, size, bold)
    if size >= 18 and face == SANS then face = 'Neon Sans Display' end
    local k = face .. size .. (bold and 'b' or 'n') .. s
    local w = widths[k]
    if w then return w end
    cairo_select_font_face(cr, face, CAIRO_FONT_SLANT_NORMAL,
        bold and CAIRO_FONT_WEIGHT_BOLD or CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, size)
    cairo_text_extents(cr, s, EXT)
    w = EXT.x_advance
    n_memo = n_memo + 1
    if n_memo > 5000 then widths, fits, n_memo = {}, {}, 0 end
    widths[k] = w
    return w
end

-- draws text; returns its advance width. align: 'l', 'r', 'c'
local function text(cr, s, x, y, face, size, bold, c, a, align)
    if size >= 18 and face == SANS then face = 'Neon Sans Display' end
    local adv = width_of(cr, s, face, size, bold)
    if (a or 1) * GA < 0.01 then return adv end
    cairo_select_font_face(cr, face, CAIRO_FONT_SLANT_NORMAL,
        bold and CAIRO_FONT_WEIGHT_BOLD or CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, size)
    if align == 'r' then x = x - adv elseif align == 'c' then x = x - adv / 2 end
    cairo_new_path(cr)
    cairo_move_to(cr, x, y)
    col(cr, c, a)
    cairo_show_text(cr, s)
    cairo_new_path(cr)
    return adv
end

-- shortens a label to fit a width
local function fit(cr, s, face, size, bold, maxw)
    local k = size .. (bold and 'b' or 'n') .. math.floor(maxw) .. face .. s
    if fits[k] then return fits[k] end
    local out = s
    if width_of(cr, s, face, size, bold) > maxw then
        local n = utf8.len(s)
        local lo, hi = 0, n or #s
        while lo < hi do
            local m = (lo + hi + 1) // 2
            local cut = n and s:sub(1, (utf8.offset(s, m + 1) or #s + 1) - 1) or s:sub(1, m)
            if width_of(cr, cut .. '…', face, size, bold) <= maxw then lo = m else hi = m - 1 end
        end
        out = (n and s:sub(1, (utf8.offset(s, lo + 1) or #s + 1) - 1) or s:sub(1, lo)) .. '…'
    end
    fits[k] = out
    return out
end

local function rrect(cr, x, y, w, h, r)
    cairo_new_path(cr)
    cairo_arc(cr, x + w - r, y + r, r, -math.pi / 2, 0)
    cairo_arc(cr, x + w - r, y + h - r, r, 0, math.pi / 2)
    cairo_arc(cr, x + r, y + h - r, r, math.pi / 2, math.pi)
    cairo_arc(cr, x + r, y + r, r, math.pi, 3 * math.pi / 2)
    cairo_close_path(cr)
end

local function seg(cr, x1, y1, x2, y2)
    cairo_new_path(cr); cairo_move_to(cr, x1, y1); cairo_line_to(cr, x2, y2); cairo_stroke(cr)
end

local function dot(cr, x, y, r, c, a)
    cairo_new_path(cr); cairo_arc(cr, x, y, r, 0, 2 * math.pi); col(cr, c, a); cairo_fill(cr)
end

local function line(cr, x, y, w, h, s, hi, c, fill, width)
    local n = #s
    if n < 2 then return end
    hi = math.max(hi or 0, 0.0001)
    local function px(i) return x + (i - 1) * w / (n - 1) end
    local function py(v) return y + h - math.max(0, math.min(1, v / hi)) * h end
    if fill then
        cairo_new_path(cr)
        cairo_move_to(cr, px(1), y + h)
        for i = 1, n do cairo_line_to(cr, px(i), py(s[i])) end
        cairo_line_to(cr, px(n), y + h); cairo_close_path(cr)
        local g = cairo_pattern_create_linear(0, y, 0, y + h)
        cairo_pattern_add_color_stop_rgba(g, 0, c[1], c[2], c[3], 0.30 * GA)
        cairo_pattern_add_color_stop_rgba(g, 1, c[1], c[2], c[3], 0.0)
        cairo_set_source(cr, g); cairo_fill(cr); cairo_pattern_destroy(g)
    end
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
    for pass = 1, 2 do
        cairo_new_path(cr)
        cairo_move_to(cr, px(1), py(s[1]))
        for i = 2, n do cairo_line_to(cr, px(i), py(s[i])) end
        cairo_set_line_width(cr, pass == 1 and width + 3.5 or width)
        col(cr, c, pass == 1 and 0.15 or 1)
        cairo_stroke(cr)
    end
end

local function commas(v)
    local s = string.format('%d', math.floor(v + 0.5))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    return (out:gsub('^,', ''))
end

local function read_first(path)
    local f = io.open(path, 'r')
    if not f then return '' end
    local s = f:read('*l') or ''
    f:close()
    return s
end

local KERNEL = read_first('/proc/sys/kernel/osrelease')
local HOST = read_first('/proc/sys/kernel/hostname')

local GCACHE = os.getenv('HOME') .. '/.cache/neon-grid/'
local GAP_Y, GLASS_TINT = 22, 0.80   -- gap_y of neon-panel.conf; background colour over the glass
local glass_img, screen, glass_stamp
local function load_glass(head)
    local f = io.open(GCACHE .. 'screens.txt', 'r')     -- xrandr --listmonitors, written by start.sh
    if f then
        for l in f:lines() do
            local n, w, h, x, y = l:match('^%s*(%d+):%s+%S+%s+(%d+)/%d+x(%d+)/%d+%+(%d+)%+(%d+)')
            if n and tonumber(n) == head then screen = {w = tonumber(w), h = tonumber(h), x = tonumber(x), y = tonumber(y)} end
        end
        f:close()
    end
    f = io.open(GCACHE .. 'glass.png', 'rb')
    local size = f and f:seek('end') or 0
    if f then f:close() end
    if size == glass_stamp then return false end
    glass_stamp = size
    if glass_img then cairo_surface_destroy(glass_img) end
    glass_img = size > 0 and cairo_image_surface_create_from_png(GCACHE .. 'glass.png') or nil
    return true
end

-- ===== state =====
local raw, d, n = nil, nil, nil            -- file text, parsed rows, numbers
local hide = dofile(os.getenv('HOME') .. '/.config/conky/neon-hide.lua')
local vis, vis_moving, HIDDEN = 1, false, 0.25
local focus, pinned = nil, nil             -- name of the hovered / pinned card
local spr = {}                             -- card -> tween
local regions, plots = {}, {}
local sort_by, selected, confirm = 'cpu', nil, nil
local order = {}                           -- app ids in the order shown
local rowpos, meter = {}, {}               -- tweens for app rows and bars
local toast, toast_at, toast_tw = nil, 0, {}
local pending = {}                         -- fan / profile just asked for, until the machine reports it
local press = nil                          -- the thing just clicked flashes
local next_look = 0
local W, H = 1770, 996
local PAD, GAP = 18, 12
local BAND = 104                           -- the notices, below the header
local TOP = 180                            -- where the cards start: 180 with a notice, 104 without
local FOOT = 54

-- one glass tile: the blurred wallpaper, one even tint, light from above on its rim. Every card is one of
-- these and nothing lies behind them, so no box ever sits inside another. hot 0..1; main: colour of a problem
-- The tinted glass is prepared once for the whole window; a tile only cuts its piece out of it.
local sheet, sheet_key
local function tile(cr, x, y, w, h, r, hot, main)
    local ok = glass_img and cairo_surface_status(glass_img) == CAIRO_STATUS_SUCCESS and screen
    local key = table.concat({ok and glass_stamp or 0, W, H, BG[1], BG[2], BG[3], CYAN[1], CYAN[2], CYAN[3]}, ' ')
    if key ~= sheet_key then
        sheet_key = key
        if sheet then cairo_surface_destroy(sheet) end
        sheet = cairo_surface_create_similar(cairo_get_target(cr), CAIRO_CONTENT_COLOR_ALPHA, W, H)
        local c = cairo_create(sheet)
        if ok then
            local iw, ih = cairo_image_surface_get_width(glass_img), cairo_image_surface_get_height(glass_img)
            local k = math.max(screen.w / iw, screen.h / ih)
            cairo_save(c)
            cairo_translate(c, (screen.w - iw * k) / 2 - (screen.w - W) / 2, (screen.h - ih * k) / 2 - GAP_Y)
            cairo_scale(c, k, k)
            cairo_set_source_surface(c, glass_img, 0, 0); cairo_paint(c)
            cairo_restore(c)
        end
        local low = math.min(CYAN[1], CYAN[2], CYAN[3]) * 0.75          -- deep, in the hue of the wallpaper, never grey
        cairo_set_source_rgba(c, BG[1] * 0.6 + (CYAN[1] - low) * 0.16, BG[2] * 0.6 + (CYAN[2] - low) * 0.16,
            BG[3] * 0.6 + (CYAN[3] - low) * 0.16, ok and GLASS_TINT or 0.90)
        cairo_paint(c)
        cairo_destroy(c)
    end
    rrect(cr, x, y, w, h, r)
    cairo_set_source_surface(cr, sheet, 0, 0)
    if GA > 0.996 then cairo_fill(cr) else cairo_save(cr); cairo_clip(cr); cairo_paint_with_alpha(cr, GA); cairo_restore(cr) end
    if main then rrect(cr, x, y, w, h, r); col(cr, main, 0.10); cairo_fill(cr) end
    local lit = main or (hot > 0.02 and CYAN) or WHITE
    local p = cairo_pattern_create_linear(0, y, 0, y + math.min(h, 220))
    cairo_pattern_add_color_stop_rgba(p, 0, WHITE[1], WHITE[2], WHITE[3], (0.075 + 0.03 * hot) * GA)
    cairo_pattern_add_color_stop_rgba(p, 1, WHITE[1], WHITE[2], WHITE[3], 0.015 * GA)
    rrect(cr, x, y, w, h, r); cairo_set_source(cr, p); cairo_fill(cr); cairo_pattern_destroy(p)
    p = cairo_pattern_create_linear(0, y, 0, y + h)
    cairo_pattern_add_color_stop_rgba(p, 0, lit[1], lit[2], lit[3], (main and 0.55 or 0.20 + 0.60 * hot) * GA)
    cairo_pattern_add_color_stop_rgba(p, 1, lit[1], lit[2], lit[3], (main and 0.22 or 0.04 + 0.36 * hot) * GA)
    rrect(cr, x + 0.5, y + 0.5, w - 1, h - 1, r - 0.5); cairo_set_source(cr, p); cairo_set_line_width(cr, 1); cairo_stroke(cr)
    cairo_pattern_destroy(p)
end

local want_since = nil

-- The grid: four equal columns, three rows. An opened card takes room from its neighbours in
-- the same row and from the other rows, so it stays under the pointer and nothing is covered.
local GRID = {
    {h = 172, open = 152, {'cpu', 1, 1.50}, {'mem', 1, 1.50}, {'gpu', 1, 1.50}, {'temp', 1, 1.50}},
    {h = 344, open = 134, {'apps', 2, 1.16}, {'net', 1, 1.46}, {'disk', 1, 1.46}},
    {h = 198, open = 134, {'claude', 2, 1}, {'cool', 1, 1}, {'power', 1, 1}},   -- only taller: their switches must not slide sideways
}
local ROW_OF = {}
for r, row in ipairs(GRID) do for _, c in ipairs(row) do ROW_OF[c[1]] = r end end

local function layout(e)                   -- e: card -> 0..1
    local out = {}
    local iw, ih = W - 2 * PAD, H - TOP - FOOT - (#GRID - 1) * GAP
    local sumh, er = 0, {}
    for r, row in ipairs(GRID) do
        sumh = sumh + row.h
        er[r] = 0
        for _, c in ipairs(row) do er[r] = er[r] + (e[c[1]] or 0) end
    end
    local hs = {}
    for r, row in ipairs(GRID) do
        local v = row.h * ih / sumh + er[r] * row.open
        for q, other in ipairs(GRID) do
            if q ~= r then v = v - er[q] * other.open * row.h / (sumh - other.h) end
        end
        hs[r] = v
    end
    local y = TOP
    for r, row in ipairs(GRID) do
        local unit = (iw - 3 * GAP) / 4
        local base, total = {}, 0
        for i, c in ipairs(row) do
            base[i] = unit * c[2] + GAP * (c[2] - 1)
            total = total + base[i]
        end
        local x = PAD
        for i, c in ipairs(row) do
            local w = base[i] + (e[c[1]] or 0) * base[i] * (c[3] - 1)
            for q, o in ipairs(row) do
                if q ~= i then w = w - (e[o[1]] or 0) * base[q] * (o[3] - 1) * base[i] / (total - base[q]) end
            end
            out[c[1]] = {x = x, y = y, w = w, h = hs[r]}
            x = x + w + GAP
        end
        y = y + hs[r] + GAP
    end
    return out
end
local function at(g, x, y)
    for k, c in pairs(g) do
        if x >= c.x and x <= c.x + c.w and y >= c.y and y <= c.y + c.h then return k end
    end
end
local function retarget()
    local f = focus
    for _ = 1, 4 do
        local hit = at(layout(f and {[f] = 1} or {}), mx, my)
        if hit == f then break end
        if hit == nil then             -- in a gap: stay as we are unless outside the grid
            if my >= TOP and my <= H - FOOT and mx >= PAD and mx <= W - PAD then return end
            f = nil
            break
        end
        f = hit
    end
    if f ~= focus then focus = f; dirty = true end
end

-- ===== actions =====
local N                                    -- notices: what is hidden, and the question about hiding (below)
local ACT = os.getenv('HOME') .. '/.config/conky/neon-act'
local OPENS = {monitor = 'the system monitor', gpu = 'the graphics monitor', files = 'Files', disk = 'the disk usage map',
    network = 'network settings', power = 'power settings', settings = 'settings', usage = 'the usage page'}
local function act(what, arg)
    if what:match('^[%a]+$') and arg:match('^[%w_%-]+$') then
        os.execute("'" .. ACT .. "' " .. what .. ' ' .. arg .. ' >/dev/null 2>&1 &')
        next_look = 0
        if what == 'open' and OPENS[arg] then toast, toast_at = 'Opening ' .. OPENS[arg] .. '…', os.time()
        elseif what == 'fan' or what == 'profile' then pending[what] = {want = arg, till = (T or 0) + 6} end
    end
end
local function region(x, y, w, h, fn, r, c)
    regions[#regions + 1] = {x = x, y = y, w = w, h = h, fn = fn, r = r or 6, c = c or CYAN}
end
-- c: filled in that colour (the one main action); without it a quiet outlined button
local function button(cr, label, x, y, w, fn, h, c)
    h = h or 32
    rrect(cr, x, y, w, h, 8)
    col(cr, c or WHITE, c and 1 or 0.10); cairo_fill(cr)
    text(cr, label, x + w / 2, y + h / 2 + 4.5, SANS, 12.5, true, c and BG or TEXT, 1, 'c')
    if GA > 0.85 then region(x, y, w, h, fn, 8, c and WHITE or CYAN) end
end
local function bwidth(cr, label) return width_of(cr, label, SANS, 12.5, true) + 28 end
-- one of several: what = the neon-act word, now = what the machine reports
local function choice(cr, x, y, w, opts, now, what)
    local p = pending[what]
    if p and (p.want == now or (T or 0) > p.till) then pending[what] = nil; p = nil end
    local h, ow = 34, (w - 6) / #opts
    rrect(cr, x, y, w, h, h / 2); col(cr, WHITE, 0.07); cairo_fill(cr)
    for i, o in ipairs(opts) do
        local ox, on, soon = x + 3 + (i - 1) * ow, now == o[2] and not p, p and p.want == o[2]
        if on or soon then
            rrect(cr, ox, y + 3, ow, h - 6, h / 2 - 3); col(cr, CYAN, on and 1 or 0.25); cairo_fill(cr)
        end
        text(cr, o[1] .. (soon and '…' or ''), ox + ow / 2, y + h / 2 + 4.5, SANS, 12.5, on, on and BG or TEXT, 1, 'c')
        if GA > 0.85 then region(ox, y + 3, ow, h - 6, function() if now ~= o[2] then act(what, o[2]) end end, h / 2 - 3) end
    end
end

function conky_mouse(event)
    if vis < 0.5 and event.type ~= 'mouse_leave' then return false end
    local t = event.type
    last_move = T or 0
    if (t == 'mouse_move' or t == 'mouse_enter') and T_step ~= FAST then T_step = FAST; conky_set_update_interval(FAST) end
    if t == 'mouse_move' or t == 'mouse_enter' then
        mx, my = event.x or -1, event.y or -1
        if not inside_panel then want_since = T or 0 end
        inside_panel = true
        if d and T and want_since and T - want_since > 0.09 then retarget() end
    elseif t == 'mouse_leave' then
        mx, my = -1, -1
        inside_panel, focus = false, nil
    elseif t == 'button_down' and d and not OTHER_BUTTON[tostring(event.button)] then
        mx, my = event.x or -1, event.y or -1
        for i = #regions, 1, -1 do
            local r = regions[i]
            if inside(r.x, r.y, r.w, r.h) then
                press = {x = r.x, y = r.y, w = r.w, h = r.h, r = r.r, x0 = 0}
                r.fn(); dirty = true; return true
            end
        end
        if focus then pinned = pinned ~= focus and focus or nil; dirty = true end
        return true
    end
    return false
end

-- ===== pieces =====
-- small line pictures, s wide and high
local ICON
do
local function path(cr, x, y, k, pts, close)
    cairo_new_path(cr); cairo_move_to(cr, x + pts[1] * k, y + pts[2] * k)
    for i = 3, #pts, 2 do cairo_line_to(cr, x + pts[i] * k, y + pts[i + 1] * k) end
    if close then cairo_close_path(cr) end
end
local function circle(cr, x, y, r) cairo_new_path(cr); cairo_arc(cr, x, y, r, 0, 2 * math.pi) end
local PIC = {
    cpu = function(cr, x, y, k)
        rrect(cr, x + 3.5 * k, y + 3.5 * k, 9 * k, 9 * k, 1.5 * k); cairo_stroke(cr)
        rrect(cr, x + 6.5 * k, y + 6.5 * k, 3 * k, 3 * k, 0.5); cairo_fill(cr)
        for _, p in ipairs({5.5, 10.5}) do
            seg(cr, x + p * k, y + 1 * k, x + p * k, y + 3.5 * k); seg(cr, x + p * k, y + 12.5 * k, x + p * k, y + 15 * k)
            seg(cr, x + 1 * k, y + p * k, x + 3.5 * k, y + p * k); seg(cr, x + 12.5 * k, y + p * k, x + 15 * k, y + p * k)
        end
    end,
    mem = function(cr, x, y, k)
        rrect(cr, x + 1 * k, y + 4 * k, 14 * k, 7 * k, 1.2 * k); cairo_stroke(cr)
        for i = 0, 3 do seg(cr, x + (3.5 + i * 3) * k, y + 11 * k, x + (3.5 + i * 3) * k, y + 14 * k) end
        for i = 0, 2 do seg(cr, x + (4.5 + i * 3.5) * k, y + 6.5 * k, x + (4.5 + i * 3.5) * k, y + 8.5 * k) end
    end,
    gpu = function(cr, x, y, k)
        rrect(cr, x + 1 * k, y + 2.5 * k, 14 * k, 9 * k, 1.5 * k); cairo_stroke(cr)
        seg(cr, x + 8 * k, y + 11.5 * k, x + 8 * k, y + 14 * k); seg(cr, x + 5 * k, y + 14 * k, x + 11 * k, y + 14 * k)
    end,
    temp = function(cr, x, y, k)
        cairo_new_path(cr)
        cairo_arc(cr, x + 8 * k, y + 11.5 * k, 3.4 * k, -math.pi * 0.28, math.pi * 1.28)
        cairo_line_to(cr, x + 5.8 * k, y + 3.2 * k); cairo_arc(cr, x + 8 * k, y + 3.2 * k, 2.2 * k, math.pi, 2 * math.pi)
        cairo_close_path(cr); cairo_stroke(cr)
        circle(cr, x + 8 * k, y + 11.5 * k, 1.5 * k); cairo_fill(cr); seg(cr, x + 8 * k, y + 6 * k, x + 8 * k, y + 11 * k)
    end,
    apps = function(cr, x, y, k)
        for i = 0, 1 do for j = 0, 1 do rrect(cr, x + (2 + i * 7) * k, y + (2 + j * 7) * k, 5 * k, 5 * k, 1.2 * k); cairo_stroke(cr) end end
    end,
    net = function(cr, x, y, k)
        path(cr, x, y, k, {5, 2, 5, 13}); cairo_stroke(cr); path(cr, x, y, k, {2, 10, 5, 13.3, 8, 10}); cairo_stroke(cr)
        path(cr, x, y, k, {11, 14, 11, 3}); cairo_stroke(cr); path(cr, x, y, k, {8.5, 5.5, 11, 2.7, 14, 5.5}); cairo_stroke(cr)
    end,
    disk = function(cr, x, y, k)
        rrect(cr, x + 2.5 * k, y + 1.5 * k, 11 * k, 13 * k, 1.8 * k); cairo_stroke(cr)
        circle(cr, x + 8 * k, y + 6.6 * k, 2.8 * k); cairo_stroke(cr); seg(cr, x + 5 * k, y + 12 * k, x + 7.5 * k, y + 12 * k)
    end,
    claude = function(cr, x, y, k)
        for i = 0, 3 do
            local a = i * math.pi / 4
            seg(cr, x + (8 - 6 * math.cos(a)) * k, y + (8 - 6 * math.sin(a)) * k, x + (8 + 6 * math.cos(a)) * k, y + (8 + 6 * math.sin(a)) * k)
        end
    end,
    cool = function(cr, x, y, k)
        circle(cr, x + 8 * k, y + 8 * k, 1.5 * k); cairo_fill(cr)
        for i = 0, 2 do
            local a = i * 2 * math.pi / 3
            cairo_new_path(cr); cairo_arc(cr, x + (8 + 3.8 * math.cos(a)) * k, y + (8 + 3.8 * math.sin(a)) * k, 2.7 * k, 0, 2 * math.pi); cairo_stroke(cr)
        end
    end,
    power = function(cr, x, y, k) path(cr, x, y, k, {9, 1.5, 3.5, 9, 7.5, 9, 6.5, 14.5, 12.5, 6.5, 8.5, 6.5}, true); cairo_stroke(cr) end,
    ok = function(cr, x, y, k) path(cr, x, y, k, {3, 8.5, 6.5, 12, 13, 4.5}); cairo_stroke(cr) end,
    x = function(cr, x, y, k) path(cr, x, y, k, {4, 4, 12, 12}); cairo_stroke(cr); path(cr, x, y, k, {12, 4, 4, 12}); cairo_stroke(cr) end,
    again = function(cr, x, y, k)
        cairo_new_path(cr); cairo_arc(cr, x + 8 * k, y + 8 * k, 5.6 * k, -math.pi * 0.15, math.pi * 1.55); cairo_stroke(cr)
        path(cr, x, y, k, {13.9, 1.9, 13.6, 5.6, 9.9, 5.3}); cairo_stroke(cr)
    end,
    warn = function(cr, x, y, k)
        path(cr, x, y, k, {8, 1.8, 15, 14, 1, 14}, true); cairo_stroke(cr)
        seg(cr, x + 8 * k, y + 6.3 * k, x + 8 * k, y + 9.6 * k); circle(cr, x + 8 * k, y + 11.9 * k, 0.9 * k); cairo_fill(cr)
    end,
    open = function(cr, x, y, k) path(cr, x, y, k, {4, 6, 8, 10, 12, 6}); cairo_stroke(cr) end,
    go = function(cr, x, y, k) path(cr, x, y, k, {6, 4, 10, 8, 6, 12}); cairo_stroke(cr) end,
    down = function(cr, x, y, k) path(cr, x, y, k, {8, 2, 8, 13}); cairo_stroke(cr); path(cr, x, y, k, {3.5, 9, 8, 13.5, 12.5, 9}); cairo_stroke(cr) end,
    up = function(cr, x, y, k) path(cr, x, y, k, {8, 14, 8, 3}); cairo_stroke(cr); path(cr, x, y, k, {3.5, 7, 8, 2.5, 12.5, 7}); cairo_stroke(cr) end,
}
ICON = function(cr, name, x, y, s, c, a, width)
    cairo_set_line_width(cr, width or 1.6); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND); cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)
    col(cr, c, a); PIC[name](cr, x, y, s / 16); cairo_new_path(cr)
end
end

local issues, state, alarm = {}, {}, {}    -- what needs attention, worst first; its colour by card / by problem
-- dark backing (text stays readable on any wallpaper), title with picture; only the card of the main
-- problem gets a coloured frame
local function card(cr, g, title, icon, e, name, note)
    local x, y, w, h = g.x, g.y, g.w, g.h
    local main = issues[1] and issues[1].card == name and issues[1].c
    tile(cr, x, y, w, h, 14, e, main)
    ICON(cr, icon, x + 15, y + 13, 16, state[name] or CYAN, 1)
    local tx = x + 40 + text(cr, title, x + 40, y + 26, SANS, 14, true, TEXT, 1, 'l')
    if pinned == name then
        rrect(cr, tx + 12, y + 11, 104, 21, 10.5); col(cr, CYAN, 0.9); cairo_fill(cr)
        ICON(cr, 'ok', tx + 20, y + 15, 12, BG, 1, 2)
        text(cr, 'Kept open', tx + 38, y + 26, SANS, 11.5, true, BG, 1, 'l')
    elseif e > 0.5 then
        text(cr, 'click to keep open', tx + 12, y + 26, SANS, 11.5, false, SOFT, smooth((e - 0.5) * 2), 'l')
    elseif note then text(cr, note, tx + 10, y + 26, SANS, 11.5, false, SOFT, 1 - 2 * e, 'l') end
end

-- remembers a bar value and moves it smoothly while somebody is looking
local draws = 0
local function moved(key, v)
    local o = meter[key]
    if not o then o = {x = v, goal = v}; meter[key] = o end
    o.seen = draws
    if not inside_panel then o.x, o.goal = v, v; return v end
    return tween(o, v, frame_dt, 0.55, BETWEEN)
end

local function bar(cr, x, y, w, h, frac, c, mark)
    frac = clamp(frac, 0, 1)
    rrect(cr, x, y, w, h, h / 2); col(cr, WHITE, 0.12); cairo_fill(cr)
    if frac > 0.004 then rrect(cr, x, y, math.max(h, w * frac), h, h / 2); col(cr, c, 1); cairo_fill(cr) end
    if mark then
        local px = x + w * clamp(mark, 0, 1)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        cairo_set_line_width(cr, 5); col(cr, BG, 0.9); seg(cr, px, y - 4, px, y + h + 4)
        cairo_set_line_width(cr, 2); col(cr, WHITE, 1); seg(cr, px, y - 4, px, y + h + 4)
    end
end

-- history chart over the last five minutes, newest on the right
local function chart(cr, x, y, w, h, series, lo, hi, e, opts)
    opts = opts or {}
    cairo_set_line_width(cr, 1)
    local steps = h > 90 and 4 or 2
    for k = 0, steps do
        if k == 0 or h > 44 then
            col(cr, WHITE, k == 0 and 0.12 or 0.05); seg(cr, x, y + h - h * k / steps, x + w, y + h - h * k / steps)
        end
    end
    local step = w / (HISTORY - 1)
    local function py(v) return y + h - clamp((v - lo) / math.max(hi - lo, 0.001), 0, 1) * h end
    for _, s in ipairs(series) do
        local v, c = s[1], s[2]
        local m = #v
        if m > 1 then
            local function px(i) return x + w - (m - i) * step end
            cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
            if s.fill then
                cairo_new_path(cr); cairo_move_to(cr, px(1), y + h)
                for i = 1, m do cairo_line_to(cr, px(i), py(v[i])) end
                cairo_line_to(cr, px(m), y + h); cairo_close_path(cr)
                local p = cairo_pattern_create_linear(0, y, 0, y + h)
                cairo_pattern_add_color_stop_rgba(p, 0, c[1], c[2], c[3], 0.34 * GA)
                cairo_pattern_add_color_stop_rgba(p, 1, c[1], c[2], c[3], 0.02 * GA)
                cairo_set_source(cr, p); cairo_fill(cr); cairo_pattern_destroy(p)
            end
            cairo_new_path(cr); cairo_move_to(cr, px(1), py(v[1]))
            for i = 2, m do cairo_line_to(cr, px(i), py(v[i])) end
            cairo_set_line_width(cr, 1.8); col(cr, c, 1); cairo_stroke(cr)
            dot(cr, px(m) - 1, py(v[m]), 5, BG, 0.9); dot(cr, px(m) - 1, py(v[m]), 3.4, c, 1)
        end
    end
    if opts.fmt and e > 0.4 and h > 50 then       -- the scale: its top and its middle
        local a = smooth((e - 0.4) / 0.5)
        for _, f in ipairs({1, 0.5}) do
            local s = opts.fmt(lo + (hi - lo) * f)
            local tw = width_of(cr, s, SANS, 11, false)
            rrect(cr, x, y + h - h * f + 1, tw + 8, 15, 3); col(cr, BG, 0.6 * a); cairo_fill(cr)
            text(cr, s, x + 4, y + h - h * f + 13, SANS, 11, false, TEXT, a, 'l')
        end
    end
    if opts.name and e > 0.97 then
        plots[#plots + 1] = {x = x, y = y, w = w, h = h, s = series, lo = lo, hi = hi, fmt = opts.read or opts.fmt,
            who = opts.who}
    end
end

local function head(cr, label, x, y, al) text(cr, label, x, y, SANS, 12, true, SOFT, 1, al or 'l') end
local function fact(cr, label, value, x, y, w, c)
    text(cr, label, x, y, SANS, 12, false, SOFT, 1, 'l')
    local room = w - width_of(cr, label, SANS, 12, false) - 10
    local v = fit(cr, value, SANS, 12, true, c and room - 18 or room)
    local adv = text(cr, v, x + w, y, SANS, 12, true, c or TEXT, 1, 'r')
    if c then ICON(cr, 'warn', x + w - adv - 18, y - 11, 13, c, 1) end
end
-- a legend key: short line in the series colour, then words in text colour
local function key(cr, label, x, y, c)
    cairo_set_line_width(cr, 3); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND); col(cr, c, 1); seg(cr, x + 1, y - 4, x + 11, y - 4)
    return 17 + text(cr, label, x + 17, y, SANS, 11.5, false, TEXT, 1, 'l')
end
local function bars_list(cr, x, y, w, items, n_max, c, f, top, step)
    step = step or 20
    for i = 1, math.min(n_max, #items) do
        local it = items[i]
        local yy = y + (i - 1) * step
        text(cr, fit(cr, it[1], SANS, 12, false, w * 0.46), x, yy, SANS, 12, false, TEXT, 1, 'l')
        bar(cr, x + w * 0.49, yy - 7, w * 0.51 - 62, 5, it[2] / math.max(top, 0.001), it[3] or c)
        text(cr, f(it[2]), x + w, yy, SANS, 12, true, TEXT, 1, 'r')
    end
end

local function mib(v) return v >= 1024 and string.format('%.1f GB', v / 1024) or string.format('%.0f MB', v) end
local function rate(k) return k >= 1024 and string.format('%.1f MB/s', k / 1024) or string.format('%.0f KB/s', k) end
local function gib(v) return string.format('%.1f GB', v) end
local function pct(v) return string.format('%.0f%%', v) end
local function deg(v) return string.format('%.0f°', v) end
local function span(s)
    s = math.max(0, math.floor(s))
    if s >= 86400 then return string.format('%d d %d h', s // 86400, s % 86400 // 3600) end
    if s >= 3600 then return string.format('%d h %d min', s // 3600, s % 3600 // 60) end
    return string.format('%d min', s // 60)
end
local function about(days)
    if days < 0.9 then local h = math.max(1, math.floor(days * 24 + 0.5)); return h == 1 and 'about an hour' or string.format('about %d hours', h) end
    if days < 1.3 then return 'about a day' end
    if days < 1.75 then return 'about a day and a half' end
    return string.format('about %d days', math.floor(days + 0.5))
end
local function stats(t)
    local lo, hi, s = math.huge, -math.huge, 0
    for _, v in ipairs(t) do lo, hi, s = math.min(lo, v), math.max(hi, v), s + v end
    if #t == 0 then return 0, 0, 0 end
    return lo, hi, s / #t
end
local function recent(t, k)                -- average of the last k samples, so one spike is not a problem
    local s, m = 0, 0
    for i = math.max(1, #t - k + 1), #t do s, m = s + t[i], m + 1 end
    return m > 0 and s / m or 0
end
local function pairs_of(t)
    local o = {}
    for i = 1, #(t or {}) - 1, 2 do o[#o + 1] = {t[i], tonumber(t[i + 1]) or 0} end
    return o
end

-- ===== is everything fine? =====
-- drive health as the drives report it: life left (NVMe 'percent used'), spare blocks, errors, warnings
local function drive_state(s)
    local life, spare, thresh = tonumber(s[2]) or -1, tonumber(s[3]) or 100, tonumber(s[4]) or 0
    if (tonumber(s[9]) or 0) > 0 or (tonumber(s[8]) or 0) > 0 or spare < thresh then return RED, 'reports errors' end
    if life >= 0 and life <= 20 then return AMBER, string.format('%d%% of its life left', life) end
    return nil, life >= 0 and string.format('%d%% of its life left', life) or 'healthy'
end
local function disk_pace()                 -- GB added per day, days until full (or nil)
    local x = d.diskx or {}
    local grew, hrs = tonumber(x[3] or ''), tonumber(x[4] or '')
    if not grew or not hrs or hrs <= 1 then return nil end
    local perday = -grew / hrs * 24        -- the collector gives the change of free space
    return perday, perday > 0.5 and (n.disk[2] or 0) / perday or nil, -grew, hrs
end
-- where a usage limit is heading: share at the reset, or seconds until it runs out
local function forecast(p, reset, window)
    local now = os.time()
    if p <= 1 or reset <= now then return nil end
    local f = clamp(1 - (reset - now) / window, 0.001, 1)
    if f <= 0.03 then return nil end
    local proj = p / f
    if proj > 100 then return proj, (100 - p) / (p / (f * window)) end
    return proj
end

-- ===== notices that were hidden =====
-- 'now': hidden until the problem has been gone for a minute, or gets worse. 'always': until it is brought back
-- here, or becomes urgent (red) when it was not. Kept in a file, so a restart does not bring them back.
N = {file = os.getenv('HOME') .. '/.config/neon-grid/notices', hid = {}, fold = {x = 1, goal = 1}, list = false}
do
    local f = io.open(N.file, 'r')
    if f then
        for l in f:lines() do
            local k, how, sev, chip = l:match('^(%a+)\t(%a+)\t(%d)\t(.*)$')
            if k then N.hid[k] = {how = how, sev = tonumber(sev), chip = chip} end
        end
        f:close()
    end
end
function N.save()
    local f = io.open(N.file .. '.tmp', 'w')
    if not f then return end
    for k, h in pairs(N.hid) do f:write(k, '\t', h.how, '\t', h.sev, '\t', h.chip, '\n') end
    f:close(); os.rename(N.file .. '.tmp', N.file)
end
function N.count() local c = 0; for _ in pairs(N.hid) do c = c + 1 end return c end
function N.hide(o, how)
    N.hid[o.key] = {how = how, sev = o.sev, chip = o.chip, at = T}
    N.ask = nil
    toast, toast_at = how == 'always' and 'Hidden. Bring it back at the bottom of the panel.' or 'Hidden until it changes', os.time()
    N.save(); N.look()
end
function N.back(k) N.hid[k] = nil; if N.count() == 0 then N.list = false end; N.save(); N.look() end
function N.sift(list)                      -- takes the hidden ones out; forgets what is over or got worse
    local out, seen, changed = {}, {}, false
    for _, i in ipairs(list) do
        local h = N.hid[i.key]
        seen[i.key] = true
        if h then h.at = T end
        if h and i.sev > h.sev then N.hid[i.key], changed, h = nil, true, nil end
        if not h then out[#out + 1] = i end
    end
    for k, h in pairs(N.hid) do
        h.at = h.at or T
        if h.how == 'now' and not seen[k] and T - h.at > 60 then N.hid[k], changed = nil, true end
    end
    if changed then N.save() end
    if N.ask and not seen[N.ask.key] then N.ask = nil end
    if N.count() == 0 then N.list = false end
    return out
end
function N.refresh()
    N.asked = {at = T, stamp = d and d.stamp and d.stamp[1]}
    act('refresh', 'now')
end
function N.told()                          -- new numbers have come after "check again"
    if N.asked and d and d.stamp and d.stamp[1] ~= N.asked.stamp then
        N.asked = nil
        toast = string.format('Checked again: %.0f GB free on the disk, %.1f GB of memory free', n.disk[2] or 0, n.memx[3] or 0)
        toast_at = os.time()
    elseif N.asked and T - N.asked.at > 8 then
        N.asked = nil; toast, toast_at = 'No new numbers came: the collector (neon-deck) does not answer', os.time()
    end
end
function N.open() return #issues > 0 or N.list end

local held = {}
local function assess()
    local list = {}
    local function add(sev, k, card, title, sub, chip, label, fn)
        list[#list + 1] = {sev = sev, c = sev == 2 and RED or AMBER, key = k, card = card, title = title, sub = sub, chip = chip,
            label = label, fn = fn, rank = #list}
    end
    for _, s in ipairs(d.ssd or {}) do
        local c = drive_state(s)
        if c == RED then
            add(2, 'drive', 'disk', 'A drive reports errors: copy your files soon', (s[1] or 'One drive') .. ' says it may fail.', 'Drive errors',
                'Open Files', function() act('open', 'files') end)
        end
    end
    local used, free = n.disk[1] or 0, n.disk[2] or 0
    if used > 0 then
        local perday, left, grew, hrs = disk_pace()
        local when = left and left < 30 and ', full in ' .. about(left) or ''
        local sub = string.format('%.0f%% of %.0f GB is used%s.', math.min(used, 99), n.disk[3] or 0,
            grew and grew > 0.05 and string.format('; %.1f GB more than %.0f hours ago', grew, hrs) or '')
        -- what counts is the room that is left: 20 GB are plenty, also when they are only 2% of a big disk
        local total = n.disk[3] or 0
        if free < math.min(10, total * 0.05) or (free < 25 and left and left < 1.5) then
            add(2, 'disk', 'disk', string.format('Disk almost full: %.1f GB left%s', free, when), sub, 'Disk almost full', 'See what fills it',
                function() act('open', 'disk') end)
        elseif free < math.min(18, total * 0.10) or (free < 60 and left and left < 4) then
            add(1, 'disk', 'disk', string.format('Disk filling up: %.0f GB left%s', free, when), sub, 'Disk filling up', 'See what fills it',
                function() act('open', 'disk') end)
        end
    end
    local hot = recent(n.h_ctemp, 5)
    if hot >= 85 then
        local max = d.fan and d.fan[5] == 'MAX'
        add(hot >= 92 and 2 or 1, 'temp', 'temp', string.format('Processor hot: %.0f°', hot), 'It slows itself down near 100°. Busiest: ' ..
            ((d.topcpu or {})[1] or '?') .. '.', 'Processor hot', not max and 'Fans to maximum' or 'See the apps',
            max and function() sort_by, order, pinned = 'cpu', {}, 'apps' end or function() act('fan', 'MAX') end)
    end
    local M = n.memx
    local avail, swap = M[3] or 99, (M[5] or 0) > 0 and (M[4] or 0) / M[5] or 0
    local function by_memory() sort_by, order, pinned = 'ram', {}, 'apps' end
    local big = (d.topmem or {})[1]
    if avail < 2 then
        add(avail < 1 and 2 or 1, 'mem', 'mem', string.format('Memory almost full: %.1f GB left', avail), big and 'The biggest app is ' .. big .. '.' or '',
            'Memory almost full', 'Biggest apps', by_memory)
    elseif swap > 0.97 then
        add(1, 'swap', 'mem', 'The memory overflow (swap) is full', string.format('%.1f GB of real memory is still available. The biggest app is %s.',
            avail, big or '?'), 'Swap is full', 'Biggest apps', by_memory)
    end
    local b = d.bat or {}
    local charge = tonumber(b[1]) or 100
    if b[2] == 'Discharging' and charge <= 25 then
        local watts = tonumber(b[3]) or 0
        add(charge <= 12 and 2 or 1, 'bat', 'power', string.format('Battery low: %.0f%%%s', charge,
            watts > 0.5 and ', ' .. span((tonumber(b[6]) or 0) / watts * 3600) .. ' left' or ''), 'Plug the charger in.', 'Battery low',
            (d.prof or {})[1] ~= 'power-saver' and 'Save power' or nil, function() act('profile', 'power-saver') end)
    end
    local vram = (n.gpu[2] or 0) / math.max(1, n.gpu[3] or 1)
    if vram > 0.95 then
        add(1, 'vram', 'gpu', string.format('Graphics memory almost full: %s left', mib((n.gpu[3] or 0) - (n.gpu[2] or 0))),
            'Most of it is used by ' .. ((d.topgpu or {})[1] or '?') .. '.', 'Graphics memory full', 'See what uses it', function() act('open', 'gpu') end)
    end
    if recent(n.h_cpu, 30) > 92 then
        add(1, 'cpu', 'cpu', 'Processor fully busy for a minute', 'Busiest: ' .. ((d.topcpu or {})[1] or '?') .. '.', 'Processor busy', 'See the apps',
            function() sort_by, order, pinned = 'cpu', {}, 'apps' end)
    end
    local c = d.claude
    if c then
        for _, l in ipairs({{tonumber(c[3]) or -1, tonumber(c[4]) or 0, 7 * 86400, 'weekly'}, {tonumber(c[1]) or -1, tonumber(c[2]) or 0, 5 * 3600, '5-hour'}}) do
            local _, out = forecast(l[1], l[2], l[3])
            if l[2] > os.time() and (l[1] >= 90 or out) then
                add(1, 'claude', 'claude', out and string.format("Claude's %s limit runs out in %s", l[4], span(out))
                    or string.format("Claude's %s limit is %.0f%% used", l[4], l[1]),
                    string.format('%.0f%% is used and it resets in %s.', l[1], span(l[2] - os.time())), 'Claude limit',
                    'Open usage page', function() act('open', 'usage') end)
                break
            end
        end
    end
    -- a problem stays for some seconds after its value goes back, so the sentence does not flicker
    local seen = {}
    for _, i in ipairs(list) do seen[i.key] = true; held[i.key] = {i = i, at = T} end
    for k, h in pairs(held) do
        if not seen[k] then if T - h.at < 8 then list[#list + 1] = h.i else held[k] = nil end end
    end
    table.sort(list, function(p, q) if p.sev ~= q.sev then return p.sev > q.sev end return p.rank < q.rank end)
    list = N.sift(list)
    issues, state, alarm = list, {}, {}
    for i = #list, 1, -1 do state[list[i].card], alarm[list[i].key] = list[i].c, list[i].c end
end

N.look = function() if d then assess() end; dirty = true end
-- a round button with only a picture on it
local function knob(cr, name, x, y, fn, c, turn)
    dot(cr, x + 15, y + 15, 15, WHITE, 0.10)
    if turn then
        cairo_save(cr); cairo_translate(cr, x + 15, y + 15); cairo_rotate(cr, turn); ICON(cr, name, -8, -8, 16, c or TEXT, 1); cairo_restore(cr)
    else ICON(cr, name, x + 7, y + 7, 16, c or TEXT, 1) end
    if GA > 0.85 then region(x, y, 30, 30, fn, 15) end
end
local function again_turn() return N.asked and (T - N.asked.at) * 7 or nil end

local function draw_verdict(cr)
    local x, y, w, h = PAD, BAND, W - 2 * PAD, 64
    local top = issues[1]
    local ask = N.ask
    local c = ask and ask.c or top and not N.list and top.c or CYAN
    tile(cr, x, y, w, h, 14, 0, not N.list and (ask or top) and c)
    local title, sub, pic
    local right = x + w - 15
    if N.list then                                     -- everything that is hidden, to bring it back
        title, sub, pic = 'Hidden notices', 'Click one to see it again.', 'ok'
        right = right - 30
        knob(cr, 'x', right, y + 17, function() N.list = false; N.look() end)
        right = right - 12
        local keys = {}
        for k in pairs(N.hid) do keys[#keys + 1] = k end
        table.sort(keys)
        for _, k in ipairs(keys) do
            local o = N.hid[k]
            local words = o.chip .. (o.how == 'always' and ', always' or ', for now')
            local cw = width_of(cr, words, SANS, 12.5, true) + 46
            right = right - cw
            rrect(cr, right, y + 14, cw, 36, 8); col(cr, WHITE, 0.10); cairo_fill(cr)
            ICON(cr, 'again', right + 11, y + 24, 15, CYAN, 1)
            text(cr, words, right + 34, y + 36.5, SANS, 12.5, true, TEXT, 1, 'l')
            region(right, y + 14, cw, 36, function() N.back(k) end, 8)
            right = right - 8
        end
    elseif ask then                                    -- how long to hide it
        title = string.format('Hide "%s"?', ask.chip)
        sub = ask.sev == 2 and 'For now: until it has been solved. Always: until you bring it back at the bottom of the panel.'
            or 'For now: until it changes. Always: it only returns if it becomes urgent, or when you bring it back.'
        pic = 'warn'
        for _, b in ipairs({{'Cancel', function() N.ask = nil; dirty = true end}, {'Hide always', function() N.hide(ask, 'always') end},
            {'Hide for now', function() N.hide(ask, 'now') end, CYAN}}) do
            local bw = bwidth(cr, b[1]) + 8
            right = right - bw
            button(cr, b[1], right, y + 14, bw, b[2], 36, b[3])
            right = right - 8
        end
    elseif top then
        title, sub, pic = top.title, top.sub, top.card == 'temp' and 'temp' or 'warn'
        local function wants(o) return function() N.ask = o; o.till = T + 20; dirty = true end end
        right = right - 30
        knob(cr, 'x', right, y + 17, wants(top))
        right = right - 38
        knob(cr, 'again', right, y + 17, N.refresh, nil, again_turn())
        right = right - 12
        if top.label then
            local bw = bwidth(cr, top.label) + 8
            right = right - bw
            button(cr, top.label, right, y + 14, bw, top.fn, 36, c)
            right = right - 12
        end
        local shown = math.min(#issues, 4)
        if #issues > shown then
            right = right - text(cr, string.format('+%d', #issues - shown), right, y + 37, SANS, 12.5, true, TEXT, 1, 'r') - 10
        end
        for i = shown, 2, -1 do
            local o = issues[i]
            local cw = width_of(cr, o.chip, SANS, 12.5, true) + 74
            right = right - cw
            rrect(cr, right, y + 14, cw, 36, 8); col(cr, WHITE, 0.10); cairo_fill(cr)
            ICON(cr, 'warn', right + 11, y + 24, 15, o.c, 1)
            text(cr, o.chip, right + 34, y + 36.5, SANS, 12.5, true, TEXT, 1, 'l')
            ICON(cr, 'x', right + cw - 25, y + 25, 14, SOFT, 1)
            region(right, y + 14, cw - 34, 36, function() pinned = pinned ~= o.card and o.card or nil end, 8)
            region(right + cw - 34, y + 14, 34, 36, wants(o), 8)
            right = right - 8
        end
        if shown > 1 then right = right - text(cr, 'Also', right - 4, y + 36.5, SANS, 12.5, false, SOFT, 1, 'r') - 16 end
    else return end
    dot(cr, x + 38, y + h / 2, 21, c, 0.20)
    ICON(cr, pic, x + 27, y + h / 2 - (pic == 'ok' and 11 or 12), 22, c, 1, 2.2)
    local room = right - (x + 74) - 10
    text(cr, fit(cr, title, SANS, 20, true, room), x + 74, y + 29, SANS, 20, true, TEXT, 1, 'l')
    text(cr, fit(cr, sub, SANS, 13, false, room), x + 74, y + 50, SANS, 13, false, SOFT, 1, 'l')
end

-- ===== row 1: the four vital signs share one frame =====
local function vital(cr, name, g, e, o)
    card(cr, g, o.title, o.icon, e, name)
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    local c = state[name]
    ICON(cr, 'open', x + w - 12, y + 14, 14, SOFT, 1)
    text(cr, o.value, x + w - 22, y + 31, SANS, 24, true, TEXT, 1, 'r')
    local lw = mix(w, w * 0.47, e)                                -- the left part when open
    bar(cr, x, y + 42, w, 6, moved(name, o.pct) / 100, alarm[name] or CYAN)
    local rw = width_of(cr, o.right, SANS, 12.5, false)
    if e < 0.5 then text(cr, o.right, x + w, y + 69, SANS, 12.5, false, SOFT, 1 - 2 * e, 'r') end
    local lx = x
    if c then ICON(cr, 'warn', x, y + 57, 14, c, 1); lx = x + 20 end
    text(cr, fit(cr, o.line, SANS, 12.5, true, mix(w - rw - 14, lw, e) - (lx - x)), lx, y + 69, SANS, 12.5, true, TEXT, 1, 'l')
    local a = smooth((e - 0.35) / 0.6)
    if a > 0 then
        local old = GA; GA = GA * a
        cairo_save(cr); cairo_rectangle(cr, g.x, g.y, g.w, g.h); cairo_clip(cr)
        fact(cr, o.more, o.right, x, y + 92, lw)
        for i, f in ipairs(o.facts) do fact(cr, f[1], f[2], x, y + 92 + i * 20, lw, f[3]) end
        o.detail(x + lw + 28, y + 69, w - lw - 28)
        cairo_restore(cr)
        GA = old
    end
    local top = y + mix(80, 102 + #o.facts * 20, e)
    local ch = y + h - 28 - top
    if ch > 16 then
        local old = GA; GA = GA * clamp((ch - 16) / 10, 0, 1)
        chart(cr, x, top, lw, ch, o.series, o.lo, o.hi, e, {fmt = o.fmt, name = name, who = o.who, read = o.read})
        GA = old
    end
    if h > 100 then
        local adv = text(cr, 'Last 5 min', x, y + h - 10, SANS, 11.5, false, SOFT, 1, 'l')
        if o.keys then
            local kx = x + adv + 16
            for _, k in ipairs(o.keys) do kx = kx + key(cr, k[1], kx, y + h - 10, k[2]) + 14 end
        end
        text(cr, o.note, x + lw, y + h - 10, SANS, 11.5, false, SOFT, 1, 'r')
    end
end

local function draw_vitals(cr, G, E)
    local lo, hi, av = stats(n.h_cpu)
    local L = n.load
    local threads = n.cpu[2] or 0
    vital(cr, 'cpu', G.cpu, E.cpu, {title = 'Processor', icon = 'cpu', pct = n.cpu[1] or 0, value = pct(n.cpu[1] or 0),
        line = 'Busiest: ' .. ((d.topcpu or {})[1] or 'nothing'), more = 'Speed now', right = string.format('%.1f GHz', L[4] or 0),
        facts = {{'Top speed', string.format('%.1f GHz', L[5] or 0)},
            {'Threads in demand', string.format('%.1f of %d', L[1] or 0, threads), (L[1] or 0) > math.max(threads, 1) and AMBER or nil},
            {'The same over 15 min', string.format('%.1f', L[3] or 0)},
            {'Programs / threads', string.format('%d / %s', L[6] or 0, commas(L[7] or 0))},
            {'Lowest / highest', string.format('%.0f / %.0f%%', lo, hi)}},
        series = {{n.h_cpu, CYAN, fill = true}}, lo = 0, hi = 100, fmt = pct, who = d.who_cpu,
        note = string.format('average %.0f%%, peak %.0f%%', av, hi),
        detail = function(x, y, w)
            head(cr, string.format('Each of the %d threads', #n.cores), x, y)
            local cw = (w + 4) / math.max(1, #n.cores)
            for i, v in ipairs(n.cores) do
                local bx, bh = x + (i - 1) * cw, 56
                rrect(cr, bx, y + 10, cw - 4, bh, 3); col(cr, CYAN, 0.16); cairo_fill(cr)
                local fh = math.max(3, bh * v / 100)
                rrect(cr, bx, y + 10 + bh - fh, cw - 4, fh, math.min(3, fh / 2)); col(cr, CYAN, 1); cairo_fill(cr)
            end
            head(cr, 'Busiest apps', x, y + 94)
            text(cr, '100% = one thread', x + w, y + 94, SANS, 11.5, false, SOFT, 1, 'r')
            local t = pairs_of(d.topcpu)
            bars_list(cr, x, y + 117, w, t, 6, CYAN, pct, t[1] and t[1][2] or 1, 21)
        end})

    local M = n.memx
    local swap_full = (M[5] or 0) > 0 and (M[4] or 0) / M[5] or 0
    lo, hi, av = stats(n.h_mem)
    vital(cr, 'mem', G.mem, E.mem, {title = 'Memory', icon = 'mem', pct = n.mem[1] or 0, value = pct(n.mem[1] or 0),
        line = gib(M[3] or 0) .. ' available' .. (swap_full > 0.97 and ', swap full' or ''),
        more = 'In use', right = string.format('%.1f of %.1f GB', n.mem[2] or 0, n.mem[3] or 0),
        facts = {{'Used by apps', gib(M[1] or 0)}, {'File cache (freed when needed)', gib(M[2] or 0)},
            {'Overflow on disk (swap)', string.format('%.1f of %.1f GB', M[4] or 0, M[5] or 0), swap_full > 0.9 and AMBER or nil},
            {'Biggest app', (d.topmem or {'-'})[1]}, {'Lowest / highest', string.format('%.0f / %.0f%%', lo, hi)}},
        series = {{n.h_mem, CYAN, fill = true}}, lo = 0, hi = 100, fmt = pct, who = d.who_mem, read = pct,
        note = string.format('average %.0f%%, peak %.0f%%', av, hi),
        detail = function(x, y, w)
            head(cr, 'Where it goes', x, y)
            local total = math.max(n.mem[3] or 1, 0.1)
            local apps, cached = M[1] or 0, math.max(0, math.min(M[2] or 0, total - (M[1] or 0)))
            local bx = x
            rrect(cr, x, y + 10, w, 12, 4); col(cr, WHITE, 0.14); cairo_fill(cr)
            for _, p in ipairs({{apps, CYAN}, {cached, MAGENTA}}) do
                local pw = w * p[1] / total
                if pw > 6 then rrect(cr, bx, y + 10, pw - 2, 12, 4); col(cr, p[2], 1); cairo_fill(cr) end
                bx = bx + pw
            end
            local kx = x + key(cr, 'apps', x, y + 42, CYAN) + 16
            kx = kx + key(cr, 'file cache', kx, y + 42, MAGENTA) + 16
            key(cr, 'free ' .. gib(math.max(0, total - apps - cached)), kx, y + 42, SOFT)
            head(cr, 'Biggest apps', x, y + 76)
            local t = pairs_of(d.topmem)
            bars_list(cr, x, y + 99, w, t, 6, CYAN, mib, t[1] and t[1][2] or 1, 21)
        end})

    local X = n.gpux
    lo, hi, av = stats(n.h_gpu)
    local idle = (X[2] or 0) > 0 and (X[3] or 0) > 0 and X[2] / X[3] < 0.25
    vital(cr, 'gpu', G.gpu, E.gpu, {title = 'Graphics', icon = 'gpu', pct = n.gpu[1] or 0, value = pct(n.gpu[1] or 0),
        line = string.format('Memory %.1f of %.1f GB', (n.gpu[2] or 0) / 1024, (n.gpu[3] or 0) / 1024), more = 'NVIDIA now',
        right = string.format('%.0f°, %.0f W', n.temp[2] or 0, X[1] or 0),
        facts = {{'Speed', string.format('%.0f of %.0f MHz%s', X[2] or 0, X[3] or 0, idle and ', idling' or '')},
            {'Power state', ((d.gpux or {})[4] or '?') .. (({P0 = ' (full speed)', P8 = ' (resting)'})[(d.gpux or {})[4] or ''] or '')},
            {'Radeon 780M (built in)', pct(X[5] or 0)},
            {'Lowest / highest', string.format('%.0f / %.0f%%', lo, hi)}},
        series = {{n.h_gpu, CYAN, fill = true, 'NVIDIA'}, {n.h_rgpu, MAGENTA, 'Radeon'}}, lo = 0, hi = 100, fmt = pct,
        keys = {{'NVIDIA', CYAN}, {'Radeon', MAGENTA}}, note = E.gpu > 0.2 and '' or string.format('average %.0f%%', av),
        detail = function(x, y, w)
            head(cr, 'Graphics memory', x, y)
            fact(cr, 'NVIDIA', mib(n.gpu[2] or 0) .. ' of ' .. mib(n.gpu[3] or 0), x, y + 22, w)
            bar(cr, x, y + 29, w, 5, (n.gpu[2] or 0) / math.max(1, n.gpu[3] or 1), state.gpu or CYAN)
            fact(cr, 'Radeon', mib(X[6] or 0) .. ' of ' .. mib(X[7] or 1), x, y + 54, w)
            bar(cr, x, y + 61, w, 5, (X[6] or 0) / math.max(1, X[7] or 1), MAGENTA)
            head(cr, 'NVIDIA memory by app', x, y + 94)
            local t = pairs_of(d.topgpu)
            bars_list(cr, x, y + 117, w, t, 4, CYAN, mib, t[1] and t[1][2] or 1, 21)
            if #t == 0 then text(cr, 'No app is using it.', x, y + 117, SANS, 12, false, SOFT, 1, 'l') end
            local bw = bwidth(cr, 'Graphics monitor')
            button(cr, 'Graphics monitor', x + w - bw, y + 206, bw, function() act('open', 'gpu') end)
        end})

    local S = pairs_of(d.sens)
    table.sort(S, function(a, b) return a[2] > b[2] end)
    lo, hi, av = stats(n.h_ctemp)
    local hot = 0
    for _, v in ipairs(n.h_ctemp) do if v >= 85 then hot = hot + SAMPLE_S end end
    local ssd = 0
    for _, s in ipairs(S) do if s[1]:match('^SSD') then ssd = math.max(ssd, s[2]) end end
    local t0 = n.temp[1] or 0
    local mode = ({AUTO = 'automatic', BETTER_AUTO = 'smart', MAX = 'maximum'})[d.fan and d.fan[5] or ''] or '?'
    vital(cr, 'temp', G.temp, E.temp, {title = 'Temperature', icon = 'temp', pct = t0, value = deg(t0),
        line = t0 >= 92 and 'Very hot' or (t0 >= 85 and 'Hot' or (t0 >= 70 and 'Warm, normal under load' or 'Normal')), more = 'Others',
        right = string.format('graphics %.0f°, drives %.0f°', n.temp[2] or 0, ssd),
        facts = {{'Above 85°', hot == 0 and 'not in the last 5 min' or string.format('%d s of the last 5 min', hot), hot > 60 and AMBER or nil},
            {'Average', deg(av)}, {'Lowest / highest', string.format('%.0f° / %.0f°', lo, hi)},
            {'Fans', string.format('%s, %.0f rpm', mode, n.fan[1] or 0)}},
        series = {{n.h_ctemp, CYAN, fill = true, 'processor'}, {n.h_gtemp, MAGENTA, 'graphics'}}, lo = 30, hi = 100, fmt = deg,
        keys = {{'processor', CYAN}, {'graphics', MAGENTA}}, note = E.temp > 0.2 and '' or string.format('peak %.0f°', hi),
        detail = function(x, y, w)
            head(cr, 'Every sensor', x, y)
            local t = {}
            for i, s in ipairs(S) do t[i] = {s[1], s[2], s[2] >= 92 and RED or (s[2] >= 85 and AMBER or CYAN)} end
            bars_list(cr, x, y + 23, w, t, 10, CYAN, deg, 100, 21)
        end})
end

-- ===== apps =====
local function apps_now()
    local list, by = {}, {}
    for _, a in ipairs(d.app or {}) do
        local it = {id = a[1], name = a[2], cpu = tonumber(a[3]) or 0, ram = tonumber(a[4]) or 0, io = tonumber(a[5]) or 0,
            n = tonumber(a[6]) or 0, thr = tonumber(a[7]) or 0, vram = tonumber(a[8]) or 0, age = tonumber(a[9]) or 0,
            can = a[10], spark = {}, rd = tonumber(a[12]) or 0, wr = tonumber(a[13]) or 0, down = tonumber(a[14]) or 0,
            up = tonumber(a[15]) or 0, conns = tonumber(a[16]) or 0}
        it.net = it.down + it.up
        for v in (a[11] or ''):gmatch('[^,]+') do it.spark[#it.spark + 1] = tonumber(v) or 0 end
        list[#list + 1], by[it.id] = it, it
    end
    -- while the pointer is on the table the order is frozen, so nothing slips away under a click
    if focus == 'apps' and #order > 0 then
        local out, seen = {}, {}
        for _, id in ipairs(order) do if by[id] then out[#out + 1] = by[id]; seen[id] = true end end
        for _, it in ipairs(list) do if not seen[it.id] then out[#out + 1] = it; order[#order + 1] = it.id end end
        return out
    end
    table.sort(list, function(a, b)
        if sort_by == 'name' then return a.name:lower() < b.name:lower() end
        if a[sort_by] == b[sort_by] then return a.ram > b.ram end
        return a[sort_by] > b[sort_by]
    end)
    order = {}
    for i, it in ipairs(list) do order[i] = it.id end
    return list
end

local function draw_apps(cr, g, e)
    local words = {cpu = 'processor use', ram = 'memory', io = 'disk use', net = 'network use', rd = 'disk reads', wr = 'disk writes',
        down = 'download', up = 'upload', age = 'running time', name = 'name'}
    card(cr, g, 'Apps', 'apps', e, 'apps', 'sorted by ' .. words[sort_by])
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    if e < 0.5 then text(cr, 'click an app to act on it', x + w, y + 26, SANS, 11.5, false, SOFT, 1 - 2 * e, 'r') end
    if e > 0.4 then
        local old = GA; GA = GA * smooth((e - 0.4) / 0.5)
        local bw = bwidth(cr, 'System monitor')
        button(cr, 'System monitor', x + w - bw, y + 7, bw, function() act('open', 'monitor') end, 28)
        text(cr, 'Click an app to act on it, a heading to sort. 100% = one thread', x + w - bw - 14, y + 26, SANS, 11.5, false, SOFT, 1, 'r')
        GA = old
    end
    local list = apps_now()
    -- closed: processor, memory, disk, network; open: disk and network split in two, then processes and running time
    local split = smooth((e - 0.5) * 2)
    local c_age = x + w - 4
    local c_n = c_age - 84 * e
    local c_up = c_age - 138 * e
    local c_net = c_age - mix(0, 216, e)
    local c_wr = c_age - mix(88, 294, e)
    local c_io = c_age - mix(88, 372, e)
    local c_ram = c_age - mix(176, 456, e)
    local c_cpu = c_age - mix(264, 540, e)
    local sx, sw = x + 206, math.max(40, c_cpu - 84 - (x + 206))
    local hy = y + 56
    local function column(label, k, cx, al)
        local on = sort_by == k
        local lw = width_of(cr, label, SANS, 12, true)
        text(cr, label, cx, hy, SANS, 12, true, on and TEXT or SOFT, 1, al)
        local bx = al == 'r' and cx - lw or cx
        if on then ICON(cr, 'open', al == 'r' and bx - 17 or bx + lw + 3, hy - 11, 14, CYAN, 1, 2) end
        region(bx - 6, hy - 18, lw + 12, 27, function() sort_by = k; order = {} local f = focus; focus = nil; apps_now(); focus = f end, 6, CYAN)
    end
    column('App', 'name', x + 4, 'l')
    text(cr, 'Last 80 s', sx, hy, SANS, 12, true, SOFT, 1, 'l')
    column('Processor', 'cpu', c_cpu, 'r'); column('Memory', 'ram', c_ram, 'r')
    if split < 1 then
        local old = GA; GA = GA * (1 - split)
        column('Disk', 'io', c_io, 'r'); column('Network', 'net', c_net, 'r')
        GA = old
    end
    if split > 0 then
        local old = GA; GA = GA * split
        column('Read', 'rd', c_io, 'r'); column('Write', 'wr', c_wr, 'r')
        column('Down', 'down', c_net, 'r'); column('Up', 'up', c_up, 'r')
        text(cr, 'Parts', c_n, hy, SANS, 12, true, SOFT, 1, 'r'); column('Running', 'age', c_age, 'r')
        GA = old
    end
    local top, room = y + 68, h - 68 - 8
    local rowh = 32
    local count = math.min(#list, math.floor((room + 4) / rowh))
    if #list == 0 then text(cr, 'No app is doing much right now.', x + 4, top + 21, SANS, 12.5, false, SOFT, 1, 'l') end
    local most = 1
    for _, a in ipairs(list) do most = math.max(most, a[sort_by == 'ram' and 'ram' or 'cpu']) end
    cairo_save(cr); cairo_rectangle(cr, g.x, top, g.w, room + 4); cairo_clip(cr)
    local shown = {}
    for i = 1, count do
        local a = list[i]
        shown[a.id] = true
        -- rows move between slots, so they always travel with their card
        local goal = i - 1
        local o = rowpos[a.id]
        if not o then o = {x = goal, goal = goal}; rowpos[a.id] = o end
        if inside_panel then tween(o, goal, frame_dt, 0.5, BETWEEN) else o.x, o.goal = goal, goal end
        local yy = top + o.x * rowh
        local by = yy + rowh / 2 + 4.5
        local sel = selected == a.id
        if sel then
            rrect(cr, g.x + 8, yy + 1, g.w - 16, rowh - 2, 7); col(cr, CYAN, 0.18); cairo_fill_preserve(cr)
            cairo_set_line_width(cr, 1.2); col(cr, CYAN, 0.9); cairo_stroke(cr)
        end
        text(cr, fit(cr, a.name, SANS, 13, true, sel and 142 or 190), x + 4, by, SANS, 13, true, sel and WHITE or TEXT, 1, 'l')
        region(g.x + 8, yy, g.w - 16, rowh, function()
            selected = selected ~= a.id and a.id or nil
            confirm = nil
        end, 7, CYAN)
        if sel then
            local bx = x + 158
            if a.can == '-' then
                text(cr, fit(cr, 'Part of the system, so it stays running', SANS, 12.5, false, c_cpu - 70 - bx), bx, by, SANS, 12.5, false, TEXT, 1, 'l')
            else
                local sure = confirm and confirm.id == a.id and T < confirm.till
                local label = sure and (a.can == 'restart' and 'Click again to restart' or 'Click again to end it') or (a.can == 'restart' and 'Restart' or 'End app')
                local bw = bwidth(cr, label)
                button(cr, label, bx, yy + 3, bw, function()
                    if confirm and confirm.id == a.id and T < confirm.till then
                        act(a.can, a.id); confirm, selected = nil, nil
                    else confirm = {id = a.id, till = T + 4} end
                end, rowh - 6, sure and RED or nil)
                bx = bx + bw + 8
                if not sure and bx + bwidth(cr, 'Lower priority') < c_cpu - 60 then
                    button(cr, 'Lower priority', bx, yy + 3, bwidth(cr, 'Lower priority'), function() act('nice', a.id); selected = nil end, rowh - 6)
                end
            end
        elseif #a.spark > 1 then
            local pk = 1
            for _, v in ipairs(a.spark) do pk = math.max(pk, v) end
            local old = GA; GA = GA * (a.cpu >= 5 and 0.95 or 0.5)
            line(cr, sx, yy + 7, sw, rowh - 14, a.spark, math.max(pk, 8), CYAN, false, 1.4)
            GA = old
        end
        local b = sort_by == 'ram' and c_ram or (sort_by == 'cpu' and c_cpu or nil)
        text(cr, a.cpu >= 0.05 and string.format('%.1f%%', a.cpu) or '0%', c_cpu, by, SANS, 13, sort_by == 'cpu', a.cpu >= 1 and TEXT or SOFT, 1, 'r')
        text(cr, mib(a.ram), c_ram, by, SANS, 13, sort_by == 'ram', TEXT, 1, 'r')
        if b then bar(cr, b - 62, yy + rowh - 5, 62, 3, moved('s' .. a.id, a[sort_by]) / most, CYAN) end
        local function cell(k, cx)
            local v = a[k]
            text(cr, v >= 1 and rate(v) or '–', cx, by, SANS, 12.5, sort_by == k, v >= 1 and TEXT or SOFT, 1, 'r')
        end
        if split < 1 then
            local old = GA; GA = GA * (1 - split)
            cell('io', c_io); cell('net', c_net)
            GA = old
        end
        if split > 0 then
            local old = GA; GA = GA * split
            cell('rd', c_io); cell('wr', c_wr); cell('down', c_net); cell('up', c_up)
            text(cr, string.format('%d', a.n), c_n, by, SANS, 12.5, false, TEXT, 1, 'r')
            text(cr, span(a.age), c_age, by, SANS, 12.5, sort_by == 'age', TEXT, 1, 'r')
            GA = old
        end
    end
    cairo_restore(cr)
    for id in pairs(rowpos) do if not shown[id] then rowpos[id] = nil end end
end

-- ===== apps as the network and the disk see them =====
-- rows: {id, name, values...}; cols: {label, right edge, index, format, alpha}. A click shows the app in the table.
local function app_list(cr, x, y, w, rows, cols, count, sort)
    head(cr, 'By app', x, y)
    local left = cols[1][2]
    for _, c in ipairs(cols) do
        if (c[5] or 1) > 0.01 then text(cr, c[1], c[2], y, SANS, 12, true, SOFT, c[5] or 1, 'r') end
        if (c[5] or 1) > 0.5 then left = math.min(left, c[2]) end
    end
    for i = 1, math.min(#rows, math.ceil(count)) do
        local row, yy = rows[i], y + 1 + i * 20
        local old = GA
        GA = GA * clamp(count - i + 1, 0, 1)
        text(cr, fit(cr, row.name, SANS, 12.5, false, left - 74 - x), x, yy, SANS, 12.5, false, TEXT, 1, 'l')
        for _, c in ipairs(cols) do
            local v = row[c[3]] or 0
            if (c[5] or 1) > 0.01 then text(cr, v >= 1 and c[4](v) or '–', c[2], yy, SANS, 12.5, false, v >= 1 and TEXT or SOFT, c[5] or 1, 'r') end
        end
        if row.id and GA > 0.85 then
            region(x - 6, yy - 15, w + 12, 20, function() sort_by, selected, order, confirm = sort, row.id, {}, nil end, 6, CYAN)
        end
        GA = old
    end
    if #rows == 0 then text(cr, 'Quiet right now.', x, y + 21, SANS, 12.5, false, SOFT, 1, 'l') end
end
local function list_room(y0, y1) return clamp(math.floor((y1 - y0 - 4) / 20), 0, 6) end

-- ===== network =====
local function draw_net(cr, g, e)
    local N = d.netx or {}
    card(cr, g, 'Network', 'net', e, 'net')
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    local sig = tonumber(N[2]) or 0
    local named = N[1] and N[1] ~= ''
    local a = smooth((e - 0.4) / 0.55)
    -- which connection, and how good
    if e < 0.6 then
        local old = GA; GA = GA * (1 - e / 0.6)
        text(cr, fit(cr, named and N[1] or ((n.net[1] or 0) > 0 and 'Cable' or 'No Wi-Fi'), SANS, 12.5, false, w - 130 - (sig > 0 and 30 or 0)), x + w - (sig > 0 and 30 or 0), y + 26,
            SANS, 12.5, false, TEXT, 1, 'r')
        GA = old
    end
    if sig > 0 then
        for i = 1, 4 do
            local bh = 3 + i * 2.6
            rrect(cr, x + w - 26 + i * 5.5, y + 27 - bh, 3.6, bh, 1.2); col(cr, CYAN, sig >= i * 25 - 20 and 1 or 0.25); cairo_fill(cr)
        end
    end
    local half = w / 2
    for i, k in ipairs({{'down', n.net[1] or 0, CYAN, 'Download'}, {'up', n.net[2] or 0, MAGENTA, 'Upload'}}) do
        local bx = x + (i - 1) * half
        ICON(cr, k[1], bx, y + 49, 18, k[3], 1, 2.2)
        local adv = text(cr, rate(k[2]), bx + 25, y + 66, SANS, 21, true, TEXT, 1, 'l')
        if bx + 25 + adv + 76 < x + i * half then text(cr, k[4], bx + 33 + adv, y + 66, SANS, 11.5, false, SOFT, 1, 'l') end
    end
    local rows = {}
    for _, p in ipairs(d.napp or {}) do
        local it = {id = p[1], name = p[2], tonumber(p[3]) or 0, tonumber(p[4]) or 0, tonumber(p[5]) or 0}
        it[4] = (tonumber(p[6]) or 0) + (tonumber(p[7]) or 0)
        it.rate = it[1] + it[2]
        if p[2] == 'other users' then it.id = nil end
        rows[#rows + 1] = it
    end
    local un = n.netu or {}
    if (un[1] or 0) + (un[2] or 0) >= 1 then
        rows[#rows + 1] = {name = 'not by app (calls, QUIC)', un[1] or 0, un[2] or 0, 0, 0, rate = (un[1] or 0) + (un[2] or 0)}
        table.sort(rows, function(p, q) if p.rate ~= q.rate then return p.rate > q.rate end return (p[4] or 0) > (q[4] or 0) end)
    end
    local want = mix(3, 6, e)                          -- app rows, the chart gets the rest
    local foot = mix(8, 108, e)
    local ly = y + h - foot - want * 20 - 8
    local cy = y + 82
    local ch = ly - 22 - cy
    if ch < 46 then ly, ch = cy + 16, 0 end
    if ch > 0 then
        local top = math.max(40, (select(2, stats(n.h_down))), (select(2, stats(n.h_up)))) * 1.1
        local up = ch * 0.36                           -- down above the line, up below it, one scale
        local px = (ch - up) / top
        chart(cr, x, cy, w, ch - up, {{n.h_down, CYAN, fill = true, 'down'}}, 0, top, e, {fmt = rate, name = 'net'})
        cairo_save(cr); cairo_rectangle(cr, x - 4, cy, w + 8, ch + 2); cairo_clip(cr)
        cairo_translate(cr, 0, 2 * (cy + ch - up)); cairo_scale(cr, 1, -1)
        chart(cr, x, cy + ch - up - up, w, up, {{n.h_up, MAGENTA, fill = true}}, 0, up / px, 0)
        cairo_restore(cr)
        if e > 0.97 then plots[#plots].also = {y = cy + ch - up, h = up, hi = up / px, s = n.h_up, c = MAGENTA, name = 'up'} end
    end
    app_list(cr, x, ly, w, rows, {
        {'Up', x + w, 2, rate}, {'Down', x + w - 84, 1, rate}, {'Since login', x + w - 178, 4, mib, a},
        {'Links', x + w - 268, 3, function(v) return string.format('%.0f', v) end, a},
    }, ch > 0 and want or list_room(ly, y + h - 8), 'net')
    if a > 0 then
        local old = GA; GA = GA * a
        local dy = y + h - 84
        local half2 = (w - 24) / 2
        fact(cr, named and 'Wi-Fi' or 'Connection', (named and N[1] or 'Cable') .. (sig > 0 and ', ' .. pct(sig) or ''), x, dy, half2)
        fact(cr, 'Link speed', N[3] or '-', x, dy + 20, half2)
        fact(cr, 'Adapter', (d.net or {})[3] or '-', x, dy + 40, half2)
        fact(cr, 'Address', N[4] or '-', x + half2 + 24, dy, half2)
        fact(cr, 'Since start', string.format('%s down, %s up', gib(tonumber(N[5]) or 0), gib(tonumber(N[6]) or 0)), x + half2 + 24, dy + 20, half2)
        local bw = bwidth(cr, 'Network settings')
        button(cr, 'Network settings', x + w - bw, dy + 34, bw, function() act('open', 'network') end)
        GA = old
    end
end

-- ===== storage =====
local function draw_disk(cr, g, e)
    local used = n.disk[1] or 0
    local c = state.disk
    card(cr, g, 'Storage', 'disk', e, 'disk')
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    text(cr, string.format('%.0f%% of %.0f GB used', math.min(used, 99), n.disk[3] or 0), x + w, y + 26, SANS, 12.5, false, SOFT, 1 - e, 'r')
    local free = n.disk[2] or 0
    local adv = text(cr, string.format(free < 100 and '%.1f GB' or '%.0f GB', free), x, y + 66, SANS, 24, true, TEXT, 1, 'l')
    text(cr, 'left', x + adv + 8, y + 66, SANS, 13, false, SOFT, 1, 'l')
    if e > 0.02 then text(cr, string.format('%.1f%% of %.0f GB used', used, n.disk[3] or 0), x + w, y + 66, SANS, 12.5, false, SOFT, e, 'r') end
    bar(cr, x, y + 77, w, 8, moved('disk', used) / 100, c or CYAN)
    local perday, left, grew, hrs = disk_pace()
    local say = 'Learning how fast it fills'
    if perday then
        say = left and left < 60 and 'Full in ' .. about(left) or (grew > 0.05 and 'Filling slowly, no hurry' or (grew < -0.05 and 'More room than before' or 'Not filling up'))
    end
    local lx = x
    if c then ICON(cr, 'warn', x, y + 95, 14, c, 1); lx = x + 20 end
    local adv2 = text(cr, say, lx, y + 107, SANS, 12.5, true, TEXT, 1, 'l')
    if grew then
        local s = math.abs(grew) < 0.05 and 'no change' or string.format('%.1f GB %s in %.0f h', math.abs(grew), grew > 0 and 'filled' or 'freed', hrs)
        if width_of(cr, s, SANS, 12.5, false) < w - (lx - x) - adv2 - 12 then text(cr, s, x + w, y + 107, SANS, 12.5, false, SOFT, 1, 'r') end
    end
    local drives = d.ssd or {}
    local a = smooth((e - 0.4) / 0.55)
    local rows = {}
    for _, p in ipairs(d.dapp or {}) do
        local it = {id = p[1], name = p[2], tonumber(p[3]) or 0, tonumber(p[4]) or 0, tonumber(p[5]) or 0, tonumber(p[6]) or 0}
        it.rate = it[1] + it[2]
        rows[#rows + 1] = it
    end
    local want = mix(3, 6, e)
    local foot = mix(8, 32 + (#drives > 0 and 26 + 20 * #drives or 0) + 26, e)
    local ly = y + h - foot - want * 20 - 8
    local cy = y + 142
    local ch = ly - 22 - cy
    if ch >= 26 then
        local kx = x + key(cr, 'read ' .. rate((n.diskx or {})[1] or 0), x, y + 131, CYAN) + 16
        key(cr, 'write ' .. rate((n.diskx or {})[2] or 0), kx, y + 131, MAGENTA)
        text(cr, 'last 5 min', x + w, y + 131, SANS, 11.5, false, SOFT, 1, 'r')
        local top = math.max(1024, (select(2, stats(n.h_read))), (select(2, stats(n.h_write)))) * 1.1
        chart(cr, x, cy, w, ch, {{n.h_read, CYAN, fill = true, 'read'}, {n.h_write, MAGENTA, 'write'}}, 0, top, e, {fmt = rate, name = 'disk'})
    else ly, ch = y + 133, 0 end
    app_list(cr, x, ly, w, rows, {
        {'Write', x + w, 2, rate}, {'Read', x + w - 84, 1, rate},
        {'Written in all', x + w - 168, 4, mib, a}, {'Read in all', x + w - 268, 3, mib, a},
    }, ch > 0 and want or list_room(ly, y + h - 8), 'io')
    if a > 0 then
        local old = GA; GA = GA * a
        local dy = y + h - foot + 20
        for i, s in ipairs(drives) do
            if i == 1 then head(cr, 'Drive health', x, dy) end
            local sc, sl = drive_state(s)
            local parts = {sl}
            if (tonumber(s[5]) or 0) > 0 then parts[#parts + 1] = string.format('%.0f°', tonumber(s[5])) end
            if (tonumber(s[7]) or -1) >= 0 then parts[#parts + 1] = string.format('%.1f TB written', tonumber(s[7])) end
            parts[#parts + 1] = string.format('on for %s h', s[6] or '?')
            fact(cr, (s[1] or 'Drive') .. (s[11] == '1' and ' (system)' or ''), table.concat(parts, ', '), x, dy + 20 * i, w, sc)
        end
        GA = old * smooth((e - 0.85) / 0.15)        -- the buttons come last, when the list above has its place
        local bw = bwidth(cr, 'What fills it')
        button(cr, 'What fills it', x + w - bw, y + h - 40, bw, function() act('open', 'disk') end, 30)
        local bw2 = bwidth(cr, 'Files')
        button(cr, 'Files', x + w - bw - bw2 - 8, y + h - 40, bw2, function() act('open', 'files') end, 30)
        GA = old
    end
end

-- ===== Claude usage, with pace =====
local function limit(cr, x, y, w, label, p, reset, window, fmtd, e)
    p, reset = tonumber(p) or -1, tonumber(reset) or 0
    local now = os.time()
    local gone = reset > 0 and reset <= now
    if gone then p = 0 end
    head(cr, label, x, y)
    if p < 0 then                                     -- a window exists only after its first message
        text(cr, 'Not started', x, y + 28, SANS, 16, true, TEXT, 1, 'l')
        bar(cr, x, y + 40, w, 8, 0, CYAN)
        text(cr, 'Starts with your next message', x, y + 68, SANS, 12.5, false, SOFT, 1, 'l')
        return
    end
    local proj, out = forecast(p, reset, window)
    local c = (p >= 90 or out) and AMBER or nil
    local adv = text(cr, pct(p), x, y + 30, SANS, 24, true, TEXT, 1, 'l')
    text(cr, 'used', x + adv + 7, y + 30, SANS, 12.5, false, SOFT, 1, 'l')
    local mark = reset > now and clamp(1 - (reset - now) / window, 0.001, 1) or nil
    if reset > now then
        text(cr, 'resets in ' .. span(reset - now), x + w, y + 30, SANS, 12.5, false, TEXT, 1, 'r')
        text(cr, os.date(fmtd, reset), x + w, y + 12, SANS, 12, false, SOFT, e, 'r')
    end
    bar(cr, x, y + 40, w, 8, moved('cl' .. label, p) / 100, c or CYAN, mark)
    local say = gone and 'Has just been reset' or (out and 'At this pace it runs out in ' .. span(out))
        or (proj and string.format('Lasts: about %.0f%% at the reset', proj)) or 'Too early for a forecast'
    local lx = x
    if c then ICON(cr, 'warn', x, y + 56, 14, c, 1); lx = x + 20 end
    text(cr, fit(cr, say, SANS, 12.5, c ~= nil, w - (lx - x)), lx, y + 68, SANS, 12.5, c ~= nil, TEXT, 1, 'l')
end
local function draw_claude(cr, g, e)
    local c = d.claude
    card(cr, g, 'Claude usage', 'claude', e, 'claude', c and c[5] or nil)
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    if not c then
        text(cr, 'No usage numbers yet', x, y + 66, SANS, 16, true, TEXT, 1, 'l')
        text(cr, 'They appear here as soon as a Claude Code session is open in a terminal.', x, y + 90, SANS, 12.5, false, SOFT, 1, 'l')
        return
    end
    if e > 0.5 then text(cr, c[5] or '', x + w, y + 26, SANS, 12.5, false, SOFT, (e - 0.5) * 2, 'r') end
    local cw = (w - 2 * 34) / 3
    local y0 = y
    y = y + clamp(h - 132, -6, 0)                     -- a squeezed card moves its numbers up a little
    limit(cr, x, y + 52, cw, '5-hour limit', c[1], c[2], 5 * 3600, 'at %H:%M', e)
    limit(cr, x + cw + 34, y + 52, cw, 'Weekly limit, all models', c[3], c[4], 7 * 86400, '%a %d %b, %H:%M', e)
    local x3 = x + 2 * (cw + 34)
    head(cr, 'This conversation', x3, y + 52)
    local ctx = tonumber(c[6]) or 0
    local adv = text(cr, pct(ctx), x3, y + 82, SANS, 24, true, TEXT, 1, 'l')
    text(cr, 'of its memory used', x3 + adv + 7, y + 82, SANS, 12.5, false, SOFT, 1, 'l')
    bar(cr, x3, y + 92, cw, 8, moved('ctx', ctx) / 100, CYAN)
    local age = os.time() - (tonumber(c[8]) or os.time())
    local cost = string.format('$%.2f', tonumber(c[7]) or 0)
    local adv2 = text(cr, cost, x3, y + 120, SANS, 12.5, true, TEXT, 1, 'l')
    text(cr, 'at API prices', x3 + adv2 + 6, y + 120, SANS, 12.5, false, SOFT, 1, 'l')
    text(cr, age < 90 and 'live' or span(age) .. ' ago', x3 + cw, y + 120, SANS, 12.5, false, age > 3600 and TEXT or SOFT, 1, 'r')
    local a = math.max(smooth((e - 0.4) / 0.55), smooth((g.h - 250) / 60))
    y = y0
    local by = y + 148
    if h > 170 then
        local old = GA; GA = GA * (1 - a * 0.999)
        bar(cr, x + 1, y + h - 22, 2, 8, 0, WHITE); col(cr, WHITE, 1); cairo_set_line_width(cr, 2); seg(cr, x + 2, y + h - 25, x + 2, y + h - 14)
        text(cr, 'The white mark is where an even pace would be now.', x + 12, y + h - 15, SANS, 11.5, false, SOFT, 1, 'l')
        GA = old
    end
    if a > 0 then
        local old = GA; GA = GA * a
        local bw = bwidth(cr, 'Open usage page')
        button(cr, 'Open usage page', x + w - bw, by - 4, bw, function() act('open', 'usage') end)
        head(cr, 'Last 24 hours', x, by + 16)
        local kx = x + 104
        kx = kx + key(cr, '5-hour limit', kx, by + 16, CYAN) + 18
        key(cr, 'weekly limit', kx, by + 16, MAGENTA)
        local cy, ch = by + 36, h - (by - y) - 36 - 28
        local tt, a5, aw = n.cl_t or {}, n.cl_5 or {}, n.cl_w or {}
        if #tt > 2 and ch > 20 then
            local t0, t1 = tt[1], tt[#tt]
            local lab = width_of(cr, '100%', SANS, 11, false) + 8
            local gx, gw = x + lab, w - lab
            for k = 0, 2 do
                cairo_set_line_width(cr, 1); col(cr, WHITE, k == 2 and 0.22 or 0.08); seg(cr, gx, cy + ch * k / 2, gx + gw, cy + ch * k / 2)
                text(cr, pct(100 - 50 * k), gx - 8, cy + ch * k / 2 + 4, SANS, 11, false, SOFT, 1, 'r')
            end
            for _, s in ipairs({{aw, MAGENTA}, {a5, CYAN}}) do
                cairo_new_path(cr)
                for i, t in ipairs(tt) do
                    local px, py = gx + gw * (t - t0) / math.max(1, t1 - t0), cy + ch - ch * clamp((s[1][i] or 0) / 100, 0, 1)
                    if i == 1 then cairo_move_to(cr, px, py) else cairo_line_to(cr, px, py) end
                end
                cairo_set_line_width(cr, 2); cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND); col(cr, s[2], 1); cairo_stroke(cr)
            end
            text(cr, os.date('%a %H:%M', math.floor(t0)), gx, y + h - 10, SANS, 11.5, false, SOFT, 1, 'l')
            text(cr, 'now', x + w, y + h - 10, SANS, 11.5, false, SOFT, 1, 'r')
        else
            text(cr, 'The history starts now and shows here after a few minutes.', x, cy + 22, SANS, 12.5, false, SOFT, 1, 'l')
        end
        GA = old
    end
end

-- ===== cooling =====
local fans_at = {}
local FAN_SAY = {AUTO = 'The laptop decides by itself.', BETTER_AUTO = 'Follows the temperature closely.', MAX = 'Full speed all the time: coolest, loudest.'}
local function draw_cool(cr, g, e)
    local mode = d.fan and d.fan[5] or '?'
    card(cr, g, 'Cooling', 'cool', e, 'cool')
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    local r = clamp((h - 92) / 3.6, 17, 29)
    fans_at = {}
    for i = 1, 2 do
        local cx, cy = x + (i - 1) * w / 2 + r + 2, y + 36 + r + clamp((h - 160) / 4, 0, 8)
        local rpm, top = n.fan[i] or 0, math.max(n.fan[i + 2] or 6000, 1)
        cairo_set_line_width(cr, 4); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND); col(cr, CYAN, 0.20)
        cairo_new_path(cr); cairo_arc(cr, cx, cy, r, 0, 2 * math.pi); cairo_stroke(cr)
        col(cr, CYAN, 1); cairo_new_path(cr)
        cairo_arc(cr, cx, cy, r, -math.pi / 2, -math.pi / 2 + 2 * math.pi * clamp(moved('fan' .. i, rpm) / top, 0, 0.999)); cairo_stroke(cr)
        fans_at[i] = {cx, cy, r - 6, rpm, CYAN}
        local adv = text(cr, pct(100 * rpm / top), cx + r + 12, cy + 2, SANS, 17, true, TEXT, 1, 'l')
        text(cr, 'fan ' .. i, cx + r + 18 + adv, cy + 2, SANS, 12, false, SOFT, 1, 'l')
        text(cr, commas(rpm) .. ' rpm', cx + r + 12, cy + 19, SANS, 12, false, SOFT, 1, 'l')
    end
    choice(cr, x, y + h - 44, w,         -- always the same distance from the bottom, which never moves
        (d.fancap or {})[1] == 'UNSUPPORTED' and {{'Automatic', 'AUTO'}, {'Maximum', 'MAX'}} or {{'Automatic', 'AUTO'}, {'Smart', 'BETTER_AUTO'}, {'Maximum', 'MAX'}}, mode, 'fan')
    local fy = y + h - 57
    if h > 165 then
        text(cr, fit(cr, FAN_SAY[mode] or 'The fan controller does not answer.', SANS, 12.5, false, w), x, fy, SANS, 12.5, false, SOFT, 1, 'l')
    end
    local a = math.max(smooth((e - 0.4) / 0.55), smooth((g.h - 250) / 60))
    if a > 0 then
        local old = GA; GA = GA * a
        local half = (w - 24) / 2
        local dy = y + 124
        fact(cr, 'CPU / graphics', string.format('%.0f° / %.0f°', n.temp[1] or 0, n.temp[2] or 0), x, dy, half)
        fact(cr, 'Keyboard', ((d.kbd or {'-'})[1] or '-'):lower(), x + half + 24, dy, half)
        local cy, ch = dy + 14, fy - 40 - (dy + 14)
        if ch > 24 then
            local top = math.ceil(math.max(n.fan[3] or 6000, n.fan[4] or 6000, 1) / 1000) * 1000
            chart(cr, x, cy, w, ch, {{n.h_fan1, CYAN, fill = true, 'fan 1'}, {n.h_fan2, MAGENTA, 'fan 2'}}, 0, top, e,
                {fmt = function(v) return commas(v) .. ' rpm' end, name = 'cool'})
            local kx = x + text(cr, 'Last 5 min', x, cy + ch + 17, SANS, 11.5, false, SOFT, 1, 'l') + 16
            kx = kx + key(cr, 'fan 1', kx, cy + ch + 17, CYAN) + 14
            key(cr, 'fan 2', kx, cy + ch + 17, MAGENTA)
        end
        GA = old
    end
end

-- ===== power =====
local PROFILE_SAY = {['power-saver'] = 'Slower and quieter, lasts longest.', balanced = 'Good for everyday work.', performance = 'Fastest, uses the most power.'}
local function draw_power(cr, g, e)
    local b = d.bat or {}
    local p = tonumber(b[1]) or 0
    local status = b[2] or '?'
    local c = state.power
    card(cr, g, 'Power', 'power', e, 'power')
    local x, y, w, h = g.x + 15, g.y, g.w - 30, g.h
    local r = clamp((h - 92) / 3.6, 17, 29)
    -- the battery itself, as tall as the fans beside it
    local bw, bh, cy = 84, math.min(40, 2 * r + 2), y + 36 + r + clamp((h - 160) / 4, 0, 8)
    local watts, full, now = tonumber(b[3]) or 0, tonumber(b[7]) or 0, tonumber(b[6]) or 0
    local big, small
    if not d.bat then big, small = 'No battery found', 'Running from the wall socket'
    elseif status == 'Discharging' then
        big = watts > 0.5 and span(now / watts * 3600) .. ' left' or 'On battery'
        small = string.format('on battery, using %.1f W', watts)
    elseif status == 'Charging' then
        big = watts > 0.5 and full > now and 'Full in ' .. span((full - now) / watts * 3600) or 'Charging'
        small = string.format('charging with %.0f W', watts)
    else
        big = status == 'Full' and 'Plugged in, full' or 'Plugged in'
        small = string.format('graphics chip uses %.0f W', (n.gpux or {})[1] or 0)
    end
    rrect(cr, x + 1, cy - bh / 2, bw, bh, 8); cairo_set_line_width(cr, 2); col(cr, c or CYAN, 0.85); cairo_stroke(cr)
    rrect(cr, x + bw + 4, cy - bh * 0.18, 4, bh * 0.36, 2); col(cr, c or CYAN, 0.85); cairo_fill(cr)
    rrect(cr, x + 5, cy - bh / 2 + 4, math.max(8, (bw - 8) * moved('bat', p) / 100), bh - 8, 5); col(cr, c or CYAN, 0.30); cairo_fill(cr)
    text(cr, d.bat and pct(p) or '–', x + 1 + bw / 2, cy + 6, SANS, 16, true, WHITE, 1, 'c')
    local fx = x + bw + 24
    text(cr, fit(cr, big, SANS, 17, true, w - bw - 24), fx, cy + 2, SANS, 17, true, TEXT, 1, 'l')
    text(cr, fit(cr, small, SANS, 12, false, w - bw - 24), fx, cy + 19, SANS, 12, false, SOFT, 1, 'l')
    local prof = (d.prof or {})[1] or '?'
    choice(cr, x, y + h - 44, w, {{'Power saver', 'power-saver'}, {'Balanced', 'balanced'}, {'Full power', 'performance'}}, prof, 'profile')
    local fy = y + h - 57
    if h > 165 then
        text(cr, fit(cr, PROFILE_SAY[prof] or 'Power modes are not available.', SANS, 12.5, false, w), x, fy, SANS, 12.5, false, SOFT, 1, 'l')
    end
    local a = math.max(smooth((e - 0.4) / 0.55), smooth((g.h - 250) / 60))
    if a > 0 then
        local old = GA; GA = GA * a
        local dy = y + 124
        local design = tonumber(b[8]) or 0
        fact(cr, 'Energy stored', string.format('%.0f of %.0f Wh', now, full), x, dy, w)
        fact(cr, 'Battery health', pct(tonumber(b[4]) or 0) .. (design > 0 and string.format(', holds %.0f of the %.0f Wh when new', full, design) or ''), x, dy + 20, w)
        fact(cr, 'Graphics chip uses', string.format('%.0f W', (n.gpux or {})[1] or 0), x, dy + 40, w)
        fact(cr, 'Processor speed', string.format('%.1f of %.1f GHz', n.load[4] or 0, n.load[5] or 0), x, dy + 60, w)
        local bw2 = bwidth(cr, 'Power settings')
        fact(cr, 'Charge cycles', string.format('%.0f', tonumber(b[5]) or 0), x, dy + 80, w)
        button(cr, 'Power settings', x + w - bw2, dy + 98, bw2, function() act('open', 'power') end)
        GA = old
    end
end

-- ===== header (unchanged) and footer =====
local pulse_at
local toast_on = false
local function draw_content(cr)
    regions, plots = {}, {}
    draws = draws + 1
    local now = os.time()
    -- ===== frame =====
    -- ===== header: day, clock, how long the computer has been on =====
    tile(cr, PAD, 8, W - 2 * PAD, 84, 14, 0)
    local lx, rx = PAD + 16, W - PAD - 16
    text(cr, os.date('%A'), lx, 48, SANS, 30, true, TEXT, 1, 'l')
    text(cr, string.format('%d %s, week %d', os.date('*t').day, os.date('%B %Y'), tonumber(os.date('%V'))), lx + 1, 73, SANS, 14, false, SOFT, 1, 'l')
    local clock = os.date('%H:%M')
    local cadv = text(cr, clock, W / 2, 68, SANS, 52, true, TEXT, 1, 'c')
    text(cr, os.date('%S'), W / 2 + cadv / 2 + 9, 68, SANS, 20, false, CYAN, 1, 'l')
    local up = tonumber(read_first('/proc/uptime'):match('^(%S+)')) or 0
    local ud, uh, um = math.floor(up / 86400), math.floor(up % 86400 / 3600), math.floor(up % 3600 / 60)
    local words = um .. ' min'
    if ud > 0 then words = string.format('%d day%s', ud, ud == 1 and '' or 's') .. (uh > 0 and string.format(' %d h', uh) or '')
    elseif uh > 0 then words = string.format('%d h %d min', uh, um) end
    local uadv = text(cr, 'On for ' .. words, rx, 45, SANS, 18, true, TEXT, 1, 'r')
    pulse_at = {rx - uadv - 15, 38.5}
    text(cr, 'since ' .. os.date('%A %e %B, %H:%M', now - math.floor(up)):gsub('  ', ' ') .. '', rx, 73, SANS, 14, false, SOFT, 1, 'r')

    local fresh = d and d.stamp and (now - (tonumber(d.stamp[1]) or 0) < 20)
    if not fresh then
        local cx, cy = W / 2, H / 2 + 30
        tile(cr, cx - 290, cy - 90, 580, 180, 14, 0, AMBER)
        ICON(cr, 'warn', cx - 13, cy - 66, 26, AMBER, 1, 2.2)
        text(cr, d and 'The numbers have stopped arriving' or 'No numbers yet', cx, cy - 6, SANS, 20, true, TEXT, 1, 'c')
        text(cr, 'The program that collects them (neon-deck) is not running. Start it with:', cx, cy + 24, SANS, 13, false, SOFT, 1, 'c')
        text(cr, 'systemctl --user restart neon-deck', cx, cy + 54, MONO, 13.5, true, TEXT, 1, 'c')
        return
    end
    if N.fold.x > 0.4 then                  -- folds away when there is nothing to say; the cards get the room
        local old = GA; GA = smooth((N.fold.x - 0.4) / 0.6)
        draw_verdict(cr); GA = old
    end
    local E = {}
    for k in pairs(ROW_OF) do E[k] = spr[k] and spr[k].x or 0 end
    local G = layout(E)
    draw_vitals(cr, G, E)
    draw_apps(cr, G.apps, E.apps); draw_net(cr, G.net, E.net); draw_disk(cr, G.disk, E.disk)
    draw_claude(cr, G.claude, E.claude); draw_cool(cr, G.cool, E.cool); draw_power(cr, G.power, E.power)

    -- footer: facts on the left, shortcuts on the right
    local fy = H - 42
    tile(cr, PAD, fy - 6, W - 2 * PAD, 40, 14, 0)
    fy = fy - 2
    local fx = PAD + 16
    for _, f in ipairs({{'Computer', HOST}, {'Kernel', KERNEL}}) do
        fx = fx + text(cr, f[1], fx, fy + 20.5, SANS, 12, false, SOFT, 1, 'l') + 7
        fx = fx + text(cr, f[2], fx, fy + 20.5, SANS, 12, true, TEXT, 1, 'l') + 22
    end
    local bx = W - PAD - 5
    for _, b in ipairs({{'Lock', 'lock'}, {'Settings', 'settings'}, {'Files', 'files'}, {'System monitor', 'monitor'}}) do
        local bw = bwidth(cr, b[1])
        bx = bx - bw
        button(cr, b[1], bx, fy + 1, bw, function() act('open', b[2]) end, 30)
        bx = bx - 6
    end
    local hidden = N.count()
    if hidden > 0 then
        local words = string.format('%d hidden', hidden)
        local bw = bwidth(cr, words)
        bx = bx - bw - 10
        button(cr, words, bx, fy + 1, bw, function() N.list = not N.list; N.ask = nil; dirty = true end, 30)
        bx = bx - 6
    end
    if #issues == 0 then
        if hidden == 0 then bx = bx - 10 end
        bx = bx - 30
        knob(cr, 'again', bx, fy + 1, N.refresh, nil, again_turn())
        local adv = text(cr, hidden > 0 and 'Nothing else needs attention' or 'All fine', bx - 12, fy + 20.5, SANS, 12.5, true, TEXT, 1, 'r')
        ICON(cr, 'ok', bx - 12 - adv - 21, fy + 8.5, 15, CYAN, 1, 2)
    end
    if not toast_on then
        text(cr, 'Point at a card for more, click to keep it open', W / 2, fy + 20.5, SANS, 12, false, SOFT, 1, 'c')
    end
end

-- ===== painted on top every frame =====
local cross = {}
local function crosshair(cr, p, dt)
    local s1 = p.s[1][1]
    local m = #s1
    if m < 2 then return false end
    local step = p.w / (HISTORY - 1)
    local i = clamp(m - math.floor((p.x + p.w - mx) / step + 0.5), 1, m)
    local key = p.y * 10000 + p.x
    local target = p.x + p.w - (m - i) * step
    if not cross.x or cross.on ~= key then cross.x, cross.v, cross.on = target, 0, key end
    local gx = follow(cross, target, dt, 55)
    local q = clamp(m - (p.x + p.w - gx) / step, 1, m)
    local function at_q(t)
        local a = math.floor(q)
        local u, v = t[a] or t[#t] or 0, t[math.min(#t, a + 1)] or 0
        return u + (v - u) * (q - a)
    end
    cairo_set_line_width(cr, 1); col(cr, WHITE, 0.45)
    seg(cr, gx, p.y, gx, p.also and p.also.y + p.also.h or p.y + p.h)
    local parts = {{i == m and 'now   ' or string.format('%d s ago   ', (m - i) * SAMPLE_S), WHITE}}
    for _, s in ipairs(p.s) do
        local v = at_q(s[1])
        local yy = p.y + p.h - clamp((v - p.lo) / math.max(p.hi - p.lo, 0.001), 0, 1) * p.h
        dot(cr, gx, yy, 7, s[2], 0.25); dot(cr, gx, yy, 3.4, WHITE, 1)
        parts[#parts + 1] = {(s[3] and s[3] .. ' ' or '') .. p.fmt(s[1][i] or 0) .. '   ', s[2]}
    end
    if p.also then
        local v = at_q(p.also.s)
        dot(cr, gx, p.also.y + clamp(v / p.also.hi, 0, 1) * p.also.h, 3.4, WHITE, 1)
        parts[#parts + 1] = {p.also.name .. ' ' .. p.fmt(p.also.s[i] or 0) .. '   ', p.also.c}
    end
    if p.who and p.who[i] then
        local nm, v = p.who[i]:match('^(.-)|(.*)$')
        if nm then parts[#parts + 1] = {'most: ' .. nm, TEXT} end
    end
    local total = 14
    for _, t in ipairs(parts) do total = total + width_of(cr, t[1], SANS, 12, true) end
    local lx = clamp(gx - total / 2, p.x, math.max(p.x, p.x + p.w - total))
    local ly = p.also and p.also.y + p.also.h - 26 or p.y - 28
    rrect(cr, lx, ly, total, 24, 6); col(cr, BG, 0.96); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, 1); col(cr, CYAN, 0.9); cairo_stroke(cr)
    local tx = lx + 7
    for _, t in ipairs(parts) do tx = tx + text(cr, t[1], tx, ly + 16.5, SANS, 12, true, t[2], 1, 'l') end
    return true
end

local hl = {y = {}, a = {}}
local function draw_hover(cr, dt)
    -- the topmost thing under the pointer lights up; inside a list the light glides
    local hit
    for i = #regions, 1, -1 do
        local r = regions[i]
        if inside(r.x, r.y, r.w, r.h) then hit = r; break end
    end
    if hit then
        local same_list = hl.x == hit.x and hl.w == hit.w
        if not same_list or (hl.a.x or 0) < 0.05 then hl.y.x, hl.y.goal = hit.y, hit.y end
        if not same_list then hl.a.x, hl.a.goal = 0.3, 0.3 end
        hl.x, hl.w, hl.h, hl.r, hl.c = hit.x, hit.w, hit.h, hit.r, hit.c
        tween(hl.y, hit.y, dt, 0.22)
    end
    local e = tween(hl.a, hit and 1 or 0, dt, 0.24)
    if e > 0.01 and hl.c then
        rrect(cr, hl.x, hl.y.x, hl.w, hl.h, hl.r); col(cr, hl.c, 0.13 * e); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1); col(cr, hl.c, 0.40 * e); cairo_stroke(cr)
    end
    if press then
        press.x0 = press.x0 + dt / 0.35
        if press.x0 >= 1 then press = nil else
            rrect(cr, press.x, press.y, press.w, press.h, press.r); col(cr, WHITE, 0.30 * (1 - smooth(press.x0))); cairo_fill(cr)
            moving = true
        end
    end
    local used = false
    if not moving then
        for _, p in ipairs(plots) do
            if inside(p.x, p.y - 4, p.w, p.h + (p.also and p.also.h or 0) + 8) then used = crosshair(cr, p, dt) or used end
        end
    end
    if not used then cross.x = nil end
end

local spin = {0, 0}
local function draw_fans(cr, dt)
    for i, f in ipairs(fans_at) do
        spin[i] = (spin[i] + dt * f[4] / 6000 * 7) % (2 * math.pi)
        local cx, cy, r = f[1], f[2], f[3]
        col(cr, f[5], 0.75)
        for k = 0, 6 do
            local a = spin[i] + k * 2 * math.pi / 7
            cairo_new_path(cr)
            cairo_move_to(cr, cx + 4 * math.cos(a), cy + 4 * math.sin(a))
            cairo_curve_to(cr, cx + r * 0.6 * math.cos(a + 0.15), cy + r * 0.6 * math.sin(a + 0.15),
                cx + r * 0.95 * math.cos(a + 0.25), cy + r * 0.95 * math.sin(a + 0.25), cx + r * math.cos(a + 0.62), cy + r * math.sin(a + 0.62))
            cairo_curve_to(cr, cx + r * 0.7 * math.cos(a + 0.75), cy + r * 0.7 * math.sin(a + 0.75),
                cx + r * 0.4 * math.cos(a + 0.7), cy + r * 0.4 * math.sin(a + 0.7), cx + 4 * math.cos(a + 0.7), cy + 4 * math.sin(a + 0.7))
            cairo_close_path(cr); cairo_fill(cr)
        end
        dot(cr, cx, cy, 4.5, f[5], 1)
    end
end

local function draw_toast(cr, dt)
    local on = toast and os.time() - toast_at < 4
    if (on or false) ~= toast_on then toast_on = on or false; dirty = true end
    local e = tween(toast_tw, on and 1 or 0, dt, 0.4, OPENING)
    if e < 0.01 or not toast then return end
    local w = width_of(cr, toast, SANS, 13.5, true) + 56
    local y = H - 34 - 10 * e
    GA = e
    rrect(cr, W / 2 - w / 2, y, w, 34, 9); col(cr, BG, 0.95); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, 1.4); col(cr, CYAN, 0.9); cairo_stroke(cr)
    dot(cr, W / 2 - w / 2 + 20, y + 17, 4, CYAN, 1)
    text(cr, toast, W / 2 + 9, y + 22, SANS, 13.5, true, WHITE, 1, 'c')
    GA = 1
end

-- ===== data =====
local function parse(txt)
    local t = {app = {}, napp = {}, dapp = {}, ssd = {}}
    for l in (txt or ''):gmatch('[^\n]+') do
        local p = {}
        for x in (l .. '\t'):gmatch('(.-)\t') do p[#p + 1] = x end
        local k = table.remove(p, 1)
        if k == 'app' or k == 'napp' or k == 'dapp' or k == 'ssd' then t[k][#t[k] + 1] = p elseif k then t[k] = p end
    end
    local m = {}
    for k, v in pairs(t) do
        if k ~= 'app' and k ~= 'napp' and k ~= 'dapp' and k ~= 'ssd' then
            local o = {}
            for i, x in ipairs(v) do o[i] = tonumber(x) or 0 end
            m[k] = o
        end
    end
    setmetatable(m, {__index = function() return {} end})
    return t, m
end

local layer, LW, LH = nil, 0, 0
local was_moving = false
local next_pal, second, pal_key, act_stamp = 0, 0, '', nil
local function look()
    if T >= next_pal then
        next_pal = T + 2
        refresh_palette()
        if load_glass(0) then dirty = true end
        local k = ''
        for _, c in ipairs({CYAN, MAGENTA, TEXT, DIM, BG, GREEN, YELLOW, ORANGE}) do k = k .. c[1] .. c[2] .. c[3] end
        if k ~= pal_key then pal_key, dirty = k, true end
    end
    if T >= next_look then
        next_look = T + 0.25
        local f = io.open(PATH, 'r')
        local txt = f and f:read('a') or nil
        if f then f:close() end
        if txt and txt ~= raw then raw = txt; d, n = parse(txt); assess(); dirty = true end
        f = io.open(RUN .. '/neon-act.txt', 'r')
        local l = f and f:read('l') or nil
        if f then f:close() end
        if l and l ~= act_stamp then
            local t, msg = l:match('^(%d+)\t(.*)$')
            if act_stamp ~= nil or (t and os.time() - tonumber(t) < 4) then toast, toast_at = msg, tonumber(t) or os.time() end
            act_stamp = l
        elseif not l then act_stamp = act_stamp or '' end
    end
    if os.time() ~= second then second, dirty = os.time(), true end
    for k, p in pairs(pending) do if T > p.till then pending[k] = nil; dirty = true end end
    if confirm and T > confirm.till then confirm, dirty = nil, true end
end

function conky_panel()
    if conky_window == nil then return end
    local dt = tick()
    vis, vis_moving = hide(dt)
    if vis <= 0 then
        if T_step ~= HIDDEN then T_step = HIDDEN; conky_set_update_interval(HIDDEN) end
        return
    end
    frame_dt = dt
    moving = false
    look()
    W, H = conky_window.width, conky_window.height
    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, W, H)
    local cr = cairo_create(cs)
    if vis < 1 then cairo_translate(cr, 0, 18 * (1 - vis)) end
    if not layer or W ~= LW or H ~= LH then
        if layer then cairo_surface_destroy(layer) end
        layer = cairo_surface_create_similar(cs, CAIRO_CONTENT_COLOR_ALPHA, W, H)
        LW, LH, dirty = W, H, true
    end
    GA = 1
    if inside_panel and d and want_since and T - want_since > 0.09 then retarget() end
    local f = focus or pinned
    for k in pairs(ROW_OF) do
        spr[k] = spr[k] or {}
        tween(spr[k], f == k and 1 or 0, dt, MOVE_S)
    end
    if N.ask and T > N.ask.till then N.ask, dirty = nil, true end
    N.told()
    if N.asked then moving = true end         -- its arrow turns
    TOP = BAND + 76 * tween(N.fold, d and N.open() and 1 or 0, dt, 0.45, BETWEEN)
    for k, o in pairs(meter) do
        if o.seen ~= draws then meter[k] = nil elseif o.x ~= o.goal then moving = true end
    end
    for _, o in pairs(rowpos) do if o.x ~= o.goal then moving = true end end
    if dirty or moving or was_moving then
        dirty = false
        was_moving = moving
        local c = cairo_create(layer)
        cairo_set_operator(c, CAIRO_OPERATOR_CLEAR); cairo_paint(c)
        cairo_set_operator(c, CAIRO_OPERATOR_OVER)
        pulse_at = nil
        draw_content(c)
        cairo_destroy(c)
    end
    cairo_set_source_surface(cr, layer, 0, 0); cairo_paint(cr)

    -- travelling highlight along the top edge
    local span, run = 170, W - 120
    local sx = 60 - span + (run + span) * curve(SWEEP, (T % 8) / 8)
    local sg = cairo_pattern_create_linear(sx, 0, sx + span, 0)
    cairo_pattern_add_color_stop_rgba(sg, 0, CYAN[1], CYAN[2], CYAN[3], 0)
    cairo_pattern_add_color_stop_rgba(sg, 0.8, 0.5 + CYAN[1] / 2, 0.5 + CYAN[2] / 2, 0.5 + CYAN[3] / 2, 0.95)
    cairo_pattern_add_color_stop_rgba(sg, 1, CYAN[1], CYAN[2], CYAN[3], 0)
    cairo_set_source(cr, sg); cairo_set_line_width(cr, 2)
    seg(cr, math.max(36, sx), 8.5, math.min(sx + span, W - 36), 8.5)
    cairo_pattern_destroy(sg)
    local pulse = 0.5 + 0.5 * math.sin(T * 2.2)
    if pulse_at then
        cairo_new_path(cr); cairo_arc(cr, pulse_at[1], pulse_at[2], 6 + 4 * pulse, 0, 2 * math.pi)
        col(cr, GREEN, 0.10 + 0.14 * (1 - pulse)); cairo_fill(cr)
        cairo_new_path(cr); cairo_arc(cr, pulse_at[1], pulse_at[2], 4, 0, 2 * math.pi); col(cr, GREEN, 1)
        cairo_fill(cr)
    end
    if d then
        draw_fans(cr, dt)
        draw_hover(cr, dt)
        draw_toast(cr, dt)
    end

    if vis < 1 then                          -- being hidden or shown
        cairo_identity_matrix(cr); cairo_reset_clip(cr)
        cairo_set_source_rgba(cr, 0, 0, 0, vis)      -- (the last used colour must not decide how visible all is)
        cairo_set_operator(cr, CAIRO_OPERATOR_DEST_IN); cairo_paint(cr)
    end
    cairo_destroy(cr)
    cairo_surface_destroy(cs)

    -- frame rate follows what is happening
    local step = (vis_moving or moving or was_moving or (inside_panel and T - last_move < 1.5)) and FAST or (inside_panel and IDLE or REST)
    if step ~= T_step then
        T_step = step
        conky_set_update_interval(step)
    end
end

