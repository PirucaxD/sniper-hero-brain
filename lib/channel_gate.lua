---ChannelGate - "is starting a channel here safe from channel-breaking disables?"
---
---ARC E1 (TINKER_ENEMY_INTERACTION_REVIEW.md, Defense case-file #1): Tinker is the first
---hero with long self-channels (Rearm 1.2-2.7s, Keen 2.93s). A channel started within a
---disabler's cast range is a guaranteed loss: the stun breaks it with the mana spent
---(channels break on stuns/hexes/forced movement - NOT on attack damage), and the
---lane_unsafe 1v1-trade rule correctly stays to FARM against a lone laner, so it can
---never gate channel starts. This module supplies the missing kit-awareness: the static
---half of "don't channel near a ready disabler". (The READINESS half - last-seen-cast
---stamps fed from modifier events - arrived with ARC E2: Stamp/ReadyAt below; unstamped
---abilities still assume ready, the conservative default.)
---
---Pure over the three data tables (no engine reads, no state): the caller passes a
---hero_data abilities list + the ability_data and threat_data MODULES and caches the
---result per hero name.

local ChannelGate = {}

-- Roles whose arrival breaks a channel. hard_disable = stuns/hexes/roots-with-break;
-- channel_on_me = enemy channels that lock us (Dismember-class). gap_close (Charge-class)
-- is EXCLUDED on purpose: cast ranges there read huge/global and would gate every channel
-- all game - armed gap-close threats are E2's job (event-driven, not proximity).
local BREAKER_ROLES = { hard_disable = true, channel_on_me = true }

-- L-030 (13 Dec 2026, Bex project; LIB_REVIEW item 12, FEATURE_RESEARCH T3): the
-- role rule misses breakers whose threat row has another role or no
-- ABILITY_TO_THREAT row at all (Burrowstrike, Skewer, Chronosphere, Hook, Black
-- Hole, Earth Spike, Lucent Beam, Ravage, Duel, Berserker's Call ... 64 in the
-- 7.42a kits), and it counts roots and links that never end a channel (Sticky
-- Snare, Sprout, Earthbind, Soul Chain ... 10). threat_data's BREAKS_CHANNEL
-- (L-019) is the reviewed list. A brain chooses it with opts.rule; without opts
-- (or with rule "roles") every answer is the one this module always gave.
--   opts.rule      "roles" (default) | "breaks_channel" (the list only) |
--                  "either" (an ability on the list or under the role rule)
--   opts.gap_close true counts listed gap closers (Charge, Nether Strike,
--                  Snowball, Hookshot, Onslaught, Gyroshell ...). Off by default,
--                  as the role rule leaves them out (see BREAKER_ROLES above).
--   opts.reach     "aoe" (ChannelGate.AoeReach) or function(ability, AD, level)
--                  -> number: the distance the spell reaches instead of its cast
--                  range (a no-target spell has cast range 0: Ravage lands 1250
--                  around Tidehunter, the floor below gives it 250).
--   opts.max_range a cap on every row's range, after the floor.
-- With an older threat_data (no BreaksChannel, no BREAKS_CHANNEL) the role rule is
-- used whatever opts.rule says. Rows found by the list carry kind (its effect:
-- "stun", "hex", "sleep", "fear", "taunt", "silence", "forced_move", "hidden"),
-- and their mod is nil when ABILITY_TO_THREAT has no row for the ability.
local RULES = { roles = true, breaks_channel = true, either = true }

local function has_list(TD)
    return type(TD.BreaksChannel) == "function" or type(TD.BREAKS_CHANNEL) == "table"
end

local function list_kind(TD, ab)
    if type(TD.BreaksChannel) == "function" then return TD.BreaksChannel(ab) end
    local t = TD.BREAKS_CHANNEL
    return type(t) == "table" and t[ab] or nil
end

-- [GUESS] the AbilityValues keys, in order, that name the radius a spell lands in
-- (7.42a names; the first one present with a value above 0 counts).
ChannelGate.AOE_KEYS = { "radius", "requiem_radius", "crush_radius", "stun_radius", "pull_radius",
                         "cast_radius", "light_strike_array_aoe", "aoe", "trap_radius",
                         "impact_radius", "destination_radius", "explosion_radius" }
-- [GUESS] the keys that name how far a line spell travels when it has no cast range
-- (Skewer "range", Mars's Spear "spear_range").
ChannelGate.LINE_KEYS = { "range", "spear_range", "travel_distance", "max_distance", "distance" }

local function first_value(AD, ab, keys, level)
    if not AD.Value then return nil end
    for _, k in ipairs(keys) do
        local v = tonumber(AD.Value(ab, k, level))
        if v and v > 0 then return v end
    end
    return nil
end

---L-030: how far from its caster a spell can reach a unit, from lib/ability_data
---(pure). A no-target spell reaches its radius (or its cast range when that is
---larger); a point spell with an area reaches its cast range plus its radius; a
---point spell with no cast range reaches the length of its line; any other
---spell reaches its cast range. nil when lib/ability_data has no row. [GUESS]
---until a field test: talents, facets, Aghanim's and the caster's own moves are
---not counted.
---@param ability string
---@param AD table     lib.ability_data module (Get, CastRange, Value)
---@param level integer|nil  default 4
---@return number|nil
function ChannelGate.AoeReach(ability, AD, level)
    local a = AD and AD.Get and AD.Get(ability)
    if not a then return nil end
    level = level or 4
    local cr = tonumber(AD.CastRange and AD.CastRange(ability, level)) or 0
    local beh = {}
    for _, b in ipairs(a.behavior or {}) do beh[b] = true end
    if beh.no_target then
        local rad = first_value(AD, ability, ChannelGate.AOE_KEYS, level) or 0
        return math.max(cr, rad)
    end
    if beh.point and beh.aoe then
        return cr + (first_value(AD, ability, ChannelGate.AOE_KEYS, level) or 0)
    end
    if beh.point and cr <= 0 then
        return first_value(AD, ability, ChannelGate.LINE_KEYS, level) or cr
    end
    return cr
end

---Every channel-breaking ability in a kit with its gate range, nil if the kit has none.
---@param abilities table|nil  hero_data HEROES[name].abilities (list of ability names)
---@param AD table             lib.ability_data module (CastRange + Get)
---@param TD table             lib.threat_data module (ABILITY_TO_THREAT + THREATS_ON_SELF)
---@param opts table|nil       L-030: { rule, gap_close, reach, max_range } (see above)
---@return table|nil  list of { ability = name, mod = modifier_name, range = number, ult = boolean|nil, kind = string|nil }
function ChannelGate.Breakers(abilities, AD, TD, opts)
    if not (abilities and AD and TD) then return nil end
    local rule = opts and RULES[opts.rule] and opts.rule or "roles"
    if rule ~= "roles" and not has_list(TD) then rule = "roles" end
    local use_roles = rule ~= "breaks_channel"
    local use_list = rule ~= "roles"
    local reach = opts and opts.reach
    local cap = opts and tonumber(opts.max_range)
    local out
    for _, ab in ipairs(abilities) do
        local mod = TD.ABILITY_TO_THREAT and TD.ABILITY_TO_THREAT[ab]
        local entry = mod and TD.THREATS_ON_SELF and TD.THREATS_ON_SELF[mod]
        -- E3c (run-77: Lina LSA + tester-reported Zeus Bolt broke channels ungated):
        -- the role taxonomy encodes SAVE semantics, not channel-break semantics -
        -- delayed_aoe/magic_burst entries can carry full stuns or ministuns. Entries
        -- tagged breaks_channel gate regardless of role.
        local by_role = use_roles and entry and (BREAKER_ROLES[entry.role] or entry.breaks_channel) and true or false
        local kind = use_list and list_kind(TD, ab) or nil
        local listed = kind ~= nil
            and ((opts and opts.gap_close) or not (entry and entry.role == "gap_close"))
        if by_role or listed then
            local r
            if reach == "aoe" then
                r = ChannelGate.AoeReach(ab, AD, 4)
            elseif type(reach) == "function" then
                local ok, v = pcall(reach, ab, AD, 4)
                r = ok and tonumber(v) or nil
            end
            if r == nil then r = tonumber(AD.CastRange and AD.CastRange(ab, 4)) or 0 end
            if r < 250 then r = 250 end   -- melee-range disables (Bash-class) still break on arrival
            if cap and r > cap then r = cap end
            -- ult flag (run-83): ultimates need hero level 6 - a pre-6 enemy CANNOT have
            -- this breaker skilled, and assume-ready over-gated (Necro Scythe deferred
            -- every Rearm in the laning phase). The caller owns the level read.
            local ad = AD.Get and AD.Get(ab)
            out = out or {}
            out[#out + 1] = { ability = ab, mod = mod, range = r,
                              ult = (ad and ad.type == "ultimate") or nil, kind = kind }
        end
    end
    return out
end

---Max cast range of any channel-breaking ability in a kit, nil if the kit has none.
---(Kept for E1 compatibility; now a thin max over Breakers.)
---@param opts table|nil  L-030: passed to Breakers
---@return number|nil
function ChannelGate.DisableRange(abilities, AD, TD, opts)
    local br = ChannelGate.Breakers(abilities, AD, TD, opts)
    if not br then return nil end
    local best
    for _, b in ipairs(br) do if not best or b.range > best then best = b.range end end
    return best
end

---E2 readiness stamps (pure; the hero owns the table + the clock).
---A stamp records an OBSERVED cast: the ability cannot be ready again before t + cd.
---ReadyAt answers "plausibly ready at time t?" - unstamped = assume ready (the
---conservative E1 default).
---@param stamps table       caller-owned { [caster_name] = { [ability] = expiry_t } }
---@param caster_name string
---@param ability string
---@param t number           observed cast time
---@param cd number           ability cooldown at the observed level
function ChannelGate.Stamp(stamps, caster_name, ability, t, cd)
    if not (stamps and caster_name and ability) then return end
    local c = stamps[caster_name]; if not c then c = {}; stamps[caster_name] = c end
    c[ability] = (t or 0) + (cd or 0)
end

---@return boolean  true when the ability is plausibly ready at time t
function ChannelGate.ReadyAt(stamps, caster_name, ability, t)
    local c = stamps and stamps[caster_name]
    local expiry = c and c[ability]
    return not expiry or (t or 0) >= expiry
end

-- LevelCleared defaults (run-83, user rule: "the disable ability level has to be checked
-- no matter the hero level"). ABIL_FRESH_S: a level-0 ability observation is trusted this
-- long - a banked skill point can be spent invisibly any time, so the window is short.
-- LVL_PACE_S: the FASTEST plausible leveling pace; aging a seen hero level by it
-- OVERESTIMATES their level, so the ult fact under-claims (the conservative direction).
ChannelGate.ABIL_FRESH_S = 25
ChannelGate.LVL_PACE_S   = 25

---Can this breaker be PROVEN unskilled at time t from level observations? (Pure; the
---hero owns the observation stamps.) Two facts, both age-guarded:
---  1. The ability itself was seen at level 0 recently - clears ANY breaker (basic or
---     ult; Lina LSA / Zeus Bolt class included).
---  2. The ULT fact: ultimates need hero level 6; the seen hero level aged at the
---     fastest-leveling bound still cannot have reached 6. Never clears basics.
---Unobserved = assume ready (the conservative E1 default).
---@param b table          Breakers entry ({ ability, ult, ... })
---@param obs table|nil    { abil = { lvl, t }|nil, hero = { lvl, t }|nil }
---@param t number         now
---@return boolean         true when the breaker provably cannot fire
function ChannelGate.LevelCleared(b, obs, t)
    if not (b and obs and t) then return false end
    local a = obs.abil
    if a and a.lvl == 0 and (t - (a.t or 0)) <= ChannelGate.ABIL_FRESH_S then return true end
    local h = obs.hero
    if b.ult and h and h.lvl and (h.lvl + (t - (h.t or 0)) / ChannelGate.LVL_PACE_S) < 6 then return true end
    return false
end

return ChannelGate
