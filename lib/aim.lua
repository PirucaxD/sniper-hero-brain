---@meta
---lib/aim.lua - where to point an area spell so that it hits one target for
---certain, then as many others as it can, each with his own margin.
---
---Plain math on numbers: no engine calls and no hero state, so it runs and is
---tested outside the game. Written for the Bex brain (COMBO_PATTERN.md 5.12:
---Cosmic Horrors' circle and the Shriek's widening cone) and moved out of
---Bex.lua in its v0.2.3 on the author's go-ahead (11 Dec 2026). Checked by
---"Bex and bogg/tests/offline/sim15_aim.py" against the reference rules of
---"Bex and bogg/tools/aim_check.py" and brute force on random layouts: never
---worse.
---
---Why not lib/geometry: BestAoeCenter's candidates (anchor, midpoints, rim
---points) leave a hero out in about 1 layout in 12, and BestLineAim sees a
---band of constant width. Both count heads only, with no margin per hero.
---They stay as they are for the brains that use them.
---
---Among the aims that hold every must-hit spot with its margin, the pick is:
---  1. the most others inside, each with his own margin (weight o.w, default 1)
---  2. then the aim that also keeps more `mad` ones inside (o.mad: counted here,
---     not in rule 1; Bex: a hero already Mad, worth damage only)
---  3. then the higher sum of o.v over the others it holds (o.v may be a
---     function: it is called only on a rule 1 and 2 tie, once, and its answer
---     kept; Bex: value(e) of COMBO 5.2)
---  4. then the aim nearest the must-hit target's own spot
---When no aim holds the must-hit spots the answer is nil: the caller does not
---cast, so an extra target never pulls a spell off the one that matters.
---
---  Aim.BestCircle(mains, others, lim) -> cx, cy, hits, mads, inside   or nil
---  Aim.BestCone(hx, hy, cone, mains, others) -> bearing, hits, mads    or nil

