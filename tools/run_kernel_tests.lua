#!/usr/bin/env lua
-- tools/run_kernel_tests.lua - offline tests for the Sniper kernels.
--
-- The kernels are the pure math a Sniper brain leans on:
--   Sniper/shot.lua   what one Assassinate does to one target
--   Sniper/zone.lua   where a Shrapnel zone does the most
-- Neither calls the engine, so both run here, with plain Lua and no stubs.
--
-- Run from the repository root:  lua5.4 tools/run_kernel_tests.lua
-- Exit code 0 when everything passes, 1 otherwise.
--
-- Most groups test against brute force: a second, deliberately plain
-- implementation that tries every case instead of reasoning about which
-- cases matter. When the clever version and the dumb version agree on a few
-- hundred random inputs, the shortcuts in the clever one are earning their
-- keep. The random inputs come from a fixed seed, so a failure repeats.

package.path = "./?.lua;" .. package.path

------------------------------------------------------------- framework ---

local pass, fail = 0, 0
local fails = {}
local after_each = {}   -- run after every test, failed or not
local function it(name, fn)
    local ok, err = pcall(fn)
    for _, f in ipairs(after_each) do f() end
    if ok then pass = pass + 1; print("  pass  " .. name)
    else fail = fail + 1; print("  FAIL  " .. name); fails[#fails + 1] = { name = name, err = err } end
end
local function describe(group, fn)
    print("[" .. group .. "]")
    fn()
end
local function assert_eq(a, b, msg)
    if a ~= b then error((msg or "expected eq") .. ": got " .. tostring(a) .. ", want " .. tostring(b), 2) end
end
local function assert_near(a, b, tol, msg)
    if type(a) ~= "number" or type(b) ~= "number" or math.abs(a - b) > tol then
        error(string.format("%s: got %s, want %s (+-%s)", msg or "expected near", tostring(a), tostring(b), tostring(tol)), 2)
    end
end
local function assert_true(v, msg) if not v then error(msg or "expected true", 2) end end
local function assert_false(v, msg) if v then error(msg or "expected false", 2) end end

-- A small seeded generator of our own, so the random cases are the same on
-- every machine and every Lua build.
local function rng(seed)
    local x = seed
    return function(a, b)
        x = (x * 1103515245 + 12345) % 2147483648
        local u = x / 2147483648
        if a == nil then return u end
        return a + (b - a) * u
    end
end

-- The highest value of x in [lo, hi] for which pred(x) holds, when pred is
-- true up to some point and false after it.
local function threshold(pred, lo, hi)
    for _ = 1, 60 do
        local mid = (lo + hi) / 2
        if pred(mid) then lo = mid else hi = mid end
    end
    return lo
end

local function armor_mult(a) return 1 - (0.06 * a) / (1 + 0.06 * a) end

---------------------------------------------------------------- shot ---

local Shot = require("Sniper.shot")

-- `pairs` skips a field set to nil, so an override cannot remove a default
-- by writing nil. NONE is the way to say "this field is not there".
local NONE = {}

-- A snapshot with sensible defaults; `o` overrides any field, `t` the target.
local function snap(o, t)
    local s = {
        r_value = 400, r_talent = 0, amp = 0, potency = 35,
        base_min = 60, base_max = 66, bonus = 100,
        ks_pct = 2.25, distance = 2000, aim_left = 2.0, speed = 2500,
        crits = {}, headshot = { chance = 40, damage = 110 }, procs = {},
        target = { hp = 600, hp_max = 2000, regen = 0, heal = 0,
                   magic_mult = 0.75, armor_mult = armor_mult(10), barriers = {}, blocks = {} },
    }
    for k, v in pairs(o or {}) do s[k] = (v ~= NONE) and v or nil end
    for k, v in pairs(t or {}) do s.target[k] = (v ~= NONE) and v or nil end
    return s
end

-- Every fact known, for hand-worked numbers. known({ k = NONE }) leaves k
-- unmeasured.
local KNOWN = { ks_scope = "attack", ks_steps = true, talent_in_value = false, hit_order = "magic_first",
                barrier_rule = "typed_first", attack_crits = true, attack_headshots = true }
local function known(over)
    local f = {}
    for k, v in pairs(KNOWN) do f[k] = v end
    for k, v in pairs(over or {}) do
        if v == NONE then f[k] = nil else f[k] = v end
    end
    return f
end

-- The facts in a fixed order. Walking Shot.READINGS with `pairs` would draw
-- the random numbers in a different order on every run.
local FACT_KEYS = { "ks_scope", "ks_steps", "talent_in_value", "hit_order", "barrier_rule",
                    "attack_crits", "attack_headshots" }

describe("Sniper/shot - the decision doc's check, reproduced", function()
    -- checks/kill_check.lua of the rebuild decision (16 Dec 2026) printed the
    -- highest health a shot kills for certain in six cases. Its rules: the
    -- roll it calls "attack damage" already holds bonus damage, Keen Scope
    -- grows per full 100 units and multiplies that roll, the talent is added
    -- on top of the reported value, the sure kill has no crit and no
    -- Headshot, his health is taken 2 s + flight later, magic resistance 25%.
    -- The same rules set as facts must give the same six numbers.
    local f = { ks_scope = "attack", ks_steps = true, talent_in_value = false, attack_crits = false,
                attack_headshots = false, hit_order = "magic_first", barrier_rule = "typed_first" }
    local cases = {
        { "1 mid game, 2400 away, no crit",           15, 170, 180, 2, 2400, 10, 8,  false, nil, 440 },
        { "2 late game, 3000 away, Daedalus, talent", 25, 310, 330, 3, 3000, 20, 15, true,  nil, 697 },
        { "3 late game, 700 away, Daedalus, talent",  25, 310, 330, 3, 700,  20, 15, true,  nil, 621 },
        { "4 as 3, 1500 away, 400 magic barrier",     25, 310, 330, 3, 1500, 20, 15, true,  400, 248 },
        { "5 early game, 1200 away",                  7,  78,  84,  1, 1200, 5,  5,  false, nil, 286 },
        { "6 as 2 without Daedalus",                  25, 310, 330, 3, 3000, 20, 15, true,  nil, 697 },
    }
    for _, c in ipairs(cases) do
        it(c[1] .. ": sure kill up to " .. c[11] .. " HP", function()
            local function shot(hp)
                return snap({ r_value = ({ 300, 400, 500 })[c[5]], r_talent = c[9] and 150 or 0,
                              base_min = c[3], base_max = c[4], bonus = 0, ks_pct = 1.5 + 0.05 * c[2],
                              distance = c[6], crits = { { chance = 30, mult = 225 } } },
                            { hp = hp, hp_max = 6000, regen = c[8], magic_mult = 0.75, armor_mult = armor_mult(c[7]),
                              barriers = c[10] and { magical = c[10] } or {} })
            end
            local top = threshold(function(hp) return Shot.Assassinate(shot(hp), f).sure end, 0, 6000)
            assert_near(top, c[11], 0.5, "highest sure-kill HP")
        end)
    end
end)

describe("Sniper/shot - hand-worked hits", function()
    it("the magical hit: value plus talent, times amp, times his magic resistance", function()
        local s = snap({ r_value = 500, r_talent = 150, amp = 10, base_min = 0, base_max = 0, bonus = 0, headshot = NONE },
                       { armor_mult = 0 })
        local r = Shot.Assassinate(s, known({ talent_in_value = false }), { full = true })
        assert_near(r.least, (500 + 150) * 1.10 * 0.75, 1e-9, "talent added")
        r = Shot.Assassinate(s, known({ talent_in_value = true }))
        assert_near(r.least, 500 * 1.10 * 0.75, 1e-9, "talent already in the value")
    end)

    it("Keen Scope: +2.25% per full 100 units is +54% at 2450, on base or on the whole attack", function()
        local s = snap({ r_value = 0, base_min = 60, base_max = 60, bonus = 100, distance = 2450, headshot = NONE },
                       { armor_mult = 1 })
        assert_near(Shot.Assassinate(s, known({ ks_scope = "attack" })).least, 160 * 1.54, 1e-9, "whole attack")
        assert_near(Shot.Assassinate(s, known({ ks_scope = "base" })).least, 60 * 1.54 + 100, 1e-9, "base only")
        assert_near(Shot.Assassinate(s, known({ ks_steps = false })).least, 160 * (1 + 0.0225 * 24.5), 1e-9, "smooth")
    end)

    it("Headshot only counts in the least when it is certain (Take Aim) and known to proc on R", function()
        local s = snap({ r_value = 0, base_min = 100, base_max = 100, bonus = 0, distance = 0,
                         headshot = { chance = 100, damage = 110 } }, { armor_mult = 1 })
        assert_near(Shot.Assassinate(s, known()).least, 210, 1e-9, "Take Aim, known to proc")
        assert_near(Shot.Assassinate(s, known({ attack_headshots = false })).least, 100, 1e-9, "known not to proc")
        assert_near(Shot.Assassinate(s, known({ attack_headshots = NONE })).least, 100, 1e-9, "unknown: not counted")
        s.headshot.chance = 40
        local r = Shot.Assassinate(s, known())
        assert_near(r.least, 100, 1e-9, "40% is not certain")
        assert_near(r.most, 210, 1e-9, "but it is in the most")
    end)

    it("Item Potency raises a proc's chance: MKB's 80% pierce is certain at +35%", function()
        local s = snap({ r_value = 0, base_min = 100, base_max = 100, bonus = 0, distance = 0, headshot = NONE,
                         procs = { { name = "pierce", chance = 80, damage = 70, kind = "magical", potency = true } } },
                       { armor_mult = 1, magic_mult = 1 })
        s.potency = 20
        assert_near(Shot.Assassinate(s, known()).least, 100, 1e-9, "96% is not certain")
        s.potency = 35
        assert_near(Shot.Assassinate(s, known()).least, 170, 1e-9, "108% caps at certain")
        s.procs[1].potency = false
        assert_near(Shot.Assassinate(s, known()).least, 100, 1e-9, "without potency it stays at 80%")
    end)

    it("a magic barrier soaks the magical hit only, the attack passes", function()
        local s = snap({ r_value = 400, base_min = 200, base_max = 200, bonus = 0, distance = 0, headshot = NONE },
                       { magic_mult = 1, armor_mult = 1, barriers = { magical = 300 } })
        assert_near(Shot.Assassinate(s, known()).least, 100 + 200, 1e-9, "400 - 300, then 200")
        s.target.barriers = { magical = 500 }
        assert_near(Shot.Assassinate(s, known()).least, 200, 1e-9, "a bigger barrier does not eat the attack")
    end)

    it("the barrier rule and the hit order change the total when he has both barrier kinds", function()
        -- 500 magical and 300 physical after resistance, a 400 magic and a 200
        -- all-damage barrier. Own kind first: 100 + 300 - 200 = 200. The
        -- all-damage barrier first eats into the magical hit, the magic
        -- barrier takes the rest, and the attack lands whole: 300.
        local s = snap({ r_value = 500, base_min = 300, base_max = 300, bonus = 0, distance = 0, headshot = NONE },
                       { magic_mult = 1, armor_mult = 1, barriers = { magical = 400, all = 200 } })
        assert_near(Shot.Assassinate(s, known({ barrier_rule = "typed_first" })).least, 200, 1e-9, "typed first")
        assert_near(Shot.Assassinate(s, known({ barrier_rule = "all_first" })).least, 300, 1e-9, "all first")
        assert_near(Shot.Assassinate(s, known({ barrier_rule = "all_first", hit_order = "attack_first" })).least,
            200, 1e-9, "all first, attack first: the attack meets the all-damage barrier")
        local r = Shot.Assassinate(s, known({ barrier_rule = NONE, hit_order = NONE }))
        assert_near(r.least, 200, 1e-9, "unknown rules: the least of the readings")
        assert_near(r.most, 300, 1e-9, "unknown rules: the most of the readings")
    end)

    it("an Infused Raindrop blocks 120 from each big magical hit while it has charges", function()
        local s = snap({ r_value = 300, base_min = 100, base_max = 100, bonus = 0, distance = 0, headshot = NONE,
                         procs = { { name = "chain", chance = 100, damage = 180, kind = "magical" } } },
                       { magic_mult = 1, armor_mult = 1,
                         blocks = { { kind = "magical", amount = 120, min = 75, charges = 1 } } })
        -- one charge: whichever magical hit lands first takes the block
        assert_near(Shot.Assassinate(s, known({ hit_order = "magic_first" })).least, 180 + 100 + 180, 1e-9, "R blocked")
        assert_near(Shot.Assassinate(s, known({ hit_order = "attack_first" })).least, 100 + 60 + 300, 1e-9, "chain blocked")
        s.procs[1].damage = 70
        assert_near(Shot.Assassinate(s, known({ hit_order = "attack_first" })).least, 100 + 70 + 180, 1e-9,
            "a 70 pierce is under the 75 threshold, the block waits for R")
    end)

    it("his health at impact: regen over the aim and the flight, plus a known heal, capped", function()
        local s = snap({ distance = 2500, aim_left = 2.0 }, { hp = 500, hp_max = 2000, regen = 10, heal = 40 })
        local hp, fly = Shot.HpAtImpact(s)
        assert_near(fly, 1.0, 1e-9, "2500 units at 2500 a second")
        assert_near(hp, 500 + 10 * 3 + 40, 1e-9, "regen for 3 s and the heal")
        s.target.hp_max = 520
        assert_near(Shot.HpAtImpact(s), 520, 1e-9, "capped at his maximum")
        s.target.hp_max, s.target.regen, s.target.heal = 2000, -20, 0
        assert_near(Shot.HpAtImpact(s), 500, 1e-9, "negative regen is not counted as damage")
    end)

    it("the margin moves the sure-kill line by exactly its size", function()
        local function top(margin)
            return threshold(function(hp)
                return Shot.Assassinate(snap({}, { hp = hp }), nil, { margin = margin }).sure
            end, 0, 3000)
        end
        assert_near(top(0) - top(50), 50, 1e-6, "50 HP of margin is 50 HP of target")
    end)
end)

-- The plain reference: every reading of the facts, every proc outcome and a
-- grid of rolls, with no shortcut. Written apart from Sniper/shot.lua on
-- purpose; only the rules in its header are shared.
local REF = {}
do
    local OPTIONS = {
        ks_scope = { "base", "attack", "physical" }, ks_steps = { true, false },
        talent_in_value = { true, false }, attack_crits = { false, true }, attack_headshots = { false, true },
        hit_order = { "magic_first", "attack_first" }, barrier_rule = { "typed_first", "all_first" },
    }
    local KEYS = { "ks_scope", "ks_steps", "talent_in_value", "attack_crits", "attack_headshots",
                   "hit_order", "barrier_rule" }
    local LEAST_SIDE = { ks_scope = "base", ks_steps = true, talent_in_value = true,
                         attack_crits = false, attack_headshots = false }

    function REF.removed(s, f, roll, crit, hs_on, procs_on)
        local tgt = s.target
        local steps = s.distance / 100
        if f.ks_steps then steps = math.floor(steps) end
        local ks = s.ks_pct / 100 * steps
        local atk
        if f.ks_scope == "base" then atk = roll * (1 + ks) + s.bonus else atk = (roll + s.bonus) * (1 + ks) end
        atk = atk * crit
        local hs = 0
        if hs_on then hs = s.headshot.damage * ((f.ks_scope == "physical") and (1 + ks) or 1) end
        local mag = (s.r_value + (f.talent_in_value and 0 or s.r_talent)) * (1 + s.amp / 100)
        local seq = {}
        if f.hit_order == "magic_first" then seq[#seq + 1] = { "magical", mag } end
        seq[#seq + 1] = { "physical", atk + hs }
        for i, p in ipairs(s.procs) do
            if procs_on[i] then seq[#seq + 1] = { p.kind, p.damage or p.fraction * atk } end
        end
        if f.hit_order == "attack_first" then seq[#seq + 1] = { "magical", mag } end
        local pool = { magical = tgt.barriers.magical or 0, physical = tgt.barriers.physical or 0,
                       all = tgt.barriers.all or 0 }
        local left = {}
        for i, b in ipairs(tgt.blocks) do left[i] = b.charges end
        local total = 0
        for _, h in ipairs(seq) do
            local kind, x = h[1], h[2]
            if kind == "magical" then x = x * tgt.magic_mult elseif kind == "physical" then x = x * tgt.armor_mult end
            for i, b in ipairs(tgt.blocks) do
                if b.kind == kind and left[i] > 0 and x >= b.min then
                    x = math.max(0, x - b.amount); left[i] = left[i] - 1; break
                end
            end
            local order = (f.barrier_rule == "all_first") and { "all", kind } or { kind, "all" }
            for _, k in ipairs(order) do
                if pool[k] and x > 0 then
                    local a = math.min(pool[k], x); pool[k] = pool[k] - a; x = x - a
                end
            end
            total = total + x
        end
        return total
    end

    -- Every proc outcome with a chance above zero: fn(weight, crit, hs, procs).
    function REF.outcomes(s, f, fn)
        local crits = f.attack_crits and s.crits or {}
        local hsp = (f.attack_headshots and s.headshot) and math.min(1, s.headshot.chance / 100) or 0
        local pp = {}
        for i, p in ipairs(s.procs) do
            local c = p.chance / 100
            if p.potency then c = c * (1 + s.potency / 100) end
            pp[i] = math.min(1, c)
        end
        local n = #crits + 1 + #s.procs
        for mask = 0, (1 << n) - 1 do
            local w, crit = 1, 1
            for i, c in ipairs(crits) do
                local on = (mask >> (i - 1)) & 1 == 1
                local p = math.min(1, c.chance / 100)
                w = w * (on and p or (1 - p))
                if on then crit = math.max(crit, c.mult / 100) end
            end
            local hs = (mask >> #crits) & 1 == 1
            w = w * (hs and hsp or (1 - hsp))
            local procs = {}
            for i = 1, #s.procs do
                procs[i] = (mask >> (#crits + i)) & 1 == 1
                w = w * (procs[i] and pp[i] or (1 - pp[i]))
            end
            if w > 0 then fn(w, crit, hs, procs) end
        end
    end

    -- Every reading of the facts: a known fact keeps its value, an unknown one
    -- takes all of its values, or (cautious) only its least side when it is
    -- one of the monotone five.
    function REF.readings(facts, cautious)
        local list = { {} }
        for _, k in ipairs(KEYS) do
            local vals
            if facts[k] ~= nil then vals = { facts[k] }
            elseif cautious and LEAST_SIDE[k] ~= nil then vals = { LEAST_SIDE[k] }
            else vals = OPTIONS[k] end
            local grown = {}
            for _, base in ipairs(list) do
                for _, v in ipairs(vals) do
                    local c = {}
                    for kk, vv in pairs(base) do c[kk] = vv end
                    c[k] = v
                    grown[#grown + 1] = c
                end
            end
            list = grown
        end
        return list
    end

    function REF.bounds(s, facts, n)
        n = n or 20
        local lo, hi = math.huge, -math.huge
        for _, f in ipairs(REF.readings(facts, false)) do
            REF.outcomes(s, f, function(_, crit, hs, procs)
                for k = 0, n do
                    local roll = s.base_min + (s.base_max - s.base_min) * k / n
                    local v = REF.removed(s, f, roll, crit, hs, procs)
                    if v < lo then lo = v end
                    if v > hi then hi = v end
                end
            end)
        end
        return lo, hi
    end

    -- `every` tries every reading of the unknown facts, not only the least
    -- side of the monotone five. Across a threshold that is what cautious
    -- means; elsewhere it gives the same answer, only slower.
    function REF.odds(s, facts, hp, n, every)
        local best_mean, best_chance = math.huge, math.huge
        local N = n or 400
        for _, f in ipairs(REF.readings(facts, not every)) do
            local mean, chance = 0, 0
            REF.outcomes(s, f, function(w, crit, hs, procs)
                local sum, kills = 0, 0
                for k = 1, N do
                    local roll = s.base_min + (s.base_max - s.base_min) * (k - 0.5) / N
                    local v = REF.removed(s, f, roll, crit, hs, procs)
                    sum = sum + v
                    if v >= hp then kills = kills + 1 end
                end
                mean = mean + w * sum / N
                chance = chance + w * kills / N
            end)
            best_mean = math.min(best_mean, mean)
            best_chance = math.min(best_chance, chance)
        end
        return best_mean, best_chance
    end
end

-- A random but plausible shot: hero level, items, procs, barriers, blocks.
local function random_snapshot(r)
    local lvl = math.floor(r(6, 30))
    local base = r(40, 140)
    local s = snap({
        r_value = ({ 300, 400, 500 })[math.floor(r(1, 4))], r_talent = (r() < 0.3) and 150 or 0,
        amp = r(0, 30), potency = ({ 20, 35, 50 })[math.floor(r(1, 4))],
        base_min = base, base_max = base + r(0, 8), bonus = r(0, 250),
        ks_pct = 1.5 + 0.05 * lvl, distance = r(200, 3100), aim_left = r(0, 2), speed = 2500,
        headshot = { chance = (r() < 0.3) and 100 or 40, damage = ({ 20, 50, 80, 110, 140 })[math.floor(r(1, 6))] },
        crits = {}, procs = {},
    }, {
        hp = r(100, 1500), hp_max = 3000, regen = r(0, 25), heal = (r() < 0.2) and r(0, 200) or 0,
        magic_mult = (r() < 0.1) and 0 or r(0.45, 1.0), armor_mult = r(0.3, 1.1),
        barriers = {}, blocks = {},
    })
    if r() < 0.4 then s.crits[#s.crits + 1] = { chance = 30, mult = 225 } end
    if r() < 0.3 then s.crits[#s.crits + 1] = { chance = 30, mult = 160 } end
    if r() < 0.4 then s.procs[#s.procs + 1] = { name = "chain", chance = 25, damage = (r() < 0.5) and 110 or 180,
                                                 kind = "magical", potency = true } end
    if r() < 0.3 then s.procs[#s.procs + 1] = { name = "pierce", chance = 80, damage = 70, kind = "magical", potency = true } end
    if r() < 0.15 then s.procs[#s.procs + 1] = { name = "brooch", chance = 15, fraction = 0.5, kind = "magical" } end
    if r() < 0.1 then s.procs[#s.procs + 1] = { name = "pure", chance = 50, damage = 60, kind = "pure" } end
    if r() < 0.35 then s.target.barriers.magical = r(50, 450) end
    if r() < 0.2 then s.target.barriers.all = r(50, 300) end
    if r() < 0.15 then s.target.barriers.physical = r(50, 300) end
    if r() < 0.3 then s.target.blocks[1] = { kind = "magical", amount = 120, min = 75, charges = math.floor(r(1, 4)) } end
    return s
end

-- A random state of knowledge: each fact known (to a random value) or not.
local function random_facts(r)
    local f = {}
    for _, k in ipairs(FACT_KEYS) do
        local opts = Shot.READINGS[k]
        if r() < 0.5 then f[k] = opts[math.floor(r(1, #opts + 1))] end
    end
    return f
end

describe("Sniper/shot - against brute force", function()
    local r = rng(20261216)
    local worst_mean, worst_chance = 0, 0
    local cases = 250
    local ok_bounds = true
    local first_bad
    local between = 0
    for n = 1, cases do
        local s = random_snapshot(r)
        local facts = random_facts(r)
        if n % 2 == 0 then
            -- Half the cases put his health inside the range, where the
            -- chance is neither 0 nor 1 and the bisection has work to do.
            local pre = Shot.Assassinate(s, facts)
            local want = pre.least + (pre.most - pre.least) * r(0.05, 0.95)
            s.target.hp = math.max(1, s.target.hp + want - pre.hp_impact)
        end
        local got = Shot.Assassinate(s, facts, { full = true })
        if got.chance > 0.001 and got.chance < 0.999 then between = between + 1 end
        local lo, hi = REF.bounds(s, facts)
        if math.abs(got.least - lo) > 1e-6 * (1 + lo) or math.abs(got.most - hi) > 1e-6 * (1 + hi) then
            ok_bounds = false
            first_bad = first_bad or string.format("case %d: least %.3f vs %.3f, most %.3f vs %.3f", n, got.least, lo, got.most, hi)
        end
        local m, c = REF.odds(s, facts, got.hp_impact)
        worst_mean = math.max(worst_mean, math.abs(got.mean - m))
        worst_chance = math.max(worst_chance, math.abs(got.chance - c))
    end
    it(cases .. " random shots: least and most equal the brute-force min and max", function()
        assert_true(ok_bounds, first_bad)
    end)
    it("mean within 0.5 HP of brute force (worst " .. string.format("%.3f", worst_mean) .. ")", function()
        assert_true(worst_mean <= 0.5, "mean off by " .. worst_mean)
    end)
    it("chance within 0.01 of brute force (worst " .. string.format("%.4f", worst_chance) .. ")", function()
        assert_true(worst_chance <= 0.01, "chance off by " .. worst_chance)
    end)
    it("the chance test had real work: " .. between .. " cases with a chance strictly between 0 and 1", function()
        assert_true(between >= cases / 5, "too few cases between 0 and 1 to trust the chance check")
    end)
end)

describe("Sniper/shot - an unknown fact widens the range, it never guesses", function()
    it("every fully measured world falls inside the range of the unmeasured one", function()
        local r = rng(7)
        for _ = 1, 120 do
            local s = random_snapshot(r)
            local wide = Shot.Assassinate(s, nil)
            local f = {}
            for _, k in ipairs(FACT_KEYS) do
                local opts = Shot.READINGS[k]
                f[k] = opts[math.floor(r(1, #opts + 1))]
            end
            local narrow = Shot.Assassinate(s, f)
            assert_true(narrow.least >= wide.least - 1e-9, "a measured world removes no less than the unknown least")
            assert_true(narrow.most <= wide.most + 1e-9, "a measured world removes no more than the unknown most")
        end
    end)

    it("with no barrier and no block the hit order cannot change anything", function()
        local r = rng(11)
        for _ = 1, 60 do
            local s = random_snapshot(r)
            s.target.barriers, s.target.blocks = {}, {}
            local a = Shot.Assassinate(s, known({ hit_order = "magic_first" }), { full = true })
            local b = Shot.Assassinate(s, known({ hit_order = "attack_first" }), { full = true })
            assert_near(a.least, b.least, 1e-9, "least")
            assert_near(a.most, b.most, 1e-9, "most")
            assert_near(a.mean, b.mean, 1e-9, "mean")
            assert_near(a.chance, b.chance, 1e-12, "chance")
        end
    end)

    it("the shot never removes more than its hits carry", function()
        local r = rng(13)
        for _ = 1, 60 do
            local s = random_snapshot(r)
            local res = Shot.Assassinate(s, nil, { full = true })
            for _, h in ipairs(res.hits_most) do
                assert_true(h.removed <= h.raw * math.max(1, s.target.armor_mult, s.target.magic_mult) + 1e-9,
                    "a hit removed more than it carried")
                assert_true(h.removed >= 0, "a hit removed a negative amount")
            end
        end
    end)
end)

describe("Sniper/shot - a block with a threshold", function()
    -- An Infused Raindrop takes 120 off magical hits of 75 or more, so a
    -- bigger hit can remove less. These cases came from the lib asks review
    -- of 16 Dec 2026 (lib_asks_checks/block_threshold_case.lua), where the
    -- plain path read its least from the low roll and its most from the
    -- high one and got both wrong. Every fact is measured, so only the dice
    -- are left.
    local FACTS = { ks_scope = "attack", ks_steps = true, talent_in_value = true, hit_order = "magic_first",
                    barrier_rule = "typed_first", attack_crits = false, attack_headshots = false }
    local function plain(lo, hi, procs, blocks)
        return snap({ r_value = 300, potency = 0, base_min = lo, base_max = hi, bonus = 0, ks_pct = 0,
                      distance = 1000, headshot = { chance = 0, damage = 0 }, procs = procs },
                    { hp = 1000, hp_max = 1000, magic_mult = 1, armor_mult = 1, blocks = blocks })
    end

    it("a physical block of 50 on hits of 80 or more, roll 60 to 100", function()
        -- 300 magical, then the attack: 60 to 79.99 passes whole, 80 and up
        -- loses 50. Least 300 + 30 at roll 80, most just under 300 + 80.
        local r = Shot.Assassinate(plain(60, 100, {}, { { kind = "physical", amount = 50, min = 80, charges = 1 } }), FACTS)
        assert_true(r.careful, "should take the careful path")
        assert_near(r.least, 330, 1e-6, "least")
        assert_near(r.most, 380, 1e-3, "most")
    end)

    it("a Brooch at half the attack against a Raindrop, roll 140 to 160", function()
        -- R's 300 loses 120 to the first charge. The Brooch hit is 70 to 80:
        -- under 75 it passes whole, from 75 it loses all of it to the second.
        local raindrop = { { kind = "magical", amount = 120, min = 75, charges = 2 } }
        local sometimes = Shot.Assassinate(plain(140, 160,
            { { name = "brooch", chance = 15, fraction = 0.5, kind = "magical" } }, raindrop), FACTS)
        assert_near(sometimes.least, 180 + 140, 1e-6, "least, no Brooch")
        assert_near(sometimes.most, 180 + 150 + 75, 1e-3, "most, a Brooch just under 75")
        local always = Shot.Assassinate(plain(140, 160,
            { { name = "brooch", chance = 100, fraction = 0.5, kind = "magical" } }, raindrop), FACTS)
        assert_near(always.least, 180 + 150, 1e-6, "least, the Brooch blocked at roll 150")
        assert_near(always.most, 180 + 150 + 75, 1e-3, "most")
    end)

    it("a threshold exactly on the high roll", function()
        -- Half of 150 is 75, so the Brooch is blocked at the top roll and
        -- passes whole just under it. Round numbers like these are common.
        -- The top roll itself is the least; the most is just under it; and
        -- one roll weighs nothing, so the mean and the chance read the
        -- straight line 180 + 1.5 x roll. Health 400 dies from roll 146.67.
        local s = plain(140, 150, { { name = "brooch", chance = 100, fraction = 0.5, kind = "magical" } },
            { { kind = "magical", amount = 120, min = 75, charges = 2 } })
        s.target.hp = 400
        local r = Shot.Assassinate(s, FACTS, { full = true })
        assert_true(r.careful, "should take the careful path")
        assert_near(r.least, 180 + 150, 1e-6, "least, the Brooch blocked at roll 150")
        assert_near(r.most, 180 + 150 + 75, 1e-3, "most, a Brooch just under 75")
        assert_near(r.mean, 180 + 1.5 * 145, 1e-6, "mean")
        assert_near(r.chance, (150 - 220 / 1.5) / 10, 1e-4, "chance")
    end)

    it("a Raindrop that every hit clears keeps the plain path", function()
        local r = Shot.Assassinate(plain(140, 160, {}, { { kind = "magical", amount = 120, min = 75, charges = 2 } }), FACTS)
        assert_false(r.careful, "R's 300 always clears 75, so nothing can switch")
        assert_near(r.least, 180 + 140, 1e-9, "least")
        assert_near(r.most, 180 + 160, 1e-9, "most")
    end)

    -- Shots built to cross thresholds: a wide roll, a Raindrop, often a
    -- Brooch whose magical half sits near 75, now and then a physical block
    -- with a threshold of its own. Left to chance, the Brooch's half lands
    -- near 75 in about one shot in five, so most of the time his magic
    -- resistance is chosen to put it there, and a physical block's threshold
    -- is set near what the attack does to him. The rest stay random, so the
    -- plain path still gets its share of the mix.
    local function threshold_snapshot(r)
        local base = r(60, 200)
        local s = snap({
            r_value = ({ 300, 400, 500 })[math.floor(r(1, 4))], r_talent = (r() < 0.3) and 150 or 0,
            amp = r(0, 20), potency = 35, base_min = base, base_max = base + r(10, 40), bonus = r(0, 80),
            ks_pct = r(0, 3), distance = r(300, 3000), aim_left = 1, speed = 2500,
            headshot = { chance = (r() < 0.2) and 100 or 40, damage = ({ 20, 50, 80, 110 })[math.floor(r(1, 5))] },
            crits = {}, procs = {},
        }, {
            hp = r(300, 1200), hp_max = 3000, regen = 0, heal = 0,
            magic_mult = r(0.5, 1.0), armor_mult = r(0.4, 1.0), barriers = {},
            blocks = { { kind = "magical", amount = 120, min = 75, charges = math.floor(r(1, 4)) } },
        })
        -- The attack at the middle of the roll, Keen Scope on all of it.
        local attack = ((s.base_min + s.base_max) / 2 + s.bonus) * (1 + s.ks_pct / 100 * s.distance / 100)
        if r() < 0.3 then s.crits[1] = { chance = 30, mult = 225 } end
        if r() < 0.7 then
            s.procs[#s.procs + 1] = { name = "brooch", chance = (r() < 0.3) and 100 or 15, fraction = 0.5, kind = "magical" }
            if r() < 0.75 then
                s.target.magic_mult = math.max(0.25, math.min(1, r(60, 90) / (0.5 * attack)))
            end
        end
        if r() < 0.3 then s.procs[#s.procs + 1] = { name = "chain", chance = 25, damage = 110, kind = "magical", potency = true } end
        if r() < 0.3 then
            local at = (r() < 0.6) and attack * s.target.armor_mult * r(0.9, 1.1) or r(80, 250)
            table.insert(s.target.blocks, 1, { kind = "physical", amount = r(20, 60), min = at, charges = 1 })
        end
        if r() < 0.2 then s.target.barriers.magical = r(50, 300) end
        if r() < 0.15 then s.target.barriers.all = r(50, 200) end
        return s
    end
    local function threshold_facts(r)
        local f = {}
        for _, k in ipairs(FACT_KEYS) do
            local opts = Shot.READINGS[k]
            if r() < 0.75 then f[k] = opts[math.floor(r(1, #opts + 1))] end
        end
        return f
    end
    -- How far one step of the reference's roll grid can move the shot: the
    -- steepest a hit can climb with the roll, times the step.
    local function grid_slack(s, n)
        local ks = s.ks_pct / 100 * s.distance / 100
        local crit = 1
        for _, c in ipairs(s.crits) do crit = math.max(crit, c.mult / 100) end
        local frac = 0
        for _, p in ipairs(s.procs) do frac = frac + (p.fraction or 0) end
        local slope = (1 + ks) * crit * (s.target.armor_mult + frac * s.target.magic_mult)
        return 1.5 * slope * (s.base_max - s.base_min) / n + 1e-6
    end

    it("40 random shots across thresholds: never above the true least, never below the true most", function()
        -- The reference walks a grid of 600 rolls, so it can sit up to one
        -- grid step inside the true ends; the kernel must not. Its least can
        -- only be lower than the grid's, its most only higher, by at most
        -- the slack of one step.
        local r = rng(4242)
        local careful, between, worst_mean, worst_chance = 0, 0, 0, 0
        for n = 1, 40 do
            local s = threshold_snapshot(r)
            local facts = threshold_facts(r)
            if n % 2 == 0 then
                -- half the shots put his health inside the range, so the
                -- chance has a roll to find
                local pre = Shot.Assassinate(s, facts)
                local want = pre.least + (pre.most - pre.least) * r(0.05, 0.95)
                s.target.hp = math.max(1, s.target.hp + want - pre.hp_impact)
            end
            local got = Shot.Assassinate(s, facts, { full = true })
            if got.careful then
                careful = careful + 1
                if got.chance > 0.001 and got.chance < 0.999 then between = between + 1 end
            end
            local lo, hi = REF.bounds(s, facts, 600)
            local slack = grid_slack(s, 600)
            local where = string.format("case %d (careful %s)", n, tostring(got.careful))
            assert_true(got.least <= lo + 1e-9, string.format("%s: least %.4f above the grid's %.4f", where, got.least, lo))
            assert_true(lo - got.least <= slack, string.format("%s: least %.4f too far under %.4f", where, got.least, lo))
            assert_true(got.most >= hi - 1e-9, string.format("%s: most %.4f under the grid's %.4f", where, got.most, hi))
            assert_true(got.most - hi <= slack, string.format("%s: most %.4f too far over %.4f", where, got.most, hi))
            local m, c = REF.odds(s, facts, got.hp_impact, 2000, true)
            worst_mean = math.max(worst_mean, math.abs(got.mean - m))
            worst_chance = math.max(worst_chance, math.abs(got.chance - c))
        end
        print(string.format("        %d careful (%d with a chance strictly between 0 and 1), mean off by %.3f at worst, chance by %.4f",
            careful, between, worst_mean, worst_chance))
        assert_true(careful >= 10, "too few shots crossed a threshold to trust this")
        assert_true(between >= 4, "too few careful shots left the chance any work")
        assert_true(worst_mean <= 0.5, "mean off by " .. worst_mean)
        assert_true(worst_chance <= 0.01, "chance off by " .. worst_chance)
    end)

    it("across thresholds too, every measured world falls inside the unmeasured range", function()
        local r = rng(77)
        for _ = 1, 30 do
            local s = threshold_snapshot(r)
            local wide = Shot.Assassinate(s, nil)
            local f = {}
            for _, k in ipairs(FACT_KEYS) do
                local opts = Shot.READINGS[k]
                f[k] = opts[math.floor(r(1, #opts + 1))]
            end
            local narrow = Shot.Assassinate(s, f)
            assert_true(narrow.least >= wide.least - 1e-6, "a measured world removes no less than the unknown least")
            assert_true(narrow.most <= wide.most + 1e-6, "a measured world removes no more than the unknown most")
        end
    end)
end)

describe("Sniper/shot - what the lobby has measured", function()
    it("Shot.MEASURED names real facts and one of their readings each", function()
        local n = 0
        for k, v in pairs(Shot.MEASURED) do
            local opts = Shot.READINGS[k]
            assert_true(opts ~= nil, "not a fact: " .. tostring(k))
            local found = false
            for _, o in ipairs(opts) do found = found or (o == v) end
            assert_true(found, "not a reading of " .. k .. ": " .. tostring(v))
            n = n + 1
        end
        assert_true(n >= 1, "nothing measured")
    end)

    it("the hit order measured, a range never wider than with it unknown", function()
        local r = rng(91)
        for _ = 1, 60 do
            local s = random_snapshot(r)
            local wide = Shot.Assassinate(s, nil)
            local narrow = Shot.Assassinate(s, Shot.MEASURED)
            assert_true(narrow.least >= wide.least - 1e-9 and narrow.most <= wide.most + 1e-9,
                "a measured fact must not widen the range")
        end
    end)

    it("the shots of the run: R's magic part as measured, rounded up by the game", function()
        -- shots.csv: R damage and magic multiplier at launch, the magic hit
        -- as the target's health fell. The kernel's part is the same
        -- product before the game rounds it up.
        local seen = { { 300, 0.704, 212 }, { 300, 0.732, 220 }, { 500, 0.681, 341 },
                       { 500, 0.699, 350 }, { 400, 0.727, 291 } }
        for _, c in ipairs(seen) do
            local s = snap({ r_value = c[1], r_talent = 0, amp = 0, base_min = 0, base_max = 0, bonus = 0,
                             headshot = { chance = 0, damage = 0 } },
                           { hp = 5000, hp_max = 5000, magic_mult = c[2], armor_mult = 0 })
            local res = Shot.Assassinate(s, Shot.MEASURED, { full = true })
            local magic = res.hits_least[1]
            assert_eq(magic.name, "assassinate", "the magic part lands first")
            assert_eq(math.ceil(magic.removed - 1e-9), c[3], string.format("%d x %.3f", c[1], c[2]))
        end
    end)
end)

describe("Sniper/shot - TalentInValue settles one fact at run time", function()
    it("value equals data plus the talent: the talent is already in it", function()
        assert_eq(Shot.TalentInValue(650, 500, 150), true)
    end)
    it("value equals the data: the talent is not in it", function()
        assert_eq(Shot.TalentInValue(500, 500, 150), false)
    end)
    it("anything else, or no talent learned: it cannot tell", function()
        assert_eq(Shot.TalentInValue(550, 500, 150), nil)
        assert_eq(Shot.TalentInValue(500, 500, 0), nil)
        assert_eq(Shot.TalentInValue(nil, 500, 150), nil)
    end)
end)

---------------------------------------------------------------- zone ---

local Zone = require("Sniper.zone")

-- Some tests move Zone.TURN_AT, a module setting. Every test gets it back
-- afterwards, so a failure in one cannot leak into the groups after it.
local TURN_AT = Zone.TURN_AT
after_each[#after_each + 1] = function() Zone.TURN_AT = TURN_AT end

-- Level 3 Shrapnel, as the rebuild decision's check had it. `o` overrides.
local function rules(o)
    local R = { radius = 450, slow = 20, dps = 60, duration = 10, linger = 2, tick = 1, first_tick = 0 }
    for k, v in pairs(o or {}) do R[k] = (v ~= NONE) and v or nil end
    return R
end

local function snap_to(v, step) return math.floor(v / step + 0.5) * step end

-- A random hero near (0, 0), the same way every run.
local STATES = { "moving", "fleeing", "held", "standing" }
local function random_hero(r, spread)
    local st = STATES[math.floor(r(1, 5))]
    local sp = r(250, 450)
    local a = r(0, 2 * math.pi)
    local h = { x = r(-spread, spread), y = r(-spread, spread), speed = sp, state = st,
                away = { x = math.cos(a), y = math.sin(a) }, need = math.floor(r(1, 4)) }
    if st == "moving" or st == "fleeing" then h.vx, h.vy = sp * math.cos(a), sp * math.sin(a) end
    if st == "held" then h.hold = snap_to(r(0.3, 3), 0.01) end
    return h
end

-- A random question for the planner. Fights get two to four heroes.
local PURPOSES = { "chase", "hold", "finish", "fight" }
local function random_question(r)
    local lvl = math.floor(r(1, 5))
    local R = rules({ radius = ({ 400, 425, 450, 475 })[lvl], slow = ({ 10, 15, 20, 25 })[lvl],
                      dps = ({ 30, 45, 60, 75 })[lvl] })
    local purpose = PURPOSES[math.floor(r(1, 5))]
    local me = { x = r(-1500, 1500), y = r(-1500, 1500) }
    local targets = {}
    local k = (purpose == "fight") and math.floor(r(2, 5)) or 1
    for i = 1, k do targets[i] = random_hero(r, (purpose == "fight") and 600 or 300) end
    return { purpose = purpose, me = me, range = 1800, arm = r(1.5, 1.9), rules = R, targets = targets }
end

describe("Sniper/zone - the decision doc's check, with the measured ticks", function()
    -- checks/shrap_sim.py of the rebuild decision (16 Dec 2026) printed this
    -- table: damage ticks / seconds slowed for a hero at 350 speed against
    -- level 3 Shrapnel armed 1.5 s after the order, for four placements and
    -- five things he can do. Its clock steps 0.01 s and the table shows one
    -- decimal, so the slow gets 0.05 s.
    --
    -- Two cells moved when the lobby measured how a zone ticks. The check
    -- ticked on the zone's clock, at 1.5, 2.5, 3.5 ...; the game ticks each
    -- hero on his own, from the moment his slow lands, which the walk takes
    -- to be the moment he steps in (not yet seen in game). The hero who
    -- stands and walks off at arming steps into the zone at 525 at 1.71 s
    -- and out at 4.93 s: the zone's clock gave him 3 ticks, his own gives 4
    -- (1.71, 2.71, 3.71, 4.71). Into the zone at 915 he steps at 2.83 s and
    -- out at 6.04 s: 3 became 4 there too. Every other cell is a hero inside
    -- when the zone arms, where the two clocks agree. The table's point
    -- stands: every placement still wins one column and loses another.
    local R = rules()
    local runner = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
    local stander = { x = 0, y = 0, speed = 350, state = "standing", away = { x = 1, y = 0 } }
    local columns = {
        { "runs on", runner, "on" },
        { "stops at 0.5 s", runner, "stop" },
        { "turns 90 at 0.5 s", runner, "left" },
        { "turns back at 0.5 s", runner, "back" },
        { "stands, walks off at arming", stander, "go" },
    }
    local rows = {
        { "on his feet", 0, { { 0, 0.0 }, { 11, 10.0 }, { 1, 2.2 }, { 1, 3.0 }, { 2, 3.6 } } },
        { "lead 0.5 s (v6.15.109)", 175, { { 1, 2.4 }, { 11, 10.0 }, { 1, 2.4 }, { 1, 2.4 }, { 3, 4.2 } } },
        { "lead 1.5 s (today)", 525, { { 2, 3.6 }, { 11, 10.0 }, { 0, 0.0 }, { 0, 0.0 }, { 4, 5.2 } } },
        { "ahead, he enters at the near edge", 915, { { 4, 5.0 }, { 0, 0.0 }, { 0, 0.0 }, { 0, 0.0 }, { 4, 5.2 } } },
    }
    for _, row in ipairs(rows) do
        it(row[1], function()
            for i, col in ipairs(columns) do
                local ticks, slow = Zone.Deliver(row[2], 0, col[2], R, 1.5, { move = col[3] })
                assert_eq(ticks, row[3][i][1], col[1] .. ", ticks")
                assert_near(slow, row[3][i][2], 0.05, col[1] .. ", seconds slowed")
            end
        end)
    end
end)

-- The brute force for the walk: a plain clock that steps dt from 0 to the
-- zone's last tick and asks "inside?" at every step. No events, no early
-- way out. Arming and every change of mind sit on the step grid. A hero's
-- own tick clock starts where he steps in, which is not on the grid, so the
-- step that finds him in (or out) is halved down to the moment he crossed
-- the rim: a straight line, since he keeps one speed within a step.
--
-- Its slow changes speed only at a step, where the walk changes it at the
-- very moment, so his path drifts from the walk's by a fraction of a unit.
-- A tick that falls within a few steps of his stepping out can land on the
-- other side of it in the two, and nothing else can differ. `edge` reports
-- how near the closest tick came to such a moment.
local function clock_walk(cx, cy, h, move, R, arm, live, dt)
    local sh = Zone.SHAPES[move]
    local at = math.huge
    if sh[4] == true then at = Zone.TURN_AT elseif sh[4] == false then at = (h.state == "held") and h.hold or arm end
    local hx, hy
    local v = math.sqrt((h.vx or 0) ^ 2 + (h.vy or 0) ^ 2)
    if v > 1e-6 then hx, hy = h.vx / v, h.vy / v else hx, hy = h.away.x, h.away.y end
    local c, s = math.cos(sh[3]), math.sin(sh[3])
    local ax, ay = hx * c - hy * s, hx * s + hy * c
    local x, y = h.x, h.y
    local t_end = arm + R.duration
    local t_out = t_end + (R.tail or Zone.RULES.tail)
    local tick = R.tick or Zone.RULES.tick
    local first = R.first_tick or Zone.RULES.first_tick
    local keep = R.keep
    if keep == nil then keep = R.linger end
    local n = math.floor(t_out / dt + 0.5)
    local ticks, slowed, edge, kept = 0, 0, math.huge, 0
    local new_until, old_until = -math.huge, -math.huge
    local stay, due, last, left = false, nil, nil, nil
    local function inzone(qx, qy) return (qx - cx) ^ 2 + (qy - cy) ^ 2 <= R.radius ^ 2 end
    -- the moment on the step from (ox, oy) at now - dt to (x, y) at now
    -- where "inside?" changes its answer
    local function crossing(now, ox, oy)
        local was = inzone(ox, oy)
        local lo, hi = 0, 1
        for _ = 1, 60 do
            local m = (lo + hi) / 2
            if inzone(ox + (x - ox) * m, oy + (y - oy) * m) == was then lo = m else hi = m end
        end
        return now - dt + dt * (lo + hi) / 2
    end
    -- Settle his ticks up to `upto` on the step that ends at `now`. Each
    -- one asks the live zones at its own moment and spot, so stacking is
    -- judged where the tick lands, not at the step. A zone's start and end
    -- go with the stretch before them, as in the walk: (from, to].
    local function settle(upto, now, ox, oy)
        while due <= upto + 1e-9 and due <= t_out + 1e-9 do
            local m = math.min(1, math.max(0, (due - (now - dt)) / dt))
            local px, py = ox + (x - ox) * m, oy + (y - oy) * m
            local in_old = false
            for _, z in ipairs(live or {}) do
                if due > z.from + 1e-9 and due <= z.to + 1e-9 then
                    local d = math.sqrt((px - z.x) ^ 2 + (py - z.y) ^ 2)
                    if d <= z.r then in_old = true end
                    edge = math.min(edge, math.abs(d - z.r) / math.max(1, h.speed))
                end
            end
            if R.stack or not in_old then ticks = ticks + 1 end
            last, due = due, due + tick
        end
    end
    local ox, oy = x, y
    for k = 0, n do
        local now = k * dt
        local armed = now >= arm - dt / 2
        local inside = armed and inzone(x, y)
        local in_old = false
        for _, z in ipairs(live or {}) do
            if now >= z.from - dt / 2 and now <= z.to + dt / 2 and (x - z.x) ^ 2 + (y - z.y) ^ 2 <= z.r ^ 2 then
                in_old = true
            end
        end
        if stay and not inside then
            local e = crossing(now, ox, oy)
            settle(e, now, ox, oy)
            edge = math.min(edge, math.abs(due - e), math.abs((last or -math.huge) - e))
            stay, left = false, e
        end
        if inside and not stay then
            local from = now
            if now > arm + dt / 2 then from = crossing(now, ox, oy) end
            if last then edge = math.min(edge, math.abs(from - left - keep)) end
            if last and from - left <= keep + 1e-9 then
                due = last + math.ceil((from - last) / tick - 1e-9) * tick
                kept = kept + 1
            else
                due = from + first
            end
            stay = true
        end
        if stay then settle(now, now, ox, oy) end
        if k == n then
            if stay then edge = math.min(edge, math.abs(due - t_out), math.abs((last or -math.huge) - t_out)) end
            break
        end
        if inside then new_until = now + R.linger end
        if in_old then old_until = now + R.linger end
        local by_new, by_old = now < new_until, now < old_until
        if by_new and not by_old and now < t_end - dt / 2 then slowed = slowed + dt end
        ox, oy = x, y
        local after = now >= at - dt / 2
        local walks, dx, dy = sh[1], hx, hy
        if after then walks, dx, dy = sh[2], ax, ay end
        if walks then
            local sp = h.speed * ((by_new or by_old) and (1 - R.slow / 100) or 1)
            x, y = x + dx * sp * dt, y + dy * sp * dt
        end
    end
    return ticks, slowed, edge, kept
end

describe("Sniper/zone - the lobby's ticks, reproduced", function()
    -- The 16 Dec 2026 Hero Demo run (lobby/2026-12-16-hotfix-run,
    -- zone_hits.csv): level 3 Shrapnel, armed 1.2 s after the cast. Ticks
    -- landed a frame or two after these times; the walk counts them.
    local arm = 1.2

    it("on the spot from arming: 11 ticks, at arming and every second to arming + 10", function()
        -- Slark, within 34 units of the center: 1.267 s, 2.267 s ... 11.267 s
        -- after the cast
        local h = { x = 0, y = 0, speed = 300, state = "standing", away = { x = 1, y = 0 } }
        assert_eq(Zone.Deliver(0, 0, h, rules(), arm, { move = "still" }), 11)
    end)

    it("a hero who comes into a live zone late is hit at once, and the zone ticks past its 10 s", function()
        -- Slark died in a zone and was back on the same spot 8.17 s after it
        -- armed. His slow landed again and he took ticks at 8.17, 9.17 and
        -- 10.17 s: the last one 0.17 s past arming + 10. The walk has no
        -- deaths, so a runner who steps in at that moment stands in for him;
        -- that a walk-in is hit as he crosses the rim is the walk's reading.
        local h = { x = -(450 + 350 * (arm + 8.167)), y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
        assert_eq(Zone.Deliver(0, 0, h, rules(), arm, { move = "on" }), 3, "with the measured tail")
        assert_eq(Zone.Deliver(0, 0, h, rules({ tail = 0 }), arm, { move = "on" }), 2, "the zone ending at 10 s would lose one")
    end)

    it("a hero back in the zone long after he left starts a new beat with a tick", function()
        -- Lion took ticks at arming and 1 s later, died in the zone, and was
        -- back on the spot 4.03 s later: a tick in the frame his slow landed
        -- again, off the zone's beat. The walk has no deaths; the nearest it
        -- has is a runner who steps out and comes back long after, past any
        -- `keep`. Here: a runner inside at arming steps out at 1.31 s,
        -- turns back at 4 s and steps in again at 6.29 s, then out at
        -- 9.51 s. His own clock: 1.2, then 6.29, 7.29, 8.29, 9.29: 5 ticks.
        -- A clock kept by the zone gives 1.2, 7.2, 8.2, 9.2: 4.
        Zone.TURN_AT = 4.0
        local h = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
        local a = Zone.Deliver(0, 0, h, rules(), arm, { move = "back" })
        local b = Zone.Deliver(0, 0, h, rules({ keep = 0 }), arm, { move = "back" })
        assert_eq(a, 5, "5 s away: a new clock whatever keep says")
        assert_eq(b, 5, "keep 0")
    end)

    it("back within `keep` of stepping out, his old beat goes on (not measured yet)", function()
        -- The same runner turning back at 1.6 s steps in again at 1.89 s,
        -- 0.59 s after leaving. With his old clock (keep = linger, 2 s) the
        -- next tick waits for 2.2 s: 1.2, 2.2, 3.2, 4.2, and he is out at
        -- 5.11 s. Ticking on entry (keep 0): 1.2, 1.89, 2.89, 3.89, 4.89.
        Zone.TURN_AT = 1.6
        local h = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
        local a = Zone.Deliver(0, 0, h, rules(), arm, { move = "back" })
        local b = Zone.Deliver(0, 0, h, rules({ keep = 0 }), arm, { move = "back" })
        assert_eq(a, 4, "keep = linger")
        assert_eq(b, 5, "keep 0")
    end)
end)

describe("Sniper/zone - the walk is exact", function()
    it("matches a 2 ms clock on 70 random zones, every way of moving", function()
        -- Half the heroes start far out, so some step in late in the zone's
        -- life, and the change of mind moves past arming, so some step out
        -- and back in: the two places the clock rules (tail, keep) show.
        local r = rng(31)
        local runs, worst, coin = 0, 0, 0
        for _ = 1, 70 do
            local R = rules({ radius = ({ 400, 425, 450, 475 })[math.floor(r(1, 5))] })
            if r() < 0.3 then R.tick = 0.5 end
            if r() < 0.2 then R.first_tick = 0.25 end
            if r() < 0.3 then R.stack = true end
            if r() < 0.3 then R.keep = 0 end
            if r() < 0.3 then R.tail = 0 end
            Zone.TURN_AT = snap_to(r(0.5, 6), 0.01)
            local h = random_hero(r, (r() < 0.5) and 400 or 1400)
            local live
            if r() < 0.4 then
                live = {}
                for _ = 1, math.floor(r(1, 3)) do
                    local from = snap_to(r(-3, 2), 0.01)
                    live[#live + 1] = { x = r(-500, 500), y = r(-500, 500), r = 450, from = from,
                                        to = from + snap_to(r(2, 9), 0.01) }
                end
            end
            local arm = snap_to(r(1.2, 2.0), 0.01)
            local cx, cy = r(-700, 700), r(-700, 700)
            for _, m in ipairs(Zone.MOVES[h.state]) do
                local a, b = Zone.Deliver(cx, cy, h, R, arm, { move = m[1], live = live })
                local a2, b2, edge = clock_walk(cx, cy, h, m[1], R, arm, live, 0.002)
                runs = runs + 1
                if a ~= a2 then
                    -- only a tick within a few steps of his stepping out may differ
                    assert_true(math.abs(a - a2) == 1 and edge < 0.01, string.format(
                        "ticks, %s %s: walk %d, clock %d, nearest tick %.4f s from a crossing",
                        h.state, m[1], a, a2, edge))
                    coin = coin + 1
                end
                worst = math.max(worst, math.abs(b - b2))
            end
        end
        print(string.format("        %d runs, %d ticks on a knife edge, slow off by %.4f s at worst", runs, coin, worst))
        assert_true(runs > 250, "too few runs")
        assert_true(coin <= 3, coin .. " knife edges is more than drift explains")
        assert_true(worst <= 0.01, string.format("seconds slowed off by %.4f", worst))
    end)

    it("matches the clock when he steps out and back in, whatever keep says", function()
        -- Runners cross the zone they are in when it arms, step out, and
        -- turn up to 2.5 s later, so they come back after short and long
        -- absences.
        local r = rng(57)
        local runs, kept, coin = 0, 0, 0
        for _ = 1, 120 do
            local R = rules()
            local kv = math.floor(r(1, 5))
            R.keep = (kv == 1 and 0) or (kv == 2 and 0.7) or (kv == 3 and 3) or nil
            if r() < 0.3 then R.tick = 0.5 end
            local arm = snap_to(r(1.2, 2.0), 0.01)
            local sp, a = r(250, 450), r(0, 2 * math.pi)
            local d = r(-350, 350)                     -- along his way from the center at arming
            local h = { x = (d - sp * arm) * math.cos(a), y = (d - sp * arm) * math.sin(a),
                        vx = sp * math.cos(a), vy = sp * math.sin(a), speed = sp, state = "moving" }
            local out = arm + (R.radius - d) / (sp * (1 - R.slow / 100))   -- about when he steps out
            Zone.TURN_AT = snap_to(out + r(0, 2.5), 0.01)
            local cx, cy = r(-60, 60), r(-60, 60)
            for _, move in ipairs({ "back", "left", "right" }) do
                local t1 = Zone.Deliver(cx, cy, h, R, arm, { move = move })
                local t2, _, edge, k = clock_walk(cx, cy, h, move, R, arm, nil, 0.002)
                runs, kept = runs + 1, kept + k
                if t1 ~= t2 then
                    assert_true(math.abs(t1 - t2) == 1 and edge < 0.01, string.format(
                        "%s: walk %d, clock %d, nearest tick %.4f s from a crossing", move, t1, t2, edge))
                    coin = coin + 1
                end
            end
        end
        print(string.format("        %d runs, %d came back on their old beat, %d knife edges", runs, kept, coin))
        assert_true(kept >= 20, "too few short absences to test keep")
        assert_true(coin <= 3, coin .. " knife edges is more than drift explains")
    end)

    it("a hero who stays inside the whole life takes every tick, blurred or not", function()
        local h = { x = 0, y = 0, speed = 300, state = "standing", away = { x = 1, y = 0 } }
        for _, blur in ipairs({ 0, 0.15, 0.4 }) do
            local ticks, slow = Zone.Deliver(0, 0, h, rules(), 1.6, { move = "still", blur = blur })
            assert_near(ticks, 11, 1e-9, "ticks with blur " .. blur)
            assert_near(slow, 10, 1e-9, "slow with blur " .. blur)
        end
    end)

    it("blur turns a count that jumps into a value that slides", function()
        -- Slide the zone along a runner's path one unit at a time. The exact
        -- count jumps by whole ticks; the blurred one moves by a sliver.
        local h = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
        local jumps, biggest = 0, 0
        local prev_e, prev_b
        for cx = 400, 1400 do
            local e = Zone.Deliver(cx, 0, h, rules(), 1.5, { move = "on" })
            local b = Zone.Deliver(cx, 0, h, rules(), 1.5, { move = "on", blur = 0.15 })
            if prev_e and e ~= prev_e then jumps = jumps + 1 end
            if prev_b then biggest = math.max(biggest, math.abs(b - prev_b)) end
            prev_e, prev_b = e, b
        end
        assert_true(jumps >= 2, "the exact count should jump along the path")
        assert_true(biggest < 0.05, string.format("blurred value moved %.3f in one unit", biggest))
    end)

    it("blur slides as a late entrant's beat crosses the zone's end", function()
        -- A runner walks into a wide zone late and is still in it when the
        -- zone ends. Each unit the zone slides moves his beats by 1/350 s,
        -- and over 350 units his last beat crosses the zone's last moment
        -- (arming + 10.2 s). The exact count drops by one there. Blurred, a
        -- beat just past the end counts by its share like one just before
        -- it, so the value slides across instead of dropping half a tick.
        local h = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "moving" }
        local R = rules({ radius = 2000, tail = 0.2 })
        local jumps, biggest = 0, 0
        local prev_e, prev_b
        for cx = 4870, 5220 do
            local e = Zone.Deliver(cx, 0, h, R, 1.5, { move = "on" })
            local b = Zone.Deliver(cx, 0, h, R, 1.5, { move = "on", blur = 0.15 })
            if prev_e and e ~= prev_e then jumps = jumps + 1 end
            if prev_b then biggest = math.max(biggest, math.abs(b - prev_b)) end
            prev_e, prev_b = e, b
        end
        assert_eq(jumps, 1, "the exact count should drop once, from 4 to 3")
        assert_true(biggest < 0.02, string.format("blurred value moved %.3f in one unit", biggest))
    end)

    it("a live zone blocks the new one's ticks until stacking is measured", function()
        -- He stands in a zone that lives until 6 s from now. The new zone on
        -- him arms at 1.5 s and ticks at 1.5, 2.5 ... 11.5: the five before
        -- 6 s land while he stands in the old one. The new zone's own slow
        -- starts to count once the old one's slow has worn off, at 8 s.
        local h = { x = 0, y = 0, speed = 300, state = "standing", away = { x = 1, y = 0 } }
        local live = { { x = 0, y = 0, r = 450, from = -2, to = 6 } }
        local ticks, slow = Zone.Deliver(0, 0, h, rules(), 1.5, { move = "still", live = live })
        assert_eq(ticks, 6, "ticks without stacking")
        assert_near(slow, 3.5, 1e-9, "slow the new zone adds")
        ticks = Zone.Deliver(0, 0, h, rules({ stack = true }), 1.5, { move = "still", live = live })
        assert_eq(ticks, 11, "ticks with stacking")
    end)
end)

describe("Sniper/zone - velocity over a time window", function()
    -- A hero walking (300, -120) for one second, read by a script called
    -- `rate` times a second. `step` hands out positions in 30 Hz steps, the
    -- way a 30 Hz server would; `noise` adds up to that many units.
    local function walk(rate, o)
        local track, t = {}, o.phase or 0
        while t <= 1 + 1e-9 do
            local ts = o.step and math.floor(t * 30 + 1e-9) / 30 or t
            local nx, ny = 0, 0
            if o.noise then nx, ny = o.r(-o.noise, o.noise), o.r(-o.noise, o.noise) end
            Zone.Track(track, t, 100 + 300 * ts + nx, 200 - 120 * ts + ny)
            t = t + 1 / rate
        end
        return track, t - 1 / rate
    end
    -- v6's reading: the first and the last of its five samples
    local function v6_reading(track)
        local a, b = track[#track - 4], track[#track]
        return (b.x - a.x) / (b.t - a.t)
    end

    it("the same walk reads the same from 15 to 144 calls a second", function()
        for _, rate in ipairs({ 15, 20, 30, 45, 60, 90, 120, 144 }) do
            for _, step in ipairs({ false, true }) do
                for k = 0, 4 do
                    local track, now = walk(rate, { step = step, phase = k * 0.0037 })
                    local vx, vy = Zone.Velocity(track, now)
                    local how = string.format("%d calls a second%s", rate, step and ", 30 Hz steps" or "")
                    assert_near(vx, 300, 10, how .. ", vx")
                    assert_near(vy, -120, 10, how .. ", vy")
                end
            end
        end
    end)

    it("v6's five samples swing as the call rate climbs; the window holds", function()
        -- At 144 calls a second five samples span 28 ms, less than one 30 Hz
        -- step, so the reading is either nothing or double. Noise of 4 units
        -- does the same at any high rate. The window keeps 0.3 s whatever
        -- the rate.
        local worst_step = 0
        for k = 0, 9 do
            local track = walk(144, { step = true, phase = k * 0.0037 })
            worst_step = math.max(worst_step, math.abs(v6_reading(track) - 300))
        end
        assert_true(worst_step >= 150, string.format("v6 at 144 calls, 30 Hz steps: off by %.0f", worst_step))
        local r = rng(41)
        for _, rate in ipairs({ 60, 120, 144 }) do
            local worst_v6, worst_new = 0, 0
            for _ = 1, 20 do
                local track, now = walk(rate, { noise = 4, r = r })
                worst_v6 = math.max(worst_v6, math.abs(v6_reading(track) - 300))
                worst_new = math.max(worst_new, math.abs(Zone.Velocity(track, now) - 300))
            end
            assert_true(worst_v6 >= 75, string.format("v6 at %d calls with noise: off by only %.0f", rate, worst_v6))
            assert_true(worst_new <= 25, string.format("the window at %d calls with noise: off by %.0f", rate, worst_new))
        end
    end)

    it("a silence longer than the gap restarts the track", function()
        local track = {}
        for i = 0, 10 do Zone.Track(track, i / 30, i * 10, 0) end
        Zone.Track(track, 10 / 30 + 0.4, 200, 0)
        assert_eq(#track, 1, "samples kept")
        assert_eq(Zone.Velocity(track, 10 / 30 + 0.4), nil, "no reading from one sample")
    end)

    it("a jump no walk can make restarts the track (Blink, a teleport)", function()
        local track = {}
        for i = 0, 10 do Zone.Track(track, i / 30, i * 10, 0) end
        Zone.Track(track, 11 / 30, 1200, 0)
        assert_eq(#track, 1, "samples kept")
    end)

    it("under 60 units a second he stands", function()
        local track = {}
        for i = 0, 15 do Zone.Track(track, i / 30, i * 40 / 30, 0) end
        local vx, vy = Zone.Velocity(track, 15 / 30)
        assert_eq(vx, 0, "vx"); assert_eq(vy, 0, "vy")
    end)

    it("too short or too old: no reading", function()
        local track = {}
        Zone.Track(track, 0, 0, 0); Zone.Track(track, 0.05, 15, 0)
        assert_eq(Zone.Velocity(track, 0.05), nil, "50 ms of samples")
        for i = 2, 10 do Zone.Track(track, i * 0.05, i * 15, 0) end
        assert_true(Zone.Velocity(track, 0.5) ~= nil, "a good track reads")
        assert_eq(Zone.Velocity(track, 0.5 + 0.3), nil, "a track 0.3 s old")
    end)

    it("the track keeps only the window", function()
        local track = {}
        for i = 0, 120 do Zone.Track(track, i / 60, i, 0) end
        assert_true(track[1].t >= 2 - Zone.TRACK.window - 1e-9, "an old sample was kept")
    end)
end)

describe("Sniper/zone - the planner, by purpose", function()
    local me = { x = -600, y = 0 }

    it("chase: ahead of a runner, so he crosses the zone, and above today's rule", function()
        local h = { x = 0, y = 0, vx = 350, vy = 0, speed = 350, state = "fleeing" }
        local q = { purpose = "chase", me = me, range = 1800, arm = 1.7, rules = rules(), targets = { h } }
        local plan = Zone.Plan(q)
        assert_true(plan.x > 350 * 1.7, "the zone should sit past where he is at arming")
        local ticks = Zone.Deliver(plan.x, plan.y, h, rules(), 1.7, { move = "on" })
        assert_true(ticks >= 3, "if he keeps running he should take three ticks or more")
        assert_true(plan.value > Zone.Score(q, 350 * 1.5, 0), "today's rule should not beat the plan")
    end)

    it("hold: on a hero held past arming, leaning toward his way out", function()
        local h = { x = 100, y = 50, speed = 320, state = "held", hold = 2.5, away = { x = 0, y = 1 } }
        local q = { purpose = "hold", me = me, range = 1800, arm = 1.7, rules = rules(), targets = { h } }
        local plan = Zone.Plan(q)
        assert_true((plan.x - h.x) ^ 2 + (plan.y - h.y) ^ 2 <= (450 - 100) ^ 2, "he should be well inside at arming")
        assert_true(plan.y > h.y, "the zone should lean the way he will walk out")
        assert_true(plan.per[1].ticks >= 3, "he should take at least three ticks")
    end)

    it("finish: ticks past the ones he needs are worth nothing", function()
        local h = { x = 0, y = 0, speed = 300, state = "standing", away = { x = 1, y = 0 }, need = 2 }
        Zone.MOVES.pinned = { { "still", 1 } }
        h.state = "pinned"
        local q = { purpose = "finish", me = me, range = 1800, arm = 1.7, rules = rules(), targets = { h } }
        local value = Zone.Score(q, 0, 0)
        Zone.MOVES.pinned = nil
        -- two ticks, and a tenth of the 10 s he is slowed
        assert_near(value, 2 + 0.1 * 10, 1e-9, "finish value")
    end)

    it("fight: covers the three who stand together, not the one far away", function()
        local hs = {
            { x = 0, y = 0, speed = 300, state = "standing", away = { x = 1, y = 0 } },
            { x = 250, y = 100, speed = 300, state = "standing", away = { x = 0, y = 1 } },
            { x = 100, y = -220, speed = 300, state = "standing", away = { x = 0, y = -1 } },
            { x = 1400, y = 900, speed = 300, state = "standing", away = { x = 1, y = 0 } },
        }
        local q = { purpose = "fight", me = me, range = 1800, arm = 1.7, rules = rules(), targets = hs }
        local plan = Zone.Plan(q)
        for i = 1, 3 do
            assert_true((plan.x - hs[i].x) ^ 2 + (plan.y - hs[i].y) ^ 2 <= 450 ^ 2, "hero " .. i .. " is outside")
        end
        assert_near(plan.per[4].ticks, 0, 1e-9, "the far hero")
    end)

    it("a hero out of range gets a zone at the edge of the range", function()
        local h = { x = 1500, y = 0, vx = 300, vy = 0, speed = 300, state = "fleeing" }
        local q = { purpose = "chase", me = me, range = 1800, arm = 1.7, rules = rules(), targets = { h } }
        local plan = Zone.Plan(q)
        local d = math.sqrt((plan.x - me.x) ^ 2 + (plan.y - me.y) ^ 2)
        assert_true(d <= 1800 + 1e-6, string.format("cast at %.1f, past the range", d))
    end)

    it("nothing to plan: no answer", function()
        assert_eq(Zone.Plan({ purpose = "chase", me = me, arm = 1.7, rules = rules(), targets = {} }), nil)
        assert_eq(Zone.Plan({ purpose = "chase", me = me, arm = 1.7, targets = { { x = 0, y = 0 } } }), nil)
        assert_eq(Zone.Plan({ purpose = "nonsense", me = me, arm = 1.7, rules = rules(), targets = { { x = 0, y = 0 } } }), nil)
    end)

    it("the same question gets the same spot", function()
        local r = rng(51)
        for _ = 1, 10 do
            local q = random_question(r)
            local a, b = Zone.Plan(q), Zone.Plan(q)
            assert_eq(a.x, b.x, "x"); assert_eq(a.y, b.y, "y"); assert_eq(a.value, b.value, "value")
        end
    end)
end)

describe("Sniper/zone - the planner against brute force", function()
    -- The grid search scores every spot 75 units apart over the whole cast
    -- range, about 1,800 of them per question. The planner scores a few
    -- hundred. On a smooth hill the climb ends past the grid's best, so a
    -- ratio over 1 is common; the hills it misses are narrow ridges, and
    -- the bounds say how often and by how much.
    it("lands at or near the grid's best on 60 random questions", function()
        local r = rng(61)
        local ratios = {}
        for _ = 1, 60 do
            local q = random_question(r)
            local plan = Zone.Plan(q)
            local best = 0
            for gx = q.me.x - 1800, q.me.x + 1800, 75 do
                for gy = q.me.y - 1800, q.me.y + 1800, 75 do
                    if (gx - q.me.x) ^ 2 + (gy - q.me.y) ^ 2 <= 1800 ^ 2 then
                        best = math.max(best, Zone.Score(q, gx, gy))
                    end
                end
            end
            ratios[#ratios + 1] = (best > 0) and plan.value / best or 1
        end
        table.sort(ratios)
        local below = 0
        for _, v in ipairs(ratios) do if v < 0.95 then below = below + 1 end end
        print(string.format("        worst %.3f, median %.3f, %d of %d under 0.95", ratios[1], ratios[30], below, #ratios))
        assert_true(ratios[1] >= 0.85, "worst case")
        assert_true(ratios[30] >= 0.995, "median")
        assert_true(below <= 3, "too many under 0.95")
    end)

    it("never below today's rule, judged by its own beliefs", function()
        -- The rebuild decision asks that the planner be compared with
        -- today's rule in simulation before it ships. This is that
        -- comparison, with the planner's own weights on how heroes move, so
        -- it proves the search, not the weights. Field tests 3 and 4 judge
        -- the weights.
        local r = rng(71)
        local sum_plan, sum_today = 0, 0
        for _ = 1, 80 do
            local q = random_question(r)
            if q.purpose ~= "fight" then
                local h = q.targets[1]
                local lx, ly = h.x + (h.vx or 0) * 1.5, h.y + (h.vy or 0) * 1.5
                local dx, dy = lx - q.me.x, ly - q.me.y
                local d = math.sqrt(dx * dx + dy * dy)
                if d > q.range then lx, ly = q.me.x + dx / d * q.range, q.me.y + dy / d * q.range end
                local today = Zone.Score(q, lx, ly)
                local plan = Zone.Plan(q)
                assert_true(plan.value >= today - 1e-9, "the plan fell below today's rule")
                sum_plan, sum_today = sum_plan + plan.value, sum_today + today
            end
        end
        print(string.format("        planner %.2f against today's %.2f on average (x%.2f)",
            sum_plan / 60, sum_today / 60, sum_plan / sum_today))
    end)
end)

describe("Sniper/zone - live zones and charges", function()
    it("the ledger hands out live zones in times from now and forgets ended ones", function()
        local ledger = {}
        Zone.Remember(ledger, 0, 0, 450, 100.0, 110.0)
        Zone.Remember(ledger, 500, 0, 450, 104.0, 114.0)
        local live = Zone.Live(ledger, 103.0)
        assert_eq(#live, 2, "both live")
        local found
        for _, z in ipairs(live) do if z.x == 500 then found = z end end
        assert_near(found.from, 1.0, 1e-9, "arms in 1 s"); assert_near(found.to, 11.0, 1e-9, "ends in 11 s")
        live = Zone.Live(ledger, 111.0)
        assert_eq(#live, 1, "the first one ended")
        assert_eq(#ledger, 1, "and the ledger forgot it")
    end)

    it("a charge is spent only on a zone worth one", function()
        local good, poor = { value = 3.0 }, { value = 0.4 }
        assert_true(Zone.Worth(good, 2), "a good zone with charges")
        assert_false(Zone.Worth(poor, 2), "a zone under one tick")
        assert_false(Zone.Worth(good, 0), "no charges")
        assert_false(Zone.Worth(nil, 3), "no plan")
        assert_false(Zone.Worth(good, 1, { min_value = 1, keep = 1 }), "the last charge kept")
    end)
end)

------------------------------------------------------------------ report ---

print()
print(string.format("%d passed, %d failed", pass, fail))
if fail > 0 then
    print()
    for i = 1, #fails do
        print("FAIL: " .. fails[i].name)
        print("  " .. tostring(fails[i].err))
    end
    os.exit(1)
end
os.exit(0)
