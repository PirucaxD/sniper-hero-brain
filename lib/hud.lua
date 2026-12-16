-- lib/hud.lua - a status panel for a hero brain: what it is doing, in a few short lines.
-- New in the implementation plan's phase 4 (Bex v0.3.2, ledger L-014).
--
-- The line model calls no engine function: New, Set, Get, Push, Clear, Entries and Lines run
-- in plain Lua (tools/run_tests.lua loads this file with nothing but the Lua base library).
-- Two outputs read the model:
--   H:ToLabels(widgets)  rewrites menu labels through :ForceLocalization, the way Lina and
--                        Sniper show their live status (Sniper.lua 10524, Lina.lua 182). Every
--                        write is in pcall, and a label is written only when its text changed.
--   H:Draw(x, y, style)  a box of text on screen through Render.FilledRect and Render.Text,
--                        the way Tinker draws its status line. Call it only from OnDraw.
--
-- A slot is a fixed line ("state", "target", "armed", "hold", "save", ...) that the brain
-- rewrites; it can carry a ttl (seconds) after which it is gone. An event is a rolling line
-- with its time; it is gone after opts.ttl seconds or when newer events push it out. Lines()
-- gives the slots in their order, then the newest events that still fit, oldest of them first.
-- Every line is cut to opts.max_chars characters, UTF-8 aware, so a Russian line is never cut
-- inside a letter. opts.now is the clock (a function); without it time stands still and only
-- the size of the rolling buffer limits the events. A clock that goes back (a new match without
-- a script reload) ends every line that has a ttl.
--
-- For the rework of the other heroes: Lina's and Sniper's own label code (their setters and
-- their per-label refresh) can move here: one Hud per brain, one Set per label, ToLabels.

local Hud = {}
local H = {}
H.__index = H

Hud.DEFAULT_MAX_LINES = 6
Hud.DEFAULT_MAX_CHARS = 64
Hud.DEFAULT_TTL = 5.0
Hud.ELLIPSIS = ".."       -- ASCII, so every font has it
Hud.EMPTY = "-"           -- what ToLabels writes into a label that has no line

-- bytes of the UTF-8 character that starts with byte c (a stray continuation byte counts as one)
local function char_bytes(c)
    if c < 0x80 then return 1 end
    if c >= 0xF0 then return 4 end
    if c >= 0xE0 then return 3 end
    if c >= 0xC0 then return 2 end
    return 1
end

---Characters (UTF-8 code points) in s.
function Hud.Len(s)
    s = tostring(s or "")
    local n, i, bytes = 0, 1, #s
    while i <= bytes do
        n = n + 1
        i = i + char_bytes(s:byte(i))
    end
    return n
end

---s cut to at most n characters; a cut line ends with Hud.ELLIPSIS, which counts in n.
function Hud.Cut(s, n)
    s = tostring(s or "")
    n = math.floor(tonumber(n) or 0)
    if n <= 0 then return "" end
    if Hud.Len(s) <= n then return s end
    local e = Hud.ELLIPSIS
    local keep = n - #e
    if keep <= 0 then return e:sub(1, n) end
    local i = 1
    for _ = 1, keep do i = i + char_bytes(s:byte(i)) end
    return s:sub(1, i - 1) .. e
end

local function clean(self, text)
    local s = tostring(text):gsub("[\r\n\t]+", " ")
    return Hud.Cut(s, self.max_chars)
end

local function whole(v, default, low)
    v = math.floor(tonumber(v) or default)
    if v < low then v = low end
    return v
end

