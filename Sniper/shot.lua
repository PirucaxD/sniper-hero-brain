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
---    1. A magical hit: R's damage value, plus 150 with the level 15 talent,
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
---GAME RULES THAT TAKE A MEASUREMENT: THE `facts` ARGUMENT
---  Each one is a parameter. Leave it nil while it is unmeasured: `least` then
---  takes the reading that removes the least, `most` the reading that removes
---  the most, so an unknown widens the range instead of being guessed. Set it
---  once a lobby measurement settles it, and the range closes.
---  Shot.MEASURED holds the ones settled so far, each with its run: pass it
---  as `facts`, or a copy with more.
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
---  hit_order         "magic_first" or "attack_first". Measured: magic first.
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
---  A block with a threshold breaks the first rule. An Infused Raindrop
---  takes 120 off a magical hit of 75 or more and nothing off a smaller one,
---  so a hit of 74 removes more than a hit of 76. When some hit can land on
---  either side of a threshold (Revenant's Brooch, half the attack as magical
---  damage, near 75), the module takes a careful path: it tries every reading
---  and every outcome of the dice and cuts the roll where a hit reaches the
---  threshold (see "blocks with a threshold" in the code). result.careful
---  says when it did.
---
---  Two facts on the lobby list do not belong here. What a kill gives back
---  changes whether a doubtful shot is worth taking, which is the hold rule,
---  not the damage (measured 16 Dec 2026: a hero kill refreshes R at every
---  level; the data's 0/5/10 s never showed). Shrapnel's tick timing belongs
---  to Sniper/zone.lua.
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
---  Measured  The magical hit removes R's damage times his magic multiplier,
---            rounded up (300 at 0.704 took 212, not 211.2), and Keen Scope
---            does not touch it. The module does not round, which leaves
---            `least` under 1 HP low a hit: the safe side.
---  Measured  The instant attack goes out at impact: Sniper carries
---            modifier_sniper_assassinate_crit for that one frame. So the
---            distance, the crit and the procs are the ones at impact.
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
---                 The bounds cost a handful of evaluations (6 to 40 us in
---                 Lua 5.4 on a desktop CPU); full costs a few hundred (20 to
---                 140 us), so a gate asks for bounds and the log asks for
---                 full. The careful path costs more: 0.15 ms for the bounds
---                 and 0.4 ms for full with every fact measured, up to 3 ms
---                 and 17 ms with none, since each unknown multiplies the
---                 readings tried. A gate that meets it should not ask every
---                 frame.
---  result
---    hp_impact, fly    his health when the shot lands, the bullet's flight
---    least, most       health removed, over every roll, proc and reading
---    careful           true when some hit could land on either side of a
---                      block's threshold, so the careful path was taken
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

    -- What lobby runs have settled so far, to pass as `facts`. Each entry
    -- names its run; copy the table to add one.
    Shot.MEASURED = {
        -- 16 Dec 2026 Hero Demo run (lobby/2026-12-16-hotfix-run): in every
        -- shot with two hits the magic part landed first and the attack
        -- second, in the same frame
        hit_order = "magic_first",
    }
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

    -- Every outcome of the dice but the roll, for one reading: visit(o, p)
    -- for each crit multiplier, Headshot or not, and each set of procs, with
    -- its probability. Outcomes that cannot happen are skipped.
    local function outcomes(s, f, visit)
        local o = { procs = {} }
        local crits = crit_outcomes(s, f)
        local hsp = (f.attack_headshots and s.headshot) and min(1, max(0, (s.headshot.chance or 0) / 100)) or 0
        local procs = s.procs or {}
        local pp = {}
        for i = 1, #procs do pp[i] = proc_p(s, procs[i]) end
        local function walk(i, weight)
            if weight <= 0 then return end
            if i > #procs then
                visit(o, weight)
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
    end

    ------------------------------------------------ blocks with a threshold ---
    -- Everything above leans on one rule: more damage never removes less
    -- health. A flat block with a threshold breaks it. An Infused Raindrop
    -- takes 120 off a magical hit of 75 or more, so a hit of 74 passes whole
    -- and a hit of 76 leaves 0. When a hit can land on either side of the
    -- threshold (Revenant's Brooch, half the attack as magical damage, near
    -- 75), the low roll is no longer the least, the high roll no longer the
    -- most, and the same goes for a crit and for Headshot.
    --
    -- The way back is that every hit is a straight line in the roll. So each
    -- hit meets each threshold at one roll at most, and between two of those
    -- rolls nothing switches: the shot only grows with the roll again. The
    -- careful path cuts the roll there and looks at both sides of every cut.
    -- It also tries every reading of the unknown facts and every crit,
    -- Headshot and proc outcome, since none of those is monotone any more.
    -- That costs tens to hundreds of times the plain path, so it runs only
    -- when some hit can actually land on both sides of a threshold.

    local NUDGE = 1e-7   -- relative: a roll this far from a cut is on that side of it
    local function nudge(x) return NUDGE * max(1, math.abs(x)) end

    -- The blocks that have a threshold and can still fire, or nil.
    local function threshold_blocks(tgt)
        local out
        local blocks = tgt.blocks
        if blocks then
            for i = 1, #blocks do
                local b = blocks[i]
                if (b.min or 0) > 0 and (b.amount or 0) > 0 and (b.charges or 0) > 0 then
                    out = out or {}
                    out[#out + 1] = b
                end
            end
        end
        return out
    end

    local function resist(tgt, kind)
        if kind == "magical" then return tgt.magic_mult or 1 end
        if kind == "physical" then return tgt.armor_mult or 1 end
        return 1
    end

    -- Can some hit land on both sides of a threshold? A hit's raw damage only
    -- grows with the roll, a crit, Headshot and the "more" reading of each
    -- fact, so two builds bracket it: everything low, everything high, with
    -- every proc that can happen in both so the hits line up.
    local function straddles(s, facts, tb)
        local f_lo = readings(facts, "least", s.target)[1]
        local f_hi = readings(facts, "most", s.target)[1]
        local o_lo, o_hi = extreme(s, f_lo, "least"), extreme(s, f_hi, "most")
        local c_lo = crit_outcomes(s, f_lo)
        o_lo.crit = c_lo[#c_lo][1]   -- sorted biggest first, so the last is the least
        if s.procs then
            for i = 1, #s.procs do
                local on = proc_p(s, s.procs[i]) > 0
                o_lo.procs[i], o_hi.procs[i] = on, on
            end
        end
        local a, b = build(s, f_lo, o_lo, {}), build(s, f_hi, o_hi, {})
        local tgt = s.target
        for i = 1, #a do
            local m = resist(tgt, a[i].kind)
            for j = 1, #tb do
                local blk = tb[j]
                if blk.kind == a[i].kind and a[i].raw * m < blk.min and b[i].raw * m >= blk.min then
                    return true
                end
            end
        end
        return false
    end

    -- Can this fact change anything in this shot? One that cannot is tried
    -- one way only: a crit rule with no crit item, a talent not learned, a
    -- barrier order with no typed barrier beside an all-damage one.
    local function matters(k, s)
        if k == "attack_crits" then return s.crits ~= nil and #s.crits > 0 end
        if k == "attack_headshots" then return s.headshot ~= nil and (s.headshot.chance or 0) > 0 end
        if k == "talent_in_value" then return (s.r_talent or 0) > 0 end
        if k == "ks_steps" then return (s.ks_pct or 0) > 0 and (s.distance or 0) % 100 ~= 0 end
        if k == "barrier_rule" then
            local b = s.target.barriers
            return b ~= nil and (b.all or 0) > 0 and ((b.magical or 0) > 0 or (b.physical or 0) > 0)
        end
        return true
    end

    -- For the ends of the range, may an unknown crit or Headshot rule skip
    -- its "false" reading? "false" only takes the crit (or Headshot)
    -- outcomes away and changes nothing else, so when no source procs every
    -- time, every shot "false" can fire is one "true" fires too. The mean
    -- and the chance weigh those shots differently, so they cannot skip it.
    local function true_covers(k, s)
        if k == "attack_crits" then
            for i = 1, #s.crits do
                if (s.crits[i].chance or 0) >= 100 then return false end
            end
            return true
        end
        if k == "attack_headshots" then return (s.headshot.chance or 0) < 100 end
        return false
    end

    -- Every reading of the facts: a known fact keeps its value, an unknown
    -- one takes all of its values, the monotone five included. `for_ends`
    -- allows the shortcut above.
    local FACT_ORDER = { "ks_scope", "ks_steps", "talent_in_value", "attack_crits", "attack_headshots",
                         "hit_order", "barrier_rule" }
    local function all_readings(facts, s, for_ends)
        local list = { {} }
        for i = 1, #FACT_ORDER do
            local k = FACT_ORDER[i]
            local v = facts and facts[k]
            local vals = (v ~= nil) and { v } or READINGS[k]
            if v == nil then
                if not matters(k, s) then
                    vals = { READINGS[k][1] }
                elseif for_ends and true_covers(k, s) then
                    vals = { true }
                end
            end
            local grown = {}
            for j = 1, #list do
                for m = 1, #vals do
                    local c = {}
                    for kk, vv in pairs(list[j]) do c[kk] = vv end
                    c[k] = vals[m]
                    grown[#grown + 1] = c
                end
            end
            list = grown
        end
        return list
    end

    -- The rolls strictly inside (lo, hi) where some hit reaches a threshold,
    -- in order. Two builds give each hit's line; each line meets each
    -- threshold once at most.
    local function cuts(s, f, o, tb, lo, hi, a, b)
        local out = {}
        if not tb or hi <= lo then return out end
        o.roll = lo
        build(s, f, o, a)
        o.roll = hi
        build(s, f, o, b)
        local tgt = s.target
        for i = 1, #a do
            local m = resist(tgt, a[i].kind)
            local slope = (b[i].raw - a[i].raw) * m / (hi - lo)
            if slope > 0 then
                for j = 1, #tb do
                    local blk = tb[j]
                    if blk.kind == a[i].kind then
                        local r = lo + (blk.min - a[i].raw * m) / slope
                        if r > lo and r < hi then out[#out + 1] = r end
                    end
                end
            end
        end
        table.sort(out)
        return out
    end

    -- Both ends of the range over every reading: the least health the shot
    -- can remove and the most, and (want_hits) the hits of each.
    local function ends(s, facts, want_hits, tb)
        local hits, pools, charges = {}, {}, {}
        local least, most, least_hits, most_hits
        local function keep(f, o, side)
            local v = removed(s, f, o, hits, pools, charges)
            if side ~= "most" and (least == nil or v < least) then
                least = v
                if want_hits then least_hits = copy_hits(hits) end
            end
            if side ~= "least" and (most == nil or v > most) then
                most = v
                if want_hits then most_hits = copy_hits(hits) end
            end
        end
        if not tb then
            -- the plain path: monotone, so the ends of the dice are the ends
            local list = readings(facts, "least", s.target)
            for i = 1, #list do keep(list[i], extreme(s, list[i], "least"), "least") end
            list = readings(facts, "most", s.target)
            for i = 1, #list do keep(list[i], extreme(s, list[i], "most"), "most") end
            return least, most, least_hits, most_hits
        end
        -- the careful path: on each piece between two cuts the shot only
        -- grows, so a piece's least is where it starts and its most just
        -- before it ends. Every roll looked at is a roll the dice can give,
        -- so each one serves both ends.
        local lo = s.base_min or 0
        local hi = max(lo, s.base_max or lo)
        local a, b = {}, {}
        local function try(f, o, roll)
            o.roll = min(hi, max(lo, roll))
            keep(f, o)
        end
        local list = all_readings(facts, s, true)
        for i = 1, #list do
            local f = list[i]
            outcomes(s, f, function(o)
                -- both ends of the roll, and just inside them in case a
                -- threshold sits exactly on one (round numbers make that
                -- likelier than it sounds: half of 200 at 25% resistance is 75)
                try(f, o, lo)
                try(f, o, lo + nudge(lo))
                try(f, o, hi - nudge(hi))
                try(f, o, hi)
                local at = cuts(s, f, o, tb, lo, hi, a, b)
                for k = 1, #at do
                    local c = at[k]
                    try(f, o, c)                -- a piece starts here
                    try(f, o, c - nudge(c))     -- the piece before ends here
                    try(f, o, c + nudge(c))     -- in case rounding put the cut a hair early
                end
            end)
        end
        return least, most, least_hits, most_hits
    end

    ---------------------------------------------------- mean and chance ---

    local ROLL_POINTS = 8      -- midpoints for the mean over each piece of the roll
    local BISECT = 24          -- halvings to find the roll that just kills

    -- Mean and kill chance for one reading, summed over every outcome of the
    -- dice. For one outcome the roll splits into pieces at the cuts (one
    -- piece when no hit can reach a threshold); on each piece health removed
    -- grows with the roll, so the chance there is the share of the piece
    -- above the roll that just kills.
    local function odds(s, f, hp, tb)
        local hits, pools, charges = {}, {}, {}
        local a_hits, b_hits = {}, {}
        local lo = s.base_min or 0
        local hi = max(lo, s.base_max or lo)
        local mean, chance = 0, 0
        outcomes(s, f, function(o, weight)
            local function at(roll)
                o.roll = roll
                return removed(s, f, o, hits, pools, charges)
            end
            if hi <= lo then
                local v = at(lo)
                mean = mean + weight * v
                if v >= hp then chance = chance + weight end
                return
            end
            local list = cuts(s, f, o, tb, lo, hi, a_hits, b_hits)
            local a = lo
            for k = 1, #list + 1 do
                local b = list[k] or hi
                if b > a then
                    local share = (b - a) / (hi - lo)
                    local sum = 0
                    for j = 1, ROLL_POINTS do sum = sum + at(a + (b - a) * (j - 0.5) / ROLL_POINTS) end
                    mean = mean + weight * share * sum / ROLL_POINTS
                    -- One roll weighs nothing, so the piece is judged just
                    -- inside its ends, clear of a threshold sitting on one.
                    local first, last = a + nudge(a), b - nudge(b)
                    if last < first then first, last = (a + b) / 2, (a + b) / 2 end
                    if at(last) >= hp then
                        if at(first) >= hp then
                            chance = chance + weight * share
                        else
                            local x, y = first, last       -- at(x) < hp <= at(y)
                            for _ = 1, BISECT do
                                local m = (x + y) / 2
                                if at(m) >= hp then y = m else x = m end
                            end
                            chance = chance + weight * (b - y) / (hi - lo)
                        end
                    end
                end
                a = b
            end
        end)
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
        -- the careful path, only when some hit can land on both sides of a
        -- block's threshold (see "blocks with a threshold")
        local tb = threshold_blocks(s.target)
        if tb and not straddles(s, facts, tb) then tb = nil end
        r.careful = tb ~= nil
        r.least, r.most, r.hits_least, r.hits_most = ends(s, facts, full, tb)
        r.gap = r.least - r.hp_impact
        r.sure = r.gap >= margin
        if full then
            -- the cautious reading, the one that gives the lower answer. On
            -- the plain path that is every unknown monotone fact at its least
            -- and each unknown two-way fact tried both ways. Across a
            -- threshold no fact is monotone, so every reading is tried.
            local list = tb and all_readings(facts, s) or readings(facts, "least", s.target)
            for i = 1, #list do
                local m, c = odds(s, list[i], r.hp_impact, tb)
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
