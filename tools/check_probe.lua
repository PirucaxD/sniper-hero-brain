-- tools/check_probe.lua: runs probes/SniperProbe.lua against a small mock of
-- the game API and checks the lines it writes.
--
--   lua5.4 tools/check_probe.lua [--log=<path>]
--
-- --log writes every line the probe logged to a file, in the form the game
-- writes them, so tools/verify_scenarios.lua can be tried on it before a
-- lobby session.
--
-- Run it from the repository root. The probe is a lobby tool, so the game is
-- the only real test. What can be checked here is the part that would waste
-- a lobby session if it were wrong: every hook returns what the framework
-- needs, each probe group writes the lines the lobby sheet asks for, and an
-- engine call that throws or returns the wrong type costs a line of data,
-- never the script.
--
-- The mock is deliberately small. A unit is a plain table and each engine
-- call reads one field of it, so a scenario sets fields and calls hooks.

-- Copied into the game's scripts folder by mistake, this file must do
-- nothing: the game gives scripts no `arg` table.
if type(arg) ~= "table" then return {} end

local root, log_path
for _, a in ipairs(arg) do
    local p = a:match("^%-%-log=(.+)$")
    if p then log_path = p else root = a end
end
root = root or (arg[0] and arg[0]:match("^(.-)tools[/\\][^/\\]+$")) or ""
if root ~= "" and not root:match("[/\\]$") then root = root .. "/" end
package.path = root .. "?.lua;" .. package.path

-- The world

local T = 100.0                    -- the game clock the probe reads
local FRAME, TICK = 5000, 3000
local lines = {}                   -- every line the probe logged
local next_idx = 1
local units = {}
local menu = {}                    -- widgets and groups by their path

local function V(x, y) return { x = x, y = y, z = 128 } end

