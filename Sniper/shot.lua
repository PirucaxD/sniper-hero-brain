---@meta
---Sniper/shot.lua - what one Assassinate does to one target, as plain math.
---
---Every R decision in a Sniper brain asks the same question: if the shot goes
---now, is he dead when it lands? This module answers it in one place, so the
---target scorer, every gate, the status panel and the log all read the same
---numbers. v6 wrote that comparison out five times, each time as
---`effective HP + 100 <= R damage`, and the reasons that fell short are the
---reasons this file exists:
---
---  * The attack inside the shot was fed average rolls, average crits and
---    average procs. A yes or no test fed averages is right on average and
---    wrong on the shot you are looking at.
---  * The attack, which is physical, was scaled by a factor built from magic
---    resistance, so a magic barrier was spread over the whole shot.
---  * A flat 100 HP buffer stood in for all of the above. It refused sure kills
---    at long range and still fired into barriers.
---
---Here the shot is a short, ordered list of hits. Each hit meets its own
---defence, and the answer is a range: the least the shot can remove, the
---most, and on request the mean and the chance to kill.
---
---It makes no engine calls. The brain reads the game into a plain table (the
---snapshot, described below) and this module turns it into numbers. That is
---what lets it run, and be tested, without the game.
---
---HOW THE SHOT IS BUILT
---  Two hits on the same target (7.42a data and patch notes, derived, not yet
---  measured in a game):
---    1. A magical hit: R's damage value, plus 150 with the level 25 talent,
---       times spell amplification.
---    2. An instant attack: Sniper's attack damage, raised by Keen Scope for
---       distance. It can crit and proc Headshot and on-hit items. Since 7.42
---       it carries +20/35/50% Item Potency, which raises the chance of the
---       item procs that scale with potency (chain lightning, pierce).
---  On-hit extras (chain lightning, pierce, Headshot's bonus) follow the
---  attack. Every hit then meets his defences in this order: magic
---  resistance or armour by damage type (pure damage skips both), a flat block
---  such as an Infused Raindrop, and last his barriers. Barriers and block
---  charges are spent hit by hit, so the order of the hits can matter.
---
---  His health is taken at impact, not now: current health, plus regeneration
---  over the rest of the aim and the flight of the bullet, plus any heal the
---  caller knows is coming, capped at his maximum. Nothing is subtracted for
---  damage other people may deal meanwhile, and no auto attacks are counted:
---  the brain does not choose who Sniper attacks, so it cannot plan on them.
---
---RULES NOBODY HAS MEASURED YET: THE `facts` ARGUMENT
---  Each one is a parameter. Leave it nil while it is unmeasured: `least` then
---  takes the reading that removes the least, `most` the reading that removes
---  the most, so an unknown widens the range instead of being guessed. Set it
---  once a lobby measurement settles it, and the range closes.
---
---  ks_scope          What Keen Scope multiplies.
---                      "base"      Sniper's base damage only
---                      "attack"    the attack damage, base plus bonus
---                      "physical"  the attack damage and Headshot's bonus
---  ks_steps          true: Keen Scope grows once per full 100 units.
---                    false: it grows smoothly with distance.
---  talent_in_value   true: the R damage value the game reports already holds
---                    the +150 talent. Shot.TalentInValue can settle this at
---                    run time when the generated ability data is current.
---  hit_order         "magic_first" or "attack_first".
---  barrier_rule      "typed_first": a barrier of the hit's own damage type
---                    absorbs before an all-damage barrier. "all_first": the
---                    all-damage barrier goes first.
---  attack_crits      true: the instant attack can crit (Daedalus, Crystalys).
---  attack_headshots  true: the instant attack can proc Headshot.
---
---  More damage never removes less health for the first five, so each has a
---  fixed least and most reading. hit_order and barrier_rule are different:
---  which way hurts more depends on his barriers, so an unknown one is tried
---  both ways. With no barrier and no block on him they cannot change the
---  total, and the module does not try them twice.
---
---  Two facts on the lobby list do not belong here. What a kill gives back
---  (a refresh, or 0/5/10 s off the cooldown) changes whether a doubtful shot
---  is worth taking, which is the hold rule, not the damage. Shrapnel's tick
---  timing belongs to Sniper/zone.lua.
---
---OTHER ASSUMPTIONS, NOT PARAMETERS (each is a place to look if a measured
---shot falls outside the range)
---  [GUESS]   The base roll is uniform between its min and max.
---  [GUESS]   Spell amplification raises the magical hit only.
---  [GUESS]   A crit multiplies the attack damage (with Keen Scope), not
---            Headshot's bonus and not the magical extras. With two crit
---            items each rolls on its own and the bigger multiplier wins.
---  Derived   Item Potency multiplies a proc's chance: 25% chain lightning at
---            +50% potency is 37.5% (the 7.42 notes give the same rule for
---            amounts: Desolator's -6 armour at 120% potency is -7.2).
---  [GUESS]   A flat block compares its threshold with the hit after
---            resistance, and one hit uses at most one block.
---  Liquipedia The instant attack has True Strike, so it never misses.
---
---  SNAPSHOT (plain numbers; the brain fills it from the game every time)
---    r_value     R's damage value for its current level, as the game reports
---                it (Ability.GetLevelSpecialValueFor(R, "damage"))
---    r_talent    the talent's bonus when it is learned (150), else 0
---    amp         spell amplification, percent (12 means +12%)
---    potency     R's bonus Item Potency, percent (bonus_potency, 20/35/50)
---    base_min, base_max
---                Sniper's base attack damage roll, without bonus damage
---    bonus       bonus attack damage from items and buffs
---    ks_pct      Keen Scope's percent per 100 units at Sniper's level, as the
---                game reports it (sniper_keen_scope, bonus_damage_for_range)
---    distance    Sniper to the target, at impact
---    aim_left    seconds until the bullet leaves the barrel: the whole aim
---                (2 s, 0.5 s with Aghanim's Scepter) before the cast, less
---                once it is running
---    speed       bullet speed (projectile_speed, 2500 in the 7.42a data)
---    crits       list of { chance = 30, mult = 225 } (percent; this one is
---                Daedalus, Crystalys is { chance = 30, mult = 160 })
---    headshot    { chance = 40, damage = 110 }: damage with its talent, and
---                chance 100 while Take Aim is active
---    procs       list of on-hit extras:
---                { chance = 25, damage = 180, kind = "magical", potency = true }
---                kind is "magical", "physical" or "pure"; potency = true when
---                Item Potency scales its chance. Instead of `damage`, a
---                `fraction` of the attack damage (Revenant's Brooch: 0.5).
---    target      { hp, hp_max, regen, heal, magic_mult, armor_mult,
---                  barriers = { magical = 0, physical = 0, all = 0 },
---                  blocks = { { kind = "magical", amount = 120, min = 75,
---                               charges = 2 } } }
---                magic_mult and armor_mult are the damage multipliers
---                (1 - resistance). Fold any incoming damage change into them.
---                A hero the attack cannot hit (ethereal) has armor_mult 0.
---
---  Shot.Assassinate(snapshot, facts, opts) -> result
---    opts.margin  HP the least must clear his health by to count as sure
---                 (default 0). A margin measured from the brain's outcome
---                 log is meant to replace v6's 100 HP guess.
---    opts.full    also compute mean, chance and the hits of both ends.
---                 The bounds cost a handful of evaluations; full costs a few
---                 hundred, so a gate asks for bounds and the log asks for full.
---  result
---    hp_impact, fly    his health when the shot lands, the bullet's flight
---    least, most       health removed, over every roll, proc and reading
---    gap               least - hp_impact (negative: the worst case falls short)
---    sure              gap >= margin
---    mean, chance      (full) over the rolls and procs, on the cautious
---                      reading of the unmeasured facts
---    hits_least, hits_most  (full) each hit as { name, kind, raw, removed }

local Shot = {}
do
    local floor, min, max = math.floor, math.min, math.max

    -- The values each fact can take, the one that removes the least first.
    local READINGS = {
        ks_scope         = { "base", "attack", "physical" },
        ks_steps         = { true, false },
        talent_in_value  = { true, false },
        attack_crits     = { false, true },
        attack_headshots = { false, true },
        hit_order        = { "magic_first", "attack_first" },
        barrier_rule     = { "typed_first", "all_first" },
    }
    Shot.READINGS = READINGS
    local MONOTONE = { "ks_scope", "ks_steps", "talent_in_value", "attack_crits", "attack_headshots" }
    local TWO_WAY = { "hit_order", "barrier_rule" }

    local DEFAULT_SPEED = 2500   -- projectile_speed in the 7.42a data, if the caller has none

    -------------------------------------------------------------- defences ---

    -- One hit through his defences. Pools (barrier health) and charges (block
    -- charges) are the caller's scratch copies and are spent here.
    local function land(dmg, kind, tgt, pools, charges, rule)
        if kind == "magical" then
            dmg = dmg * (tgt.magic_mult or 1)
        elseif kind == "physical" then
            dmg = dmg * (tgt.armor_mult or 1)
        end
        local blocks = tgt.blocks
        if blocks then
            for i = 1, #blocks do
                local b = blocks[i]
                if b.kind == kind and charges[i] > 0 and dmg >= (b.min or 0) then
                    dmg = max(0, dmg - (b.amount or 0))
                    charges[i] = charges[i] - 1
                    break
                end
            end
        end
        -- Barriers last. Pure damage has no barrier of its own type.
        local own = (kind == "magical" or kind == "physical") and kind or nil
        local first, second = own, "all"
        if rule == "all_first" then first, second = "all", own end
        if first and dmg > 0 then
            local a = min(pools[first], dmg)
            pools[first] = pools[first] - a
            dmg = dmg - a
        end
        if second and dmg > 0 then
            local a = min(pools[second], dmg)
            pools[second] = pools[second] - a
            dmg = dmg - a
        end
        return dmg
    end

    -- Does anything on him make the order of the hits matter?
    local function order_matters(tgt)
        local b = tgt.barriers
        if b and ((b.magical or 0) > 0 or (b.physical or 0) > 0 or (b.all or 0) > 0) then return true end
        local blocks = tgt.blocks
        if blocks then
            for i = 1, #blocks do
                if (blocks[i].charges or 0) > 0 and (blocks[i].amount or 0) > 0 then return true end
            end
        end
        return false
    end

    ------------------------------------------------------------- the shot ---

    -- Chance in [0, 1] that one on-hit extra procs on R's attack.
    local function proc_p(s, p)
        local c = (p.chance or 0) / 100
        if p.potency then c = c * (1 + (s.potency or 0) / 100) end
        return min(1, max(0, c))
    end

    -- Keen Scope as a fraction (0.54 means +54%).
    local function keen(s, f)
        local steps = (s.distance or 0) / 100
        if f.ks_steps then steps = floor(steps) end
        return (s.ks_pct or 0) / 100 * steps
    end

    -- Write hit number n into `out`, reusing the table already there. The
    -- shot is rebuilt hundreds of times for one full answer, so the scratch
    -- lists are kept instead of allocated per call.
    local function put(out, n, name, kind, raw)
        local h = out[n]
        if not h then h = {}; out[n] = h end
        h.name, h.kind, h.raw, h.removed = name, kind, raw, nil
        return n
    end

    -- The hits of one shot for one reading `f` of the facts and one outcome
    -- `o` of the dice, written into `out` in landing order. o.roll is the base
    -- roll, o.crit the crit multiplier (1 for none), o.headshot true when it
    -- procs, o.procs[i] true when procs[i] procs. Each hit is
    -- { name, kind, raw }, raw being the damage before his defences.
    local function build(s, f, o, out)
        local ks = keen(s, f)
        local bonus = s.bonus or 0
        local attack
        if f.ks_scope == "base" then
            attack = o.roll * (1 + ks) + bonus
        else
            attack = (o.roll + bonus) * (1 + ks)
        end
        attack = attack * o.crit
        local physical = attack
        if o.headshot then
            local hs = s.headshot.damage or 0
            if f.ks_scope == "physical" then hs = hs * (1 + ks) end
            physical = physical + hs
        end
        local talent = f.talent_in_value and 0 or (s.r_talent or 0)
        local magical = ((s.r_value or 0) + talent) * (1 + (s.amp or 0) / 100)

        local n = 0
        if f.hit_order ~= "attack_first" then n = put(out, n + 1, "assassinate", "magical", magical) end
        n = put(out, n + 1, "attack", "physical", physical)
        local procs = s.procs
        if procs then
            for i = 1, #procs do
                if o.procs[i] then
                    local p = procs[i]
                    n = put(out, n + 1, p.name or "proc", p.kind or "magical",
                            p.damage or ((p.fraction or 0) * attack))
                end
            end
        end
        if f.hit_order == "attack_first" then n = put(out, n + 1, "assassinate", "magical", magical) end
        for i = #out, n + 1, -1 do out[i] = nil end
        return out
    end

    -- Health removed by one shot: build its hits, land each in order.
    local function removed(s, f, o, hits, pools, charges)
        build(s, f, o, hits)
        local tgt = s.target
        local b = tgt.barriers
        pools.magical = b and b.magical or 0
        pools.physical = b and b.physical or 0
        pools.all = b and b.all or 0
        local blocks = tgt.blocks
        if blocks then
            for i = 1, #blocks do charges[i] = blocks[i].charges or 0 end
        end
        local total = 0
        for i = 1, #hits do
            local h = hits[i]
            h.removed = land(h.raw, h.kind, tgt, pools, charges, f.barrier_rule)
            total = total + h.removed
        end
        return total
    end

    -- Every reading of the facts for one side ("least" or "most"): the
    -- monotone facts fixed at that side, an unknown two-way fact tried both
    -- ways (only when something on him makes the order matter).
    local function readings(facts, side, tgt)
        local base = {}
        for i = 1, #MONOTONE do
            local k = MONOTONE[i]
            local v = facts and facts[k]
            if v == nil then
                -- Not `side == "most" and opts[#opts] or opts[1]`: that idiom
                -- returns opts[1] whenever opts[#opts] is false, and false is
                -- the most reading of ks_steps and talent_in_value.
                local opts = READINGS[k]
                if side == "most" then v = opts[#opts] else v = opts[1] end
            end
            base[k] = v
        end
        local list = { base }
        local matters = order_matters(tgt)
        for i = 1, #TWO_WAY do
            local k = TWO_WAY[i]
            local v = facts and facts[k]
            if v ~= nil or not matters then
                if v == nil then v = READINGS[k][1] end
                for j = 1, #list do list[j][k] = v end
            else
                local grown = {}
                for j = 1, #list do
                    for m = 1, #READINGS[k] do
                        local c = {}
                        for kk, vv in pairs(list[j]) do c[kk] = vv end
                        c[k] = READINGS[k][m]
                        grown[#grown + 1] = c
                    end
                end
                list = grown
            end
        end
        return list
    end

    -- The dice at one end. "least": the low roll and only what procs every
    -- time. "most": the high roll and every proc that can happen at all.
    local function extreme(s, f, side)
        local o = { procs = {} }
        local hi = (side == "most")
        o.roll = hi and (s.base_max or s.base_min or 0) or (s.base_min or 0)
        o.crit = 1
        if f.attack_crits and s.crits then
            for i = 1, #s.crits do
                local c = s.crits[i]
                local p = (c.chance or 0) / 100
                if (hi and p > 0) or p >= 1 then o.crit = max(o.crit, (c.mult or 100) / 100) end
            end
        end
        local hsp = (f.attack_headshots and s.headshot) and ((s.headshot.chance or 0) / 100) or 0
        o.headshot = (hi and hsp > 0) or hsp >= 1
        if s.procs then
            for i = 1, #s.procs do
                local p = proc_p(s, s.procs[i])
                o.procs[i] = (hi and p > 0) or p >= 1
            end
        end
        return o
    end

    local function copy_hits(hits)
        local c = {}
        for i = 1, #hits do
            local h = hits[i]
            c[i] = { name = h.name, kind = h.kind, raw = h.raw, removed = h.removed }
        end
        return c
    end

    -- One end of the range: the least (or most) over every reading.
    local function bound(s, facts, side, want_hits)
        local hits, pools, charges = {}, {}, {}
        local best, best_hits
        local list = readings(facts, side, s.target)
        for i = 1, #list do
            local f = list[i]
            local v = removed(s, f, extreme(s, f, side), hits, pools, charges)
            if best == nil or (side == "least" and v < best) or (side == "most" and v > best) then
                best = v
                if want_hits then best_hits = copy_hits(hits) end
            end
        end
        return best, best_hits
    end

    ---------------------------------------------------- mean and chance ---

    -- The crit outcomes as { mult, p } pairs: with several crit sources each
    -- rolls on its own and the biggest multiplier that procs wins.
    local function crit_outcomes(s, f)
        if not (f.attack_crits and s.crits and #s.crits > 0) then return { { 1, 1 } } end
        local c = {}
        for i = 1, #s.crits do
            c[i] = { (s.crits[i].mult or 100) / 100, min(1, max(0, (s.crits[i].chance or 0) / 100)) }
        end
        table.sort(c, function(a, b) return a[1] > b[1] end)
        local out, none = {}, 1
        for i = 1, #c do
            local p = none * c[i][2]
            if p > 0 then out[#out + 1] = { c[i][1], p } end
            none = none * (1 - c[i][2])
        end
        if none > 0 then out[#out + 1] = { 1, none } end
        return out
    end

    local ROLL_POINTS = 8      -- midpoints for the mean over the roll
    local BISECT = 24          -- halvings to find the roll that just kills

    -- Mean and kill chance for one reading, summed over every proc outcome.
    -- For one outcome, health removed grows with the roll, so the chance is
    -- the share of the roll range above the roll that just kills.
    local function odds(s, f, hp)
        local hits, pools, charges = {}, {}, {}
        local lo = s.base_min or 0
        local hi = max(lo, s.base_max or lo)
        local o = { procs = {} }
        local crits = crit_outcomes(s, f)
        local hsp = (f.attack_headshots and s.headshot) and min(1, max(0, (s.headshot.chance or 0) / 100)) or 0
        local procs = s.procs or {}
        local pp = {}
        for i = 1, #procs do pp[i] = proc_p(s, procs[i]) end
        local mean, chance = 0, 0

        local function one(weight)
            -- mean over the roll
            local sum = 0
            if hi > lo then
                for k = 1, ROLL_POINTS do
                    o.roll = lo + (hi - lo) * (k - 0.5) / ROLL_POINTS
                    sum = sum + removed(s, f, o, hits, pools, charges)
                end
                sum = sum / ROLL_POINTS
            else
                o.roll = lo
                sum = removed(s, f, o, hits, pools, charges)
            end
            mean = mean + weight * sum
            -- chance over the roll
            o.roll = hi
            if removed(s, f, o, hits, pools, charges) < hp then return end
            o.roll = lo
            if removed(s, f, o, hits, pools, charges) >= hp then chance = chance + weight; return end
            local a, b = lo, hi          -- removed(a) < hp <= removed(b)
            for _ = 1, BISECT do
                local m = (a + b) / 2
                o.roll = m
                if removed(s, f, o, hits, pools, charges) >= hp then b = m else a = m end
            end
            chance = chance + weight * (hi - b) / (hi - lo)
        end

        -- walk every combination of headshot and the procs, depth first
        local function walk(i, weight)
            if weight <= 0 then return end
            if i > #procs then
                one(weight)
                return
            end
            o.procs[i] = true
            walk(i + 1, weight * pp[i])
            o.procs[i] = false
            walk(i + 1, weight * (1 - pp[i]))
        end
        for c = 1, #crits do
            o.crit = crits[c][1]
            if hsp > 0 then
                o.headshot = true
                walk(1, crits[c][2] * hsp)
            end
            if hsp < 1 then
                o.headshot = false
                walk(1, crits[c][2] * (1 - hsp))
            end
        end
        return mean, chance
    end

    ----------------------------------------------------------------- API ---

    ---His health when the shot lands, and the bullet's flight time.
    ---@return number hp_at_impact
    ---@return number fly_seconds
    function Shot.HpAtImpact(s)
        local t = s.target
        local fly = (s.distance or 0) / ((s.speed and s.speed > 0) and s.speed or DEFAULT_SPEED)
        local hp = (t.hp or 0) + max(0, t.regen or 0) * ((s.aim_left or 0) + fly) + max(0, t.heal or 0)
        if t.hp_max then hp = min(t.hp_max, hp) end
        return hp, fly
    end

    ---What the shot does to him. See the header for the snapshot, the facts
    ---and the result.
    function Shot.Assassinate(s, facts, opts)
        local margin = (opts and opts.margin) or 0
        local full = opts and opts.full
        local r = {}
        r.hp_impact, r.fly = Shot.HpAtImpact(s)
        r.least, r.hits_least = bound(s, facts, "least", full)
        r.most, r.hits_most = bound(s, facts, "most", full)
        r.gap = r.least - r.hp_impact
        r.sure = r.gap >= margin
        if full then
            -- the cautious reading: every unknown monotone fact at its least,
            -- every unknown two-way fact at whichever way gives the lower
            -- answer
            local list = readings(facts, "least", s.target)
            for i = 1, #list do
                local m, c = odds(s, list[i], r.hp_impact)
                if r.mean == nil or m < r.mean then r.mean = m end
                if r.chance == nil or c < r.chance then r.chance = c end
            end
        end
        return r
    end

    ---True when the R damage value the game reports already holds the talent,
    ---false when it does not, nil when the numbers do not say (the talent is
    ---not learned, or the generated data is from another patch). api_value is
    ---what Ability.GetLevelSpecialValueFor(R, "damage") returns, data_value
    ---the same level's value in the generated ability data.
    function Shot.TalentInValue(api_value, data_value, talent_bonus)
        if not (api_value and data_value and talent_bonus) or talent_bonus <= 0 then return nil end
        if math.abs(api_value - (data_value + talent_bonus)) < 0.5 then return true end
        if math.abs(api_value - data_value) < 0.5 then return false end
        return nil
    end

    ---One line for the log or the panel.
    function Shot.Describe(r)
        local s = string.format("least=%.0f most=%.0f hp_impact=%.0f gap=%+.0f sure=%s",
            r.least, r.most, r.hp_impact, r.gap, r.sure and "y" or "n")
        if r.mean then s = s .. string.format(" mean=%.0f chance=%.2f", r.mean, r.chance) end
        return s
    end
end

return Shot
