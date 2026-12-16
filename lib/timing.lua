---@meta
---lib/timing.lua - predictive cast-window math.
---
---Tier 2 helper for predicting *future* invuln / dispel / out-of-game
---states. Replaces `Target.WillBeInvulnIn` v1, which read currently-active
---state durations only.
---
---**Pure helpers** - no game-state mutation. WillBeInvulnIn / EscapeReadiness take:
---  - The target entity.
---  - A look-ahead window in seconds.
---Returns: `WillBeInvulnIn` -> (boolean, "now" | "state_active" | item name | nil);
---`EscapeReadiness` -> 0..1; `ArrivalWatchdog` -> "hold" | "release", why, over;
---`HoldLeft` -> seconds before a unit can walk again.
---
---v1 covers the most common 7.41C cases. Add ability/modifier names as
---new heroes ship.

local Timing = {}

local MS = Enum.ModifierState

-- v6.15.2 M1: removed the empty INFLIGHT_INVULN table + its dead pairs loop
-- below. Repopulate when in-flight modifier observation is available.

-- Items the target may activate this tick to escape. Cooldown ≤ window
-- means "could fire". Maps item internal name to its CAST POINT - we add
-- this to the cooldown check so we know the order can resolve within the
-- prediction window. v6.15.2 C4: dropped `item_eul_scepter` (not a real
-- internal name in 7.41C - canonical is item_cyclone for the base Eul item).
-- v6.15.2 H4: Aeon Disk has `passive = true` so the predictor gates on
-- target HP being below the 70% trigger threshold instead of treating it
-- like an active cast (which would always say "yes Aeon will pop").
local ESCAPE_ACTIVES = {
    item_black_king_bar = { cast_point = 0.0,  effect = "magic_immune" },
    item_manta          = { cast_point = 0.1,  effect = "dispel_basic" },
    item_cyclone        = { cast_point = 0.0,  effect = "invuln" },
    item_wind_waker     = { cast_point = 0.0,  effect = "invuln" },
    item_aeon_disk      = { cast_point = 0.0,  effect = "invuln",
                            passive = true, hp_trigger_frac = 0.70 },
    item_lotus_orb      = { cast_point = 0.0,  effect = "reflect" },
    item_satanic        = { cast_point = 0.0,  effect = "dispel_basic" },
}

---Currently in an invuln-class state? (Predicts nothing - just reads.)
---@param entity userdata|nil
---@return boolean
function Timing.IsInvulnNow(entity)
    if not entity or not Entity.IsNPC(entity) then return false end
    if NPC.HasState(entity, MS.MODIFIER_STATE_INVULNERABLE) then return true end
    if NPC.HasState(entity, MS.MODIFIER_STATE_OUT_OF_GAME) then return true end
    if NPC.HasState(entity, MS.MODIFIER_STATE_MAGIC_IMMUNE) then return true end
    return false
end

---Will the target be invuln / magic-immune / dispel-active within the
---window? Returns a tuple of (boolean, reason_string|nil).
---@param entity         userdata|nil
---@param window_seconds number
---@return boolean, string|nil
function Timing.WillBeInvulnIn(entity, window_seconds)
    if not entity or not Entity.IsNPC(entity) then return false, nil end
    if Timing.IsInvulnNow(entity) then return true, "now" end

    -- One call: the states are table KEYS and the result is keyed the same way (npc.md,
    -- UCZone API docs 2026-11-06). An absent state may read nil or 0, hence `or 0`.
    local d = NPC.GetStatesDuration and NPC.GetStatesDuration(entity, {
        [MS.MODIFIER_STATE_INVULNERABLE] = true, [MS.MODIFIER_STATE_OUT_OF_GAME] = true,
        [MS.MODIFIER_STATE_MAGIC_IMMUNE] = true }) or {}
    local d_invuln = d[MS.MODIFIER_STATE_INVULNERABLE] or 0
    local d_oog    = d[MS.MODIFIER_STATE_OUT_OF_GAME] or 0
    local d_mi     = d[MS.MODIFIER_STATE_MAGIC_IMMUNE] or 0
    if d_invuln > 0 or d_oog > 0 or d_mi > 0 then
        return true, "state_active"
    end

    -- v6.15.2 M1: in-flight cast modifier loop removed (table was empty).

    -- Item-active prediction: any escape-active off CD or about to come off
    -- within (window - its cast point) counts. Mana-gated: skip if the
    -- target lacks the item's mana cost. v6.15.2 H4: passive-trigger items
    -- (Aeon Disk) also require HP to be below the trigger threshold.
    local target_mana = NPC.GetMana(entity) or 0
    local hp     = Entity.GetHealth(entity) or 0
    local hp_max = Entity.GetMaxHealth(entity) or 1
    local hp_frac = (hp_max > 0) and (hp / hp_max) or 1
    for item_name, info in pairs(ESCAPE_ACTIVES) do
        local it = NPC.GetItem(entity, item_name, true)
        if it then
            -- Passive trigger: HP must be below threshold for it to fire.
            if info.passive then
                if hp_frac > (info.hp_trigger_frac or 0.70) then
                    -- HP too high - won't trigger this commit. Skip.
                else
                    local cd = Ability.GetCooldown(it) or 999
                    if cd <= window_seconds then return true, item_name end
                end
            else
                local mana_cost = Ability.GetManaCost(it) or 0
                if mana_cost <= target_mana then
                    local cd = Ability.GetCooldown(it) or 999
                    local effective_window = window_seconds - (info.cast_point or 0)
                    if cd <= effective_window then
                        return true, item_name
                    end
                end
            end
        end
    end

    return false, nil
