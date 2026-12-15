-- Neon-Grid Search Console board: draws ~/.cache/neon-grid/gsc-<days>.txt (by neon-gsc.py).
-- Two views: Overview (one sentence, what rose and fell, then sites and searches; the hovered row
-- opens up, "Show all" lengthens a list) and Compare (one chart per measure sharing the date axis,
-- one line per site). Colour: CYAN = clicks, MAGENTA = views, YELLOW = place; GREEN and RED only for
-- changes big enough to matter, AMBER for something that needs attention.
-- Words: views = impressions, click rate = CTR, place = average position (1 is the top).
--
-- How it stays smooth: each view is drawn once into a cached surface and only redrawn while
-- something moves or changes; pointer read-outs are painted on top. The frame rate follows
-- what is happening (FAST while moving or hovered, IDLE otherwise), see the end of conky_gsc().
require 'cairo'
pcall(require, 'cairo_xlib')

local CACHE = os.getenv('HOME') .. '/.cache/neon-grid/'
local RANGES = {28, 60, 90, 365}
local WEEKLY = 120          -- longer ranges are drawn per week
local GAP_X, GAP_Y = 22, 24 -- gap_x and gap_y of neon-gsc.conf (for the glass)
local GLASS_TINT = 0.58     -- how much of the background colour lies over the glass
local FAST, IDLE = 1 / 75, 1 / 25   -- seconds per frame while something moves / while the pointer is on the board
local REST = 1                       -- pointer elsewhere: one frame a second (screen sharing has to send every frame);
                                     -- a pointer event switches to FAST at once
local PAD = 18              -- space between the outer frame and the content
local RELOAD_S = 20         -- look for new data this often
local MOVE_S = 0.38         -- seconds for sections to open and close
local Y1, A0, EA = 62, 546, 88              -- summary: top, height, growth when open
local HEAD, FOLD, BIG = 70, 38, 370         -- list heading, "show all" line, opened row
local MAX_LINES = 8         -- sites drawn in colour on the comparison charts

local CYAN    = {0.00, 0.94, 1.00}
local MAGENTA = {1.00, 0.17, 0.84}
local GREEN   = {0.16, 1.00, 0.64}
local YELLOW  = {0.98, 0.97, 0.44}
local RED     = {1.00, 0.38, 0.33}
local TEXT    = {0.84, 0.96, 1.00}
local DIM     = {0.48, 0.53, 0.66}
local BG      = {0.031, 0.039, 0.078}
local WHITE   = {1, 1, 1}
local AMBER   = {1.00, 0.74, 0.20}
local SOFT    = {0.66, 0.70, 0.80}   -- quiet text: DIM lifted further
local CARD_TINT = 0.50               -- background colour behind each card, on top of the glass: keeps 4.5:1 on bright wallpapers
local SANS, MONO, DISPLAY = 'Noto Sans', 'JetBrains Mono', 'Orbitron'
-- one shared object: conky never frees these, so making one per text draw leaks GiBs a day
local EXT = cairo_text_extents_t:create()

-- wallpaper colours (neon-palette); without it the colours above are used
local ok_pal, make_pal = pcall(dofile, os.getenv('HOME') .. '/.config/conky/neon-palette.lua')
local refresh_palette = ok_pal and make_pal({CYAN = CYAN, MAGENTA = MAGENTA, TEXT = TEXT, DIM = DIM, BG = BG,
    GREEN = GREEN, YELLOW = YELLOW})
    or function() end
do  -- the glass lets bright wallpaper through: quiet text is lifted towards the normal text colour
    local plain = refresh_palette
    refresh_palette = function()
        plain()
        for i = 1, 3 do DIM[i] = DIM[i] + (TEXT[i] - DIM[i]) * 0.45; SOFT[i] = DIM[i] + (TEXT[i] - DIM[i]) * 0.35 end
    end
end
refresh_palette()

local mx, my = -1, -1       -- pointer in content coordinates, or -1
local inside_board = false
local last_move = 0         -- time of the latest pointer event
local data = nil
local dirty = true          -- cached view needs redrawing
local GA = 1                -- global alpha, used for fades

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

local function corners(cr, x, y, w, h, L, c, a, width)
    cairo_set_line_width(cr, width); cairo_set_line_cap(cr, CAIRO_LINE_CAP_SQUARE); col(cr, c, a)
    for _, p in ipairs({
        {x, y + L, x, y, x + L, y}, {x + w - L, y, x + w, y, x + w, y + L},
        {x + w, y + h - L, x + w, y + h, x + w - L, y + h}, {x + L, y + h, x, y + h, x, y + h - L},
    }) do
        cairo_new_path(cr)
        cairo_move_to(cr, p[1], p[2]); cairo_line_to(cr, p[3], p[4]); cairo_line_to(cr, p[5], p[6])
        cairo_stroke(cr)
    end
end

local function dot(cr, x, y, r, c, a)
    cairo_new_path(cr); cairo_arc(cr, x, y, r, 0, 2 * math.pi); col(cr, c, a); cairo_fill(cr)
end

-- up or down, drawn so that the direction shows without colour
local function tri(cr, x, y, up, c, r)
    r = r or 4.5
    local k = up and -1 or 1
    cairo_new_path(cr); cairo_move_to(cr, x - r, y - k * r * 0.7); cairo_line_to(cr, x + r, y - k * r * 0.7)
    cairo_line_to(cr, x, y + k * r * 0.9); cairo_close_path(cr); col(cr, c, 1); cairo_fill(cr)
end

-- small line pictures, s wide and high
local ICON
do
local PIC = {
    ok = {{3, 8.5, 6.5, 12, 13, 4.5}}, open = {{4, 6, 8, 10, 12, 6}}, up2 = {{4, 10, 8, 6, 12, 10}}, go = {{6, 4, 10, 8, 6, 12}},
    out = {{4.5, 11.5, 11.5, 4.5}, {6, 4.5, 11.5, 4.5, 11.5, 10}}, warn = {{8, 1.8, 15, 14, 1, 14, 8, 1.8}, {8, 6.3, 8, 9.6}, {8, 11.8, 8, 11.9}},
    info = {{8, 7.5, 8, 13}, {8, 3.6, 8, 3.7}},
    star = {{8, 1.6, 9.9, 6, 14.6, 6.4, 11, 9.5, 12.1, 14.1, 8, 11.6, 3.9, 14.1, 5, 9.5, 1.4, 6.4, 6.1, 6, 8, 1.6}},
}
ICON = function(cr, name, x, y, size, c, a, width)
    cairo_set_line_width(cr, width or 1.6); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND); cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)
    col(cr, c, a)
    local k = size / 16
    for _, p in ipairs(PIC[name]) do
        cairo_new_path(cr); cairo_move_to(cr, x + p[1] * k, y + p[2] * k)
        for i = 3, #p, 2 do cairo_line_to(cr, x + p[i] * k, y + p[i + 1] * k) end
        cairo_stroke(cr)
    end
end
end

-- a section with its dark backing (text stays readable on any wallpaper); hot = 0..1 how lit up it is
local function card(cr, x, y, w, h, title, note, hot, right)
    rrect(cr, x, y, w, h, 12); col(cr, BG, CARD_TINT); cairo_fill(cr)
    if hot > 0.02 then rrect(cr, x, y, w, h, 12); cairo_set_line_width(cr, 5); col(cr, CYAN, 0.12 * hot); cairo_stroke(cr) end
    rrect(cr, x, y, w, h, 12); cairo_set_line_width(cr, 1 + 0.4 * hot)
    col(cr, hot > 0.02 and CYAN or WHITE, 0.13 + 0.7 * hot); cairo_stroke(cr)
    if not title then return end
    local adv = text(cr, title, x + 15.5, y + 28, SANS, 15, true, TEXT, 1, 'l')
    if note then text(cr, note, x + 26 + adv, y + 28, SANS, 12.5, false, SOFT, 1, 'l') end
    if right then text(cr, right, x + w - 15.5, y + 28, SANS, 12.5, false, SOFT, 1, 'r') end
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
        cairo_pattern_add_color_stop_rgba(g, 0, c[1], c[2], c[3], 0.22 * GA)
        cairo_pattern_add_color_stop_rgba(g, 1, c[1], c[2], c[3], 0.0)
        cairo_set_source(cr, g); cairo_fill(cr); cairo_pattern_destroy(g)
    end
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
    cairo_new_path(cr)
    cairo_move_to(cr, px(1), py(s[1]))
    for i = 2, n do cairo_line_to(cr, px(i), py(s[i])) end
    cairo_set_line_width(cr, width); col(cr, c, 1); cairo_stroke(cr)
end

-- daily counts as thin columns centred on the same x positions as line()
local function columns(cr, x, y, w, h, s, hi, c)
    local n = #s
    if n < 2 then return end
    hi = math.max(hi or 0, 0.0001)
    local bw = math.max(2, w / n * 0.5)
    col(cr, c, 0.9)
    for i = 1, n do
        local bh = clamp(s[i] / hi, 0, 1) * h
        if bh > 0.5 then
            local bx, r = x + (i - 1) * w / (n - 1) - bw / 2, math.min(3, bw / 2, bh)
            cairo_new_path(cr)
            cairo_move_to(cr, bx, y + h); cairo_line_to(cr, bx, y + h - bh + r)
            cairo_arc(cr, bx + r, y + h - bh + r, r, math.pi, 1.5 * math.pi)
            cairo_arc(cr, bx + bw - r, y + h - bh + r, r, 1.5 * math.pi, 2 * math.pi)
            cairo_line_to(cr, bx + bw, y + h); cairo_close_path(cr); cairo_fill(cr)
        end
    end
end

-- position in the results: 0 = not shown that day (gap); better (smaller) is higher up
local function posline(cr, x, y, w, h, s, hi, c, width)
    local n = #s
    if n < 2 then return end
    local function px(i) return x + (i - 1) * w / (n - 1) end
    local function py(v) return y + clamp((v - 1) / math.max(hi - 1, 1), 0, 1) * h end
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
    local pen = false
    cairo_new_path(cr)
    for i = 1, n do
        if s[i] > 0 then
            if pen then cairo_line_to(cr, px(i), py(s[i])) else cairo_move_to(cr, px(i), py(s[i])) end
            pen = true
        else pen = false end
    end
    cairo_set_line_width(cr, width or 1.6); col(cr, c, 1); cairo_stroke(cr)
    for i = 1, n do
        if s[i] > 0 and (s[i - 1] or 0) == 0 and (s[i + 1] or 0) == 0 then
            dot(cr, px(i), py(s[i]), 2, c, 1)
        end
    end
end

-- small label box; kept inside x0..x1
local function tooltip(cr, parts, cx, y, x0, x1, c)
    local total = 14
    for _, p in ipairs(parts) do total = total + width_of(cr, p[1], SANS, 12, true) end
    local lx = math.max(x0, math.min(x1 - total, cx - total / 2))
    rrect(cr, lx, y, total, 24, 6); col(cr, BG, 0.96); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, 1); col(cr, c, 0.9); cairo_stroke(cr)
    local tx = lx + 7
    for _, p in ipairs(parts) do tx = tx + text(cr, p[1], tx, y + 16.5, SANS, 12, true, p[2], 1, 'l') end
end

local function commas(v)
    local s = string.format('%d', math.floor(v + 0.5))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    return (out:gsub('^,', ''))
end

local function maxof(t) local m = 0; for _, v in ipairs(t) do if v > m then m = v end end; return m end

local function nums(t, from)
    local o = {}
    for i = from or 1, #t do o[#o + 1] = tonumber(t[i]) or 0 end
    return o
end