local Aim = {}
do
    local AIM_EPS = 1e-3

    -- o.v (Bex: value(e) of COMBO 5.2) is asked for only when rules 1 and 2
    -- tie. A function in o.v is called once and its answer kept.
    local function aim_val(o)
        if type(o.v) == "function" then o.v = o.v() or 0 end
        return o.v or 0
    end

    local function aim_val_sum(hits)
        local s = 0
        for i = 1, #hits do s = s + aim_val(hits[i]) end
        return s
    end

    -- The four rules in order. s1 secondaries hit (weighted), s2 Mad heroes
    -- hit, hits the secondaries (for rule 3), s4 minus the distance to his own
    -- spot. True when the candidate beats the best so far (and becomes it).
    local function aim_pick(best, s1, s2, hits, s4)
        local s3
        if best.s1 ~= nil then
            if s1 < best.s1 - 1e-9 then return false end
            if s1 <= best.s1 + 1e-9 then                                   -- rule 1 ties
                if s2 < best.s2 then return false end
                if s2 == best.s2 then                                      -- rule 2 ties
                    s3 = aim_val_sum(hits)
                    if best.s3 == nil then best.s3 = aim_val_sum(best.hits) end
                    if s3 < best.s3 - 1e-9 then return false end
                    if s3 <= best.s3 + 1e-9 and s4 <= best.s4 + 1e-9 then return false end   -- rule 4
                end
            end
        end
        best.s1, best.s2, best.hits, best.s3, best.s4 = s1, s2, hits, s3, s4
        return true
    end

    -- Both crossing points of the circles a and b ({x, y, r}), a hair inward.
    local function aim_crossings(a, b, add)
        local dx, dy = b.x - a.x, b.y - a.y
        local d = math.sqrt(dx * dx + dy * dy)
        if d < 1e-6 or d > a.r + b.r or d < math.abs(a.r - b.r) then return end
        local l = (a.r * a.r - b.r * b.r + d * d) / (2 * d)
        local h = math.sqrt(math.max(0, a.r * a.r - l * l))
        local px, py = a.x + dx * l / d, a.y + dy * l / d
        local nx, ny = -dy / d, dx / d
        for s = -1, 1, 2 do
            local qx, qy = px + s * nx * h, py + s * ny * h
            add(qx + (px - qx) * 1e-6, qy + (py - qy) * 1e-6)
        end
    end

    ---The best centre for a circle of effect. `mains`: one or two discs
    ---{x, y, r} that must all hold the centre (Bex: where the main target
    ---stands, and where he is predicted to be when he is not held; r is the
    ---spell's radius minus his margin). `others`: discs {x, y, r, w, mad, v},
    ---w 1 by default (Bex: 1.5 for a latched hero who could still walk out).
    ---`lim` (optional): {x, y, min, max, fx, fy}, the caster's spot, the
    ---distance band the centre must sit in, and the caster's facing.
    ---Candidates: the must-hit spots and their middle, every other spot, the
    ---midpoints with the must-hit spots, both crossing points of every pair of
    ---circles, the point of each circle nearest the must-hit middle, and where
    ---the circles cross the band's edges. A centre closer than `min` moves out
    ---to it along its own line; one past `max` moves in. Rules 1 to 4 above
    ---pick among the candidates that hold every must-hit disc.
    ---@return number|nil cx
    ---@return number cy
    ---@return integer hits  others inside (unweighted, `mad` ones apart)
    ---@return integer mads  `mad` ones inside
    ---@return table inside  the others inside: their entries of `others`
    function Aim.BestCircle(mains, others, lim)
        if #mains == 0 then return nil end
        local ox, oy = 0, 0                                   -- his own spot: the middle of his discs
        for i = 1, #mains do ox = ox + mains[i].x; oy = oy + mains[i].y end
        ox, oy = ox / #mains, oy / #mains
        local cand = {}
        local function add(x, y) cand[#cand + 1] = x; cand[#cand + 1] = y end
        add(ox, oy)
        local all = {}
        for i = 1, #mains do all[#all + 1] = mains[i]; add(mains[i].x, mains[i].y) end
        for i = 1, #others do
            local o = others[i]
            all[#all + 1] = o
            add(o.x, o.y)
            for j = 1, #mains do
                local m = mains[j]
                local dx, dy = o.x - m.x, o.y - m.y
                if dx * dx + dy * dy <= (o.r + m.r) ^ 2 then add((o.x + m.x) / 2, (o.y + m.y) / 2) end
            end
        end
        for i = 1, #all do
            for j = i + 1, #all do aim_crossings(all[i], all[j], add) end
            -- the point of each circle nearest his own spot (rule 4 inside a lens)
            local c = all[i]
            local dx, dy = ox - c.x, oy - c.y
            local d = math.sqrt(dx * dx + dy * dy)
            if d > c.r then add(c.x + dx / d * (c.r - 1e-6), c.y + dy / d * (c.r - 1e-6)) end
        end
        if lim then
            if lim.fx and lim.fy then add(lim.x + lim.fx * lim.min, lim.y + lim.fy * lim.min) end
            local inner = { x = lim.x, y = lim.y, r = lim.min }
            local outer = { x = lim.x, y = lim.y, r = lim.max }
            for i = 1, #all do
                aim_crossings(inner, all[i], add)
                aim_crossings(outer, all[i], add)
            end
        end
        local best, bx, by = {}, nil, nil
        for k = 1, #cand, 2 do
            local x, y = cand[k], cand[k + 1]
            if lim then
                local dx, dy = x - lim.x, y - lim.y
                local d = math.sqrt(dx * dx + dy * dy)
                if d < lim.min then
                    if d < 1 then x = nil else x, y = lim.x + dx / d * lim.min, lim.y + dy / d * lim.min end
                elseif d > lim.max then
                    x, y = lim.x + dx / d * lim.max, lim.y + dy / d * lim.max
                end
            end
            if x then
                local ok = true
                for i = 1, #mains do
                    local m = mains[i]
                    if (x - m.x) ^ 2 + (y - m.y) ^ 2 > (m.r + AIM_EPS) ^ 2 then ok = false; break end
                end
                if ok then
                    local s1, s2, hits = 0, 0, {}
                    for i = 1, #others do
                        local o = others[i]
                        if (x - o.x) ^ 2 + (y - o.y) ^ 2 <= (o.r + AIM_EPS) ^ 2 then
                            if o.mad then s2 = s2 + 1 else s1 = s1 + (o.w or 1); hits[#hits + 1] = o end
                        end
                    end
                    if aim_pick(best, s1, s2, hits, -math.sqrt((x - ox) ^ 2 + (y - oy) ^ 2)) then bx, by = x, y end
                end
            end
        end
        if not bx then return nil end
        return bx, by, #best.hits, best.s2, best.hits
    end

    ---The best bearing for a cone that widens away from the caster at (hx, hy)
    ---(Bex: the Shriek). `cone`: {w0, w1, len, m}, the half widths at the
    ---caster and at the far end, the length, the margin. `mains`: one or two
    ---spots {x, y} that must all be inside (Bex: where the first wave meets
    ---the main target, and where the Grasp's pull ends him when it lands
    ---during the channel). `others`: {x, y, mad, v}. Candidates: the first
    ---must-hit bearing, and each spot's bearing and both edges of the band of
    ---bearings that holds that spot, kept only where every must-hit spot is
    ---inside. Rule 4 measures the turn away from the first must-hit bearing.
    ---@return number|nil bearing  radians
    ---@return integer hits  others inside (unweighted, `mad` ones apart)
    ---@return integer mads  `mad` ones inside
    function Aim.BestCone(hx, hy, cone, mains, others)
        if #mains == 0 then return nil end
        local k = (cone.w1 - cone.w0) / cone.len
        local kk = math.sqrt(1 + k * k)
        local cand, b0 = {}, nil
        -- a hero d away is inside when the aim is within
        -- asin((w0 - m) / (d * sqrt(1 + k^2))) + atan(k) of his bearing
        local function add_band(x, y)
            local dx, dy = x - hx, y - hy
            local d = math.sqrt(dx * dx + dy * dy)
            if d < 1 or d > cone.len then return nil end
            local b = math.atan(dy, dx)
            local a = math.asin(math.min(1, math.max(0, cone.w0 - cone.m) / (d * kk))) + math.atan(k)
            cand[#cand + 1] = b
            cand[#cand + 1] = b - a + 1e-7
            cand[#cand + 1] = b + a - 1e-7
            return b
        end
        local function inside(x, y, ux, uy)
            local dx, dy = x - hx, y - hy
            local along = dx * ux + dy * uy
            if along < 0 or along > cone.len then return false end
            return math.abs(dy * ux - dx * uy) <= cone.w0 + k * along - cone.m + AIM_EPS
        end
        for i = 1, #mains do
            local b = add_band(mains[i].x, mains[i].y)
            if not b then return nil end                       -- he is past the cone's length
            b0 = b0 or b
        end
        for i = 1, #others do add_band(others[i].x, others[i].y) end
        local best, bb = {}, nil
        for c = 1, #cand do
            local b = cand[c]
            local ux, uy = math.cos(b), math.sin(b)
            local ok = true
            for i = 1, #mains do
                if not inside(mains[i].x, mains[i].y, ux, uy) then ok = false; break end
            end
            if ok then
                local s1, s2, hits = 0, 0, {}
                for i = 1, #others do
                    local o = others[i]
                    if inside(o.x, o.y, ux, uy) then
                        if o.mad then s2 = s2 + 1 else s1 = s1 + 1; hits[#hits + 1] = o end
                    end
                end
                local db = math.abs((b - b0 + math.pi) % (2 * math.pi) - math.pi)
                if aim_pick(best, s1, s2, hits, -db) then bb = b end
            end
        end
        if not bb then return nil end
        return bb, #best.hits, best.s2
    end
end

return Aim