end

---Probability-style readiness for an escape (not a boolean). Returns 0..1.
---0  = no escape items / all on very-long CD.
---0.3 = at least one item within 2× window.
---0.6 = at least one item within 1× window.
---1.0 = at least one item ready RIGHT NOW.
---L-034: with opts.exits = true the exits of Timing.CanLeave count too: 1.0
---when one can be used now, else 0.6 / 0.3 by cooldown as for the items above
---(a ready exit he cannot use while held scores as cooldown 0). opts is passed
---to CanLeave. Without opts, the seven items only, as before.
---@param entity         userdata|nil
---@param window_seconds number
---@param opts           table|nil
---@return number
function Timing.EscapeReadiness(entity, window_seconds, opts)
    if not entity or not Entity.IsNPC(entity) then return 0 end
    if Timing.IsInvulnNow(entity) then return 1.0 end
    if opts and opts.exits then
        if Timing.CanLeave(entity, opts) then return 1.0 end
        local cd = Timing.ExitCooldown(entity, opts)
        local items = Timing.EscapeReadiness(entity, window_seconds)
        local exits = 0
        if cd and cd <= window_seconds then exits = 0.6
        elseif cd and cd <= window_seconds * 2 then exits = 0.3 end
        return math.max(items, exits)
    end
    local target_mana = NPC.GetMana(entity) or 0
    -- v6.15.2 H4: Aeon HP gate.
    local hp     = Entity.GetHealth(entity) or 0
    local hp_max = Entity.GetMaxHealth(entity) or 1
    local hp_frac = (hp_max > 0) and (hp / hp_max) or 1
    local best = 0
    for item_name, info in pairs(ESCAPE_ACTIVES) do
        local it = NPC.GetItem(entity, item_name, true)
        if it then
            if info.passive then
                if hp_frac <= (info.hp_trigger_frac or 0.70) then
                    if Ability.IsReady(it) then return 1.0 end
                    local cd = Ability.GetCooldown(it) or 999
                    if cd <= window_seconds then best = math.max(best, 0.6)
                    elseif cd <= window_seconds * 2 then best = math.max(best, 0.3)
                    end
                end
            else
                local mana_cost = Ability.GetManaCost(it) or 0
                if mana_cost <= target_mana then
                    if Ability.IsReady(it) then return 1.0 end
                    local cd = Ability.GetCooldown(it) or 999
                    local effective_window = window_seconds - (info.cast_point or 0)
                    if cd <= effective_window then best = math.max(best, 0.6)
                    elseif cd <= effective_window * 2 then best = math.max(best, 0.3)
                    end
                end
            end
        end
    end
    return best
end

