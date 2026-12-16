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
local function it(name, fn)
    local ok, err = pcall(fn)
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

    function REF.bounds(s, facts)
        local lo, hi = math.huge, -math.huge
        for _, f in ipairs(REF.readings(facts, false)) do
            REF.outcomes(s, f, function(_, crit, hs, procs)
                for k = 0, 20 do
                    local roll = s.base_min + (s.base_max - s.base_min) * k / 20
                    local v = REF.removed(s, f, roll, crit, hs, procs)
                    if v < lo then lo = v end
                    if v > hi then hi = v end
                end
            end)
        end
        return lo, hi
    end

    function REF.odds(s, facts, hp)
        local best_mean, best_chance = math.huge, math.huge
        local N = 400
        for _, f in ipairs(REF.readings(facts, true)) do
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