local function new_unit(u)
    u.idx = next_idx
    next_idx = next_idx + 1
    u.pos = u.pos or V(0, 0)
    u.yaw = u.yaw or 0
    u.hp = u.hp or 1000
    u.maxhp = u.maxhp or 1000
    if u.alive == nil then u.alive = true end
    u.mods = u.mods or {}
    u.abilities = u.abilities or {}
    u.items = u.items or {}
    u.states = u.states or {}
    units[#units + 1] = u
    return u
end

local function new_ability(name, a)
    a = a or {}
    a.name = name
    a.idx = next_idx
    next_idx = next_idx + 1
    a.level = a.level or 1
    a.cd = a.cd or 0
    a.specials = a.specials or {}
    return a
end

local function new_mod(name, m)
    m = m or {}
    m.name = name
    return m
end

local function dist(a, b)
    local dx, dy = a.pos.x - b.pos.x, a.pos.y - b.pos.y
    return math.sqrt(dx * dx + dy * dy)
end

-- The engine tables the probe reads

Logger = function()
    return { info = function(_, msg) lines[#lines + 1] = msg end }
end

Enum = {
    UnitOrder = {
        DOTA_UNIT_ORDER_MOVE_TO_POSITION = 1, DOTA_UNIT_ORDER_MOVE_TO_TARGET = 2,
        DOTA_UNIT_ORDER_ATTACK_MOVE = 3, DOTA_UNIT_ORDER_ATTACK_TARGET = 4,
        DOTA_UNIT_ORDER_CAST_POSITION = 5, DOTA_UNIT_ORDER_CAST_TARGET = 6,
        DOTA_UNIT_ORDER_CAST_TARGET_TREE = 7, DOTA_UNIT_ORDER_CAST_NO_TARGET = 8,
        DOTA_UNIT_ORDER_CAST_TOGGLE = 9, DOTA_UNIT_ORDER_HOLD_POSITION = 10,
        DOTA_UNIT_ORDER_TRAIN_ABILITY = 11, DOTA_UNIT_ORDER_STOP = 21,
        DOTA_UNIT_ORDER_MOVE_ITEM = 19, DOTA_UNIT_ORDER_CAST_TOGGLE_AUTO = 20,
        DOTA_UNIT_ORDER_VECTOR_TARGET_POSITION = 30, DOTA_UNIT_ORDER_MOVE_TO_DIRECTION = 33,
        DOTA_UNIT_ORDER_MOVE_RELATIVE = 39,
    },
    ModifierState = {
        MODIFIER_STATE_ROOTED = 0, MODIFIER_STATE_DISARMED = 1, MODIFIER_STATE_SILENCED = 3,
        MODIFIER_STATE_MUTED = 4, MODIFIER_STATE_STUNNED = 5, MODIFIER_STATE_HEXED = 6,
        MODIFIER_STATE_INVULNERABLE = 8, MODIFIER_STATE_MAGIC_IMMUNE = 9,
        MODIFIER_STATE_COMMAND_RESTRICTED = 20, MODIFIER_STATE_OUT_OF_GAME = 33,
        MODIFIER_STATE_DEBUFF_IMMUNE = 56,
    },
    TeamType = { TEAM_ENEMY = 0, TEAM_FRIEND = 1, TEAM_BOTH = 2 },
    GameActivity = { ACT_DOTA_IDLE = 1500, ACT_DOTA_RUN = 1502, ACT_DOTA_ATTACK = 1503,
                     ACT_DOTA_CAST_ABILITY_1 = 1510, ACT_DOTA_CAST_ABILITY_4 = 1513 },
    ModifierFunction = { MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE = 1,
                         MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE_UNIQUE = 2 },
}

local function path(...) return table.concat({ ... }, "/") end

Menu = {
    Find = function(...) return menu[path(...)] end,
    Create = function(...)
        local p = path(...)
        local g = { path = p }
        function g:Switch(label, default)
            local w = { v = default }
            function w:Get() return self.v end
            menu[p .. "/" .. label] = w
            return w
        end
        menu[p] = g
        return g
    end,
}

local local_hero = nil
local talent_learned = false

GlobalVars = {
    GetCurTime = function() return T end,
    GetFrameCount = function() return FRAME end,
    GetServerTick = function() return TICK end,
    GetIntervalPerTick = function() return 1 / 30 end,
    GetAbsFrameTime = function() return 1 / 60 end,
    GetMapName = function() return "maps/dota.vpk" end,
}
GameRules = { GetGameTime = function() return T - 0.02 end }

Entity = {
    GetIndex = function(e) return e.idx end,
    GetAbsOrigin = function(e) return e.pos end,
    GetHealth = function(e) return e.hp end,
    GetMaxHealth = function(e) return e.maxhp end,
    IsAlive = function(e) return e.alive end,
    IsDormant = function(e) return e.dormant == true end,
    GetTeamNum = function(e) return e.team end,
    GetClassName = function(e) return e.cls or "C_DOTA_BaseNPC" end,
    GetOwner = function(e) return e.owner end,
    GetRotationPYR = function(e) return 0, e.yaw, 0 end,
    GetUnitName = function(e) return e.name end,
}

local function related(u, team, tt)
    if tt == Enum.TeamType.TEAM_ENEMY then return u.team ~= team end
    if tt == Enum.TeamType.TEAM_FRIEND then return u.team == team end
    return true
end

local function in_radius(want_heroes)
    return function(pos, r, team, tt, omit_illusions, omit_dormant)
        local out = {}
        for _, u in ipairs(units) do
            local dx, dy = u.pos.x - pos.x, u.pos.y - pos.y
            if (not want_heroes or u.hero) and u.alive and related(u, team, tt)
               and math.sqrt(dx * dx + dy * dy) <= r
               and not (omit_illusions and u.illusion) and not (omit_dormant and u.dormant) then
                out[#out + 1] = u
            end
        end
        return out
    end
end

Heroes = {
    GetLocal = function() return local_hero end,
    GetAll = function()
        local out = {}
        for _, u in ipairs(units) do if u.hero then out[#out + 1] = u end end
        return out
    end,
    InRadius = in_radius(true),
}
NPCs = { InRadius = in_radius(false) }

NPC = {
    GetUnitName = function(u) return u.name end,
    IsHero = function(u) return u.hero == true end,
    IsIllusion = function(u) return u.illusion == true end,
    HasState = function(u, s) return u.states[s] == true end,
    GetAbility = function(u, name) return u.abilities[name] end,
    GetModifiers = function(u) return u.mods end,
    HasModifier = function(u, name)
        for _, m in ipairs(u.mods) do if m.name == name then return true end end
        return false
    end,
    GetItemByIndex = function(u, slot) return u.items[slot] end,
    GetBarriers = function(u) return u.barriers end,
    GetForwardVector = function(u)
        local r = math.rad(u.yaw)
        return V(math.cos(r), math.sin(r))
    end,
    IsRunning = function(u) return u.running == true end,
    GetTimeToFacePosition = function() return 0.13 end,
    GetTurnRate = function() return 0.7 end,
    GetMana = function() return 600 end,
    GetMoveSpeed = function(u) return u.ms or 300 end,
    GetCurrentLevel = function(u) return u.level or 25 end,
    GetBaseSpellAmp = function() return 5.5 end,
    GetModifierProperty = function() return 0 end,
    GetSpellAmplification = function() return 5.5 end,
    GetMinDamage = function() return 100 end,
    GetBonusDamage = function() return 88 end,
    GetTrueDamage = function() return 188 end,
    GetTrueMaximumDamage = function() return 194 end,
    GetMagicalArmorValue = function() return 0.25 end,
    GetPhysicalArmorValue = function() return 6 end,
    GetMagicalArmorDamageMultiplier = function() return 0.75 end,
    GetArmorDamageMultiplier = function() return 0.74 end,
    GetHealthRegen = function() return 4.5 end,
    GetCastRangeBonus = function() return 0 end,
    GetAttackRange = function(u) return u.atk_range or 550 end,
    GetAttackRangeBonus = function(u) return u.atk_bonus or 0 end,
    IsVisible = function(u) return u.dormant ~= true end,
}

Hero = {
    GetHurtAmount = function(u) return u.hurt or 0 end,
    GetLastHurtTime = function(u) return u.hurt_t or 0 end,
    TalentIsLearned = function() return talent_learned end,
    GetLastVisibleTime = function(u) return u.lvt end,
}

Ability = {
    GetName = function(a) return a.name end,
    GetCooldown = function(a) return a.cd end,
    GetCurrentCharges = function(a) return a.charges end,
    GetLevelSpecialValueFor = function(a, key) return a.specials[key] end,
    GetSpecialValueFor = function(a, key) return a.specials[key] end,
    GetDamage = function() return 0 end,
    GetLevel = function(a) return a.level end,
    IsInAbilityPhase = function(a) return a.phase == true end,
    GetCastPoint = function(a) return a.cp or 0 end,
    GetCastRange = function(a) return a.range or 0 end,
    IsHidden = function(a) return a.hidden == true end,
    IsActivated = function() return true end,
    IsCastable = function() return true end,
    GetCooldownLength = function(a) return a.cdlen or 0 end,
}

Modifier = {
    GetName = function(m) return m.name end,
    GetCaster = function(m) return m.caster end,
    GetAbility = function(m) return m.ability end,
    GetDuration = function(m) return m.dur or -1 end,
    GetDieTime = function(m) return m.die or 0 end,
    IsDebuff = function(m) return m.debuff == true end,
    GetThinkInterval = function(m) return m.think or 0 end,
    GetPreviousTick = function(m) return m.prev or 0 end,
}

-- The cast: Sniper, an ally, two enemies and a creep

local R = new_ability("sniper_assassinate", { level = 3, cd = 0, cp = 2, range = 3000, cdlen = 10,
    specials = { damage = 500, bonus_potency = 50, cooldown_reduction_on_kill = 10, attack_factor = 0 } })
local Q = new_ability("sniper_shrapnel", { level = 4, charges = 3, cp = 0.3,
    specials = { radius = 475, damage_delay = 1.2, shrapnel_damage = 75, duration = 10 } })
-- Take Aim at level 3; the mock's range bonus holds its passive (320).
local E = new_ability("sniper_take_aim", { level = 3,
    specials = { passive_attack_range_bonus = 320, active_attack_range_bonus = 225 } })
local E_STOP = new_ability("sniper_take_aim_stop", { hidden = true })
local KEEN = new_ability("sniper_keen_scope", { specials = { bonus_damage_for_range = 2.75,
                                                             bonus_damage_distance = 100 } })
local HS = new_ability("sniper_headshot", { level = 4, specials = { damage = 110, proc_chance = 40 } })
local TALENT = new_ability("special_bonus_unique_sniper_1", { level = 0, specials = { value = 150 } })
local PIKE = new_ability("item_hurricane_pike", { cd = 0, cp = 0 })
local SATANIC = new_ability("item_satanic", { cd = 0 })

local me = new_unit({ name = "npc_dota_hero_sniper", hero = true, team = 2, pos = V(0, 0), yaw = 0,
    abilities = { sniper_assassinate = R, sniper_shrapnel = Q, sniper_take_aim = E,
                  sniper_take_aim_stop = E_STOP, sniper_keen_scope = KEEN, sniper_headshot = HS,
                  special_bonus_unique_sniper_1 = TALENT },
    items = { [0] = PIKE, [1] = SATANIC } })
me.atk_bonus = 320
local ally = new_unit({ name = "npc_dota_hero_crystal_maiden", hero = true, team = 2, pos = V(-600, 0) })
local enemy = new_unit({ name = "npc_dota_hero_axe", hero = true, team = 3, pos = V(2000, 0), hp = 900 })
local far_enemy = new_unit({ name = "npc_dota_hero_pudge", hero = true, team = 3, pos = V(0, 2400) })
local creep = new_unit({ name = "npc_dota_creep_badguys_melee", team = 3, pos = V(1500, 300), hp = 550 })

menu[path("Heroes", "Hero List", "Sniper", "Extra Settings", "Hit & Run", "Enabled")] =
    { Get = function() return true end }
-- The brain's slider starts at 0, as it stood in the 298 test run.
local brain_verbosity = { v = 0 }
menu[path("Heroes", "Hero List", "Sniper", "Brain", "Diagnostics", "Log verbosity")] =
    { Get = function() return brain_verbosity.v end }

-- Checks

local passed, failed = 0, 0
local function check(name, ok, detail)
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and ("\n      " .. detail) or ""))
    end
end

local mark = 0
local function since_mark()
    local out = {}
    for i = mark + 1, #lines do out[#out + 1] = lines[i] end
    mark = #lines
    return out
end

-- Lines of one event that hold every key=value fragment given.
local function find(list, event, ...)
    local want = { ... }
    local out = {}
    for _, l in ipairs(list) do
        if l:sub(1, #event + 3) == event .. " | " then
            local all = true
            for _, frag in ipairs(want) do
                if not l:find("| " .. frag, 1, true) then all = false; break end
            end
            if all then out[#out + 1] = l end
        end
    end
    return out
end

local function expect(list, name, event, ...)
    local got = find(list, event, ...)
    local frags = table.concat({ ... }, ", ")
    check(name, #got > 0, "no " .. event .. " line with " .. (frags ~= "" and frags or "any keys")
        .. "; lines seen:\n      " .. table.concat(list, "\n      "))
    return got[1]
end

local function expect_none(list, name, event)
    local got = find(list, event)
    check(name, #got == 0, got[1])
end

-- Load

local cb = dofile(root .. "probes/SniperProbe.lua")
check("load: returns a callbacks table", type(cb) == "table")
for _, k in ipairs({ "OnUpdate", "OnUpdateEx", "OnPrepareUnitOrders", "OnAddUnitOrder", "OnUnitOrderAdded",
                     "OnKeyEvent", "OnModifierCreate", "OnModifierDestroy", "OnUnitAnimation",
                     "OnUnitAddGesture", "OnProjectile", "OnProjectileLoc", "OnTargetProjectileDestroy",
                     "OnLinearProjectileCreate", "OnEntityCreate", "OnParticleCreate", "OnParticleUpdate",
                     "OnEntityHurt", "OnNpcDying", "OnSetDormant", "OnGameEnd" }) do
    check("load: callback " .. k, type(cb[k]) == "function")
end
local l = since_mark()
expect(l, "load: probe_loaded with the menu", "probe_loaded", "menu=y")
check("load: nine switches", menu[path("Heroes", "Hero List", "Sniper", "Brain", "Lobby probes",
    "Q-01 Q-22 update rate, clocks, combo key share")] ~= nil)

local function tick(n, dt)
    for _ = 1, n or 1 do
        T = T + (dt or 1 / 30)
        FRAME = FRAME + 2
        TICK = TICK + 1
        cb.OnUpdate()
        cb.OnUpdateEx()
    end
end

-- No hero yet: the probe waits quietly.
tick(5)
check("no hero: no lines", #since_mark() == 0)

local_hero = me
tick(1)
l = since_mark()
expect(l, "boot: threat catalog counts from the synced lib", "probe_boot", "threat_rows=238",
    "threat_counter=264", "hr=on", "ow=?", "menu=y")
expect(l, "boot: the brain's log verbosity", "probe_boot", "verbosity=0", "ver=3")
expect(l, "boot: Take Aim stop at load", "probe_take_aim", "why=load", "stop=y", "hidden=y")
expect(l, "boot: his range and Take Aim's range values", "probe_take_aim", "why=load", "e_lvl=3", "rng=550",
    "rng_bonus=320", "kv_passive=320", "kv_active=225")

-- Verbosity: a line for each change, read once a second, none while it holds.
brain_verbosity.v = 3
tick(90)
l = since_mark()
expect(l, "verbosity: the change to 3", "probe_verbosity", "v=3", "was=0")
check("verbosity: one line for one change", #find(l, "probe_verbosity") == 1,
    table.concat(find(l, "probe_verbosity"), "\n"))

-- Rate (Q-01)

tick(40)
l = since_mark()
expect(l, "rate: one line a second", "probe_rate", "step_min=2", "step_max=2", "ipt=0.033", "combo=0.00")
-- The brain's combo key widget shows up late (its menu built after the
-- probe first looked); the probe finds it on a later try.
local combo_down = true
menu[path("Heroes", "Hero List", "Sniper", "Brain", "Core", "Combo key")] =
    { IsDown = function() return combo_down end }
tick(200)
l = since_mark()
expect(l, "rate: combo key found on a later try", "probe_rate", "combo=1.00")
combo_down = false

-- Hooks return what the framework needs, whatever they are given

for _, d in ipairs({ false, {}, { npc = me }, { npc = creep, order = 1 } }) do
    local arg1 = d or nil
    check("hooks: prepare returns true", cb.OnPrepareUnitOrders(arg1) == true)
    check("hooks: add returns true", cb.OnAddUnitOrder(arg1) == true)
end
check("hooks: key event returns true", cb.OnKeyEvent({ key = 1, event = 1 }) == true)
tick(31)

-- Orders (Q-02, Q-11, Q-12, Q-16, Q-18)

since_mark()
-- The player's move: prepared, then added.
local move = { npc = me, order = 1, position = V(-800, 40), queue = false, identifier = "", orderIssuer = 0 }
cb.OnPrepareUnitOrders(move)
cb.OnAddUnitOrder(move)
cb.OnUnitOrderAdded(move)
-- A built-in module's move: added, never prepared. Then the same move as
-- the player's, added a second time: one prepared order matches one add.
cb.OnAddUnitOrder({ npc = me, order = 1, position = V(300, 300), identifier = "", orderIssuer = 2 })
cb.OnAddUnitOrder({ npc = me, order = 1, position = V(-800, 40), identifier = "", orderIssuer = 2 })
-- The brain's Pike on the enemy: prepared with the brain's identifier; it goes out.
local pike = { npc = me, order = 6, target = enemy, ability = PIKE, position = V(0, 0),
               identifier = "sniper-l2-pike", orderIssuer = 2 }
cb.OnPrepareUnitOrders(pike)
cb.OnAddUnitOrder(pike)
PIKE.cd = 19.5
-- The brain's Satanic while duelled: prepared, refused by some script, so never added.
me.mods[#me.mods + 1] = new_mod("modifier_legion_commander_duel", { debuff = true })
cb.OnPrepareUnitOrders({ npc = me, order = 8, ability = SATANIC, position = V(0, 0),
                         identifier = "sniper-l2-satanic", orderIssuer = 2 })
tick(30)
l = since_mark()
expect(l, "orders: player's move prepared and added", "probe_order", "cb=add", "ord=move", "src=none",
    "prepared=y")
expect(l, "orders: built-in move added unprepared", "probe_order", "cb=add", "ord=move", "d=424",
    "prepared=n")
expect(l, "orders: a copy of the player's move is not his", "probe_order", "cb=add", "ord=move", "d=801",
    "issuer=2", "prepared=n")
expect(l, "orders: brain cast named", "probe_order", "cb=prep", "ord=cast_target", "src=brain",
    "id=sniper-l2-pike", "ab=item_hurricane_pike", "tgt=axe", "d=2000")
expect(l, "orders: Pike went out", "probe_cast", "ab=item_hurricane_pike", "fired=y", "rooted=n", "moved=0")
expect(l, "orders: Satanic in the duel did not", "probe_cast", "ab=item_satanic", "fired=n", "duel=y")
expect(l, "orders: Satanic never added", "probe_order_not_added", "ord=cast_none", "src=brain",
    "ab=item_satanic")
expect(l, "orders: per-second counts", "probe_orders", "prep=3", "prep_none=1", "prep_brain=2", "add=4",
    "add_none=3", "add_brain=1", "add_unprepared=2", "added=1")
table.remove(me.mods)
tick(31)
-- The count lands in the second the sweep runs, this one or the next.
for _, line in ipairs(since_mark()) do l[#l + 1] = line end
expect(l, "orders: the refused one counted", "probe_orders", "not_added=1")

-- Turn time (Q-15)

since_mark()
me.yaw = 0
cb.OnPrepareUnitOrders({ npc = me, order = 1, position = V(-1000, 0), identifier = "" })
-- A built-in order while he turns, then the turn itself at 0.7 rad per tick.
cb.OnAddUnitOrder({ npc = me, order = 4, target = enemy, position = V(0, 0), identifier = "" })
for _ = 1, 20 do
    me.yaw = math.min(180, me.yaw + 40)
    tick(1)
end
l = since_mark()
expect(l, "turn: measured with the native switches", "probe_turn", "a0=180", "t2=0.167", "api=0.130",
    "hr=on", "ow=?", "others=1")
check("turn: reaches 11.5 degrees before 2", (find(l, "probe_turn")[1] or ""):find("t11=0%.1") ~= nil,
    find(l, "probe_turn")[1])

-- Threats (Q-04, Q-06, Q-07, Q-14, Q-20, Q-23, Q-24)

since_mark()
local silence = new_mod("modifier_silencer_global_silence", { caster = enemy, debuff = true, dur = 4.5,
                                                               die = T + 4.5 })
me.mods[#me.mods + 1] = silence
me.states[Enum.ModifierState.MODIFIER_STATE_SILENCED] = true
cb.OnModifierCreate(me, silence)
tick(3)
table.remove(me.mods)
me.states[Enum.ModifierState.MODIFIER_STATE_SILENCED] = nil
cb.OnModifierDestroy(me, silence)
local stun = new_mod("modifier_lion_impale", { caster = far_enemy, debuff = true })
cb.OnModifierCreate(ally, stun)
local charge = new_mod("modifier_spirit_breaker_charge_of_darkness_vision", { caster = far_enemy })
cb.OnModifierCreate(ally, charge)
local phase = new_mod("modifier_puck_phase_shift", { caster = enemy })
cb.OnModifierCreate(enemy, phase)
cb.OnModifierCreate(far_enemy, new_mod("modifier_item_phase_boots_active"))   -- not watched: no line
enemy.yaw = 180
cb.OnUnitAnimation({ unit = enemy, activity = 1513, sequenceName = "cast4_laguna", castpoint = 0.45,
                     playbackRate = 1 })
cb.OnUnitAnimation({ unit = enemy, activity = 1503, sequenceName = "attack", castpoint = 0.3 })
cb.OnUnitAddGesture({ npc = far_enemy, activity = 1510, sequenceName = "pudge_hook_throw", slot = 2,
                      playbackRate = 1 })
cb.OnLinearProjectileCreate({ source = enemy, name = "mirana_arrow", velocity = V(-857, 0),
                              distance = 3000 })
me.hp = 700
tick(1)
me.hp = 1000
enemy.states[Enum.ModifierState.MODIFIER_STATE_MAGIC_IMMUNE] = true
enemy.states[Enum.ModifierState.MODIFIER_STATE_DEBUFF_IMMUNE] = true
enemy.mods[#enemy.mods + 1] = new_mod("modifier_black_king_bar_immune")
tick(5)
l = since_mark()
expect(l, "threats: silence on him", "probe_mod_me", "ev=create", "mod=modifier_silencer_global_silence",
    "caster=axe", "dur=4.50", "debuff=y", "st=silenced")
expect(l, "threats: silence ends", "probe_mod_me", "ev=destroy", "since=0.10")
expect(l, "threats: ally disabled near him", "probe_mod_ally", "unit=crystal_maiden",
    "mod=modifier_lion_impale", "d_me=600", "debuff=y")
expect(l, "threats: Charge mark on the ally", "probe_mod_hero", "unit=crystal_maiden",
    "mod=modifier_spirit_breaker_charge_of_darkness_vision", "enemy=n")
expect(l, "threats: Phase Shift on the enemy", "probe_mod_hero", "unit=axe", "enemy=y")
check("threats: unwatched enemy buff ignored",
    #find(l, "probe_mod_hero", "mod=modifier_item_phase_boots_active") == 0)
expect(l, "threats: cast animation, facing him", "probe_anim", "unit=axe", "seq=cast4_laguna", "act=1513",
    "cp=0.45", "d=2000", "face=0")
check("threats: attack animation ignored", #find(l, "probe_anim", "seq=attack") == 0)
expect(l, "threats: Hook gesture", "probe_gesture", "unit=pudge", "seq=pudge_hook_throw", "slot=2")
expect(l, "threats: line projectile", "probe_linear", "src=axe", "name=mirana_arrow", "spd=857")
expect(l, "threats: big hit on him", "probe_hp_me", "hp=700", "dhp=-300")
expect(l, "threats: BKB, both states", "probe_immune", "unit=axe", "mi=y", "di=y",
    "mods=modifier_black_king_bar_immune")
enemy.states = {}
enemy.mods = {}

-- A charge of his own: the enemy's speed from his position (v7 playbook)

since_mark()
local CHARGE = new_ability("spirit_breaker_charge_of_darkness", { level = 3 })
local bara = new_unit({ name = "npc_dota_hero_spirit_breaker", hero = true, team = 3, pos = V(0, 4200),
                        ms = 690 })
local run = new_mod("modifier_spirit_breaker_charge_of_darkness", { caster = bara, ability = CHARGE })
cb.OnModifierCreate(bara, run)
for _ = 1, 60 do
    bara.pos = V(0, bara.pos.y - 23)          -- 23 units a frame at 30 frames: 690 a second
    tick(1)
end
cb.OnModifierDestroy(bara, run)
bara.pos = V(9000, 9000)
l = since_mark()
expect(l, "charge: start beyond 3,000", "probe_mover", "ev=start", "unit=spirit_breaker", "lvl=3",
    "ms=690", "d_me=4200", "dormant=n")
expect(l, "charge: speed from the position", "probe_mover", "ev=move", "spd=690", "lvl=3")
expect(l, "charge: end with the average", "probe_mover", "ev=end", "path=1380", "avg=690")
check("charge: the target's mark is no mover", #find(l, "probe_mover", "vision") == 0)
check("charge: its start past 3,000 has no watched line",
    #find(l, "probe_mod_hero", "ev=create", "unit=spirit_breaker") == 0)
expect(l, "charge: its end inside 3,000 has one, with level and speed", "probe_mod_hero", "ev=destroy",
    "unit=spirit_breaker", "lvl=3", "ms=690")

-- Tusk's Snowball (v7 playbook): his marks, his windup, the roll and its end

since_mark()
local SNOWBALL = new_ability("tusk_snowball", { level = 3 })
local tusk = new_unit({ name = "npc_dota_hero_tusk", hero = true, team = 3, pos = V(0, 1250), ms = 625 })
cb.OnUnitAnimation({ unit = tusk, activity = 1504, sequenceName = "snowball_windup", castpoint = 0.1,
                     playbackRate = 1 })
cb.OnModifierCreate(me, new_mod("modifier_tusk_snowball_visible", { caster = tusk, debuff = true }))
tick(15)                                       -- half a second of windup
local roll = new_mod("modifier_tusk_snowball_movement", { caster = tusk, ability = SNOWBALL })
cb.OnModifierCreate(tusk, roll)
cb.OnProjectile({ source = tusk, target = me, ability = SNOWBALL, moveSpeed = 625, isAttack = false,
                  handle = 90, maxImpactTime = 0 })
for _ = 1, 60 do
    tusk.pos = V(0, tusk.pos.y - 625 / 30)     -- 625 a second
    tick(1)
end
cb.OnTargetProjectileDestroy({ handle = 90 })
cb.OnModifierCreate(me, new_mod("modifier_tusk_snowball_target", { caster = tusk, debuff = true }))
cb.OnModifierDestroy(tusk, roll)
-- One at an ally, and an end event whose start the probe never saw.
cb.OnProjectile({ source = tusk, target = ally, ability = SNOWBALL, moveSpeed = 625, isAttack = false,
                  handle = 91 })
cb.OnModifierCreate(ally, new_mod("modifier_tusk_snowball_target", { caster = tusk, debuff = true }))
tick(3)
cb.OnTargetProjectileDestroy({ handle = 91 })
cb.OnTargetProjectileDestroy({ handle = 4242 })
-- Projectiles to a spot come through their own callback: his, then Tusk's.
cb.OnProjectileLoc({ source = me, sourceLoc = V(0, 0), targetLoc = V(300, 400), moveSpeed = 1200,
                     isAttack = false, name = "spot_test" })
cb.OnProjectileLoc({ source = tusk, sourceLoc = V(0, 0), targetLoc = V(0, 300), moveSpeed = 900,
                     isAttack = false })
tusk.pos = V(9000, 9000)
l = since_mark()
expect(l, "snowball: the cast animation", "probe_anim", "unit=tusk", "d=1250")
expect(l, "snowball: a mark on him, with its caster", "probe_mod_me", "ev=create",
    "mod=modifier_tusk_snowball_visible", "caster=tusk")
expect(l, "snowball: Tusk's own modifier, with its level", "probe_mod_hero", "ev=create", "unit=tusk",
    "mod=modifier_tusk_snowball_movement", "lvl=3", "d_me=1250")
expect(l, "snowball: the roll is followed", "probe_mover", "ev=start", "unit=tusk", "lvl=3")
expect(l, "snowball: the roll's speed", "probe_mover", "ev=move", "unit=tusk", "spd=625")
expect(l, "snowball: the roll's average", "probe_mover", "ev=end", "unit=tusk", "path=1250", "avg=625")
expect(l, "snowball: launch", "probe_proj", "src=tusk", "tgt=sniper", "ab=tusk_snowball", "spd=625",
    "d_src=1250", "d_tgt=1250", "at_me=y")
expect(l, "snowball: its end, with the flight", "probe_proj_end", "src=tusk", "ab=tusk_snowball",
    "flight=2.000", "d0=1250", "avg=625", "at_me=y")
expect(l, "snowball: the mark at the end", "probe_mod_me", "ev=create", "mod=modifier_tusk_snowball_target")
expect(l, "snowball: a mark on an ally", "probe_mod_hero", "ev=create", "unit=crystal_maiden",
    "mod=modifier_tusk_snowball_target", "caster=tusk")
expect(l, "snowball: at an ally", "probe_proj_end", "tgt=crystal_maiden", "d0=600", "at_me=n")
check("snowball: an end it never saw start has no line", #find(l, "probe_proj_end") == 2)
expect(l, "spot: his own", "probe_proj_me", "kind=loc", "name=spot_test", "spd=1200", "d=500")
expect(l, "spot: an enemy's", "probe_proj", "kind=loc", "src=tusk", "spd=900", "d=300", "spot_me=300")

-- Take Aim (Q-17) and Assassinate at range (Q-19)

-- A new level of Take Aim raises its passive range: one line, read once in
-- half a second, and none while the level holds.
since_mark()
E.level = 4
E.specials.passive_attack_range_bonus, E.specials.active_attack_range_bonus = 400, 300
me.atk_bonus = 400
tick(20)
l = since_mark()
expect(l, "take aim: a new level", "probe_take_aim", "why=level", "e_lvl=4", "rng=550", "rng_bonus=400",
    "kv_passive=400", "kv_active=300")
tick(20)
l = since_mark()
check("take aim: one line for one new level", #find(l, "probe_take_aim") == 0,
    #find(l, "probe_take_aim") .. " more")

-- The passive range bonus comes when the skill is learned and stays; only
-- the _bonus modifier means Take Aim is running.
since_mark()
local ta_passive = new_mod("modifier_sniper_take_aim")
me.mods[#me.mods + 1] = ta_passive
cb.OnModifierCreate(me, ta_passive)
tick(2)
expect_none(since_mark(), "take aim: the passive alone is not Take Aim", "probe_take_aim")
local ta = new_mod("modifier_sniper_take_aim_bonus")
me.mods[#me.mods + 1] = ta
E_STOP.hidden = false
me.ms = 105
me.atk_bonus = 700
cb.OnModifierCreate(me, ta)
tick(2)
table.remove(me.mods)
E_STOP.hidden = true
me.ms = 300
me.atk_bonus = 400
cb.OnModifierDestroy(me, ta)
tick(2)
-- R aimed at the enemy, who runs out to 3,300 behind a magic barrier; the
-- aim completes.
enemy.barriers = { physical = { total = 0, current = 0 }, magic = { total = 400, current = 400 },
                   all = { total = 0, current = 0 } }
cb.OnPrepareUnitOrders({ npc = me, order = 6, target = enemy, ability = R, position = V(0, 0),
                         identifier = "sniper-l1-r" })
R.phase = true
for i = 1, 60 do
    enemy.pos = V(2000 + i * 22, 0)
    tick(1)
end
R.phase = false
R.cd = 10
cb.OnProjectile({ source = me, target = enemy, ability = R, moveSpeed = 2500, isAttack = false,
                  name = "sniper_assassinate", handle = 77, maxImpactTime = T + 1.3 })
tick(8)
l = since_mark()
expect(l, "take aim: on, stop shown, slowed", "probe_take_aim", "why=on", "hidden=n", "ms=105",
    "ta_mods=modifier_sniper_take_aim,modifier_sniper_take_aim_bonus")
expect(l, "take aim: off", "probe_take_aim", "why=off", "hidden=y", "ms=300")
expect(l, "take aim: the range with the buff", "probe_take_aim", "why=on", "rng=550", "rng_bonus=700",
    "kv_active=300")
expect(l, "take aim: the range after it", "probe_take_aim", "why=off", "rng=550", "rng_bonus=400")
expect(l, "R: aim starts", "probe_r_cast", "ev=start", "n=1", "tgt=axe", "src=brain", "range=3000")
expect(l, "R: aim ends past 3,000 and fires", "probe_r_cast", "ev=end", "n=1", "launched=y", "aim=2.00",
    "d0=2022", "d_end=3320")

-- His other projectiles: the grenade's speed, whichever way it flies (v7 playbook)

local GRENADE = new_ability("sniper_concussive_grenade", { level = 1 })
local ETHEREAL = new_ability("item_ethereal_blade", { cd = 0 })
since_mark()
-- The grenade is a point cast: no target, only the spot it flies to.
cb.OnProjectile({ source = me, target_loc = V(480, 360), ability = GRENADE, moveSpeed = 2500,
                  isAttack = false, name = "sniper_concussive_grenade", handle = 78, maxImpactTime = T + 0.24 })
cb.OnProjectile({ source = me, target = ally, ability = ETHEREAL, moveSpeed = 1275, isAttack = false,
                  name = "item_ethereal_blade", handle = 80, maxImpactTime = T + 0.47 })
cb.OnProjectile({ source = me, target = enemy, isAttack = true, moveSpeed = 3000, handle = 79 })
cb.OnLinearProjectileCreate({ source = me, name = "sniper_grenade_line", velocity = V(0, 2500),
                              distance = 900 })
local g = since_mark()
expect(g, "grenade: tracking projectile to a spot", "probe_proj_me", "ab=sniper_concussive_grenade",
    "spd=2500", "tgt=-", "d=600", "impact_in=0.240")
expect(g, "his projectile at a unit", "probe_proj_me", "ab=item_ethereal_blade", "spd=1275",
    "tgt=crystal_maiden", "d=600", "impact_in=0.470")
check("grenade: his attacks are not logged", #find(g, "probe_proj_me", "spd=3000") == 0)
expect(g, "grenade: line projectile", "probe_linear_me", "name=sniper_grenade_line", "spd=2500",
    "dist=900")
for _, line in ipairs(g) do l[#l + 1] = line end

-- The shot

expect(l, "shot: launch line", "probe_shot", "ev=launch", "n=1", "tgt=axe", "d=3320", "lvl=25", "r_lvl=3",
    "dmg_special=500", "dmg_svf=500", "talent=n", "talent_api=n", "talent_val=150", "potency=50",
    "amp_base=5.50", "keen=2.750", "keen_dist=100", "hs_lvl=4", "hs_dmg=110", "take_aim=n",
    "items=hurricane_pike,satanic", "mmul=0.750", "pmul=0.740", "bar=p0/m400/a0", "impact_in=1.300")
tick(10)
enemy.hp = 600
enemy.barriers.magic.current = 0
cb.OnEntityHurt({ source = me, target = enemy, ability = R, damage = 375 })
cb.OnEntityHurt({ source = me, target = enemy, ability = R, damage = 300 })
cb.OnModifierCreate(enemy, new_mod("modifier_sniper_headshot_slow"))
cb.OnTargetProjectileDestroy({ handle = 77, location = V(3320, 10) })
tick(1)
enemy.hp = 0
enemy.alive = false
cb.OnNpcDying(enemy)
R.cd = 0
tick(30)
l = since_mark()
expect(l, "shot: health read per update", "probe_shot_hp", "n=1", "hp=600", "dhp=-300", "bar=p0/m0/a0")
expect(l, "shot: first hit", "probe_shot_hit", "n=1", "hit=1", "dmg=375.00",
    "ab=sniper_assassinate", "d=3320", "bar=p0/m0/a0")
expect(l, "shot: second hit", "probe_shot_hit", "hit=2", "dmg=300.00")
expect(l, "shot: Headshot's slow on the target", "probe_shot_mod", "n=1", "ev=create",
    "mod=modifier_sniper_headshot_slow")
expect(l, "shot: impact", "probe_shot", "ev=impact", "d=3320", "miss=10")
expect(l, "shot: end", "probe_shot", "ev=end", "hp0=900", "hp1=0", "lost=900", "hits=2", "alive=n")
expect(l, "shot: kill refund", "probe_r_kill", "n=1", "r_lvl=3", "cd_now=0.00", "cut_value=10")
enemy.alive, enemy.hp, enemy.barriers, enemy.pos = true, 900, nil, V(2000, 0)

-- Shrapnel zones

since_mark()
cb.OnPrepareUnitOrders({ npc = me, order = 5, ability = Q, position = V(1500, 300), identifier = "" })
tick(2)
Q.charges = 2
tick(1)
local shard = new_unit({ name = "npc_dota_thinker", team = 2, pos = V(1510, 290), cls = "C_DOTA_BaseNPC",
                         owner = me })
cb.OnEntityCreate(shard)
cb.OnParticleCreate({ index = 12, name = "sniper_shrapnel", fullName = "particles/sniper_shrapnel.vpcf",
                      entity = shard })
cb.OnParticleUpdate({ index = 12, controlPoint = 0, position = V(1500, 300) })
cb.OnParticleUpdate({ index = 99, controlPoint = 0, position = V(0, 0) })     -- not a Shrapnel one
tick(10)
local slow = new_mod("modifier_sniper_shrapnel_slow", { think = 1, prev = T })
creep.mods[#creep.mods + 1] = slow
cb.OnModifierCreate(creep, slow)
creep.hp = 494
tick(1)
cb.OnEntityHurt({ source = me, target = creep, ability = Q, damage = 56 })
-- A second zone on the same spot, then a tick from both.
cb.OnPrepareUnitOrders({ npc = me, order = 5, ability = Q, position = V(1500, 300), identifier = "" })
Q.charges = 1
tick(1)
creep.mods[#creep.mods + 1] = new_mod("modifier_sniper_shrapnel_slow")
creep.hp = 382
tick(1)
l = since_mark()
expect(l, "zone: cast seen from the charge", "probe_zone", "n=1", "ev=cast", "x=1500", "y=300",
    "charges=2", "radius=475", "delay=1.20")
expect(l, "zone: the game's entity near the spot", "probe_zone_ent", "n=1", "name=thinker", "d_spot=14",
    "owner=sniper")
expect(l, "zone: particle", "probe_zone_particle", "n=1", "idx=12", "name=sniper_shrapnel", "ent=thinker")
expect(l, "zone: particle spot", "probe_zone_particle_cp", "idx=12", "cp=0", "x=1500", "d_spot=0")
check("zone: other particles ignored", #find(l, "probe_zone_particle_cp", "idx=99") == 0)
expect(l, "zone: modifier on the creep", "probe_zone_mod", "n=1", "ev=create", "unit=creep_badguys_melee",
    "mod=modifier_sniper_shrapnel_slow", "think=1.00")
expect(l, "zone: a tick", "probe_zone_hp", "unit=creep_badguys_melee", "zones=1@0", "ages=0.37", "dhp=-56",
    "smods=1", "prev_tick=")
expect(l, "zone: hit with unsafe mode", "probe_zone_hit", "n=1", "unit=creep_badguys_melee", "dmg=56.00")
expect(l, "zone: two zones over him", "probe_zone_hp", "zones=2@0,1@0", "dhp=-112", "smods=2")
tick(400)
l = since_mark()
expect(l, "zone: the first ends after 12.5 s", "probe_zone", "n=1", "ev=end", "drops=2")
expect(l, "zone: the second", "probe_zone", "n=2", "ev=end", "drops=1")
creep.mods = {}

-- Fog (Q-10)

since_mark()
far_enemy.dormant = true
far_enemy.lvt = T - 0.5
cb.OnSetDormant(far_enemy, 1)
tick(10)
l = since_mark()
expect(l, "fog: into the fog", "probe_fog", "unit=pudge", "dormant=y", "lvt_type=number", "visible=n")
expect(l, "fog: dormancy callback", "probe_dormant", "unit=pudge", "type=1")
far_enemy.lvt = nil
tick(70)
l = since_mark()
expect(l, "fog: a nil read is shown as nil", "probe_fog", "unit=pudge", "lvt_type=nil", "age_cur=?")
far_enemy.dormant = false
tick(10)
expect(since_mark(), "fog: out of the fog", "probe_fog", "unit=pudge", "dormant=n")

-- Engine calls that fail

since_mark()
NPC.GetModifiers = function() error("renamed") end
cb.OnModifierCreate(me, new_mod("modifier_test_after_rename"))
tick(3)
local saved_origin = Entity.GetAbsOrigin
Entity.GetAbsOrigin = function() return 5 end            -- a number where a vector belongs
cb.OnPrepareUnitOrders({ npc = me, order = 1, position = V(10, 10), identifier = "" })
tick(3)
Entity.GetAbsOrigin = saved_origin
NPC.GetModifiers = function(u) return u.mods end
tick(40)
l = since_mark()
expect(l, "errors: a throwing call costs a field", "probe_mod_me", "mod=modifier_test_after_rename")
expect(l, "errors: a wrong type is logged where it happened", "probe_error", "where=")
local errs = find(l, "probe_error")
check("errors: each place reports once in 5 s", #errs <= 8, table.concat(errs, "\n      "))
expect(l, "errors: the probe keeps running", "probe_rate")

-- The line budget

since_mark()
for _ = 1, 150 do cb.OnLinearProjectileCreate({ source = enemy, name = "spam", velocity = V(1, 0) }) end
-- Past the next second, when the count is written.
tick(70)
l = since_mark()
local kept = #find(l, "probe_linear")
check("budget: at most 80 lines in a second", kept <= 80 and kept >= 70, kept)
-- Other lines can share that second, so the count is at least the spam that
-- was not kept.
local dropped = expect(l, "budget: the rest are counted", "probe_dropped")
local n_dropped = dropped and tonumber(dropped:match("lines=(%d+)"))
check("budget: every line past the budget is counted", n_dropped ~= nil and n_dropped >= 150 - kept,
    tostring(n_dropped) .. " counted, " .. kept .. " kept")

-- Switches

menu[path("Heroes", "Hero List", "Sniper", "Brain", "Lobby probes",
    "Lobby probes (log only, sends no orders)")].v = false
tick(40)
since_mark()
cb.OnModifierCreate(me, silence)
cb.OnPrepareUnitOrders(move)
tick(40)
l = since_mark()
check("switches: master off silences the probe", #l == 0, table.concat(l, "\n      "))
check("switches: hooks still return true", cb.OnPrepareUnitOrders(move) == true)

-- End of the game

cb.OnGameEnd()
expect(since_mark(), "end: totals", "probe_end", "shots=1", "zones=2")

-- No line may carry a float with more digits than the probe means to give.
local long = {}
for _, line in ipairs(lines) do
    if line:find("%d%.%d%d%d%d") then long[#long + 1] = line end
end
check("format: numbers are rounded", #long == 0, long[1])

if log_path then
    local f = assert(io.open(log_path, "w"))
    for _, line in ipairs(lines) do f:write("[INFO] [SniperProbe] ", line, "\n") end
    f:close()
end

print(string.format("check_probe: %d passed, %d failed, %d lines logged", passed, failed, #lines))
os.exit(failed == 0 and 0 or 1)