---opts: max_lines (6: the most lines Lines() gives), max_events (= max_lines: the rolling
---buffer), max_chars (64), ttl (5 s: an event's life), now (a function giving seconds),
---slots (the slot names in the order they show; a slot not listed shows after them, in the
---order it was first set).
function Hud.New(opts)
    opts = opts or {}
    local self = setmetatable({}, H)
    self.max_lines = whole(opts.max_lines, Hud.DEFAULT_MAX_LINES, 1)
    self.max_events = whole(opts.max_events, self.max_lines, 0)
    self.max_chars = whole(opts.max_chars, Hud.DEFAULT_MAX_CHARS, 4)
    self.ttl = tonumber(opts.ttl) or Hud.DEFAULT_TTL
    self.now = opts.now
    self.order, self.known = {}, {}
    self.slots, self.events = {}, {}
    self.shown = {}          -- label -> the text ToLabels last wrote into it
    self.widths = {}         -- text -> pixel width at size w_size (Draw), cleared past 64 texts
    self.n_widths, self.w_size = 0, nil
    for _, slot in ipairs(opts.slots or {}) do
        if not self.known[slot] then self.known[slot] = true; self.order[#self.order + 1] = slot end
    end
    return self
end

---The clock: opts.now(), or 0 when there is none or it fails.
function H:Time()
    local f = self.now
    if type(f) == "function" then
        local ok, v = pcall(f)
        if ok and type(v) == "number" then return v end
    end
    return 0
end

local function alive(e, t)
    if e.ttl == nil then return true end
    return t >= e.t and t - e.t <= e.ttl
end

---A fixed line. nil or "" clears the slot; ttl (seconds) makes the line expire.
function H:Set(slot, text, ttl)
    if slot == nil then return end
    if text == nil or text == "" then self.slots[slot] = nil; return end
    if not self.known[slot] then self.known[slot] = true; self.order[#self.order + 1] = slot end
    local e = self.slots[slot] or {}
    e.text, e.t, e.ttl = clean(self, text), self:Time(), tonumber(ttl)
    self.slots[slot] = e
end

---The slot's text, or nil when it is empty or expired.
function H:Get(slot)
    local e = self.slots[slot]
    if e and alive(e, self:Time()) then return e.text end
    return nil
end

---A rolling event line. The same text as the newest event only renews that event's time.
function H:Push(text, ttl)
    if text == nil or text == "" or self.max_events <= 0 then return end
    local s, t = clean(self, text), self:Time()
    local ev = self.events
    local last = ev[#ev]
    if last and last.text == s then
        last.t, last.ttl = t, tonumber(ttl) or self.ttl
        return
    end
    ev[#ev + 1] = { text = s, t = t, ttl = tonumber(ttl) or self.ttl }
    while #ev > self.max_events do table.remove(ev, 1) end
end

---Empties every slot and the event buffer (the slot order stays).
function H:Clear()
    self.slots, self.events = {}, {}
end

---What shows now: a list of { slot = name or "event", text = line }. Drops expired lines.
function H:Entries(t)
    t = t or self:Time()
    local out, max = {}, self.max_lines
    for i = 1, #self.order do
        local slot = self.order[i]
        local e = self.slots[slot]
        if e then
            if not alive(e, t) then
                self.slots[slot] = nil
            elseif #out < max then
                out[#out + 1] = { slot = slot, text = e.text }
            end
        end
    end
    local keep = {}
    for i = 1, #self.events do
        local e = self.events[i]
        if alive(e, t) then keep[#keep + 1] = e end
    end
    self.events = keep
    local room = max - #out
    for i = math.max(1, #keep - room + 1), #keep do
        out[#out + 1] = { slot = "event", text = keep[i].text }
    end
    return out
end

---The strings to show now; expired lines are gone.
function H:Lines(t)
    local out = {}
    local entries = self:Entries(t)
    for i = 1, #entries do out[i] = entries[i].text end
    return out
end

local SETTERS = { "ForceLocalization", "SetText" }
local function index(w, k) return w[k] end

---Writes s into a menu label: :ForceLocalization, else :SetText, each in pcall.
---@return boolean written
function Hud.SetLabel(w, s)
    if w == nil then return false end
    for i = 1, #SETTERS do
        local ok, f = pcall(index, w, SETTERS[i])
        if ok and type(f) == "function" then
            return (pcall(f, w, s))
        end
    end
    return false
end

---Line i goes into widgets[i]; a label with no line shows `empty` (Hud.EMPTY). A label is
---written only when its text changed. `lines` defaults to self:Lines().
---@return integer written  how many labels were written
function H:ToLabels(widgets, empty, lines)
    if type(widgets) ~= "table" then return 0 end
    lines = lines or self:Lines()
    empty = empty or Hud.EMPTY
    local n = 0
    for i = 1, #widgets do
        local w = widgets[i]
        local s = lines[i] or empty
        if w ~= nil and self.shown[w] ~= s and Hud.SetLabel(w, s) then
            self.shown[w] = s
            n = n + 1
        end
    end
    return n
end

---Forget what ToLabels wrote, so the next call writes every label again.
function H:ResetLabels()
    self.shown = {}
end

local function text_width(self, font, size, s)
    if self.w_size ~= size then self.widths, self.n_widths, self.w_size = {}, 0, size end
    local w = self.widths[s]
    if w then return w end
    local ok, v = pcall(Render.TextSize, font, size, s)
    if ok and v ~= nil and type(v) ~= "number" then
        local okx, x = pcall(index, v, "x")
        w = (okx and type(x) == "number") and x or nil
    end
    w = w or Hud.Len(s) * size * 0.55
    if self.n_widths >= 64 then self.widths, self.n_widths = {}, 0 end
    self.widths[s] = w
    self.n_widths = self.n_widths + 1
    return w
end

local function draw(self, x, y, st)
    local entries = st.entries or self:Entries()
    local title = st.title
    if #entries == 0 and not title then return false end
    local size = st.size or 14
    local font = st.font or self.font
    if not font then
        font = Render.LoadFont(st.font_name or "Tahoma", 0, st.font_weight or 500)
        self.font = font
    end
    local pad, gap = st.pad or 6, st.gap or 3
    local line_h = size + gap
    local width = st.min_width or 0
    if title then width = math.max(width, text_width(self, font, size, title)) end
    for i = 1, #entries do width = math.max(width, text_width(self, font, size, entries[i].text)) end
    local n = #entries + (title and 1 or 0)
    self.bg = self.bg or Color(0, 0, 0, 160)
    self.fg = self.fg or Color(225, 225, 225, 255)
    local fg = st.fg or self.fg
    Render.FilledRect(Vec2(x - pad, y - pad), Vec2(x + width + pad, y + n * line_h - gap + pad),
        st.bg or self.bg, st.rounding or 4)
    local cy = y
    if title then
        Render.Text(font, size, title, Vec2(x, cy), st.title_fg or fg)
        cy = cy + line_h
    end
    local colors = st.colors
    for i = 1, #entries do
        local e = entries[i]
        Render.Text(font, size, e.text, Vec2(x, cy), (colors and colors[e.slot]) or fg)
        cy = cy + line_h
    end
    return true
end

---Draws the lines in a box whose text starts at (x, y), in pixels. style: entries (what to
---draw; default self:Entries()), title, font (a handle) or font_name ("Tahoma") and font_weight,
---size (14), pad (6), gap (3), min_width, rounding (4), bg, fg, title_fg, colors (slot ->
---Color). Needs Render, Vec2 and Color: call it only from OnDraw.
---@return boolean drawn
---@return string|nil err  when it could not draw
function H:Draw(x, y, style)
    local ok, res = pcall(draw, self, tonumber(x) or 0, tonumber(y) or 0, style or {})
    if not ok then return false, tostring(res) end
    return res
end

return Hud