---The arrival watchdog ruler (v0.1.334, TINKER_ARRIVAL_WATCHDOG_DESIGN.md):
---promise-relative overdue adjudication for a committed, PRE-CAST wave wait.
---The live eta is NOT the ruler (a sliding promise never ages - g334 t=620 read
---"~2s away" for 40 straight seconds); time past the ORIGINAL promise is.
---A REAL, reachable, imminent scan read may extend the stand up to the cap;
---estimates never pin (the .241 law's spirit). why on release: fog = no real
---read; slow = real read but not imminent at wake; flicker = the cap tripped
---while the scan still claimed imminence.
---@param now number
---@param promise0 number   the ORIGINAL committed arrival, never rolled
---@param scan table|nil    { est=boolean, reach=boolean, eta=number|nil } latest lane read
---@param k table           { grace=number, hold_t=number, hold_max=number }
---@return string verdict   "hold" | "release"
---@return string|nil why   set on release
---@return number over      seconds past the promise (the logline held= value)
function Timing.ArrivalWatchdog(now, promise0, scan, k)
    local over = now - promise0
    if over <= k.grace then return "hold", nil, over end
    local real_eta = scan and (not scan.est) and scan.reach and scan.eta or nil
    if real_eta and real_eta <= k.hold_t then
        if over > k.hold_max then return "release", "flicker", over end
        return "hold", nil, over
    end
    if real_eta then return "release", "slow", over end
    return "release", "fog", over
end

-- HoldLeft (added for the Bex brain, v0.2.3): the hard holds that keep a unit
-- in place. A root counts: he cannot walk, although he can still cast.
local HOLD_STATES = {}
for _, nm in ipairs({ "MODIFIER_STATE_STUNNED", "MODIFIER_STATE_HEXED", "MODIFIER_STATE_ROOTED",
                      "MODIFIER_STATE_NIGHTMARED", "MODIFIER_STATE_FROZEN" }) do
    if MS and MS[nm] ~= nil then HOLD_STATES[MS[nm]] = true end
end

---Seconds before the unit can walk again: the longest of stunned, hexed,
---rooted, asleep (nightmared) and frozen, read in one NPC.GetStatesDuration
---call, and of any extra modifier the caller names (its die time minus now).
---Bex passes her Engorge's "swallowed" modifier: its victim is carried, not
---stunned. 0 when he is free, and 0 when the API gives no time, so callers
---that aim treat him as free, which is the safe side.
---@param entity          userdata|nil
---@param now_t           number|nil     game time; GameRules.GetGameTime() when nil
---@param extra_modifiers string[]|nil   modifier names whose remaining time also holds him
---@return number seconds
function Timing.HoldLeft(entity, now_t, extra_modifiers)
    if not entity then return 0 end
    local left = 0
    local ok, d = pcall(NPC.GetStatesDuration, entity, HOLD_STATES)
    if ok and type(d) == "table" then
        for _, v in pairs(d) do
            if type(v) == "number" and v > left then left = v end
        end
    end
    if extra_modifiers then
        local t = now_t or GameRules.GetGameTime()
        for i = 1, #extra_modifiers do
            local okm, mod = pcall(NPC.GetModifier, entity, extra_modifiers[i])
            if okm and mod then
                local okd, die = pcall(Modifier.GetDieTime, mod)
                if okd and type(die) == "number" and die - t > left then left = die - t end
            end
        end
    end
    return left
end

----------------------------------------------------------------------------
-- CanLeave (L-034, 13 Dec 2026, Bex project; plan S11, M1): has the unit a ready
-- ability or item that moves him out, which his current hold does not switch
-- off? Lifted from Bex's Fight.can_leave (Bex.lua v0.4.1, section 3.4):
--   stunned, hexed, asleep (nightmared), frozen, or a modifier in
--     opts.hold_modifiers (Bex: her Engorge's victim): nothing works
--   rooted: the items of EXIT_ITEMS_ROOTED only (pushes, Eul's, Wind Waker on
--     himself, BKB and Manta, which remove the root)
--   otherwise also EXIT_ITEMS_FREE (Blink Dagger and its upgrades) and every
--     ability lib/ability_data flags "root_disables" (blinks, leaps, charges),
--     channelled ones left out
--   silenced: no abilities; muted: no items
-- [GUESS until Bex's probe 18]: the lists; speed buffs (Windrun, Shukuchi,
-- Surge) are not exits; Blink Dagger's 3 s damage cooldown is what the API's
-- IsReady shows. Items are found by name with NPC.GetItem(unit, name, true)
-- (slots 1-6 and the neutral slot), not by reading a name off an item (the
-- API's gotcha list has Ability.GetName throwing on items in one framework
-- path); abilities by slot (0-23) and Ability.GetName, as Bex does. Every
-- engine call is in pcall. Stateless: a caller that asks often keeps its own
-- per-tick cache, as Bex does.
----------------------------------------------------------------------------
Timing.EXIT_ITEMS_ROOTED = { "item_force_staff", "item_hurricane_pike", "item_cyclone", "item_wind_waker",
                             "item_black_king_bar", "item_manta", "item_caduceus" }
Timing.EXIT_ITEMS_FREE   = { "item_blink", "item_overwhelming_blink", "item_swift_blink", "item_arcane_blink" }

local function pc(f, ...)
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, ...)
    if ok then return v end
    return nil
end

local exit_cache = setmetatable({}, { __mode = "k" })

---The set of exit abilities in an ability_data module: "root_disables" and not
---"channelled". Cached per module (and skip pattern). Pure.
---@param AD table|nil           lib.ability_data (nil: required lazily)
---@param skip_pattern string|nil names that match it are left out (Bex: "^bex_")
---@return table  { [ability_name] = true }
function Timing.ExitAbilities(AD, skip_pattern)
    if AD == nil then
        local ok, m = pcall(require, "lib.ability_data")
        AD = ok and m or nil
    end
    if type(AD) ~= "table" or type(AD.ABILITIES) ~= "table" then return {} end
    local per = exit_cache[AD]
    if not per then per = {}; exit_cache[AD] = per end
    local key = skip_pattern or ""
    if per[key] then return per[key] end
    local set = {}
    for name, row in pairs(AD.ABILITIES) do
        local rd, ch = false, false
        for _, b in ipairs(type(row) == "table" and row.behavior or {}) do
            if b == "root_disables" then rd = true elseif b == "channelled" then ch = true end
        end
        if rd and not ch and not (skip_pattern and name:find(skip_pattern)) then set[name] = true end
    end
    per[key] = set
    return set
end

local function held_by(unit, opts)
    if pc(NPC.IsStunned, unit) then return "stunned" end
    for _, nm in ipairs({ "MODIFIER_STATE_STUNNED", "MODIFIER_STATE_HEXED", "MODIFIER_STATE_NIGHTMARED",
                          "MODIFIER_STATE_FROZEN" }) do
        local st = MS and MS[nm]
        if st ~= nil and pc(NPC.HasState, unit, st) then return nm end
    end
    for _, m in ipairs(opts and opts.hold_modifiers or {}) do
        if pc(NPC.HasModifier, unit, m) then return m end
    end
    return nil
end

local function state(unit, nm)
    local st = MS and MS[nm]
    return st ~= nil and pc(NPC.HasState, unit, st) and true or false
end

-- calls fn(handle, name, kind) for each exit he owns that his state lets him use
-- (kind "item" or "ability"); stops when fn returns true
local function each_exit(unit, opts, fn, ignore_state)
    local rooted = not ignore_state and state(unit, "MODIFIER_STATE_ROOTED")
    if ignore_state or not state(unit, "MODIFIER_STATE_MUTED") then
        local lists = { opts and opts.items_rooted or Timing.EXIT_ITEMS_ROOTED }
        if not rooted then lists[2] = opts and opts.items_free or Timing.EXIT_ITEMS_FREE end
        for _, list in ipairs(lists) do
            for _, n in ipairs(list) do
                local it = pc(NPC.GetItem, unit, n, true)
                if it and fn(it, n, "item") then return true end
            end
        end
    end
    if ignore_state or not (rooted or state(unit, "MODIFIER_STATE_SILENCED")) then
        local set = Timing.ExitAbilities(opts and opts.ability_data, opts and opts.skip_pattern)
        for i = 0, 23 do
            local ab = pc(NPC.GetAbilityByIndex, unit, i)
            local n = ab and pc(Ability.GetName, ab)
            if type(n) == "string" and set[n] and (pc(Ability.GetLevel, ab) or 0) > 0
               and not pc(Ability.IsHidden, ab) then
                if fn(ab, n, "ability") then return true end
            end
        end
    end
    return false
end

---Can the unit leave now: a ready exit his hold does not switch off.
---@param unit userdata|nil
---@param opts table|nil  { hold_modifiers = {names}, ability_data = AD, skip_pattern = "^bex_",
---                         items_rooted = {names}, items_free = {names} }
---@return boolean can, string|nil by  the exit's name, or the hold's when he cannot
function Timing.CanLeave(unit, opts)
    if not unit then return false, nil end
    local hold = held_by(unit, opts)
    if hold then return false, nil end
    local by
    each_exit(unit, opts, function(h, n)
        if pc(Ability.IsReady, h) then by = n; return true end
        return false
    end)
    if by then return true, by end
    return false, nil
end

---Seconds until the first of his exits is off cooldown, whatever his state now
---(0 when one is ready), nil when he has none. For EscapeReadiness's scale.
---@param unit userdata|nil
---@param opts table|nil  as for CanLeave
---@return number|nil
function Timing.ExitCooldown(unit, opts)
    if not unit then return nil end
    local best
    each_exit(unit, opts, function(h)
        local cd = pc(Ability.IsReady, h) and 0 or (tonumber(pc(Ability.GetCooldown, h)) or math.huge)
        if not best or cd < best then best = cd end
        return best == 0
    end, true)
    return best
end

return Timing
