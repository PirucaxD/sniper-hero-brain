---@meta
---lib/ally_saves.lua - saves cast ON an allied hero (a brain's support mode).
---
---Lifted from Lina.lua's ally code, read only: ALLY_SAVE_FIRE,
---ALLY_CHAIN_BY_CATEGORY, ally_is_endangered, try_save_ally and
---handle_ally_save (Lina v0.2.7 to v0.5.40). Written 12 Dec 2026 for Bex.lua
---v0.4.0 (implementation plan phase 8, ledger L-027). New module: no other
---lib file changed for it.
---
---What it holds:
---  - the item bodies cast on an ally (AllySaves.Build): Glimmer Cape, Lotus
---    Orb, Force Staff, Caduceus, Hurricane Pike, Solar Crest, Pavise and
---    Linken's Sphere;
---  - the reach of each (AllySaves.Range): the live cast range of the item,
---    else lib/item_data's, else the 7.42a value below, plus the caster's
---    cast range bonus;
---  - a chain per threat category and a default chain (AllySaves.Chain):
---    Lina's six categories as the starting values, the new items behind
---    hers;
---  - the "really in danger" gate (AllySaves.IsEndangered), Lina's numbers;
---  - the attempt (AllySaves.Try): Dispatcher:DispatchAlly of lib/defense
---    WITH a fire thunk, so the lock of the ally domain and the reaction
---    window are the dispatcher's, and the walk over the ally chain and the
---    cast on the ally are this module's.
---
---What Lina's code taught, kept here:
---  - The threat is the trigger; health is one part of the gate. Lina's
---    first version polled her allies' health: in her own comment it
---    spammed Lotus on low allies and never fired Glimmer (v0.2.7).
---  - No THREATS_ON_SELF row is needed: a category with an ally chain is the
---    filter. That requirement dropped Finger of Death on an ally (v0.5.2).
---  - DispatchAlly with a thunk. Without one the lib runs its own chain walk,
---    which fires the hero's self-cast bodies: nothing lands on the ally.
---    On the thunk branch the lib does not call on_save_fired, so the thunk
---    reports the save (cfg.on_fired, else dispatcher:MarkFired).
---Not lifted: Lina's range table (ALLY_SAVE_RANGE). It has 800 for Glimmer
---Cape and Force Staff, where the data says 600 and 550 in 7.41C and 7.42a,
---and 425 for the Pike, which is its range on an enemy (650 on an ally).
---
---  local AllySaves = require("lib.ally_saves")
---  local fire = AllySaves.Build {
---      item         = fn(name) -> the hero's item handle or nil,
---      issue_target = fn(intent, item, ally) -> true when the order went out,
---      self_npc     = fn() -> the hero,
---      dist_to      = fn(unit) -> distance from the hero to unit,
---      ready        = fn(name, item) -> boolean   (optional; default: off
---                     cooldown and the mana for it),
---  }
---  -- A hero adds its own spells to `fire` under names of its own:
---  --   fire.my_spell = { short = "ally_x", fire = fn(intent, ally, caster, mod) -> bool,
---  --                     usable = fn(ally, caster) -> ok, why_not }   (usable optional)
---  local fired = AllySaves.Try(dispatcher, ally, threat_mod, threat_caster, {
---      fire_map   = fire,
---      category   = "close_gap",   -- picks the chain (AllySaves.Chain)
---      chain      = { ... },       -- optional: walk this list instead
---      after_hit  = true,          -- the hit has landed: Linken's Sphere is skipped
---      skip       = fn(name, entry, ally, caster) -> reason or nil   (the hero's own rules)
---      on_fired   = fn(intent, short, mod, caster, ally, name)       (the hero's bookkeeping)
---      endangered = nil | false | { hp_frac =, focus_radius =, focus_count = }
---      intent, ability, ctx, tlog, uname,
---  })
---
---Log lines (through cfg.tlog), with Lina's names so her greps keep working:
---ally_save_skip (level 3: reason=not_endangered), ally_save_chain_skip
---(level 3: save, reason) and ally_save_fire (level 1: ally, item, threat,
---category).

local Target = require("lib.target")

local AllySaves = {}

-- Lina's gate (Lina.lua K.ALLY_DANGER_HP_FRAC, K.ALLY_FOCUS_RADIUS and
-- K.ALLY_FOCUS_COUNT, v0.5.21): under 65% health, or two live enemy heroes
-- (not illusions) within 1,100 of the ally.
AllySaves.DANGER_HP_FRAC = 0.65
AllySaves.FOCUS_RADIUS   = 1100
AllySaves.FOCUS_COUNT    = 2

-- Cast range on an ally, patch 7.42a (lib/item_data, items.json). Read only
-- when neither the item handle nor lib/item_data gives one.
AllySaves.RANGE = {
    item_glimmer_cape   = 600,
    item_lotus_orb      = 900,
    item_force_staff    = 550,
    item_caduceus       = 550,
    item_hurricane_pike = 650,    -- on an ally; 425 is its range on an enemy
    item_solar_crest    = 1000,
    item_pavise         = 1000,
    item_sphere         = 700,
}

-- The short name each body reports (Lina's "ally_" prefix).
AllySaves.SHORT = {
    item_glimmer_cape   = "ally_glimmer",
    item_lotus_orb      = "ally_lotus",
    item_force_staff    = "ally_force",
    item_caduceus       = "ally_caduceus",
    item_hurricane_pike = "ally_pike",
    item_solar_crest    = "ally_solar",
    item_pavise         = "ally_pavise",
    item_sphere         = "ally_linken",
}

-- Useful only before the hit lands: Linken's Sphere passes its spell block,
-- which does nothing once the spell is on him.
AllySaves.BEFORE_HIT = { item_sphere = true }

-- One cooldown, so the hero owns one of them at a time: each stands in the
-- place of the first one in a chain (Caduceus and Hurricane Pike for Force
-- Staff, Pavise for Solar Crest). A name already in the chain is not added
-- twice.
AllySaves.SHARED = {
    item_force_staff = { "item_caduceus", "item_hurricane_pike" },
    item_solar_crest = { "item_pavise" },
}

-- Lina's six chains (ALLY_CHAIN_BY_CATEGORY) with the new items behind
-- hers: Glimmer first against a gap-closer or a chaser (invisibility breaks
-- his target), Lotus first against a disable or a burst (it dispels and
-- reflects), Force Staff against a channel (it pushes the ally out of the
-- tether). Linken's heads the three lists of targeted spells (before the
-- hit only). targeted_disable is not one of Lina's six: the threat data
-- files 62 disables there, so without it an ally save would never answer a
-- stun or a hex [GUESS: lockdown's chain].
AllySaves.CATEGORY_CHAINS = {
    close_gap        = { "item_glimmer_cape", "item_force_staff", "item_lotus_orb", "item_solar_crest" },
    physical_chase   = { "item_glimmer_cape", "item_force_staff", "item_lotus_orb", "item_solar_crest" },
    lockdown         = { "item_sphere", "item_lotus_orb", "item_glimmer_cape", "item_force_staff" },
    targeted_disable = { "item_sphere", "item_lotus_orb", "item_glimmer_cape", "item_force_staff" },
    targeted_burst   = { "item_sphere", "item_lotus_orb", "item_glimmer_cape" },
    channel_on_self  = { "item_force_staff", "item_lotus_orb", "item_hurricane_pike" },
    drain            = { "item_force_staff" },
}
AllySaves.DEFAULT_CHAIN = { "item_glimmer_cape", "item_lotus_orb", "item_force_staff" }

local function no_log() end
local function default_uname(e)
    if not (e and Entity.IsEntity(e)) then return "-" end
    local ok, n = pcall(NPC.GetUnitName, e)
    return ok and n or "-"
end

---A list with each SHARED stand-in right after its item, no name twice. Pure.
---@param list string[]
---@return string[]
function AllySaves.Expand(list)
    local out, seen = {}, {}
    local function add(n)
        if not seen[n] then seen[n] = true; out[#out + 1] = n end
    end
    for i = 1, #(list or {}) do
        add(list[i])
        local alt = AllySaves.SHARED[list[i]]
        if alt then for j = 1, #alt do add(alt[j]) end end
    end
    return out
end

---The chain for a threat category, expanded (AllySaves.Expand). nil when
---the category has none: no ally save for it. opts.chains replaces the
---category table, opts.default the chain taken for a nil category (none
---when opts.default is not given).
---@param category string|nil
---@param opts table|nil
---@return string[]|nil
function AllySaves.Chain(category, opts)
    opts = opts or {}
    local chains = opts.chains or AllySaves.CATEGORY_CHAINS
    local list = category and chains[category]
    if not list and category == nil then list = opts.default end
    if not list then return nil end
    return AllySaves.Expand(list)
end

---Lina's "actually endangered" gate: health under opts.hp_frac (0.65), or
---opts.focus_count (2) live enemy heroes, not illusions, within
---opts.focus_radius (1,100) of the ally. Returns the reason as a second
---value: "hp" or "focus".
---@param ally any
---@param opts table|nil
---@return boolean, string|nil
function AllySaves.IsEndangered(ally, opts)
    opts = opts or {}
    if not (ally and Entity.IsEntity(ally)) then return false, nil end
    local hp = Entity.GetHealth(ally) or 0
    local mx = Entity.GetMaxHealth(ally) or 1
    local frac = (mx > 0) and (hp / mx) or 1
    if frac < (opts.hp_frac or AllySaves.DANGER_HP_FRAC) then return true, "hp" end
    local pos = Entity.GetAbsOrigin(ally)
    if pos then
        local okf, foes = pcall(Heroes.InRadius, pos, opts.focus_radius or AllySaves.FOCUS_RADIUS,
            Entity.GetTeamNum(ally), Enum.TeamType.TEAM_ENEMY)
        local n = 0
        if okf and type(foes) == "table" then
            for i = 1, #foes do
                local e = foes[i]
                if e and Target.IsAlive(e) and Target.NotIllusion(e) then n = n + 1 end
            end
        end
        if n >= (opts.focus_count or AllySaves.FOCUS_COUNT) then return true, "focus" end
    end
    return false, nil
end

local item_data   -- lib/item_data, read once when a range is needed (false: not there)
local function data_range(name)
    if item_data == nil then
        local ok, d = pcall(require, "lib.item_data")
        item_data = (ok and type(d) == "table") and d or false
    end
    local row = item_data and item_data.ITEMS and item_data.ITEMS[name]
    local r = row and row.cast_range
    if type(r) == "table" then r = r[1] end
    return (type(r) == "number" and r > 0) and r or nil
end

---The reach of an item cast on an ally: the live cast range of the handle,
---else lib/item_data's, else AllySaves.RANGE, plus the hero's cast range
---bonus.
---@param name string
---@param item any|nil
---@param hero any|nil
---@return number
function AllySaves.Range(name, item, hero)
    local r
    if item then
        local ok, v = pcall(Ability.GetCastRange, item)
        if ok and type(v) == "number" and v > 0 then r = v end
    end
    r = r or data_range(name) or AllySaves.RANGE[name] or 600
    if hero then
        local okb, b = pcall(NPC.GetCastRangeBonus, hero)
        if okb and type(b) == "number" then r = r + b end
    end
    return r
end

local function item_ready(cfg, name, it)
    if cfg.ready then return cfg.ready(name, it) == true end
    local okr, rdy = pcall(Ability.IsReady, it)
    if not (okr and rdy) then return false end
    local me = cfg.self_npc and cfg.self_npc()
    if me and Ability.IsCastable then
        local okc, c = pcall(Ability.IsCastable, it, NPC.GetMana(me))
        if okc and c == false then return false end
    end
    return true
end

---One body per ally item: { short, item, usable(ally) -> ok, why, fire(intent, ally) }.
---The fields of cfg are read when a body runs, so a hero can set them after Build.
---@param cfg table see the header
---@return table<string, table>
function AllySaves.Build(cfg)
    local map = {}
    for name, short in pairs(AllySaves.SHORT) do
        map[name] = {
            short = short,
            item  = name,
            usable = function(ally)
                local it = cfg.item(name)
                if not it then return false, "not_owned" end
                if not item_ready(cfg, name, it) then return false, "not_ready" end
                local d = cfg.dist_to(ally)
                local r = AllySaves.Range(name, it, cfg.self_npc and cfg.self_npc())
                if not (type(d) == "number" and d <= r) then return false, "range" end
                return true
            end,
            fire = function(intent, ally)
                local it = cfg.item(name)
                if not it then return false end
                return cfg.issue_target(intent, it, ally) == true
            end,
        }
    end
    return map
end

---Why a save in the walk is not tried, or nil when it is. In this order:
---no body, Linken's after the hit, the hero's own rule (cfg.skip), the
---body's own test (usable: owned, ready, in reach).
---@return string|nil
function AllySaves.SkipReason(name, entry, ally, caster, cfg)
    if not entry then return "no_body" end
    if cfg.after_hit and AllySaves.BEFORE_HIT[name] then return "after_hit" end
    if cfg.skip then
        local why = cfg.skip(name, entry, ally, caster)
        if why then return why end
    end
    if entry.usable then
        local ok, why = entry.usable(ally, caster)
        if not ok then return why or "not_usable" end
    end
    return nil
end

---The first save of the walk that would be tried (no order sent), for a
---hero that waits for a save's own lead before the hit. Same skips as Try.
---@return string|nil name
function AllySaves.FirstUsable(chain, ally, caster, cfg)
    local fire_map = cfg.fire_map or {}
    for i = 1, #(chain or {}) do
        local n = chain[i]
        if not AllySaves.SkipReason(n, fire_map[n], ally, caster, cfg) then return n end
    end
    return nil
end

---Save `ally` from threat_mod: the gate, then Dispatcher:DispatchAlly with
---a fire thunk that walks the chain and casts the first usable save on him.
---@return boolean fired
function AllySaves.Try(dispatcher, ally, threat_mod, threat_caster, cfg)
    cfg = cfg or {}
    local log = cfg.tlog or no_log
    local uname = cfg.uname or default_uname
    if not (dispatcher and ally and Entity.IsEntity(ally) and Target.IsAlive(ally)) then return false end
    if cfg.endangered ~= false then
        local hot = AllySaves.IsEndangered(ally, cfg.endangered)
        if not hot then
            log(3, "ally_save_skip", { ally = uname(ally), reason = "not_endangered", mod = tostring(threat_mod) })
            return false
        end
    end
    local category = cfg.category
    local chain = cfg.chain or AllySaves.Chain(category, cfg)
    if not chain then
        log(3, "ally_save_skip", { ally = uname(ally), reason = "no_chain", category = tostring(category) })
        return false
    end
    local fire_map = cfg.fire_map or {}
    local thunk = function()
        for i = 1, #chain do
            local name = chain[i]
            local entry = fire_map[name]
            local why = AllySaves.SkipReason(name, entry, ally, threat_caster, cfg)
            if why then
                log(3, "ally_save_chain_skip", { save = entry and entry.short or name, reason = why })
            else
                local intent = "save_" .. entry.short
                if entry.fire(intent, ally, threat_caster, threat_mod) then
                    if cfg.on_fired then
                        cfg.on_fired(intent, entry.short, threat_mod, threat_caster, ally, name)
                    else
                        dispatcher:MarkFired(threat_caster)
                    end
                    log(1, "ally_save_fire", { ally = uname(ally), item = entry.short,
                        threat = threat_mod or "-", category = category or "-" })
                    return true
                end
                log(3, "ally_save_chain_skip", { save = entry.short, reason = "fire_returned_false" })
            end
        end
        return false
    end
    return dispatcher:DispatchAlly(cfg.intent or "save_ally", threat_mod, threat_caster, ally, thunk,
        nil, category, cfg.ability, nil, nil, cfg.ctx) == true
end

---Let go of the ally-domain lock DispatchAlly took for this threat (for a
---save the game dropped, so the threat can be answered again). lib/defense
---has no public call for the ally domain, so this uses its own
---(_ReleaseLockOnDomain on in_flight_locks_ally), with the dispatcher's
---canonical name. false when the dispatcher has neither.
---@return boolean released
function AllySaves.ReleaseLock(dispatcher, ally, threat_mod, threat_caster)
    if not (dispatcher and type(dispatcher.in_flight_locks_ally) == "table"
            and type(dispatcher._ReleaseLockOnDomain) == "function") then
        return false
    end
    local mod = threat_mod
    local c = dispatcher.cfg
    if mod and c and c.canonicalize_mod then
        local ok, cm = pcall(c.canonicalize_mod, mod)
        if ok and type(cm) == "string" then mod = cm end
    end
    dispatcher:_ReleaseLockOnDomain(dispatcher.in_flight_locks_ally, ally, mod, threat_caster, true)
    return true
end

return AllySaves