local function csv(s)
    local o = {}
    for v in (s or ''):gmatch('[^,]+') do o[#o + 1] = tonumber(v) or 0 end
    return o
end

-- the domain comes with the data, so nothing about it is written in here
local function esc(t) return (t:gsub('%W', '%%%0')) end
local function domain() return data and data.domain or '' end
local function short(host) -- 'blog.example.com' -> 'blog'
    local sub = host:gsub('%.?' .. esc(domain()) .. '$', '')
    return sub == '' and domain() or sub
end
local function short_url(u) return (u:gsub('^([%w%-]*)%.?' .. esc(domain()), function(p)
    return p == '' and domain() or p end)) end

local DETAIL = {ap = 1, ac = 1, ad = 1, sq = 1, sp = 1, sc = 1, sd = 1, qp = 1, qc = 1, qd = 1}
local function load_data(days)
    local f = io.open(CACHE .. 'gsc-' .. days .. '.txt', 'r')
    if not f then return nil end
    local d = {site = {}, query = {}, op = {}, det = {}}
    for l in f:lines() do
        local p = {}
        for x in (l .. '\t'):gmatch('(.-)\t') do p[#p + 1] = x end
        local k = table.remove(p, 1)
        if k == 'site' then
            local n = function(i) return tonumber(p[i]) or 0 end
            table.insert(d.site, {host = p[1], c = n(2), i = n(3), ctr = n(4), pos = n(5), pc = n(6),
                pi = n(7), impr = csv(p[8]), clicks = csv(p[9]), posd = csv(p[10]), ppos = n(11)})
        elseif k == 'query' then
            local n = function(i) return tonumber(p[i]) or 0 end
            table.insert(d.query, {q = p[1], c = n(2), i = n(3), pos = n(4), pc = n(5), pi = n(6),
                ppos = n(7), impr = csv(p[8]), clicks = csv(p[9]), posd = csv(p[10])})
        elseif k == 'op' then table.insert(d.op, {q = p[1], c = tonumber(p[2]) or 0,
            i = tonumber(p[3]) or 0, pos = tonumber(p[4]) or 0, page = p[5] or ''})
        elseif DETAIL[k] then
            d.det[k] = d.det[k] or {}
            d.det[k][p[1]] = d.det[k][p[1]] or {}
            table.insert(d.det[k][p[1]], {label = p[2], c = tonumber(p[3]) or 0,
                i = tonumber(p[4]) or 0, pos = tonumber(p[5]) or 0, share = tonumber(p[6]) or 0})
        elseif k then d[k] = p end
    end
    f:close()
    if not d.meta or not d.tot then return nil end
    d.days, d.has_prev, d.step = tonumber(d.meta[4]) or 28, d.meta[5] ~= '0', 1
    d.domain = d.meta[6] or ''
    d.by_host = {}
    for _, s in ipairs(d.site) do d.by_host[s.host] = s end
    d.h_impr, d.h_clicks, d.h_pos = nums(d.h_impr or {}), nums(d.h_clicks or {}), nums(d.h_pos or {})
    d.tot = nums(d.tot)
    if d.days > WEEKLY then            -- long ranges: one point per week, whole weeks up to the last day
        d.step = 7
        local n = #d.h_impr
        d.skip = n % 7
        local function weeks(im, ck, po)
            local a, b, c = {}, {}, {}
            for i = d.skip + 1, n, 7 do
                local x, y, z, w = 0, 0, 0, 0
                for j = i, math.min(n, i + 6) do
                    x, y = x + (im[j] or 0), y + (ck[j] or 0)
                    z, w = z + (po[j] or 0) * (im[j] or 0), w + ((po[j] or 0) > 0 and (im[j] or 0) or 0)
                end
                a[#a + 1], b[#b + 1], c[#c + 1] = x, y, w > 0 and z / w or 0
            end
            return a, b, c
        end
        d.h_impr, d.h_clicks, d.h_pos = weeks(d.h_impr, d.h_clicks, d.h_pos)
        for _, l in ipairs({d.site, d.query}) do
            for _, s in ipairs(l) do s.impr, s.clicks, s.posd = weeks(s.impr, s.clicks, s.posd) end
        end
    end
    d.per = d.step == 7 and 'week' or 'day'
    -- growth: against the previous period, or second half against first half when there is none
    for _, s in ipairs(d.site) do
        if d.has_prev then s.gi, s.gc, s.oi, s.oc = s.i - s.pi, s.c - s.pc, s.pi, s.pc; s.ni, s.nc = s.i, s.c
        else
            local h, a, b, c, e = #s.impr // 2, 0, 0, 0, 0
            for i, v in ipairs(s.impr) do if i <= h then a = a + v else b = b + v end end
            for i, v in ipairs(s.clicks) do if i <= h then c = c + v else e = e + v end end
            s.gi, s.gc, s.oi, s.oc, s.ni, s.nc = b - a, e - c, a, c, b, e
        end
    end
    return d
end
local function det(kind, id) return data.det[kind] and data.det[kind][id] or {} end

local function day_time(s, offset)
    local y, m, dd = s:match('(%d+)-(%d+)-(%d+)')
    if not y then return os.time() end
    return os.time({year = y, month = m, day = dd, hour = 12}) + (offset or 0) * 86400
end

local function at_day(i)              -- date of point i (0 = first) of the current data
    if not data or data.step == 1 then return i or 0 end
    return (data.skip or 0) + (i or 0) * 7
end
local function nice_date(s, offset) return os.date('%d %b', day_time(s, offset)) end
local function point_date(i) return os.date(data.step == 7 and '%b %Y' or '%d %b', day_time(data.meta[1], at_day(i))) end

local function long_date(i)
    if data.step == 1 then return os.date('%a %d %b', day_time(data.meta[1], i)) end
    local a = day_time(data.meta[1], at_day(i))
    return os.date('%d %b', a) .. ' to ' .. os.date('%d %b %Y', a + 6 * 86400)
end

-- ===== state =====
local view = {x = 0, goal = 0, want = 0}             -- 0 overview, 1 compare
local hide = dofile(os.getenv('HOME') .. '/.config/conky/neon-hide.lua')
local vis, vis_moving, HIDDEN = 1, false, 0.25
local focus, pinned = nil, nil                    -- {k = 'A'|'S'|'Q', i = n}
local panel = 0                                   -- hovered comparison chart
local sprA, sprS, sprQ, sprP = {}, {}, {}, {}
local toast, toast_at, toast_tw, press = nil, 0, {}, nil   -- a short message; the thing just clicked flashes
local regions, plots = {{}, {}}, {{}, {}}         -- clickable areas / charts per view
local cur = 1                                     -- view being drawn (index into the two above)
local W, H = 1000, 1508
local GAP = 12
local want_since

local range_i, range_pos, fade = 1, {x = 1, goal = 1}, {x = 1, goal = 1}
local cmp = {avg = false, scale = 'Numbers', sel = {}, slot = {}, alpha = {}, rev = 0,
    morph = {x = 1, goal = 1}, key = nil, hover = nil}

local function region(x, y, w, h, fn, r, c)
    regions[cur][#regions[cur] + 1] = {x = x, y = y, w = w, h = h, fn = fn, r = r or 6, c = c or CYAN}
end
local function button(cr, label, x, y, w, on, fn, h)
    h = h or 28
    rrect(cr, x, y, w, h, 8)
    col(cr, CYAN, on and 0.28 or 0.12); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, on and 1.4 or 1); col(cr, CYAN, on and 1 or 0.4); cairo_stroke(cr)
    text(cr, label, x + w / 2, y + h / 2 + 4.5, SANS, 12.5, true, on and WHITE or TEXT, 1, 'c')
    if GA > 0.9 then region(x, y, w, h, fn, 8) end
end
local function bwidth(cr, label) return width_of(cr, label, SANS, 12.5, true) + 24 end

local function open_url(u, say)
    if u:match("^https://[%w%.%-_/%%%?=&:!+~]+$") then
        os.execute("xdg-open '" .. u .. "' >/dev/null 2>&1 &")
        toast, toast_at = say, os.time()
    end
end
local function enc(s) return (s:gsub('[^%w%-_%.~]', function(c) return string.format('%%%02X', c:byte()) end)) end
local GSC = 'https://search.google.com/search-console/performance/search-analytics?resource_id=sc-domain%3A'

-- ===== overview layout =====
-- The summary is fixed to the top; below it the sites and the searches share the rest. The opened row
-- takes BIG, every other row of both lists the same smaller height, so the pointer is always still
-- inside the row it opened and nothing flickers. "Show all" lengthens one list and shortens the other.
local more, hold = nil, false                     -- 'S' or 'Q'; hold: the summary stays closed after a click in it
local sprM = {S = {}, Q = {}}
local function live_sites()
    local o = {}
    for _, s in ipairs(data.site) do if s.i > 0 then o[#o + 1] = s end end
    return o
end
local function counts()                           -- rows shown: sites, searches (short / all sites / all searches)
    local s, q = #live_sites(), math.min(#data.query, 20)
    s = math.min(s, 24)
    local s0 = math.min(s, 12 + math.max(0, 11 - q))
    return s0, math.min(q, 11), s, math.min(q, 5), math.min(s, 6), q
end

local function layout(eA, eS, eQ, mS, mQ)
    local s0, q0, s1, q1, s2, q2 = counts()
    local g = {nS = s1, nQ = q2, cS = s0, y1 = Y1, wS = {}, wQ = {}, sS = 0, sQ = 0}
    local sum = 0
    for i = 1, s1 do
        local w = i <= s0 and 1 or 0
        w = w + mS * ((i <= s1 and 1 or 0) - w) + mQ * ((i <= s2 and 1 or 0) - w)
        g.wS[i] = clamp(w, 0, 1); sum = sum + g.wS[i]; g.sS = g.sS + (eS[i] or 0)
    end
    for i = 1, q2 do
        local w = i <= q0 and 1 or 0
        w = w + mS * ((i <= q1 and 1 or 0) - w) + mQ * ((i <= q2 and 1 or 0) - w)
        g.wQ[i] = clamp(w, 0, 1); sum = sum + g.wQ[i]; g.sQ = g.sQ + (eQ[i] or 0)
    end
    g.foldS = (#data.site > s0) and FOLD or 0
    g.foldQ = q2 > q0 and FOLD or 0
    local fixed = Y1 + 2 * GAP + 2 * HEAD + g.foldS + g.foldQ + 8 + 1
    local short = (s0 + q0)                       -- few rows: they do not stretch, the graphs get the room
    local least = math.max(short * 44, BIG + (short - 1) * 26, 88)
    local room = math.min(H - fixed - A0, least)
    g.h1 = math.min(H - fixed - room, 800)
    room = room - eA * EA
    g.h1 = g.h1 + eA * EA
    local open = clamp(g.sS + g.sQ, 0, 1)
    local h = math.min(44, room / math.max(sum, 1))
    local small = math.min(h, (room - BIG) / math.max(sum - 1, 1))
    h = mix(h, small, open)
    local function rows(n, w, e, top)
        local ys, hs, y = {}, {}, top
        for i = 1, n do
            ys[i], hs[i] = y, w[i] * (h + (e[i] or 0) * (BIG - small))
            y = y + hs[i]
        end
        return ys, hs, y
    end
    local y
    g.y2 = g.y1 + g.h1 + GAP
    g.sy, g.sh, y = rows(s1, g.wS, eS, g.y2 + HEAD)
    if s1 == 0 then y = y + 44 end
    g.h2 = y + 4 + g.foldS - g.y2
    g.y3 = g.y2 + g.h2 + GAP
    g.qy, g.qh, y = rows(q2, g.wQ, eQ, g.y3 + HEAD)
    if q2 == 0 then y = y + 44 end
    g.hq = y + 4 + g.foldQ - g.y3
    return g
end

local function layout_for(f)
    local eS, eQ = {}, {}
    if f and f.k == 'S' then eS[f.i] = 1 elseif f and f.k == 'Q' then eQ[f.i] = 1 end
    return layout(f and f.k == 'A' and 1 or 0, eS, eQ, more == 'S' and 1 or 0, more == 'Q' and 1 or 0)
end

local function item_at(g, x, y)
    if x < 0 or x > W then return nil end
    if y >= g.y1 and y <= g.y1 + g.h1 then return {k = 'A', i = 1} end
    for i = 1, g.nS do if g.wS[i] > 0 and y >= g.sy[i] and y < g.sy[i] + g.sh[i] then return {k = 'S', i = i} end end
    for i = 1, g.nQ do if g.wQ[i] > 0 and y >= g.qy[i] and y < g.qy[i] + g.qh[i] then return {k = 'Q', i = i} end end
end
local function same(a, b) return (a == nil and b == nil) or (a and b and a.k == b.k and a.i == b.i) end

-- ===== comparison layout =====
local PANELS = {'Views', 'Clicks', 'Click rate', 'Place in the results'}
local function cmp_layout(e)
    local rows = math.ceil(#live_sites() / 5)
    local g = {ty = Y1, th = 92 + rows * 34 + 6}
    g.ih = 118
    g.iy = H - 1 - g.ih
    local top = g.ty + g.th + GAP
    local area = g.iy - GAP - top - 3 * 10
    local sum = e[1] + e[2] + e[3] + e[4]
    g.py, g.ph = {}, {}
    local y = top
    for i = 1, 4 do
        g.ph[i] = area / 4 * (1 + e[i] * 0.6 - (sum - e[i]) * 0.2)
        g.py[i] = y
        y = y + g.ph[i] + 10
    end
    return g
end

-- ===== pointer =====
local function retarget()
    if view.want == 1 then
        local e = {0, 0, 0, 0}
        if panel > 0 then e[panel] = 1 end
        local g = cmp_layout(e)
        local hit = 0
        for i = 1, 4 do
            if my >= g.py[i] and my < g.py[i] + g.ph[i] + 10 and mx >= 0 then hit = i end
        end
        panel = hit
        return
    end
    local f = focus
    local hit = item_at(layout_for(f or pinned), mx, my)
    if hold then
        if hit and hit.k == 'A' then return end
        hold = false
    end
    if hit == nil then return end                 -- on a heading or a "show all" line: nothing moves away
    if f == nil and pinned and same(hit, pinned) then focus = {k = hit.k, i = hit.i}; return end
    f = hit
    for _ = 1, 4 do
        hit = item_at(layout_for(f), mx, my)
        if hit == nil or same(hit, f) then break end
        f = hit
    end
    if not same(f, focus) then focus = f end
end

local OTHER_BUTTON = {right = true, middle = true, back = true, forward = true, ['2'] = true, ['3'] = true,
    ['273'] = true, ['274'] = true}
function conky_gsc_mouse(event)
    if vis < 0.5 and event.type ~= 'mouse_leave' then return false end
    local t = event.type
    last_move = T or 0
    if (t == 'mouse_move' or t == 'mouse_enter') and T_step ~= FAST then T_step = FAST; conky_set_update_interval(FAST) end
    if t == 'mouse_move' or t == 'mouse_enter' then
        mx, my = (event.x or -1) - PAD, (event.y or -1) - PAD
        if not inside_board then want_since = T or 0 end
        inside_board = true
        if data and T and want_since and T - want_since > 0.09 then retarget() end
    elseif t == 'mouse_leave' then
        mx, my = -1, -1
        inside_board, focus, panel, hold = false, nil, 0, false
        if cmp.hover then cmp.hover = nil; dirty = true end
    elseif t == 'button_down' and data and not OTHER_BUTTON[tostring(event.button)] then
        mx, my = (event.x or -1) - PAD, (event.y or -1) - PAD
        local list = regions[view.want + 1]
        for i = #list, 1, -1 do
            local r = list[i]
            if inside(r.x, r.y, r.w, r.h) then
                press = {x = r.x, y = r.y, w = r.w, h = r.h, r = r.r, t = 0}
                r.fn(); dirty = true; return true
            end
        end
        if view.want == 0 and focus then   -- click keeps a section open after the pointer leaves
            if same(focus, pinned) then pinned = nil else
                local s = focus.k == 'S' and data.site[focus.i] or data.query[focus.i]
                pinned = {k = focus.k, i = focus.i, id = focus.k ~= 'A' and (s.host or s.q) or nil}
            end
            dirty = true
        end
        return true
    end
    return false
end

-- ===== small building blocks =====
local function share_rows(cr, x, y, w, title, rows, n, step)
    text(cr, title, x, y, SANS, 12, true, SOFT, 1, 'l')
    local top = 0
    for i = 1, math.min(n, #rows) do top = math.max(top, rows[i].share) end
    for i = 1, math.min(n, #rows) do
        local r, yy = rows[i], y + 2 + i * step
        text(cr, fit(cr, r.label, SANS, 12, false, 78), x, yy, SANS, 12, false, TEXT, 1, 'l')
        local bx, bw = x + 84, w - 84 - 38
        rrect(cr, bx, yy - 7, bw, 5, 2.5); col(cr, MAGENTA, 0.2); cairo_fill(cr)
        rrect(cr, bx, yy - 7, math.max(5, bw * r.share / math.max(top, 1)), 5, 2.5); col(cr, MAGENTA, 1); cairo_fill(cr)
        text(cr, string.format('%.0f%%', r.share), x + w, yy, SANS, 12, false, TEXT, 1, 'r')
    end
    if #rows == 0 then text(cr, 'Google gives no detail', x, y + 2 + step, SANS, 12, false, SOFT, 1, 'l') end
end

local function list_rows(cr, x, y, w, title, rows, n, step, label)
    text(cr, title, x, y, SANS, 12, true, SOFT, 1, 'l')
    text(cr, 'Clicks', x + w - 98, y, SANS, 12, true, SOFT, 1, 'r')
    text(cr, 'Views', x + w - 46, y, SANS, 12, true, SOFT, 1, 'r')
    text(cr, 'Place', x + w, y, SANS, 12, true, SOFT, 1, 'r')
    for i = 1, math.min(n, #rows) do
        local r, yy = rows[i], y + 2 + i * step
        text(cr, fit(cr, label and label(r.label) or r.label, SANS, 12, false, w - 148), x, yy, SANS, 12, false, TEXT, 1, 'l')
        text(cr, commas(r.c), x + w - 98, yy, SANS, 12, true, r.c > 0 and TEXT or SOFT, 1, 'r')
        text(cr, commas(r.i), x + w - 46, yy, SANS, 12, false, TEXT, 1, 'r')
        text(cr, string.format('%.1f', r.pos), x + w, yy, SANS, 12, false, TEXT, 1, 'r')
    end
    if #rows == 0 then text(cr, 'Google gives no detail for this one', x, y + 2 + step, SANS, 12, false, SOFT, 1, 'l') end
end

local function strip_title(cr, x, y, w, label, note, c)
    cairo_set_line_width(cr, 3); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND); col(cr, c, 1); seg(cr, x + 1, y - 4, x + 11, y - 4)
    text(cr, label, x + 18, y, SANS, 12, true, TEXT, 1, 'l')
    text(cr, note, x + w, y, SANS, 12, false, SOFT, 1, 'r')
end
local function baseline(cr, x, y, w) cairo_set_line_width(cr, 1); col(cr, WHITE, 0.22); seg(cr, x, y, x + w, y) end

-- registers a chart group for the crosshair
local function plot(p) if GA > 0.9 then plots[cur][#plots[cur] + 1] = p end end

local function sum(t) local s = 0; for _, v in ipairs(t) do s = s + v end; return s end
local function worst(t) local m = 1; for _, v in ipairs(t) do if v > m then m = v end end; return m end

-- ===== overview =====
local set_sites            -- defined with the comparison view
local draw_overview
do
local X = {name = 34, sp = 330, spw = 210, cl = 640, cld = 704, im = 800, imd = 866, ctr = 932}
local DX, DW = 34, 540            -- opened charts: left edge and width
local RX, RW = 606, 378           -- opened lists

-- change of a count against the period before: a triangle, coloured only when it is big enough to matter
local function change(cr, now, before, xr, y, least)
    if before < 0 or (before == 0 and now == 0) then return end
    local new = before == 0
    local p = new and 0 or (now - before) / before * 100
    if not new and math.abs(p) < 0.5 then text(cr, 'same', xr, y, SANS, 12, false, SOFT, 1, 'r'); return end
    local s = new and 'new' or (math.abs(p) > 999 and '>999%' or string.format('%d%%', math.floor(math.abs(p) + 0.5)))
    local matters = math.abs(now - before) >= least and (new or math.abs(p) >= 15)
    local up = now > before
    local adv = text(cr, s, xr, y, SANS, 12, false, matters and TEXT or SOFT, 1, 'r')
    tri(cr, xr - adv - 8, y - 4.5, up, matters and (up and GREEN or RED) or SOFT)
end

local function header_numbers(cr, s, by)
    X.pos = W - 16
    local live = s.i > 0
    text(cr, commas(s.c), X.cl, by, SANS, 13, true, s.c > 0 and TEXT or SOFT, 1, 'r')
    change(cr, s.c, s.pc, X.cld, by, 5)
    text(cr, commas(s.i), X.im, by, SANS, 13, false, live and TEXT or SOFT, 1, 'r')
    change(cr, s.i, s.pi, X.imd, by, 50)
    local ctr = s.ctr or (live and 100 * s.c / s.i or 0)
    text(cr, live and string.format('%.1f%%', ctr) or '–', X.ctr, by, SANS, 13, false, live and TEXT or SOFT, 1, 'r')
    text(cr, live and string.format('%.1f', s.pos) or '–', X.pos, by, SANS, 13, false, live and TEXT or SOFT, 1, 'r')
end

-- frame of an opened row
local function row_frame(cr, y, h, e)
    if e <= 0.01 then return end
    rrect(cr, 8.5, y + 1, W - 17, h - 2, 9); col(cr, CYAN, 0.10 * e); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, 1.4); col(cr, CYAN, 0.85 * e); cairo_stroke(cr)
end

-- charts and lists of an opened site or query
local function opened(cr, d, s, y, e, kind, id, pin)
    local a = smooth((e - 0.35) / 0.6)
    if a <= 0 then return end
    local old = GA
    GA = GA * a
    local n = #s.impr
    local site = kind == 'S'
    local full = site and s.host or (fit(cr, s.q, SANS, 16, true, 286) ~= s.q and s.q) or nil       -- a cut search, in full
    local adv = full and text(cr, fit(cr, full, SANS, 12, false, 350), DX, y + 45, SANS, 12, false, SOFT, 1, 'l') + 14 or 0
    if pin then ICON(cr, 'ok', DX + adv, y + 35, 12, CYAN, 1, 2); adv = adv + 18 end
    text(cr, pin and 'kept open, click to close' or 'click to keep open', DX + adv, y + 45, SANS, 12, false, SOFT, 1, 'l')
    strip_title(cr, DX, y + 72, DW, 'Clicks per ' .. d.per, 'most: ' .. commas(maxof(s.clicks)), CYAN)
    columns(cr, DX, y + 80, DW, 52, s.clicks, math.max(1, maxof(s.clicks)), CYAN)
    baseline(cr, DX - 5, y + 132, DW + 10)
    local pmax = worst(s.posd)
    strip_title(cr, DX, y + 258, DW, 'Place in the results, 1 is the top', string.format('lowest: %.0f', pmax), YELLOW)
    posline(cr, DX, y + 268, DW, 54, s.posd, pmax, YELLOW)
    baseline(cr, DX, y + 324, DW)
    for _, k in ipairs({0, 0.25, 0.5, 0.75, 1}) do
        local i = math.floor((n - 1) * k + 0.5)
        text(cr, point_date(i), DX + DW * k, y + 343, SANS, 12, false, SOFT, 1, k == 0 and 'l' or (k == 1 and 'r' or 'c'))
    end
    if site then
        list_rows(cr, RX, y + 72, RW, 'Searched for', det('sq', id), 5, 18)
        list_rows(cr, RX, y + 196, RW, 'Pages found', det('sp', id), 4, 18)
        share_rows(cr, RX, y + 302, 180, 'Countries', det('sc', id), 3, 18)
        share_rows(cr, RX + 198, y + 302, 180, 'Devices', det('sd', id), 3, 18)
        local w1, w2 = bwidth(cr, 'Open site'), bwidth(cr, 'Compare')
        button(cr, 'Open site', X.sp, y + 6, w1, false, function()
            if s.host:match('^[%w%.%-]+$') then open_url('https://' .. s.host .. '/', 'Opening ' .. s.host .. '…') end end)
        button(cr, 'Compare', X.sp + w1 + 8, y + 6, w2, false, function()
            set_sites({s.host}, true); view.want = 1 end)
    else
        list_rows(cr, RX, y + 72, RW, 'Pages shown for it', det('qp', id), 4, 18, short_url)
        share_rows(cr, RX, y + 172, 180, 'Countries', det('qc', id), 4, 18)
        share_rows(cr, RX + 198, y + 172, 180, 'Devices', det('qd', id), 3, 18)
        if d.has_prev then
            text(cr, string.format('The %d days before', d.days), RX, y + 282, SANS, 12, true, SOFT, 1, 'l')
            text(cr, string.format('%s clicks, %s views, place %s', commas(s.pc), commas(s.pi), s.ppos > 0 and string.format('%.1f', s.ppos) or '–'),
                RX, y + 302, SANS, 12, false, TEXT, 1, 'l')
        end
        button(cr, 'Open in Search Console', X.sp + 14, y + 6, bwidth(cr, 'Open in Search Console'), false, function()
            open_url(GSC .. enc(domain()) .. '&query=!' .. enc(s.q), 'Opening Search Console…') end)
    end
    if e > 0.98 then
        plot({x = DX, y = y + 60, w = DW, h = 266, n = n, t0 = d.meta[1],
            strips = {{s.clicks, y + 80, 52, math.max(1, maxof(s.clicks)), CYAN},
                {s.impr, y + 166, 62, math.max(1, maxof(s.impr) * 1.08), MAGENTA}, {s.posd, y + 268, 54, worst(s.posd), YELLOW, true}},
            impr = s.impr, clicks = s.clicks, pos = s.posd, ty = y + 136})
    end
    GA = old
end

-- the small graph of a row, growing into the opened chart
local function grow_graph(cr, s, y, h, e)
    local p = 7 * math.min(1, h / 36)
    local gx, gw = mix(X.sp, DX, e), mix(X.spw, DW, e)
    local gy, gh = mix(y + (h - math.min(h, 36)) / 2 * (1 - e) + p, y + 166, e), mix(math.min(h, 36) - 2 * p, 62, e)
    local top = maxof(s.impr) * mix(1, 1.08, e)
    if e > 0.3 then
        local old = GA; GA = GA * smooth((e - 0.3) / 0.6)
        baseline(cr, gx, gy + gh, gw)
        strip_title(cr, gx, gy - 8, gw, 'Views per ' .. data.per, string.format('most: %s, average: %s',
            commas(maxof(s.impr)), commas(sum(s.impr) / math.max(1, #s.impr))), MAGENTA)
        GA = old
    end
    line(cr, gx, gy, gw, gh, s.impr, top, MAGENTA, e > 0.01, mix(1.4, 1.8, e))
end

local function signed(v) return (v < 0 and '-' or '+') .. commas(math.abs(v)) end

-- is it going well? one sentence, one explanation, and what moved most
local function summary(d)
    if d.say then return d.say end
    local t = d.tot
    local o = {up = {}, down = {}}
    for i, s in ipairs(d.site) do s.index = i end
    local l = {}
    for _, s in ipairs(d.site) do if s.gc ~= 0 then l[#l + 1] = s end end
    table.sort(l, function(a, b) if a.gc ~= b.gc then return a.gc > b.gc end return a.i > b.i end)
    for i = 1, 3 do
        if l[i] and l[i].gc >= 2.5 then o.up[#o.up + 1] = l[i] end
        local e = l[#l + 1 - i]
        if e and e.gc <= -2.5 then o.down[#o.down + 1] = e end
    end
    local now, before, than = t[1], t[5], string.format('than in the %d days before', d.days)
    if not d.has_prev then
        local half = #d.h_clicks // 2
        now, before = 0, 0
        for i, v in ipairs(d.h_clicks) do if i <= half then before = before + v elseif i > #d.h_clicks - half then now = now + v end end
        than = string.format('in the second half of these %d days than in the first', d.days)
    end
    local p = before > 0 and (now - before) / before * 100 or (now > 0 and 100 or 0)
    local main
    if t[2] <= 0 then
        o.title, o.sub, o.icon = 'Nothing yet: no site was shown in Google', 'New sites need some weeks before they appear in the results.', 'info'
    elseif math.max(now, before) < 10 then
        o.title, o.icon = string.format('Quiet so far: %s click%s', commas(t[1]), t[1] == 1 and '' or 's'), 'info'
    elseif p >= 8 then o.title, o.icon, main = string.format('Going well: %.0f%% more clicks %s', p, than), 'ok', o.up[1]
    elseif p <= -8 then o.title, o.icon, main = string.format('Going down: %.0f%% fewer clicks %s', -p, than), 'warn', o.down[1]
    else o.title, o.icon = d.has_prev and string.format('Steady: about as many clicks as in the %d days before', d.days) or 'Steady: clicks stayed about the same', 'ok' end
    if not o.sub then
        local parts = {}
        if main and math.abs(main.gc) >= 0.3 * math.abs(now - before) then
            parts[1] = string.format('%s made the biggest difference (%s clicks).', short(main.host), signed(main.gc))
        end
        if d.has_prev and t[6] > 0 and t[8] > 0 then
            local v, q = (t[2] - t[6]) / t[6] * 100, t[4] - t[8]
            local seen = math.abs(v) < 5 and 'Shown about as often as before' or string.format('Shown %.0f%% %s often than before', math.abs(v), v > 0 and 'more' or 'less')
            local where = math.abs(q) < 0.5 and 'in about the same place' or (q > 0 and 'in lower places' or 'in higher places')
            parts[#parts + 1] = seen .. (((v > 0) == (q > 0)) and math.abs(q) >= 0.5 and math.abs(v) >= 5 and ', but ' or ', ') .. where .. '.'
        elseif not d.has_prev then parts[#parts + 1] = 'Google keeps no full year before that to compare with.' end
        o.sub = table.concat(parts, ' ')
    end
    d.say = o
    return o
end

-- opens a site's row from the summary; the summary itself stays closed until the pointer has left it
local function show_site(s)
    local closed = counts()
    if s.index > closed and more ~= 'S' then more = 'S' end
    pinned, focus, hold = {k = 'S', i = s.index, id = s.host}, nil, true
end

local function draw_summary(cr, d, y1, h1, eA)
    local t, say = d.tot, summary(d)
    card(cr, 0.5, y1, W - 1, h1, nil, nil, eA)
    local sc = say.icon == 'warn' and AMBER or CYAN
    dot(cr, 38, y1 + 39, 21, sc, 0.20); ICON(cr, say.icon, 27, y1 + (say.icon == 'warn' and 27 or 28), 22, sc, 1, 2.2)
    text(cr, fit(cr, say.title, SANS, 20, true, W - 90), 74, y1 + 36, SANS, 20, true, TEXT, 1, 'l')
    text(cr, fit(cr, say.sub, SANS, 13, false, W - 90), 74, y1 + 58, SANS, 13, false, SOFT, 1, 'l')
    -- four numbers, each with what it was before
    local tw = (W - 32) / 4
    for i, k in ipairs({{'Clicks', commas(t[1]), t[1], t[5], commas(math.max(0, t[5]))}, {'Views', commas(t[2]), t[2], t[6], commas(math.max(0, t[6]))},
        {'Click rate', string.format('%.2f%%', t[3]), t[3], t[7], string.format('%.2f%%', t[7])}, {'Average place', string.format('%.1f', t[4]), t[4], t[8], string.format('%.1f', t[8])}}) do
        local tx = 16.5 + (i - 1) * tw
        text(cr, k[1], tx, y1 + 94, SANS, 12.5, true, SOFT, 1, 'l')
        text(cr, k[2], tx, y1 + 124, SANS, 27, true, TEXT, 1, 'l')
        if d.has_prev and k[4] > 0 then
            local diff = k[3] - k[4]
            local p = diff / k[4] * 100
            local good, words = diff > 0, string.format('%.0f%% %s', math.abs(p), diff > 0 and 'more' or 'less')
            if i == 3 then words = string.format('%.0f%% %s', math.abs(p), diff > 0 and 'higher' or 'lower')
            elseif i == 4 then good = diff < 0; words = string.format('%.1f %s', math.abs(diff), good and 'higher up' or 'further down') end
            if (i < 4 and math.abs(p) < 0.5) or (i == 4 and math.abs(diff) < 0.05) then
                text(cr, 'same as before', tx, y1 + 144, SANS, 12.5, false, SOFT, 1, 'l')
            else
                tri(cr, tx + 5, y1 + 139.5, good, good and GREEN or RED)
                local adv = text(cr, words, tx + 16, y1 + 144, SANS, 12.5, true, TEXT, 1, 'l')
                text(cr, 'was ' .. k[5], tx + 22 + adv, y1 + 144, SANS, 12.5, false, SOFT, 1, 'l')
            end
        end
    end
    -- what moved, and where a better title or page would pay off
    local bw = (W - 32 - 24) / 3
    local function box(i, title, icon, c, note)
        local x = 16 + (i - 1) * (bw + 12)
        rrect(cr, x, y1 + 162, bw, 146, 9); col(cr, WHITE, 0.045); cairo_fill(cr)
        if icon then ICON(cr, icon, x + 12, y1 + 172, 14, c, 1) else tri(cr, x + 18, y1 + 179.5, i == 1, c, 5.5) end
        local adv = text(cr, title, x + 33, y1 + 184, SANS, 13, true, TEXT, 1, 'l')
        if note then text(cr, note, x + 41 + adv, y1 + 184, SANS, 12, false, SOFT, 1, 'l') end
        return x
    end
    local function entry(x, i, name, value, icon, fn)
        local y = y1 + 194 + (i - 1) * 36
        local vw = text(cr, value, x + bw - 30, y + 22.5, SANS, 12.5, false, TEXT, 1, 'r')
        text(cr, fit(cr, name, SANS, 13, true, bw - vw - 54), x + 12, y + 22.5, SANS, 13, true, TEXT, 1, 'l')
        ICON(cr, icon, x + bw - 24, y + 11, 14, SOFT, 1)
        region(x + 4, y + 1, bw - 8, 34, fn, 7)
    end
    for k, l in ipairs({say.up, say.down}) do
        local x = box(k, k == 1 and 'Rising' or 'Falling', nil, k == 1 and GREEN or RED, not d.has_prev and '2nd half against 1st' or nil)
        for i, s in ipairs(l) do
            entry(x, i, short(s.host), string.format('%s click%s, now %s', signed(s.gc), math.abs(s.gc) == 1 and '' or 's', commas(s.nc)), 'go', function() show_site(s) end)
        end
        if #l == 0 then text(cr, k == 1 and 'No site gained clicks worth naming.' or 'No site lost clicks worth naming.', x + 12, y1 + 216, SANS, 12.5, false, SOFT, 1, 'l') end
    end
    local x = box(3, 'Worth improving', 'star', CYAN, 'seen often, hardly clicked')
    for i = 1, math.min(3, #d.op) do
        local q = d.op[i]
        entry(x, i, q.q, string.format('%s views, %s click%s', commas(q.i), commas(q.c), q.c == 1 and '' or 's'), 'out', function()
            open_url(GSC .. enc(domain()) .. '&query=!' .. enc(q.q), 'Opening Search Console…') end)
    end
    if #d.op == 0 then text(cr, 'Nothing stands out.', x + 12, y1 + 216, SANS, 12.5, false, SOFT, 1, 'l') end

    -- clicks and views: one graph each, sharing the dates
    local hi, hc, hp = d.h_impr, d.h_clicks, d.h_pos
    local gx, gw = 16.5, mix(W - 33, DW + 16, eA)
    local h = (h1 - eA * EA - 408) / 2                        -- taller when the lists below are short
    local cy, vy = y1 + 342, y1 + 342 + h + 32
    local cmax, vmax = math.max(1, maxof(hc) * 1.06), math.max(1, maxof(hi) * 1.06)
    local function best(t) local k = 1; for i, v in ipairs(t) do if v > t[k] then k = i end end return k - 1 end
    strip_title(cr, gx, cy - 9, gw, 'Clicks per ' .. d.per, string.format('most: %s, %s', commas(maxof(hc)), long_date(best(hc))), CYAN)
    strip_title(cr, gx, vy - 9, gw, 'Views per ' .. d.per, string.format('most: %s, %s', commas(maxof(hi)), long_date(best(hi))), MAGENTA)
    for _, g in ipairs({{cy, hc, cmax, CYAN}, {vy, hi, vmax, MAGENTA}}) do
        cairo_set_line_width(cr, 1); col(cr, WHITE, 0.07); seg(cr, gx, g[1], gx + gw, g[1]); seg(cr, gx, g[1] + h / 2, gx + gw, g[1] + h / 2)
        line(cr, gx, g[1], gw, h, g[2], g[3], g[4], true, 2)
        baseline(cr, gx, g[1] + h, gw)
    end
    local fin = smooth((eA - 0.35) / 0.6)
    local py = vy + h + 34
    if fin > 0 then
        GA = fin
        local pmax = worst(hp)
        strip_title(cr, gx, py - 9, gw, 'Average place, 1 is the top', string.format('lowest: %.1f', pmax), YELLOW)
        posline(cr, gx, py, gw, 56, hp, pmax, YELLOW)
        baseline(cr, gx, py + 60, gw)
        list_rows(cr, RX, y1 + 333, RW, 'Pages found most', det('ap', 'all'), 6, 19, short_url)
        share_rows(cr, RX, y1 + 475, 180, 'Countries', det('ac', 'all'), 6, 19)
        share_rows(cr, RX + 198, y1 + 475, 180, 'Devices', det('ad', 'all'), 3, 19)
        GA = 1
        if eA > 0.98 then
            plot({x = gx, y = cy - 4, w = gw, h = py + 64 - cy, n = #hi, t0 = d.meta[1], impr = hi, clicks = hc, pos = hp, ty = cy + h + 2,
                strips = {{hc, cy, h, cmax, CYAN}, {hi, vy, h, vmax, MAGENTA}, {hp, py, 56, pmax, YELLOW, true}}})
        end
    end
    for _, k in ipairs({0, 0.25, 0.5, 0.75, 1}) do
        text(cr, point_date(math.floor((#hi - 1) * k + 0.5)), gx + gw * k, y1 + h1 - 11, SANS, 12, false, SOFT, 1, k == 0 and 'l' or (k == 1 and 'r' or 'c'))
    end
end

-- the last line of a list: shows all of it, or the short version again
local function fold_line(cr, y, label, note, fn, on)
    baseline(cr, 16, y + 2, W - 32)
    ICON(cr, on and 'up2' or 'open', 32, y + 14, 14, CYAN, 1, 2)
    local adv = text(cr, label, 54, y + 25.5, SANS, 13, true, TEXT, 1, 'l')
    text(cr, fit(cr, note, SANS, 12.5, false, W - 110 - adv), W - 16, y + 25.5, SANS, 12.5, false, SOFT, 1, 'r')
    region(8, y + 5, W - 16, 31, fn, 7)
end

function draw_overview(cr, d, g)
    draw_summary(cr, d, g.y1, g.h1, sprA.x or 0)
    X.pos = W - 16
    local function heads(y, first)
        text(cr, first, X.name, y, SANS, 12, true, SOFT, 1, 'l')
        for _, k in ipairs({{'Clicks', X.cl}, {'Views', X.im}, {'Click rate', X.ctr}, {'Place', X.pos}}) do text(cr, k[1], k[2], y, SANS, 12, true, SOFT, 1, 'r') end
    end
    -- ----- sites -----
    local y2, live = g.y2, #live_sites()
    local none = #d.site - live
    card(cr, 0.5, y2, W - 1, g.h2, 'Sites', 'of ' .. domain() .. ', most seen first', 0, 'point at a row for more')
    heads(y2 + 56, 'Site')
    text(cr, 'Views per ' .. d.per, X.sp, y2 + 56, SANS, 12, true, SOFT, 1 - clamp(g.sS, 0, 1), 'l')
    for r = 1, g.nS do
        local s, yy, h = d.site[r], g.sy[r], g.sh[r]
        local w = g.wS[r]
        if w > 0.02 and h > 3 then
            local e = sprS[r] and sprS[r].x or 0
            local old = GA; GA = GA * smooth(w)
            row_frame(cr, yy, h, e)
            local by = yy + mix(h / 2 + 4.5, 25, e)
            local size = math.floor(mix(13, 16, e) * 4 + 0.5) / 4
            text(cr, fit(cr, short(s.host), SANS, size, true, 282), X.name, by, SANS, size, true, TEXT, 1, 'l')
            grow_graph(cr, s, yy, h, e)
            header_numbers(cr, s, by)
            if e > 0.3 then
                cairo_save(cr); cairo_rectangle(cr, 0, yy, W, h); cairo_clip(cr)
                opened(cr, d, s, yy, e, 'S', s.host, pinned and pinned.k == 'S' and pinned.i == r)
                cairo_restore(cr)
            end
            GA = old
        end
    end
    if live == 0 then text(cr, 'No site was shown in Google in these ' .. d.days .. ' days.', X.name, y2 + 92, SANS, 13, false, SOFT, 1, 'l') end
    if g.foldS > 0 then
        local names = {}
        for i = live + 1, #d.site do names[#names + 1] = short(d.site[i].host) end
        local never = none > 0 and string.format('%s never shown: %s', none == 1 and 'one' or none, table.concat(names, ', ')) or 'all of them were shown in Google'
        fold_line(cr, y2 + g.h2 - FOLD, more == 'S' and 'Show fewer sites' or string.format('Show all %d sites', #d.site),
            more == 'S' and never or (live > g.cS and string.format('%d quieter ones', live - g.cS) .. (none > 0 and ', ' or '') or '') .. (none > 0 and more ~= 'S' and string.format('%d never shown', none) or ''),
            function() more = more ~= 'S' and 'S' or nil; pinned, focus = nil, nil end, more == 'S')
    end

    -- ----- searches -----
    local y3 = g.y3
    card(cr, 0.5, y3, W - 1, g.hq, 'What people searched for', 'most clicked first', 0)
    heads(y3 + 56, 'Search')
    text(cr, 'Views per ' .. d.per, X.sp, y3 + 56, SANS, 12, true, SOFT, 1 - clamp(g.sQ, 0, 1), 'l')
    for r = 1, g.nQ do
        local q, yy, h = d.query[r], g.qy[r], g.qh[r]
        local w = g.wQ[r]
        if w > 0.02 and h > 3 then
            local e = sprQ[r] and sprQ[r].x or 0
            local old = GA; GA = GA * smooth(w)
            row_frame(cr, yy, h, e)
            local by = yy + mix(h / 2 + 4.5, 25, e)
            local size = math.floor(mix(13, 16, e) * 4 + 0.5) / 4
            text(cr, fit(cr, q.q, SANS, size, e > 0.5, 286), X.name, by, SANS, size, e > 0.5, TEXT, 1, 'l')
            grow_graph(cr, q, yy, h, e)
            header_numbers(cr, q, by)
            if e > 0.3 then
                cairo_save(cr); cairo_rectangle(cr, 0, yy, W, h); cairo_clip(cr)
                opened(cr, d, q, yy, e, 'Q', tostring(r), pinned and pinned.k == 'Q' and pinned.i == r)
                cairo_restore(cr)
            end
            GA = old
        end
    end
    if g.nQ == 0 then text(cr, 'Google has not named any searches yet.', X.name, y3 + 92, SANS, 13, false, SOFT, 1, 'l') end
    if g.foldQ > 0 then
        fold_line(cr, y3 + g.hq - FOLD, more == 'Q' and 'Show fewer searches' or string.format('Show all %d searches', g.nQ), '',
            function() more = more ~= 'Q' and 'Q' or nil; pinned, focus = nil, nil end, more == 'Q')
    end
end

end

-- ===== comparison =====
local is_sel, preset, colour_of, build_series, norm, norm_at, fmt, panel_rect, draw_compare
do
-- validated dark-surface categorical order; a site keeps its colour while it stays selected
local HUES = {}
for i, h in ipairs({'3987e5', 'd95926', '199e70', 'c98500', 'd55181', '0ca30c', '9085e9', 'e66767'}) do
    HUES[i] = {tonumber(h:sub(1, 2), 16) / 255, tonumber(h:sub(3, 4), 16) / 255, tonumber(h:sub(5, 6), 16) / 255}
end
local GREY = {0.62, 0.62, 0.6}

function is_sel(h) for _, x in ipairs(cmp.sel) do if x == h then return true end end return false end
local function free_slot()
    local used = {}
    for _, h in ipairs(cmp.sel) do if cmp.slot[h] then used[cmp.slot[h]] = true end end
    for i = 1, MAX_LINES do if not used[i] then return i end end
    return 1
end
local function bump() cmp.rev = cmp.rev + 1; dirty = true end
local function remove_site(h)
    for i, x in ipairs(cmp.sel) do if x == h then table.remove(cmp.sel, i) break end end
end
local function add_site(h)
    if is_sel(h) then return end
    if #cmp.sel >= MAX_LINES then table.remove(cmp.sel, 1) end
    cmp.slot[h] = free_slot()
    cmp.sel[#cmp.sel + 1] = h
end
set_sites = function(list, keep_context)
    local want = {}
    for i = 1, math.min(#list, MAX_LINES) do want[list[i]] = true end
    for i = #cmp.sel, 1, -1 do if not want[cmp.sel[i]] then table.remove(cmp.sel, i) end end
    for i = 1, math.min(#list, MAX_LINES) do add_site(list[i]) end
    if keep_context then   -- one site on its own says little: add the three biggest for scale
        for _, s in ipairs(live_sites()) do if #cmp.sel < 4 then add_site(s.host) end end
    end
    bump()
end
function preset(key, n)
    local l = live_sites()
    if key == 'impr' then table.sort(l, function(a, b) return a.i > b.i end)
    elseif key == 'clicks' then table.sort(l, function(a, b) return a.c > b.c end)
    elseif key == 'rise' then table.sort(l, function(a, b) return a.gi > b.gi end)
    else table.sort(l, function(a, b) return a.gi < b.gi end) end
    local o = {}
    for i = 1, math.min(n, #l) do o[i] = l[i].host end
    set_sites(o)
end
function colour_of(h) return is_sel(h) and HUES[cmp.slot[h] or 1] or GREY end

-- series for every live site under the current settings; false = no value that day
local cache = {}
function build_series()
    local key = data.days .. tostring(cmp.avg) .. data.meta[3]
    if cache.key == key then return cache end
    cache = {key = key, s = {}}
    for _, site in ipairs(live_sites()) do
        local L = {impr = site.impr, clicks = site.clicks, pos = site.posd}
        if #L.impr > 0 then
            local N = #L.impr
            local out = {{}, {}, {}, {}}
            local n = N
            for k = 1, n do
                local j = N - n + k
                local from = cmp.avg and math.max(1, j - (data.step == 7 and 3 or 6)) or j
                local im, ck, pw = 0, 0, 0
                for m = from, j do
                    im, ck, pw = im + L.impr[m], ck + L.clicks[m], pw + L.pos[m] * L.impr[m]
                end
                local cnt = j - from + 1
                out[1][k], out[2][k] = im / cnt, ck / cnt
                out[3][k] = im > 0 and 100 * ck / im or false
                out[4][k] = im > 0 and pw / im or false
            end
            local a = {0, 0, 0}
            for j = N - n + 1, N do
                a[1], a[2], a[3] = a[1] + L.impr[j], a[2] + L.clicks[j], a[3] + L.pos[j] * L.impr[j]
            end
            cache.s[site.host] = {out = out, n = n, tot = {a[1], a[2], a[1] > 0 and 100 * a[2] / a[1] or false,
                a[1] > 0 and a[3] / a[1] or false}}
            cache.n = n
        end
    end
    return cache
end

local function nice_top(v)
    if v <= 0 then return 1 end
    local p = 10 ^ math.floor(math.log(v, 10))
    for _, m in ipairs({1, 1.5, 2, 3, 4, 5, 6, 8, 10}) do if m * p >= v then return m * p end end
    return 10 * p
end

-- normalised 0..1 lines (1 = top of the chart) plus the axis top of each panel
norm = {v = {}, top = {}}
local function build_norm()
    local S = build_series()
    local key = S.key .. cmp.scale .. cmp.rev
    if norm.key == key then return norm end
    local old = norm
    norm = {key = key, top = {}, v = {}, n = S.n}
    for p = 1, 4 do
        local top = 0
        local shown = cmp.sel
        if #shown == 0 then shown = {}; for h in pairs(S.s) do shown[#shown + 1] = h end end
        for _, h in ipairs(shown) do
            local s = S.s[h]
            if s then for _, v in ipairs(s.out[p]) do if v and v > top then top = v end end end
        end
        if p == 3 then top = math.min(top, 100) end
        if p == 4 then top = math.min(math.max(top, 10), 80) end
        norm.top[p] = nice_top(top)
    end
    for h, s in pairs(S.s) do
        norm.v[h] = {}
        for p = 1, 4 do
            local o, peak = {}, 0
            for _, v in ipairs(s.out[p]) do if v and v > peak then peak = v end end
            for k, v in ipairs(s.out[p]) do
                if not v then o[k] = false
                elseif p == 4 then o[k] = 1 - (v - 1) / math.max(norm.top[4] - 1, 1)
                elseif p <= 2 and cmp.scale == '% of own best' then o[k] = peak > 0 and v / peak or 0
                elseif p <= 2 and cmp.scale == 'Log scale' then
                    o[k] = math.log(1 + v) / math.log(1 + norm.top[p])
                else o[k] = v / norm.top[p] end
            end
            -- start the morph from what is on screen now
            local from = old.v and old.v[h] and old.v[h][p]
            if from and #from.to > 1 and #o > 1 then
                local m = cmp.morph.x
                local st = {}
                for k = 1, #o do
                    local q = 1 + (k - 1) * (#from.to - 1) / (#o - 1)
                    local i = math.floor(q + 0.5)
                    local a, b = from.st[i], from.to[i]
                    st[k] = (a and b) and mix(a, b, m) or b or a or false
                end
                norm.v[h][p] = {st = st, to = o}
            else
                norm.v[h][p] = {st = o, to = o}
            end
        end
    end
    cmp.morph.x, cmp.morph.from, cmp.morph.goal, cmp.morph.t = 0, 0, 1, 0
    return norm
end

function norm_at(h, p, k)
    local v = norm.v[h] and norm.v[h][p]
    if not v then return false end
    local a, b = v.st[k], v.to[k]
    if a and b then return mix(a, b, cmp.morph.x) end
    return b
end

function fmt(p, v)
    if not v then return '–' end
    if p == 1 then return v >= 10 and commas(v) or (v == math.floor(v) and commas(v) or string.format('%.1f', v)) end
    if p == 2 then return v == math.floor(v) and commas(v) or string.format('%.1f', v) end
    if p == 3 then return string.format('%.1f%%', v) end
    return string.format('%.1f', v)
end

-- plot rectangle of a panel
local CX, CW = 58, 0
function panel_rect(g, p)
    CW = W - 58 - 236
    return CX, g.py[p] + 42, CW, g.ph[p] - 42 - 26
end

local function draw_line_norm(cr, h, p, x, y, w, hh, n, c, a, width)
    local pen, drew = false, false
    cairo_new_path(cr)
    for k = 1, n do
        local v = norm_at(h, p, k)
        if v then
            local px, py = x + (k - 1) * w / (n - 1), y + hh - clamp(v, 0, 1) * hh
            if pen then cairo_line_to(cr, px, py) else cairo_move_to(cr, px, py) end
            pen, drew = true, true
        else pen = false end
    end
    if drew then cairo_set_line_width(cr, width); col(cr, c, a); cairo_stroke(cr) end
end

local function insights(d)
    if d.ins then return d.ins end
    local up, down, spike
    for _, s in ipairs(live_sites()) do
        if not up or s.gc > up.gc then up = s end
        if not down or s.gc < down.gc then down = s end
        local sorted = {}
        for k, v in ipairs(s.impr) do sorted[k] = v end
        table.sort(sorted)
        local med = sorted[math.max(1, #sorted // 2)] or 0
        for k, v in ipairs(s.impr) do
            local score = v - med
            local rel = v / math.max(med, 8)
            if v >= 30 and (not spike or score * rel > spike.score) then
                spike = {s = s, k = k, v = v, med = med, score = score * rel}
            end
        end
    end
    local o = {}
    if up then o[#o + 1] = {d.has_prev and 'Rising fastest' or 'Rising, 2nd half of it', short(up.host), string.format('%s clicks, was %s', commas(up.nc), commas(up.oc)),
        string.format('%s views, was %s%s', commas(up.ni), commas(up.oi), d.has_prev and '' or ''), GREEN, up.host} end
    if down and down.gc >= 0 then o[#o + 1] = {d.has_prev and 'Falling most' or 'Falling, 2nd half of it', 'No site', 'none lost clicks', 'in this period', GREEN, nil}
    elseif down then o[#o + 1] = {d.has_prev and 'Falling most' or 'Falling, 2nd half of it', short(down.host), string.format('%s clicks, was %s', commas(down.nc), commas(down.oc)),
        string.format('%s views, was %s%s', commas(down.ni), commas(down.oi), d.has_prev and '' or ''), RED, down.host} end
    if d.op[1] then
        local q = d.op[1]
        o[#o + 1] = {'Worth improving', q.q, string.format('%s views, %s', commas(q.i), q.c < 1 and 'no clicks' or string.format('only %s click%s', commas(q.c), q.c == 1 and '' or 's')),
            string.format('place %.1f, %s', q.pos, short_url(q.page)), CYAN, q.page:match('^[^/]+')}
    end
    if spike then o[#o + 1] = {'Biggest spike', short(spike.s.host), string.format('%s views on %s', commas(spike.v),
        (d.step == 7 and 'the week of ' or '') .. nice_date(d.meta[1], at_day(spike.k - 1))), string.format('a usual ' .. d.per .. ': %s', commas(spike.med)), CYAN, spike.s.host} end
    d.ins = o
    return o
end

function draw_compare(cr, d, g)
    local S = build_series()
    build_norm()
    -- ----- toolbar and legend -----
    card(cr, 0.5, g.ty, W - 1, g.th, 'Compare sites', nil, 0)
    local x = W - 16
    local function group(opts)
        for i = #opts, 1, -1 do
            local o = opts[i]
            local w = bwidth(cr, o[1])
            x = x - w
            button(cr, o[1], x, g.ty + 10, w, o[2], o[3])
            x = x - 5
        end
        x = x - 16
    end
    local function scale_opt(n) return {n, cmp.scale == n, function() cmp.scale = n; bump() end} end
    group({scale_opt('Numbers'), scale_opt('% of own best'), scale_opt('Log scale')})
    group({{d.step == 7 and 'Weekly' or 'Daily', not cmp.avg, function() cmp.avg = false; bump() end},
        {d.step == 7 and '4-week average' or '7-day average', cmp.avg, function() cmp.avg = true; bump() end}})
    x = 16
    x = x + text(cr, 'Pick', x, g.ty + 69, SANS, 12.5, false, SOFT, 1, 'l') + 10
    for _, o in ipairs({{'Most seen', function() preset('impr', 5) end},
        {'Most clicked', function() preset('clicks', 5) end}, {'Rising', function() preset('rise', 5) end},
        {'Falling', function() preset('fall', 5) end}, {'None', function() set_sites({}) end}}) do
        local w = bwidth(cr, o[1])
        button(cr, o[1], x, g.ty + 50, w, false, o[2])
        x = x + w + 6
    end
    text(cr, string.format('click a site to show or hide it, %d of at most %d shown', #cmp.sel, MAX_LINES), W - 16, g.ty + 69,
        SANS, 12.5, false, SOFT, 1, 'r')
    local cw = (W - 32 + 6) / 5
    for i, s in ipairs(live_sites()) do
        local cx, cy = 16 + ((i - 1) % 5) * cw, g.ty + 90 + ((i - 1) // 5) * 34
        local on = is_sel(s.host)
        local c = colour_of(s.host)
        rrect(cr, cx, cy, cw - 6, 28, 7); col(cr, on and c or WHITE, on and 0.22 or 0.05); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1); col(cr, on and c or WHITE, on and 1 or 0.16); cairo_stroke(cr)
        if on then ICON(cr, 'ok', cx + 7, cy + 7, 14, c, 1, 2.4)
        else rrect(cr, cx + 10, cy + 10, 8, 8, 2); cairo_set_line_width(cr, 1.2); col(cr, SOFT, 0.8); cairo_stroke(cr) end
        local vw = text(cr, commas(s.i), cx + cw - 15, cy + 18.5, SANS, 12, false, SOFT, 1, 'r')
        text(cr, fit(cr, short(s.host), SANS, 12.5, on, cw - 50 - vw), cx + 27, cy + 18.5, SANS, 12.5, on, TEXT, 1, 'l')
        region(cx, cy, cw - 6, 28, function()
            if is_sel(s.host) then remove_site(s.host); cmp.mute = s.host else add_site(s.host); cmp.mute = nil end
            bump()
        end, 7, c)
        regions[cur][#regions[cur]].host = s.host
    end

    -- ----- charts -----
    local n = S.n or 0
    for p = 1, 4 do
        local y, h = g.py[p], g.ph[p]
        local e = sprP[p] and sprP[p].x or 0
        rrect(cr, 0.5, y, W - 1, h, 12); col(cr, BG, CARD_TINT); cairo_fill(cr)
        rrect(cr, 0.5, y, W - 1, h, 12); cairo_set_line_width(cr, 1 + 0.4 * e); col(cr, e > 0.02 and CYAN or WHITE, 0.13 + 0.6 * e); cairo_stroke(cr)
        local adv = text(cr, PANELS[p], 16, y + 25, SANS, 14, true, TEXT, 1, 'l')
        local note = p == 4 and '1 is the top'
            or (p <= 2 and (cmp.scale == '% of own best' and "% of each site's own best " .. d.per
            or ((cmp.scale == 'Log scale' and 'log scale, ' or '') .. 'per ' .. d.per)) or 'clicks out of 100 views')
        if cmp.avg then note = note .. (d.step == 7 and ', 4-week average' or ', 7-day average') end
        text(cr, note, 16 + adv + 10, y + 25, SANS, 12.5, false, SOFT, 1, 'l')
        local px, py, pw, ph = panel_rect(g, p)
        if #cmp.sel == 0 then text(cr, 'Pick a site above to see its line here.', px + pw / 2, py + ph / 2, SANS, 14, true, TEXT, 1, 'c') end
        local steps = e > 0.5 and 4 or 2
        for k = 0, steps do
            local f = k / steps
            local yy = py + ph * (1 - f)
            cairo_set_line_width(cr, 1); col(cr, WHITE, k == 0 and 0.22 or 0.08); seg(cr, px, yy, px + pw, yy)
            local lab
            if p == 4 then lab = string.format('%.0f', norm.top[4] - f * (norm.top[4] - 1))
            elseif p <= 2 and cmp.scale == '% of own best' then lab = string.format('%d%%', f * 100)
            elseif p <= 2 and cmp.scale == 'Log scale' then
                lab = fmt(p, math.floor((1 + norm.top[p]) ^ f - 1 + 0.5))
            else lab = fmt(p, norm.top[p] * f) end
            text(cr, lab, px - 8, yy + 4, SANS, 12, false, SOFT, 1, 'r')
        end
        cairo_save(cr)
        cairo_rectangle(cr, px - 2, py - 3, pw + 4, ph + 6); cairo_clip(cr)
        cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND); cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        if n > 1 then
            for _, s in ipairs(live_sites()) do      -- unselected sites as quiet context
                if not is_sel(s.host) and p <= 2 then draw_line_norm(cr, s.host, p, px, py, pw, ph, n, GREY, 0.24, 1) end
            end
            for _, hst in ipairs(cmp.sel) do
                local quiet = cmp.hover and cmp.hover ~= hst
                if not quiet then draw_line_norm(cr, hst, p, px, py, pw, ph, n, colour_of(hst), 0.18, 6) end
                draw_line_norm(cr, hst, p, px, py, pw, ph, n, colour_of(hst), quiet and 0.22 or 1,
                    cmp.hover == hst and 2.8 or 2)
            end
            if cmp.hover and not is_sel(cmp.hover) then
                draw_line_norm(cr, cmp.hover, p, px, py, pw, ph, n, WHITE, 0.9, 2)
            end
        end
        cairo_restore(cr)
        cairo_new_path(cr)
        if n > 1 then
            for k = 0, 4 do
                local i = math.floor((n - 1) * k / 4 + 0.5)
                text(cr, point_date(i), px + pw * i / (n - 1), y + h - 9, SANS, 12, false, SOFT, 1,
                    k == 0 and 'l' or (k == 4 and 'r' or 'c'))
            end
        end
    end

    -- ----- insights -----
    local ins = insights(d)
    local iw = (W - 3 * 10) / 4                       -- each of them compares its site when clicked
    for i, o in ipairs(ins) do
        local ix = (i - 1) * (iw + 10)
        local c = o[5]
        rrect(cr, ix + 0.5, g.iy, iw - 1, g.ih, 12); col(cr, BG, CARD_TINT); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1); col(cr, WHITE, 0.13); cairo_stroke(cr)
        if i <= 2 then tri(cr, ix + 20, g.iy + 21.5, i == 1, c, 5) else ICON(cr, i == 3 and 'star' or 'info', ix + 13, g.iy + 14, 14, c, 1) end
        text(cr, o[1], ix + 34, g.iy + 26, SANS, 12.5, true, SOFT, 1, 'l')
        text(cr, fit(cr, o[2], SANS, 15, true, iw - 28), ix + 14, g.iy + 54, SANS, 15, true, TEXT, 1, 'l')
        text(cr, fit(cr, o[3], SANS, 12.5, false, iw - 28), ix + 14, g.iy + 78, SANS, 12.5, false, TEXT, 1, 'l')
        text(cr, fit(cr, o[4], SANS, 12.5, false, iw - 28), ix + 14, g.iy + 98, SANS, 12.5, false, SOFT, 1, 'l')
        region(ix, g.iy, iw, g.ih, function() if o[6] and d.by_host[o[6]] then set_sites({o[6]}, true) end end, 10, c)
    end
end
end

-- ===== things drawn on top every frame =====
local cross = {x = nil, v = 0}

local function value_list(cr, g, p, k)
    local S = build_series()
    local x1 = W - 16
    local x0 = W - 218
    local y = g.py[p] + 25
    text(cr, k and long_date(k - 1) or (p <= 2 and 'Total' or 'Average'), x1, y, SANS, 12, true, k and WHITE or SOFT, 1, 'r')
    local rows = {}
    local function add(h)
        local s = S.s[h]
        if s then rows[#rows + 1] = {h, k and s.out[p][k] or (not k and s.tot[p]) or false} end
    end
    for _, h in ipairs(cmp.sel) do add(h) end
    if cmp.hover and not is_sel(cmp.hover) then add(cmp.hover) end
    table.sort(rows, function(a, b)
        if (a[2] and true or false) ~= (b[2] and true or false) then return a[2] and true or false end
        if not a[2] or a[2] == b[2] then return a[1] < b[1] end
        if p == 4 then return a[2] < b[2] end
        return a[2] > b[2]
    end)
    local room = math.floor((g.ph[p] - 40) / 20)
    for i = 1, math.min(#rows, room) do
        local h, v = rows[i][1], rows[i][2]
        local yy = y + 5 + i * 20
        local hot = cmp.hover == h
        local c = is_sel(h) and colour_of(h) or WHITE
        if hot then rrect(cr, x0 - 6, yy - 14, x1 - x0 + 12, 20, 5); col(cr, c, 0.22); cairo_fill(cr) end
        rrect(cr, x0, yy - 9, 9, 9, 2); col(cr, c, 1); cairo_fill(cr)
        text(cr, fit(cr, short(h), SANS, 12.5, hot, 124), x0 + 17, yy, SANS, 12.5, hot, TEXT, 1, 'l')
        text(cr, fmt(p, v), x1, yy, SANS, 12.5, true, v and TEXT or SOFT, 1, 'r')
    end
    if #rows > room then
        text(cr, string.format('+%d more', #rows - room), x0 + 17, y + 4 + (room + 1) * 20, SANS, 12, false, SOFT, 1, 'l')
    end
end

-- which site the pointer is on: legend chip, value list row or nearest line
local function find_hover(g)
    for _, r in ipairs(regions[2]) do
        if r.host and inside(r.x, r.y, r.w, r.h) then
            if r.host == cmp.mute then return nil end      -- just switched off: no preview until the pointer comes back
            cmp.mute = nil
            return r.host
        end
    end
    cmp.mute = nil
    if panel == 0 then return nil end
    local px, py, pw, ph = panel_rect(g, panel)
    local n = norm.n or 0
    if n < 2 or not inside(px - 4, py - 4, pw + 8, ph + 8) then return nil end
    local f = clamp((mx - px) / pw, 0, 1) * (n - 1) + 1
    local a = math.min(n - 1, math.floor(f))
    local best, bd = nil, 13
    local function try(h, bias)
        local u, v = norm_at(h, panel, a), norm_at(h, panel, a + 1)
        if u and v then
            local yy = py + ph - clamp(mix(u, v, f - a), 0, 1) * ph
            local dd = math.abs(yy - my) + bias
            if dd < bd then best, bd = h, dd end
        end
    end
    for _, h in ipairs(cmp.sel) do try(h, 0) end
    if panel <= 2 then for _, s in ipairs(live_sites()) do if not is_sel(s.host) then try(s.host, 7) end end end
    return best
end

local function glide(target, dt)
    if not cross.x or math.abs(cross.x - target) > 400 then cross.x, cross.v = target, 0 end
    return follow(cross, target, dt, 48)
end

local function lerp_at(s, f)
    local a = math.floor(f)
    local u, v = s[a], s[math.min(#s, a + 1)]
    if not u or not v then return u or v end
    return mix(u, v, f - a)
end

local function draw_overlay(cr, d, dt, g, gc)
    local used = false
    if view.want == 0 then
        for _, p in ipairs(plots[1]) do
            if inside(p.x - 6, p.y, p.w + 12, p.h) and p.n > 1 then
                used = true
                local k = clamp(math.floor((mx - p.x) / (p.w / (p.n - 1)) + 0.5) + 1, 1, p.n)
                local cx = glide(p.x + (k - 1) * p.w / (p.n - 1), dt)
                local f = clamp((cx - p.x) / p.w, 0, 1) * (p.n - 1) + 1
                local last = p.strips[#p.strips]
                cairo_set_line_width(cr, 1); col(cr, WHITE, 0.4)
                seg(cr, cx, p.strips[1][2], cx, last[2] + last[3])
                for _, s in ipairs(p.strips) do
                    local v = s[6] and s[1][k] or lerp_at(s[1], f)
                    if v and not (s[6] and v == 0) then
                        local yy = s[6] and s[2] + clamp((v - 1) / math.max(s[4] - 1, 1), 0, 1) * s[3]
                            or s[2] + s[3] * (1 - clamp(v / s[4], 0, 1))
                        dot(cr, cx, yy, 7, s[5], 0.25); dot(cr, cx, yy, 3.4, WHITE, 1)
                    end
                end
                local i, c, po = p.impr[k] or 0, p.clicks[k] or 0, p.pos[k] or 0
                tooltip(cr, {{long_date(k - 1) .. '   ', WHITE}, {commas(i) .. ' views   ', TEXT},
                    {commas(c) .. ' clicks   ', TEXT}, {i > 0 and string.format('%.1f%% click rate   ', 100 * c / i) or 'no views   ', TEXT},
                    {po > 0 and string.format('place %.1f', po) or 'not shown', TEXT}}, cx, p.ty, p.x, p.x + p.w, CYAN)
            end
        end
    else
        local S = build_series()
        local k, cx
        GA = smooth(clamp(view.x * 2 - 1, 0, 1))             -- comes in with its view
        if panel > 0 and (S.n or 0) > 1 then
            local px, _, pw = panel_rect(gc, panel)
            if mx >= px - 6 and mx <= px + pw + 6 then
                k = clamp(math.floor((mx - px) / (pw / (S.n - 1)) + 0.5) + 1, 1, S.n)
                cx = glide(px + (k - 1) * pw / (S.n - 1), dt)
                used = true
            end
        end
        for p = 1, 4 do
            local px, py, pw, ph = panel_rect(gc, p)
            if cx then
                cairo_set_line_width(cr, 1); col(cr, WHITE, p == panel and 0.5 or 0.28); seg(cr, cx, py, cx, py + ph)
                local f = clamp((cx - px) / pw, 0, 1) * (S.n - 1) + 1
                local a = math.min(S.n - 1, math.floor(f))
                for _, h in ipairs(cmp.sel) do
                    local u, v = norm_at(h, p, a), norm_at(h, p, a + 1)
                    local q = (u and v) and mix(u, v, f - a) or norm_at(h, p, k)
                    if q and not (cmp.hover and cmp.hover ~= h) then
                        local yy = py + ph - clamp(q, 0, 1) * ph
                        dot(cr, cx, yy, 5.5, BG, 1); dot(cr, cx, yy, 4, colour_of(h), 1)
                    end
                end
            end
            value_list(cr, gc, p, k)
        end
        local hv = inside_board and find_hover(gc) or nil
        if hv ~= cmp.hover then cmp.hover = hv; dirty = true end
        GA = 1
    end
    if not used then cross.x = nil end
    -- buttons light up under the pointer
    for _, r in ipairs(regions[view.want + 1]) do
        if inside(r.x, r.y, r.w, r.h) then
            rrect(cr, r.x, r.y, r.w, r.h, r.r); col(cr, r.c, 0.16); cairo_fill_preserve(cr)
            cairo_set_line_width(cr, 1.5); col(cr, r.c, 1); cairo_stroke(cr)
        end
    end
    if press then
        press.t = press.t + dt / 0.35
        if press.t >= 1 then press = nil else
            rrect(cr, press.x, press.y, press.w, press.h, press.r); col(cr, WHITE, 0.30 * (1 - smooth(press.t))); cairo_fill(cr)
            moving = true
        end
    end
    local te = tween(toast_tw, toast and os.time() - toast_at < 4 and 1 or 0, dt, 0.4)
    if te > 0.01 and toast then
        local tw = width_of(cr, toast, SANS, 13.5, true) + 56
        local tx, ty = W / 2 - tw / 2, H - 20 - 34 * te
        GA = te
        rrect(cr, tx, ty, tw, 36, 9); col(cr, BG, 0.96); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1.4); col(cr, CYAN, 0.9); cairo_stroke(cr); dot(cr, tx + 20, ty + 18, 4, CYAN, 1)
        text(cr, toast, W / 2 + 9, ty + 23, SANS, 13.5, true, WHITE, 1, 'c')
        GA = 1
    end
end

-- ===== frame, header, main =====
local next_load, switch = 0, false
local glass_img, screen, glass_stamp
local function load_glass(head)
    local f = io.open(CACHE .. 'screens.txt', 'r')     -- xrandr --listmonitors, written by start.sh
    if f then
        for l in f:lines() do
            local n, w, h, x, y = l:match('^%s*(%d+):%s+%S+%s+(%d+)/%d+x(%d+)/%d+%+(%d+)%+(%d+)')
            if n and tonumber(n) == head then screen = {w = tonumber(w), h = tonumber(h), x = tonumber(x), y = tonumber(y)} end
        end
        f:close()
    end
    f = io.open(CACHE .. 'glass.png', 'rb')
    local size = f and f:seek('end') or 0
    if f then f:close() end
    if size == glass_stamp then return false end
    glass_stamp = size
    if glass_img then cairo_surface_destroy(glass_img) end
    glass_img = size > 0 and cairo_image_surface_create_from_png(CACHE .. 'glass.png') or nil
    return true
end
local function draw_frame(cr, FW, FH)
    local tint = 0.84
    if glass_img and cairo_surface_status(glass_img) == CAIRO_STATUS_SUCCESS and screen then
        -- the blurred wallpaper, placed exactly where the sharp one lies behind this window
        local iw, ih = cairo_image_surface_get_width(glass_img), cairo_image_surface_get_height(glass_img)
        local k = math.max(screen.w / iw, screen.h / ih)
        cairo_save(cr)
        rrect(cr, 1, 1, FW - 2, FH - 2, 16); cairo_clip(cr)
        cairo_translate(cr, (screen.w - iw * k) / 2 - GAP_X, (screen.h - ih * k) / 2 - GAP_Y)
        cairo_scale(cr, k, k)
        cairo_set_source_surface(cr, glass_img, 0, 0)
        cairo_paint(cr)
        cairo_restore(cr)
        tint = GLASS_TINT
    end
    rrect(cr, 1, 1, FW - 2, FH - 2, 16)
    col(cr, BG, tint); cairo_fill(cr)
    local sheen = cairo_pattern_create_linear(0, 0, FW * 0.5, FH)   -- light falling on the glass
    cairo_pattern_add_color_stop_rgba(sheen, 0, 1, 1, 1, 0.055)
    cairo_pattern_add_color_stop_rgba(sheen, 0.35, 1, 1, 1, 0.012)
    cairo_pattern_add_color_stop_rgba(sheen, 1, 1, 1, 1, 0)
    rrect(cr, 1, 1, FW - 2, FH - 2, 16)
    cairo_set_source(cr, sheen); cairo_fill_preserve(cr); cairo_pattern_destroy(sheen)
    cairo_set_line_width(cr, 1); col(cr, CYAN, 0.45); cairo_stroke(cr)
    corners(cr, 5, 5, FW - 10, FH - 10, 26, CYAN, 0.14, 6)
    corners(cr, 5, 5, FW - 10, FH - 10, 26, CYAN, 0.95, 2)
    cairo_set_line_width(cr, 2); col(cr, MAGENTA, 0.9)
    seg(cr, FW / 2 - 36, 5, FW / 2 + 36, 5); seg(cr, FW / 2 - 36, FH - 5, FW / 2 + 36, FH - 5)
end

-- ===== header =====
local range_names, TAB, tab_rect, range_rect, draw_header, draw_synced
do
range_names = {'28 days', '60 days', '90 days', '365 days'}
TAB = {{'Overview', 0}, {'Compare', 1}}
local function pill_rect(cr, x, names, i)          -- names: texts, or {text, ...}
    local function w(k) local n = names[k]; return width_of(cr, type(n) == 'table' and n[1] or n, SANS, 13, true) + 26 end
    for k = 1, i - 1 do x = x + w(k) + 2 end
    return x, 5, w(i), 30
end
function tab_rect(cr, i) return pill_rect(cr, 192, TAB, i) end
function range_rect(cr, i) return pill_rect(cr, 412, range_names, i) end

function draw_header(cr, d)
    text(cr, 'SEARCH CONSOLE', 4, 26, DISPLAY, 15, true, CYAN, 1, 'l')
    local lg = cairo_pattern_create_linear(0, 0, W, 0)
    for _, s in ipairs({{0, CYAN}, {0.5, MAGENTA}, {1, CYAN}}) do
        cairo_pattern_add_color_stop_rgba(lg, s[1], s[2][1], s[2][2], s[2][3], 0.9)
    end
    cairo_set_source(cr, lg); cairo_set_line_width(cr, 1); seg(cr, 0, 49, W, 49)
    cairo_pattern_destroy(lg)
    if d then
        local y = d.days > 300 and ' %Y' or ''
        local s = os.date('%d %b' .. y, day_time(d.meta[1])) .. ' to ' .. os.date('%d %b' .. y, day_time(d.meta[2]))
        local w = math.max(188, width_of(cr, s, SANS, 13, true)) + 24
        rrect(cr, W - w, 1, w, 43, 10); col(cr, BG, 0.5); cairo_fill(cr)
        text(cr, s, W - 12, 18, SANS, 13, true, TEXT, 1, 'r')
        return
    end
    local cx, cy = W / 2, 330
    rrect(cr, cx - 330, cy - 110, 660, 250, 14); col(cr, BG, 0.6); cairo_fill_preserve(cr)
    cairo_set_line_width(cr, 1.2); col(cr, WHITE, 0.16); cairo_stroke(cr)
    dot(cr, cx, cy - 62, 23, CYAN, 0.2); ICON(cr, 'info', cx - 12, cy - 74, 24, CYAN, 1, 2.4)
    text(cr, 'No search figures yet', cx, cy - 4, SANS, 20, true, TEXT, 1, 'c')
    text(cr, 'How often your sites were seen and clicked in Google appears here. It is fetched every hour;', cx, cy + 26, SANS, 13, false, SOFT, 1, 'c')
    text(cr, 'the domain and its key belong in ~/.config/neon-grid/.env. To fetch it now:', cx, cy + 46, SANS, 13, false, SOFT, 1, 'c')
    text(cr, 'systemctl --user start neon-gsc.service', cx, cy + 82, MONO, 13.5, true, TEXT, 1, 'c')
end

-- how old the figures are, counted live; the exact time on hover
function draw_synced(cr, d)
    local at = tonumber(d.meta[3]) or 0
    local age = math.max(0, os.time() - at)
    local h, m = age // 3600, age % 3600 // 60
    local since = h >= 48 and string.format('%d days', h // 24) or (h > 0 and string.format('%d h %d min', h, m) or (m > 0 and m .. ' min' or age .. ' s'))
    local late = age > 6 * 3600 and RED or (age > 2 * 3600 and AMBER) or nil
    local adv = text(cr, (late and 'not updated for ' or 'updated ') .. since .. (late and '' or ' ago'), W - 12, 36, SANS, 12.5, false, late and TEXT or SOFT, 1, 'r')
    if late then ICON(cr, 'warn', W - 12 - adv - 20, 24, 14, late, 1)
    else
        local pulse = 0.5 + 0.5 * math.sin(T * 2.2)
        dot(cr, W - 12 - adv - 11, 31.5, 4 + 3 * pulse, GREEN, 0.10 + 0.14 * (1 - pulse)); dot(cr, W - 12 - adv - 11, 31.5, 3, GREEN, 1)
    end
    if inside(W - 220, 0, 220, 44) then
        tooltip(cr, {{string.format('fetched %s, %d:%02d:%02d ago, %s', os.date('%d %b at %H:%M:%S', at), h, m, age % 60,
            late and 'should be every hour' or 'next one within the hour'), TEXT}},
            W - 100, 50, 0, W, CYAN)
    end
end
end

-- cached drawing surfaces
local layer, LW, LH = {}, 0, 0
local function layer_begin(cs, name)
    if not layer[name] then
        layer[name] = cairo_surface_create_similar(cs, CAIRO_CONTENT_COLOR_ALPHA, LW, LH)
    end
    local c = cairo_create(layer[name])
    cairo_set_operator(c, CAIRO_OPERATOR_CLEAR); cairo_paint(c)
    cairo_set_operator(c, CAIRO_OPERATOR_OVER)
    return c
end
local function layer_paint(cr, name, a)
    if not layer[name] or a < 0.004 then return end
    cairo_set_source_surface(cr, layer[name], 0, 0)
    if a >= 0.996 then cairo_paint(cr) else cairo_paint_with_alpha(cr, a) end
end

local next_pal, pal_key, drawn = 0, '', {}
local store = {}                    -- days -> data, so switching back is instant
local function palette_check()
    if T < next_pal then return end
    next_pal = T + 2
    refresh_palette()
    if load_glass(1) then drawn.frame = nil end
    local k = ''
    for _, c in ipairs({CYAN, MAGENTA, TEXT, DIM, BG, GREEN, YELLOW}) do k = k .. c[1] .. c[2] .. c[3] end
    if k ~= pal_key then pal_key = k; dirty = true; drawn.frame = nil end
end
local function data_check()
    if T < next_load then return end
    next_load = T + RELOAD_S
    local days = RANGES[range_i]
    local f = io.open(CACHE .. 'gsc-' .. days .. '.txt', 'r')
    local first = f and f:read('l') or ''
    if f then f:close() end
    local d = store[days]
    if not d or d.first ~= first then
        local new = load_data(days)
        if new then new.first = first; store[days] = new; d = new end
    end
    if not d and not data then                -- nothing for this range yet: take any other there is
        for i, k in ipairs(RANGES) do
            d = load_data(k)
            if d then range_i, store[k] = i, d; break end
        end
    elseif not d and switch then              -- asked for a range that has no file: say so and stay
        for i, k in ipairs(RANGES) do if k == data.days then range_i = i end end
        switch, dirty = false, true
        toast, toast_at = string.format('No figures for %d days yet, still showing %d', days, data.days), os.time()
    end
    if not d or d == data then return end
    local fresh = data == nil
    if switch and not fresh then            -- keep the old picture and fade it out
        local name = view.want == 1 and 'comp' or 'over'
        if layer.old then cairo_surface_destroy(layer.old) end
        layer.old, layer[name] = layer[name], nil
        fade.x, fade.from, fade.goal, fade.t = 0, 0, 1, 0
        focus, panel, cross.x = nil, 0, nil
    end
    switch = false
    data = d
    dirty, drawn.frame, drawn.over, drawn.comp = true, nil, nil, nil
    for i = #cmp.sel, 1, -1 do if not d.by_host[cmp.sel[i]] then table.remove(cmp.sel, i) end end
    if fresh then preset('impr', 5) end
    if pinned and pinned.k ~= 'A' then        -- a kept row follows its site or search, not its rank
        local list, found = pinned.k == 'Q' and d.query or d.site, nil
        for i, s in ipairs(list) do if (s.host or s.q) == pinned.id then found = i end end
        local s0, q0, s1, q1, s2, q2 = counts()
        local shown = pinned.k == 'S' and (more == 'S' and s1 or (more == 'Q' and s2 or s0)) or (more == 'Q' and q2 or (more == 'S' and q1 or q0))
        pinned = found and found <= shown and {k = pinned.k, i = found, id = pinned.id} or nil
    end
end

function conky_gsc()
    if conky_window == nil then return end
    local dt = tick()
    vis, vis_moving = hide(dt)
    if vis <= 0 then
        if T_step ~= HIDDEN then T_step = HIDDEN; conky_set_update_interval(HIDDEN) end
        return
    end
    moving = false
    palette_check()
    data_check()
    local FW, FH = conky_window.width, conky_window.height
    if FW ~= LW or FH ~= LH then
        for _, s in pairs(layer) do cairo_surface_destroy(s) end
        layer, LW, LH, dirty, drawn = {}, FW, FH, true, {}
        fade.x, fade.goal = 1, 1
    end
    W, H = FW - 2 * PAD, FH - 2 * PAD
    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, FW, FH)
    local cr = cairo_create(cs)
    if vis < 1 then cairo_translate(cr, 0, 18 * (1 - vis)) end
    local d = data

    -- resting pointer: opening waits a moment so crossing the board does not set everything off
    if inside_board and d and want_since and T - want_since > 0.09 then retarget() end

    local tabs_v = tween(view, view.want, dt, 0.46, BETWEEN)
    local range_v = tween(range_pos, range_i, dt, 0.42, BETWEEN)
    local fresh_v = tween(fade, 1, dt, 0.42, BETWEEN)
    if not drawn.frame then
        local c = layer_begin(cs, 'frame')
        GA = 1
        draw_frame(c, FW, FH); cairo_translate(c, PAD, PAD); draw_header(c, d)
        cairo_destroy(c)
        drawn.frame = true
    end
    layer_paint(cr, 'frame', 1)

    local g, gc
    if d then
        local was = moving
        moving = false
        local f = (view.want == 0) and (focus or pinned) or nil
        tween(sprA, f and f.k == 'A' and 1 or 0, dt)
        local nS, nQ = #d.site, #d.query
        local eS, eQ = {}, {}
        for i = 1, nS do
            sprS[i] = sprS[i] or {}
            eS[i] = tween(sprS[i], f and f.k == 'S' and f.i == i and 1 or 0, dt)
        end
        for i = 1, nQ do
            sprQ[i] = sprQ[i] or {}
            eQ[i] = tween(sprQ[i], f and f.k == 'Q' and f.i == i and 1 or 0, dt)
        end
        g = layout(clamp(sprA.x, 0, 1), eS, eQ, tween(sprM.S, more == 'S' and 1 or 0, dt, 0.45, BETWEEN),
            tween(sprM.Q, more == 'Q' and 1 or 0, dt, 0.45, BETWEEN))
        local moveO = moving
        moving = false
        local eP = {}
        for i = 1, 4 do
            sprP[i] = sprP[i] or {}
            eP[i] = tween(sprP[i], view.want == 1 and panel == i and 1 or 0, dt)
        end
        tween(cmp.morph, 1, dt, 0.55, BETWEEN)
        gc = cmp_layout(eP)
        local moveC = moving
        moving = was or moveO or moveC
        if tabs_v < 0.996 and (moveO or dirty or not drawn.over) then
            local c = layer_begin(cs, 'over')
            cairo_translate(c, PAD, PAD)
            cur, regions[1], plots[1], GA = 1, {}, {}, 1
            draw_overview(c, d, g)
            cairo_destroy(c)
            drawn.over = true
        end
        if tabs_v > 0.004 and (moveC or dirty or not drawn.comp) then
            local c = layer_begin(cs, 'comp')
            cairo_translate(c, PAD, PAD)
            cur, regions[2], plots[2], GA = 2, {}, {}, 1
            draw_compare(c, d, gc)
            cairo_destroy(c)
            drawn.comp = true
        end
        if dirty then       -- the hidden view catches up when it is next shown
            if tabs_v >= 0.996 then drawn.over = nil end
            if tabs_v <= 0.004 then drawn.comp = nil end
        end
        dirty = false
        local s = tabs_v
        cairo_save(cr); cairo_translate(cr, -60 * s, 0); layer_paint(cr, 'over', (1 - s) * fresh_v); cairo_restore(cr)
        cairo_save(cr); cairo_translate(cr, 60 * (1 - s), 0); layer_paint(cr, 'comp', s * fresh_v); cairo_restore(cr)
        if fresh_v < 1 then layer_paint(cr, 'old', 1 - fresh_v)
        elseif layer.old then cairo_surface_destroy(layer.old); layer.old = nil end
    end

    -- moving highlight along the top edge
    GA = 1
    local span, run = 150, FW - 120
    local sx = 60 - span + (run + span) * curve(SWEEP, (T % 7) / 7)
    local sg = cairo_pattern_create_linear(sx, 0, sx + span, 0)
    cairo_pattern_add_color_stop_rgba(sg, 0, CYAN[1], CYAN[2], CYAN[3], 0)
    cairo_pattern_add_color_stop_rgba(sg, 0.8, 0.5 + CYAN[1] / 2, 0.5 + CYAN[2] / 2, 0.5 + CYAN[3] / 2, 0.95)
    cairo_pattern_add_color_stop_rgba(sg, 1, CYAN[1], CYAN[2], CYAN[3], 0)
    cairo_set_source(cr, sg); cairo_set_line_width(cr, 2)
    seg(cr, math.max(30, sx), 1.5, math.min(sx + span, FW - 30), 1.5)
    cairo_pattern_destroy(sg)

    cairo_translate(cr, PAD, PAD)
    -- tabs: the filled pill slides between them
    local x1, ty, w1, th = tab_rect(cr, 1)
    local x2, _, w2 = tab_rect(cr, 2)
    local tx, tw = mix(x1, x2, tabs_v), mix(w1, w2, tabs_v)
    local function trough(x, w)
        rrect(cr, x, ty - 3, w, th + 6, 10); col(cr, BG, 0.5); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1); col(cr, WHITE, 0.14); cairo_stroke(cr)
    end
    local function chosen(x, w)
        rrect(cr, x, ty, w, th, 8); col(cr, CYAN, 0.28); cairo_fill_preserve(cr)
        cairo_set_line_width(cr, 1.4); col(cr, CYAN, 1); cairo_stroke(cr)
    end
    trough(x1 - 3, x2 + w2 - x1 + 6); chosen(tx, tw)
    for i = 1, 2 do
        local x, y, w, h = tab_rect(cr, i)
        local on = math.abs(tabs_v - TAB[i][2]) < 0.5
        text(cr, TAB[i][1], x + w / 2, y + 19.5, SANS, 13, on, on and WHITE or TEXT, 1, 'c')
    end
    local a1 = range_rect(cr, 1)
    local a4, _, w4 = range_rect(cr, 4)
    local lo = math.max(1, math.min(3, math.floor(range_v)))
    local xa, _, wa = range_rect(cr, lo)
    local xb, _, wb = range_rect(cr, lo + 1)
    trough(a1 - 3, a4 + w4 - a1 + 6); chosen(mix(xa, xb, range_v - lo), mix(wa, wb, range_v - lo))
    for i = 1, 4 do
        local x, y, w, h = range_rect(cr, i)
        local on = math.abs(range_v - i) < 0.5
        text(cr, range_names[i], x + w / 2, y + 19.5, SANS, 13, on, on and WHITE or TEXT, 1, 'c')
    end
    for v = 1, 2 do
        if not regions[v].tabs then
            regions[v].tabs = true
            for i = 1, 4 do
                local x, y, w, h = range_rect(cr, i)
                table.insert(regions[v], {x = x, y = y, w = w, h = h, r = 8, c = CYAN, fn = function()
                    if i ~= range_i then range_i, next_load = i, 0; switch = true end
                end})
            end
            for i = 1, 2 do
                local x, y, w, h = tab_rect(cr, i)
                table.insert(regions[v], {x = x, y = y, w = w, h = h, r = 8, c = CYAN, fn = function()
                    if view.want ~= TAB[i][2] then view.want = TAB[i][2]; focus, panel, cmp.hover = nil, 0, nil end
                end})
            end
        end
    end
    if d then draw_synced(cr, d) end
    if d then draw_overlay(cr, d, dt, g, gc) end

    if vis < 1 then                          -- being hidden or shown
        cairo_identity_matrix(cr); cairo_reset_clip(cr)
        cairo_set_source_rgba(cr, 0, 0, 0, vis)      -- (the last used colour must not decide how visible all is)
        cairo_set_operator(cr, CAIRO_OPERATOR_DEST_IN); cairo_paint(cr)
    end
    cairo_destroy(cr)
    cairo_surface_destroy(cs)

    -- frame rate follows what is happening
    local step = (vis_moving or moving or dirty or (inside_board and T - last_move < 1.5)) and FAST or (inside_board and IDLE or REST)
    if step ~= T_step then
        T_step = step
        conky_set_update_interval(step)
    end
end
