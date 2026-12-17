-- SniperProbe.lua: measurements for one lobby session with the Sniper brain.
--
-- A second script that runs beside Sniper.lua and only writes to the debug
-- log. It sends no orders and touches none of the brain's state. Its order
-- and key callbacks always return true, every engine call goes through
-- pcall, and an error inside a callback is logged and swallowed, so a
-- renamed API costs a line of data, never the session.
--
-- Install: copy this file next to Sniper.lua (C:\Umbrella\scripts\). The
-- switches sit at Heroes > Hero List > Sniper > Brain > Lobby probes, all on
-- by default. Take the file out after the session: it is a measuring tool,
-- not part of the brain.
--
-- Every line reads `probe_<name> | t=<game clock> | key=value | ...`. The
-- lobby sheet says which line answers which question. The questions are the
-- probe rows Q-01 to Q-24 of the unified Sniper review, plus the shot and
-- zone measures of the v7 plan:
--
--   rate       Q-01 Q-22   update calls per second, frame counter step,
--                     clocks, and how much of each second the combo key is held
--   orders     Q-02 Q-03 Q-05 Q-11 Q-12 Q-16 Q-18
--                     every order on Sniper in the three order hooks, who sent
--                     it, whether it was added, and for each cast whether it
--                     went out (cooldown or charge moved)
--   threats    Q-04 Q-06 Q-07 Q-08 Q-09 Q-14 Q-20 Q-23 Q-24
--                     modifiers on him, debuffs on allies near him, enemy
--                     cast animations and gestures, enemy immunity states,
--                     big health drops on him, how fast an enemy moves
--                     under a charge of his own (Charge of Darkness, the
--                     Snowball's roll), and how long an enemy spell that
--                     flies takes to land
--   turn       Q-15   time from a move order to facing the spot
--   abilities  Q-13 Q-17 Q-19   each Assassinate aim from start to end; Take
--                     Aim's stop ability and his speed with it on; his attack
--                     range as the API gives it, with Take Aim's range values;
--                     the speed of his own projectiles (the grenade)
--   shot       v7     each Assassinate: what the shot model needs to predict
--                     it, each hit, and the cooldown after a kill
--   zone       v7     each Shrapnel: what the game creates for it, and when
--                     and how much each unit in it loses
--   fog        Q-10   what Hero.GetLastVisibleTime returns, in and out of fog
--
-- Q-21 (are the brain's status labels visible with the menu closed) has no
-- line: it is a look at the screen.
--
-- probe_boot also carries the brain's Log verbosity (Brain > Diagnostics),
-- and probe_verbosity marks each change of it. Most runs read the brain's
-- own lines, and at 0 it writes none of them.
--
-- Two framework rules shape the code. The script sandbox has no _G, so
-- engine tables are read as plain globals. And this file must not name the
-- environment table explicitly: UCZone's parser refuses the whole file.

local LOG = Logger("SniperProbe")
local VERSION = "3"

local HERO = "npc_dota_hero_sniper"
local AB = {
    R = "sniper_assassinate", Q = "sniper_shrapnel", E = "sniper_take_aim",
    D = "sniper_concussive_grenade", E_STOP = "sniper_take_aim_stop",
    KEEN = "sniper_keen_scope", HS = "sniper_headshot",
    -- +150 Assassinate damage. Sniper.lua reads the same name; the 7.42a
    -- data ties it to the ability's `damage` value.
    R_TALENT = "special_bonus_unique_sniper_1",
}
-- Take Aim while it runs. The plain modifier_sniper_take_aim is its passive
-- range bonus, on him from the moment the skill is learned (298 test run).
local TA_ACTIVE = "modifier_sniper_take_aim_bonus"
-- lib/order.lua tags every brain order "<hero>-<layer>-<intent>".
local BRAIN_ID = "sniper-"

-- What a cast or push looks like to the probe. A self push moves him, so
-- the cast check also reports how far he went (Q-16: rooted or not).
local PUSHERS = { [AB.D] = true, item_force_staff = true, item_hurricane_pike = true }

-- Modifier names worth a line on any hero within 3,000, ally or enemy, when
-- they come and when they go. Substrings, so a name the catalog guessed
-- wrong still shows up.
local WATCH = {
    "black_king_bar", "phase_shift", "charge_of_darkness", "duel", "global_silence",
    "swift_slash", "omni_slash", "blade_fury", "meat_hook", "laguna", "finger_of_death",
    "shallow_grave", "false_promise", "aeon_disk", "lotus", "hex", "sheep", "voodoo",
    "snowball",
}
local IMMUNE_WORDS = { "immune", "black_king_bar", "repel", "aeon" }
-- Watched names that carry the hero who cast them on himself. The probe
-- follows his speed while it lasts (probe_mover).
local MOVER_WORDS = { "charge_of_darkness", "snowball_movement" }

-- At most this many lines a second for the whole script; the rest are
-- counted and reported as probe_dropped.
local LINES_PER_S = 80
local ORDER_LINES_PER_S = 12        -- per order hook
local ANIM_LINES_PER_UNIT_S = 4

-- The probe's state lives in one table.
local P = {
    me = nil, on = {}, on_next = 0, booted = false, calls = 0,
    input_t = -99,
    checks = {}, check_last = {},
    prep_recent = {},
    orders = { sec = -1 },
    anim_cap = {},
    eproj = {},
    verbosity = nil, verbosity_next = 0,
    mod_born = {}, immune = {}, immune_next = 0,
    hp_last = nil, movers = {},
    turn = nil,
    r_ab = nil, q_ab = nil, ab_next = 0,
    r_order = nil, r_cast = nil, r_cast_n = 0, r_launch_t = nil,
    add_seen = false,
    ta = { active = false, hidden = nil, next = 0, e_lvl = nil, lvl_next = 0 },
    shot = nil, shot_n = 0,
    q_order = nil, q_charges = nil, zones = {}, zone_n = 0, zone_hp = {},
    zone_ents = {}, zone_particles = {},
    fog = {}, fog_next = 0,
    err = {}, lines = { sec = -1, n = 0, dropped = 0, total = 0 },
}

local function call(f, ...)
    if type(f) ~= "function" then return nil end
    local ok, a, b, c = pcall(f, ...)
    if ok then return a, b, c end
    return nil
end

local function now() return call(GlobalVars.GetCurTime) or 0 end

local function f0(x) return type(x) == "number" and string.format("%.0f", x) or "?" end
local function f2(x) return type(x) == "number" and string.format("%.2f", x) or "?" end
local function f3(x) return type(x) == "number" and string.format("%.3f", x) or "?" end
local function yn(b)
    if b == nil then return "?" end
    return b and "y" or "n"
end

-- One log line: the event, the clock, then key=value pairs in the order
-- given. A nil value drops its pair, so optional fields cost nothing.
local function plog(event, ...)
    local t = now()
    local L = P.lines
    local sec = math.floor(t)
    if sec ~= L.sec then
        if L.dropped > 0 then
            LOG:info("probe_dropped | t=" .. f3(t) .. " | lines=" .. L.dropped)
        end
        L.sec, L.n, L.dropped = sec, 0, 0
    end
    if L.n >= LINES_PER_S then
        L.dropped = L.dropped + 1
        return
    end
    L.n, L.total = L.n + 1, L.total + 1
    local parts = { event, "t=" .. f3(t) }
    local n = select("#", ...)
    for i = 1, n - 1, 2 do
        local k, v = select(i, ...)
        if v ~= nil then parts[#parts + 1] = k .. "=" .. tostring(v) end
    end
    LOG:info(table.concat(parts, " | "))
end

local function report_error(where, err)
    local t = now()
    local last = P.err[where]
    if last ~= nil and t - last < 5 then return end
    P.err[where] = t
    LOG:info("probe_error | t=" .. f3(t) .. " | where=" .. where .. " | err=" .. tostring(err))
end

local function guard(where, fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then report_error(where, err) end
    end
end

-- Menu

local SWITCHES = {
    { "master", "Lobby probes (log only, sends no orders)" },
    { "rate", "Q-01 Q-22 update rate, clocks, combo key share" },
    { "orders", "Orders and casts: Q-02 Q-03 Q-05 Q-11 Q-12 Q-16 Q-18" },
    { "threats", "Threats: Q-04 Q-06 Q-07 Q-08 Q-09 Q-14 Q-20 Q-23 Q-24" },
    { "turn", "Q-15 turn time" },
    { "abilities", "Q-17 Take Aim stop, Q-19 Assassinate at range" },
    { "shot", "Assassinate shots: hits, barriers, cooldown after a kill" },
    { "zone", "Shrapnel zones: ticks, stacking, what the game shows" },
    { "fog", "Q-10 fog clock" },
}
local W = {}

local function setup_menu()
    local ok, g = pcall(function()
        return Menu.Find("Heroes", "Hero List", "Sniper", "Brain", "Lobby probes")
            or Menu.Create("Heroes", "Hero List", "Sniper", "Brain", "Lobby probes")
    end)
    if not ok or g == nil then return false end
    for _, s in ipairs(SWITCHES) do
        local okw, w = pcall(function() return g:Switch(s[2], true) end)
        if okw and w ~= nil then W[s[1]] = w end
    end
    return true
end

-- Without a menu every probe stays on.
local function switch_on(key)
    local w = W[key]
    if w == nil then return true end
    local ok, v = pcall(function() return w:Get() end)
    if not ok then return true end
    return v == true
end

local function refresh_switches(t)
    if t < P.on_next then return end
    P.on_next = t + 0.5
    local master = switch_on("master")
    for _, s in ipairs(SWITCHES) do
        if s[1] ~= "master" then P.on[s[1]] = master and switch_on(s[1]) end
    end
end

-- A widget of the framework's own Sniper menu. A hit is kept; a miss is
-- tried again 150 updates later, in case the menu is built after the probe
-- first asks.
local found = {}
local function find_widget(key, ...)
    local f = found[key]
    if f ~= nil and (f.w ~= nil or P.calls < f.retry) then return f.w end
    local ok, w = pcall(Menu.Find, ...)
    found[key] = { w = (ok and w) or nil, retry = P.calls + 150 }
    return found[key].w
end

-- "on", "off" or "?" for a built-in module's Enabled switch (Q-11, Q-15).
local function native_state(group)
    local w = find_widget("native:" .. group, "Heroes", "Hero List", "Sniper", "Extra Settings", group, "Enabled")
    if w == nil then return "?" end
    local ok, v = pcall(function() return w:Get() end)
    if not ok then return "?" end
    return v and "on" or "off"
end

-- The brain's Log verbosity slider, as text ("?" when the menu has none).
local function brain_verbosity()
    local w = find_widget("verbosity", "Heroes", "Hero List", "Sniper", "Brain", "Diagnostics", "Log verbosity")
    if w == nil then return "?" end
    local ok, v = pcall(function() return w:Get() end)
    if not ok then return "?" end
    return f0(v)
end

-- Units

local function idx(u)
    if u == nil then return nil end
    return call(Entity.GetIndex, u)
end

local function same(a, b)
    local ia, ib = idx(a), idx(b)
    return ia ~= nil and ia == ib
end

local function uname(u)
    if u == nil then return "-" end
    local n = call(NPC.GetUnitName, u) or call(Entity.GetUnitName, u)
    if type(n) ~= "string" then return "?" end
    n = n:gsub("^npc_dota_hero_", "")
    n = n:gsub("^npc_dota_", "")
    return n
end

local function origin(u)
    if u == nil then return nil end
    return call(Entity.GetAbsOrigin, u)
end

local function d2(a, b)
    if a == nil or b == nil then return nil end
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

local function dist(a, b) return d2(origin(a), origin(b)) end

-- Facing in degrees. The forward vector comes first because its angle is
-- measured exactly as bearing() measures one, so the two always compare;
-- the rotation's yaw is the fallback (Sniper.lua reads it the same way).
local function yaw(u)
    if u == nil then return nil end
    local f = call(NPC.GetForwardVector, u)
    if f ~= nil then
        local ok, y = pcall(function() return math.deg(math.atan(f.y, f.x)) end)
        if ok and type(y) == "number" then return y end
    end
    local _, y = call(Entity.GetRotationPYR, u)
    if type(y) == "number" then return y end
    return nil
end

local function bearing(from, to)
    if from == nil or to == nil then return nil end
    return math.deg(math.atan(to.y - from.y, to.x - from.x))
end

local function adiff(a, b)
    if a == nil or b == nil then return nil end
    local d = (a - b) % 360
    if d > 180 then d = 360 - d end
    return d
end

local MS = (Enum and Enum.ModifierState) or {}
local TT = (Enum and Enum.TeamType) or {}
local UO = (Enum and Enum.UnitOrder) or {}
local ACT = (Enum and Enum.GameActivity) or {}

local function has_state(u, name)
    local v = MS[name]
    if u == nil or v == nil then return nil end
    return call(NPC.HasState, u, v) == true
end

local STATE_FLAGS = {
    { "stunned", "MODIFIER_STATE_STUNNED" }, { "hexed", "MODIFIER_STATE_HEXED" },
    { "silenced", "MODIFIER_STATE_SILENCED" }, { "muted", "MODIFIER_STATE_MUTED" },
    { "rooted", "MODIFIER_STATE_ROOTED" }, { "disarmed", "MODIFIER_STATE_DISARMED" },
    { "magic_immune", "MODIFIER_STATE_MAGIC_IMMUNE" },
    { "debuff_immune", "MODIFIER_STATE_DEBUFF_IMMUNE" },
    { "invulnerable", "MODIFIER_STATE_INVULNERABLE" },
    { "out_of_game", "MODIFIER_STATE_OUT_OF_GAME" },
    { "cmd_restricted", "MODIFIER_STATE_COMMAND_RESTRICTED" },
}

-- His states joined by "+", or "ok".
local function state_flags(u)
    if u == nil then return "-" end
    local out = {}
    for _, f in ipairs(STATE_FLAGS) do
        if has_state(u, f[2]) then out[#out + 1] = f[1] end
    end
    return #out > 0 and table.concat(out, "+") or "ok"
end

local function team(u) return call(Entity.GetTeamNum, u) end

local function is_hero(u) return u ~= nil and call(NPC.IsHero, u) == true end

local function is_enemy_hero(u)
    if not is_hero(u) or P.me == nil or call(NPC.IsIllusion, u) == true then return false end
    local a, b = team(u), team(P.me)
    return a ~= nil and b ~= nil and a ~= b
end

local function is_ally_hero(u)
    if not is_hero(u) or P.me == nil or same(u, P.me) then return false end
    local a, b = team(u), team(P.me)
    return a ~= nil and a == b
end

local function ab_name(ab)
    if ab == nil then return "-" end
    local n = call(Ability.GetName, ab)
    return type(n) == "string" and n or "?"
end

local function cooldown(ab)
    if ab == nil then return nil end
    return call(Ability.GetCooldown, ab)
end

local function charges(ab)
    if ab == nil then return nil end
    return call(Ability.GetCurrentCharges, ab)
end

local function my_ability(name)
    if P.me == nil then return nil end
    return call(NPC.GetAbility, P.me, name)
end

local function special(ab, key)
    if ab == nil then return nil end
    return call(Ability.GetLevelSpecialValueFor, ab, key)
end

-- Names of the modifiers on a unit that pass `keep` (all when nil), at most `max`.
local function mod_names(u, keep, max)
    local list = call(NPC.GetModifiers, u)
    if type(list) ~= "table" then return "?" end
    local out = {}
    for i = 1, #list do
        local n = call(Modifier.GetName, list[i])
        if type(n) == "string" and (keep == nil or keep(n)) then
            out[#out + 1] = n
            if #out >= (max or 12) then break end
        end
    end
    return #out > 0 and table.concat(out, ",") or "-"
end

local function has_word(n, words)
    for _, w in ipairs(words) do
        if n:find(w, 1, true) then return true end
    end
    return false
end

local function count_mods(u, word)
    local list = call(NPC.GetModifiers, u)
    if type(list) ~= "table" then return nil end
    local c = 0
    for i = 1, #list do
        local n = call(Modifier.GetName, list[i])
        if type(n) == "string" and n:find(word, 1, true) then c = c + 1 end
    end
    return c
end

-- Inventory slots 0 to 5 and the neutral slot (16), without the item_ prefix.
local function item_list(u)
    local out = {}
    for _, slot in ipairs({ 0, 1, 2, 3, 4, 5, 16 }) do
        local it = call(NPC.GetItemByIndex, u, slot)
        if it ~= nil then
            local n = ab_name(it)
            if n ~= "?" and n ~= "-" then out[#out + 1] = (n:gsub("^item_", "")) end
        end
    end
    return #out > 0 and table.concat(out, ",") or "none"
end

-- "p<physical>/m<magic>/a<all>", what is left of each barrier, or "none".
local function barriers(u)
    local b = call(NPC.GetBarriers, u)
    if type(b) ~= "table" then return "none" end
    local function cur(k)
        local e = b[k]
        return (type(e) == "table" and type(e.current) == "number") and f0(e.current) or "0"
    end
    return "p" .. cur("physical") .. "/m" .. cur("magic") .. "/a" .. cur("all")
end

local function count_keys(t)
    local c = 0
    if type(t) == "table" then for _ in pairs(t) do c = c + 1 end end
    return c
end

local function find_me()
    local h = call(Heroes.GetLocal)
    if h == nil or call(NPC.GetUnitName, h) ~= HERO then return nil end
    return h
end

local function input_ago(t) return f2(t - P.input_t) end

-- Rate (Q-01, Q-22)
-- One line a second: OnUpdate and OnUpdateEx calls, the smallest and largest
-- step of the frame counter between two OnUpdateEx calls, how many distinct
-- values the brain's clock (GlobalVars.GetCurTime) took, server ticks, the
-- game time, the engine's frame times, the share of updates with the combo
-- key held (Q-22 divides the brain's queue_observed lines by it), and how
-- many events each callback saw. The probe's own work rides on OnUpdateEx,
-- as the brain's does.

local Rate = { t0 = nil, upd = 0, updex = 0, steps = nil, step_max = nil, last_fc = nil,
               cur_n = 0, last_cur = nil, tick0 = nil, gt0 = nil,
               aft_sum = 0, aft_n = 0, aft_max = 0, combo_n = 0, ev = {} }

local function rate_event(name) Rate.ev[name] = (Rate.ev[name] or 0) + 1 end

local function rate_reset(t)
    Rate.t0, Rate.upd, Rate.updex, Rate.cur_n = t, 0, 0, 0
    Rate.steps, Rate.step_max = nil, nil
    Rate.tick0 = call(GlobalVars.GetServerTick)
    Rate.gt0 = call(GameRules.GetGameTime)
    Rate.aft_sum, Rate.aft_n, Rate.aft_max, Rate.combo_n = 0, 0, 0, 0
    Rate.ev = {}
end

local function rate_updex(t)
    Rate.updex = Rate.updex + 1
    local fc = call(GlobalVars.GetFrameCount)
    if type(fc) == "number" and type(Rate.last_fc) == "number" then
        local step = fc - Rate.last_fc
        if Rate.steps == nil or step < Rate.steps then Rate.steps = step end
        if Rate.step_max == nil or step > Rate.step_max then Rate.step_max = step end
    end
    Rate.last_fc = fc
    if t ~= Rate.last_cur then Rate.cur_n = Rate.cur_n + 1 end
    Rate.last_cur = t
    local aft = call(GlobalVars.GetAbsFrameTime)
    if type(aft) == "number" then
        Rate.aft_sum, Rate.aft_n = Rate.aft_sum + aft, Rate.aft_n + 1
        if aft > Rate.aft_max then Rate.aft_max = aft end
    end
    local key = find_widget("combo", "Heroes", "Hero List", "Sniper", "Brain", "Core", "Combo key")
    if key ~= nil then
        local ok, down = pcall(function() return key:IsDown() end)
        if ok and down then Rate.combo_n = Rate.combo_n + 1 end
    end
end

local function rate_flush(t)
    if Rate.t0 == nil then rate_reset(t); return end
    if t - Rate.t0 < 1.0 then return end
    if P.on.rate then
        local evs = {}
        for k, v in pairs(Rate.ev) do evs[#evs + 1] = k .. ":" .. v end
        table.sort(evs)
        local tick1, gt1 = call(GlobalVars.GetServerTick), call(GameRules.GetGameTime)
        local mp = origin(P.me)
        local enemies = mp and call(Heroes.InRadius, mp, 1500, team(P.me), TT.TEAM_ENEMY, true, true)
        plog("probe_rate",
            "cur_d", f3(t - Rate.t0), "upd", Rate.upd, "updex", Rate.updex,
            "step_min", Rate.steps, "step_max", Rate.step_max, "cur_n", Rate.cur_n,
            "tick_d", (type(tick1) == "number" and type(Rate.tick0) == "number") and (tick1 - Rate.tick0) or "?",
            "ipt", f3(call(GlobalVars.GetIntervalPerTick)),
            "aft_ms", Rate.aft_n > 0 and f2(Rate.aft_sum / Rate.aft_n * 1000) or "?",
            "aft_max_ms", f2(Rate.aft_max * 1000),
            "gt_d", f3(type(gt1) == "number" and type(Rate.gt0) == "number" and (gt1 - Rate.gt0) or nil),
            "enemies", type(enemies) == "table" and #enemies or "?",
            "combo", Rate.updex > 0 and f2(Rate.combo_n / Rate.updex) or "?",
            "ev", #evs > 0 and table.concat(evs, ",") or "-")
    end
    rate_reset(t)
end

-- Orders and casts
-- Bex's v0.4.6 notes say OnPrepareUnitOrders sees only the player's orders
-- and those a script sends through it, while OnAddUnitOrder sees every order
-- added to a unit. So an added order with no matching prepared one, and no
-- script identifier, is the built-in modules' (Q-11), and a prepared order
-- that is never added was refused by some script's OnPrepareUnitOrders
-- (Q-12: the brain's cast guard). input_ago is the time since the last key
-- or mouse event: a long one beside an order means nobody touched the keys.

local ORDER_NAME = {}
local CAST_ORDER = {}
local MOVE_ORDER = nil
do
    local names = {
        MOVE_TO_POSITION = "move", MOVE_TO_TARGET = "move_to", ATTACK_MOVE = "attack_move",
        ATTACK_TARGET = "attack", CAST_POSITION = "cast_pos", CAST_TARGET = "cast_target",
        CAST_TARGET_TREE = "cast_tree", CAST_NO_TARGET = "cast_none", CAST_TOGGLE = "toggle",
        HOLD_POSITION = "hold", STOP = "stop", MOVE_TO_DIRECTION = "move_dir",
        VECTOR_TARGET_POSITION = "vector", MOVE_RELATIVE = "move_rel", MOVE_ITEM = "move_item",
        CAST_TOGGLE_AUTO = "autocast", TRAIN_ABILITY = "train",
    }
    for k, short in pairs(names) do
        local v = UO["DOTA_UNIT_ORDER_" .. k]
        if v ~= nil then ORDER_NAME[v] = short end
    end
    for _, k in ipairs({ "CAST_POSITION", "CAST_TARGET", "CAST_TARGET_TREE", "CAST_NO_TARGET",
                         "CAST_TOGGLE", "VECTOR_TARGET_POSITION" }) do
        local v = UO["DOTA_UNIT_ORDER_" .. k]
        if v ~= nil then CAST_ORDER[v] = true end
    end
    MOVE_ORDER = UO.DOTA_UNIT_ORDER_MOVE_TO_POSITION
end

local function order_name(o) return ORDER_NAME[o] or tostring(o) end

local function order_source(id)
    if type(id) ~= "string" or id == "" then return "none" end
    if id:sub(1, #BRAIN_ID) == BRAIN_ID then return "brain" end
    return "script"
end

local function r_in_phase()
    if P.r_ab == nil then return nil end
    return call(Ability.IsInAbilityPhase, P.r_ab) == true
end

local function orders_count(key)
    local o = P.orders
    o[key] = (o[key] or 0) + 1
end

-- A line budget per kind of line and second, kept in the per-second table.
local function order_line_ok(key)
    local o = P.orders
    local n = o[key] or 0
    if n >= ORDER_LINES_PER_S then return false end
    o[key] = n + 1
    return true
end

local function order_sig(data, src)
    local p = data.position
    return {
        t = now(), ord = data.order, ab = idx(data.ability), tgt = idx(data.target),
        x = (p ~= nil) and p.x or nil, y = (p ~= nil) and p.y or nil,
        src = src, ab_name = data.ability and ab_name(data.ability) or "-",
    }
end

-- Was this added order prepared in the last quarter second? The prepared
-- one it matches is marked, so sweep_prepared can tell which prepared
-- orders were never added.
local function prepared(data)
    local s = order_sig(data)
    for i = #P.prep_recent, 1, -1 do
        local r = P.prep_recent[i]
        if s.t - r.t > 0.25 then break end
        if not r.matched and r.ord == s.ord and r.ab == s.ab and r.tgt == s.tgt then
            if r.x == nil or s.x == nil or (math.abs(r.x - s.x) < 5 and math.abs(r.y - s.y) < 5) then
                r.matched = true
                return true
            end
        end
    end
    return false
end

local function remember_prep(data, src)
    local list = P.prep_recent
    list[#list + 1] = order_sig(data, src)
    if #list > 32 then
        local old = table.remove(list, 1)
        if not old.matched and not old.swept then orders_count("prep_lost") end
    end
end

-- Prepared orders older than half a second that no OnAddUnitOrder call
-- matched. Only once that callback has fired at least once: on a framework
-- build without it every order would count.
local function sweep_prepared(t)
    if not P.add_seen then return end
    for _, r in ipairs(P.prep_recent) do
        if not r.matched and not r.swept and t - r.t > 0.5 then
            r.swept = true
            orders_count("not_added")
            if P.on.orders and order_line_ok("lines_not_added") then
                plog("probe_order_not_added", "ord", order_name(r.ord), "src", r.src or "?",
                    "ab", r.ab_name, "age", f2(t - r.t), "r_phase", yn(r_in_phase()))
            end
        end
    end
end

local ORDER_KEYS = { "prep", "prep_none", "prep_brain", "prep_script", "add", "add_none", "add_brain",
                     "add_script", "add_unprepared", "added", "not_added", "prep_lost",
                     "other_unit", "no_unit" }

-- One line a second with the counts that are not zero.
local function orders_flush(t)
    local o = P.orders
    local sec = math.floor(t)
    if sec == o.sec then return end
    if o.sec >= 0 and P.on.orders then
        local parts = {}
        for _, k in ipairs(ORDER_KEYS) do
            if (o[k] or 0) > 0 then
                parts[#parts + 1] = k
                parts[#parts + 1] = o[k]
            end
        end
        if #parts > 0 then plog("probe_orders", table.unpack(parts)) end
    end
    P.orders = { sec = sec }
end

local function schedule_cast_check(data, via, src)
    local ab = data.ability
    local key = idx(ab)
    if key == nil then return end
    local t = now()
    local last = P.check_last[key]
    if last ~= nil and t - last < 0.25 then return end
    P.check_last[key] = t
    if #P.checks >= 24 then return end
    local me = P.me
    local name = ab_name(ab)
    local cp = call(Ability.GetCastPoint, ab)
    local c = {
        ab = ab, name = name, via = via, src = src, ord = order_name(data.order),
        due = t + (type(cp) == "number" and cp or 0) + 0.35,
        cd0 = cooldown(ab), ch0 = charges(ab), st = state_flags(me),
        duel = call(NPC.HasModifier, me, "modifier_legion_commander_duel") == true,
        tgt = data.target and uname(data.target) or "-",
    }
    if PUSHERS[name] then
        c.pos0 = origin(me)
        c.rooted = has_state(me, "MODIFIER_STATE_ROOTED") == true
    end
    P.checks[#P.checks + 1] = c
end

-- fired=y when the cooldown went up or a charge went down by the time the
-- cast point and a little more had passed.
local function run_cast_checks(t)
    local i = 1
    while i <= #P.checks do
        local c = P.checks[i]
        if t >= c.due then
            table.remove(P.checks, i)
            local cd1, ch1 = cooldown(c.ab), charges(c.ab)
            local fired = (type(cd1) == "number" and type(c.cd0) == "number" and cd1 > c.cd0 + 0.05)
                or (type(ch1) == "number" and type(c.ch0) == "number" and ch1 < c.ch0)
            plog("probe_cast", "ab", c.name, "ord", c.ord, "src", c.src, "via", c.via, "fired", yn(fired),
                "cd0", f2(c.cd0), "cd1", f2(cd1), "ch0", c.ch0, "ch1", ch1, "st", c.st,
                "duel", yn(c.duel), "tgt", c.tgt,
                "rooted", c.rooted ~= nil and yn(c.rooted) or nil,
                "moved", c.pos0 and f0(d2(c.pos0, origin(P.me))) or nil)
        else
            i = i + 1
        end
    end
end

local function turn_start(data, t)
    local me = P.me
    if P.turn ~= nil or call(NPC.IsRunning, me) == true then return end
    local p0, pos = origin(me), data.position
    if p0 == nil or pos == nil or (d2(p0, pos) or 0) < 150 then return end
    local a0 = adiff(yaw(me), bearing(p0, pos))
    if a0 == nil or a0 < 45 then return end
    P.turn = {
        t0 = t, pos = pos, a0 = a0, others = 0,
        api = call(NPC.GetTimeToFacePosition, me, pos), rate = call(NPC.GetTurnRate, me),
        hr = native_state("Hit & Run"), ow = native_state("Orb Walker"),
    }
end

-- cb is "prep" (OnPrepareUnitOrders), "add" (OnAddUnitOrder) or "added"
-- (OnUnitOrderAdded). Only the first two get a line per order; "added"
-- is counted.
local function on_order(cb, data)
    rate_event(cb)
    if cb == "add" then P.add_seen = true end
    if type(data) ~= "table" then return end
    local me = P.me
    if me == nil then return end
    local t = now()
    local npc = data.npc
    if npc == nil then orders_count("no_unit"); return end
    if not same(npc, me) then orders_count("other_unit"); return end
    local src = order_source(data.identifier)
    orders_count(cb)
    if cb == "added" then return end
    orders_count(cb .. "_" .. src)
    local seen = nil
    if cb == "prep" then
        remember_prep(data, src)
    else
        seen = prepared(data)
        if not seen then orders_count("add_unprepared") end
        -- An order the player did not give, while he turns (Q-15).
        if P.turn ~= nil and (src ~= "none" or not seen) then P.turn.others = P.turn.others + 1 end
    end
    local is_cast = data.ability ~= nil and CAST_ORDER[data.order] == true
    if P.on.orders and order_line_ok("lines_" .. cb .. (is_cast and "_cast" or "")) then
        local p = data.position
        local d = data.target and dist(me, data.target)
            or ((p ~= nil and (p.x ~= 0 or p.y ~= 0)) and d2(origin(me), p) or nil)
        local id = data.identifier
        plog("probe_order", "cb", cb, "ord", order_name(data.order),
            "src", src, "id", (type(id) == "string" and id ~= "") and id or "-",
            "issuer", tostring(data.orderIssuer), "ab", data.ability and ab_name(data.ability) or "-",
            "tgt", data.target and uname(data.target) or "-", "d", d and f0(d) or nil,
            "q", yn(data.queue), "prepared", seen ~= nil and yn(seen) or nil,
            "input_ago", input_ago(t), "r_phase", yn(r_in_phase()), "st", state_flags(me))
    end
    -- One cast check per order: at the prepare, or at the add of an order
    -- nobody prepared.
    if is_cast and P.on.orders and (cb == "prep" or seen == false) then
        schedule_cast_check(data, cb, src)
    end
    if data.ability ~= nil then
        local n = ab_name(data.ability)
        if n == AB.R and data.target ~= nil then P.r_order = { t = t, tgt = data.target, src = src } end
        if n == AB.Q and data.position ~= nil then P.q_order = { t = t, pos = data.position } end
    end
    if cb == "prep" and src == "none" and data.order == MOVE_ORDER and P.on.turn then
        turn_start(data, t)
    end
end

-- Turn time (Q-15)
-- From the player's move order to facing the spot within 11.5 and 2
-- degrees. The clock starts in OnPrepareUnitOrders, so the time includes
-- the order's trip to the server. api= is what NPC.GetTimeToFacePosition
-- said at the order; others= counts orders on him meanwhile that the player
-- did not give (the built-in modules walking him, as in Bex's round D).

local function turn_tick(t)
    local tr = P.turn
    if tr == nil then return end
    local me = P.me
    local rem = adiff(yaw(me), bearing(origin(me), tr.pos))
    if rem ~= nil then
        if rem <= 11.5 and tr.t11 == nil then tr.t11 = t - tr.t0 end
        if rem <= 2 and tr.t2 == nil then tr.t2 = t - tr.t0 end
    end
    if tr.t2 ~= nil or t - tr.t0 > 1.5 then
        P.turn = nil
        plog("probe_turn", "a0", f0(tr.a0), "t11", f3(tr.t11), "t2", f3(tr.t2), "api", f3(tr.api),
            "turn_rate", f2(tr.rate), "hr", tr.hr, "ow", tr.ow, "others", tr.others, "rem", f0(rem))
    end
end

-- Threats
-- Every modifier on him, created and destroyed. Debuffs on allied heroes
-- within 1,500 (Q-24). WATCH modifiers on any hero within 3,000. Enemy
-- heroes' cast animations and gestures within 2,500, without the walking,
-- standing and attacking ones. Each time an enemy hero gains or loses
-- magic or debuff immunity (Q-14). Health drops of 60 or more on him in one
-- update (Q-20: the hit's time, against the modifier's and the animation's).

local QUIET_ACT = {}
for _, n in ipairs({ "ACT_DOTA_IDLE", "ACT_DOTA_IDLE_RARE", "ACT_DOTA_RUN", "ACT_DOTA_ATTACK",
                     "ACT_DOTA_ATTACK2", "ACT_DOTA_ATTACK_EVENT", "ACT_DOTA_DIE", "ACT_DOTA_FLINCH",
                     "ACT_DOTA_FLAIL", "ACT_DOTA_DISABLED", "ACT_DOTA_SPAWN", "ACT_DOTA_CONSTANT_LAYER",
                     "ACT_DOTA_KILLTAUNT", "ACT_DOTA_TAUNT" }) do
    local v = ACT[n]
    if v ~= nil then QUIET_ACT[v] = true end
end
-- Attacks are known by their activity; a sequence name with "attack" in it
-- may still be a cast, so the names below leave it out.
local QUIET_SEQ = { "run", "idle", "walk", "flail", "death", "spawn", "turn" }

local zone_mod, shot_mod   -- set with the zones and the shots, below

-- Movers: an enemy hero under a charge he cast on himself. His speed comes
-- from his position every half second, next to what the API reports. In
-- the fog his position stands still: those lines read 0 with dormant=y,
-- and the first line after the fog reads the whole jump.
local function mover_end(key, m, t)
    P.movers[key] = nil
    local pos = origin(m.u)
    if pos ~= nil and m.pos ~= nil then m.path = m.path + d2(m.pos, pos) end
    local dt = t - m.t0
    plog("probe_mover", "ev", "end", "unit", uname(m.u), "mod", m.name, "lvl", m.lvl,
        "dur", f2(dt), "path", f0(m.path), "avg", dt > 0 and f0(m.path / dt) or "?",
        "d_me", f0(dist(P.me, m.u)))
end

local function mover_mod(entity, mod, name, created, t)
    local key = idx(entity)
    if key == nil then return end
    if not created then
        local m = P.movers[key]
        if m ~= nil and m.name == name then mover_end(key, m, t) end
        return
    end
    if not is_enemy_hero(entity) then return end
    local caster = call(Modifier.GetCaster, mod)
    if caster == nil or not same(caster, entity) then return end
    local ab = call(Modifier.GetAbility, mod)
    local m = { u = entity, name = name, lvl = ab and call(Ability.GetLevel, ab) or nil,
                t0 = t, t = t, pos = origin(entity), path = 0, n = 0 }
    P.movers[key] = m
    plog("probe_mover", "ev", "start", "unit", uname(entity), "mod", name, "lvl", m.lvl,
        "ms", f0(call(NPC.GetMoveSpeed, entity)), "d_me", f0(dist(P.me, entity)),
        "dormant", yn(call(Entity.IsDormant, entity)))
end

local function mover_tick(t)
    for key, m in pairs(P.movers) do
        if t - m.t0 > 20 then
            P.movers[key] = nil
        elseif t - m.t >= 0.5 then
            local pos = origin(m.u)
            if pos ~= nil and m.pos ~= nil then
                local step = d2(m.pos, pos)
                m.path = m.path + step
                if m.n < 16 then
                    m.n = m.n + 1
                    plog("probe_mover", "ev", "move", "unit", uname(m.u), "lvl", m.lvl,
                        "spd", f0(step / (t - m.t)), "ms", f0(call(NPC.GetMoveSpeed, m.u)),
                        "d_me", f0(dist(P.me, m.u)), "dormant", yn(call(Entity.IsDormant, m.u)))
                end
            end
            m.t, m.pos = t, pos
        end
    end
end

local function on_mod(entity, mod, created)
    rate_event(created and "mod_create" or "mod_destroy")
    local me = P.me
    if me == nil or entity == nil then return end
    local name = call(Modifier.GetName, mod)
    if type(name) ~= "string" then return end
    local t = now()
    if same(entity, me) then
        if P.on.threats then
            if created then
                P.mod_born[name] = t
                local die = call(Modifier.GetDieTime, mod)
                plog("probe_mod_me", "ev", "create", "mod", name,
                    "caster", uname(call(Modifier.GetCaster, mod)),
                    "ab", ab_name(call(Modifier.GetAbility, mod)),
                    "dur", f2(call(Modifier.GetDuration, mod)),
                    "die_in", f2(type(die) == "number" and (die - t) or nil),
                    "debuff", yn(call(Modifier.IsDebuff, mod)), "st", state_flags(me),
                    "hp", f0(call(Entity.GetHealth, me)))
            else
                local born = P.mod_born[name]
                P.mod_born[name] = nil
                plog("probe_mod_me", "ev", "destroy", "mod", name,
                    "since", f2(born and (t - born) or nil), "st", state_flags(me))
            end
        end
        if name:find("take_aim", 1, true) then P.ta.dirty = true end
        return
    end
    if P.on.zone and zone_mod ~= nil and name:find("shrapnel", 1, true) then
        zone_mod(entity, mod, name, created, t)
    end
    if P.on.shot and shot_mod ~= nil then shot_mod(entity, name, created, t) end
    if not P.on.threats or not is_hero(entity) then return end
    -- A charge can start far beyond the 3,000 below.
    if has_word(name, MOVER_WORDS) then mover_mod(entity, mod, name, created, t) end
    local d = dist(me, entity)
    if d == nil or d > 3000 then return end
    -- A watched name on any hero, ally or enemy: both ends of it, with the
    -- level of the ability behind it and the hero's move speed then.
    if has_word(name, WATCH) then
        local ab = call(Modifier.GetAbility, mod)
        plog("probe_mod_hero", "ev", created and "create" or "destroy", "unit", uname(entity),
            "enemy", yn(is_enemy_hero(entity)), "mod", name,
            "caster", created and uname(call(Modifier.GetCaster, mod)) or nil,
            "lvl", ab and call(Ability.GetLevel, ab) or nil, "ms", f0(call(NPC.GetMoveSpeed, entity)),
            "d_me", f0(d), "st", state_flags(entity))
        return
    end
    -- Any other debuff, or anything an enemy hero put on an ally near him.
    if created and d <= 1500 and is_ally_hero(entity) then
        local caster = call(Modifier.GetCaster, mod)
        local debuff = call(Modifier.IsDebuff, mod) == true
        if debuff or (caster ~= nil and is_enemy_hero(caster)) then
            plog("probe_mod_ally", "unit", uname(entity), "mod", name, "caster", uname(caster),
                "d_me", f0(d), "debuff", yn(debuff), "st", state_flags(entity))
        end
    end
end

local function on_anim(kind, data)
    rate_event(kind)
    if not P.on.threats or type(data) ~= "table" or P.me == nil then return end
    local u = (kind == "anim") and data.unit or data.npc
    if not is_enemy_hero(u) then return end
    if QUIET_ACT[data.activity] then return end
    local seq = data.sequenceName
    if type(seq) == "string" and has_word(seq:lower(), QUIET_SEQ) then return end
    local me = P.me
    local d = dist(me, u)
    if d == nil or d > 2500 then return end
    local t = now()
    local key = idx(u)
    local cap = P.anim_cap[key]
    if cap == nil or t - cap.t0 >= 1 then
        cap = { t0 = t, n = 0 }
        P.anim_cap[key] = cap
    end
    if cap.n >= ANIM_LINES_PER_UNIT_S then return end
    cap.n = cap.n + 1
    local face = adiff(yaw(u), bearing(origin(u), origin(me)))
    plog(kind == "anim" and "probe_anim" or "probe_gesture", "unit", uname(u), "seq", tostring(seq),
        "act", tostring(data.activity), "cp", f2(data.castpoint), "rate", f2(data.playbackRate),
        "slot", kind == "gesture" and tostring(data.slot) or nil, "d", f0(d), "face", f0(face))
end

local function on_linear(data)
    rate_event("linear")
    if type(data) ~= "table" or P.me == nil then return end
    local src = data.source
    local v = data.velocity
    local spd = v and f0(math.sqrt(v.x * v.x + v.y * v.y)) or "?"
    -- His own, for the speed of the grenade if it flies as a line.
    if src ~= nil and same(src, P.me) then
        if P.on.abilities then
            plog("probe_linear_me", "name", tostring(data.name), "spd", spd, "dist", f0(data.distance))
        end
        return
    end
    if not P.on.threats or not is_enemy_hero(src) then return end
    local d = dist(P.me, src)
    if d == nil or d > 3000 then return end
    plog("probe_linear", "src", uname(src), "name", tostring(data.name), "d_src", f0(d),
        "spd", spd, "dist", f0(data.distance))
end

local function hp_me_tick()
    local hp = call(Entity.GetHealth, P.me)
    if type(hp) ~= "number" then return end
    local last = P.hp_last
    P.hp_last = hp
    if last == nil or hp > last - 60 then return end
    plog("probe_hp_me", "hp", f0(hp), "dhp", f0(hp - last),
        "hurt", f0(call(Hero.GetHurtAmount, P.me)), "hurt_t", f3(call(Hero.GetLastHurtTime, P.me)),
        "st", state_flags(P.me))
end

local function immune_tick(t)
    if t < P.immune_next then return end
    P.immune_next = t + 0.1
    local all = call(Heroes.GetAll)
    if type(all) ~= "table" then return end
    for i = 1, #all do
        local e = all[i]
        if is_enemy_hero(e) and call(Entity.IsDormant, e) ~= true then
            local key = idx(e)
            local mi = has_state(e, "MODIFIER_STATE_MAGIC_IMMUNE") == true
            local di = has_state(e, "MODIFIER_STATE_DEBUFF_IMMUNE") == true
            local w = P.immune[key]
            local changed = (w == nil and (mi or di)) or (w ~= nil and (w.mi ~= mi or w.di ~= di))
            P.immune[key] = { mi = mi, di = di }
            if changed then
                plog("probe_immune", "unit", uname(e), "mi", yn(mi), "di", yn(di),
                    "mods", mod_names(e, function(n) return has_word(n, IMMUNE_WORDS) end, 6),
                    "d_me", f0(dist(P.me, e)))
            end
        end
    end
end

-- Abilities: Assassinate aims (Q-13, Q-19) and Take Aim's stop (Q-17)
-- Each Assassinate aim is followed from start to end: who ordered it,
-- launched or not, the distance at the start, at the end and the largest
-- seen. A Linken's loop shows as start and end pairs, numbered. The stop
-- ability's flags and his move speed (does the stop end the slow?) are
-- logged at load, whenever Take Aim starts or ends on him, and while it
-- runs each time the hidden flag flips.
--
-- The same line carries his attack range as the API gives it, base and
-- bonus, next to Take Aim's two range values from its data. Whether the
-- bonus holds the passive's range is read across a change of Take Aim's
-- level, which gets a line of its own; whether it holds the active's range
-- is read across why=on and why=off. The brain's range math leans on both
-- answers.

local function take_aim_report(why)
    local me = P.me
    local stop = my_ability(AB.E_STOP)
    local e = my_ability(AB.E)
    local hidden = stop and call(Ability.IsHidden, stop)
    local e_lvl = e and call(Ability.GetLevel, e) or nil
    P.ta.hidden, P.ta.e_lvl = hidden, e_lvl
    plog("probe_take_aim", "why", why, "stop", yn(stop ~= nil),
        "lvl", stop and call(Ability.GetLevel, stop) or nil, "hidden", stop and yn(hidden) or nil,
        "activated", stop and yn(call(Ability.IsActivated, stop)) or nil,
        "castable", stop and yn(call(Ability.IsCastable, stop, call(NPC.GetMana, me) or 0)) or nil,
        "ms", f0(call(NPC.GetMoveSpeed, me)),
        "e_lvl", e_lvl,
        "rng", f0(call(NPC.GetAttackRange, me)), "rng_bonus", f0(call(NPC.GetAttackRangeBonus, me)),
        "kv_passive", e and f0(special(e, "passive_attack_range_bonus")) or nil,
        "kv_active", e and f0(special(e, "active_attack_range_bonus")) or nil,
        "ta_mods", mod_names(me, function(n) return n:find("take_aim", 1, true) ~= nil end, 4))
end

local function take_aim_tick(t)
    local ta = P.ta
    if ta.dirty then
        ta.dirty = false
        local active = (count_mods(P.me, TA_ACTIVE) or 0) > 0
        if active ~= ta.active then
            ta.active = active
            take_aim_report(active and "on" or "off")
        end
    end
    -- Learning or leveling Take Aim changes its passive range: a line with
    -- the new level, read against the line before it.
    if t >= ta.lvl_next then
        ta.lvl_next = t + 0.5
        local e = my_ability(AB.E)
        local lvl = e and call(Ability.GetLevel, e) or nil
        if lvl ~= ta.e_lvl then take_aim_report("level") end
    end
    if ta.active and t >= ta.next then
        ta.next = t + 0.2
        local stop = my_ability(AB.E_STOP)
        local hidden = stop and call(Ability.IsHidden, stop)
        if hidden ~= ta.hidden then take_aim_report("change") end
    end
end

local function r_cast_end(c)
    P.r_cast = nil
    local launched = P.r_launch_t ~= nil and P.r_launch_t >= c.t0 - 0.05
    plog("probe_r_cast", "ev", "end", "n", c.n, "tgt", uname(c.tgt), "launched", yn(launched),
        "aim", f2(c.end_t - c.t0), "d0", f0(c.d0), "d_end", f0(c.dlast), "d_max", f0(c.dmax),
        "alive", c.tgt and yn(call(Entity.IsAlive, c.tgt)) or nil,
        "dormant", c.tgt and yn(call(Entity.IsDormant, c.tgt)) or nil)
end

local function r_tick(t)
    local r = P.r_ab
    if r == nil then return end
    local c = P.r_cast
    local phase = call(Ability.IsInAbilityPhase, r) == true
    if phase and (c == nil or c.end_t ~= nil) then
        -- A new aim right after the last one (the Linken's loop of Q-13):
        -- the last one is reported first.
        if c ~= nil then r_cast_end(c) end
        local o = P.r_order
        local tgt = (o ~= nil and t - o.t < 1.0) and o.tgt or nil
        local d = tgt and dist(P.me, tgt) or nil
        P.r_cast_n = P.r_cast_n + 1
        P.r_cast = { n = P.r_cast_n, t0 = t, tgt = tgt, d0 = d, dmax = d or 0, dlast = d }
        plog("probe_r_cast", "ev", "start", "n", P.r_cast_n, "tgt", uname(tgt), "d", f0(d),
            "src", o and o.src or "?",
            "range", f0(call(Ability.GetCastRange, r)), "bonus", f0(call(NPC.GetCastRangeBonus, P.me)))
        return
    end
    if c == nil then return end
    if c.end_t == nil then
        local d = c.tgt and dist(P.me, c.tgt) or nil
        if d ~= nil then
            c.dlast = d
            if d > c.dmax then c.dmax = d end
        end
        if not phase then c.end_t = t end
        return
    end
    -- The projectile event can come a little after the phase ends.
    if t - c.end_t >= 0.15 then r_cast_end(c) end
end

-- Shots (v7 plan, lobby measures)
-- From the Assassinate projectile's launch to 0.7 s after it lands. The
-- launch line holds everything the shot model needs to predict the shot:
-- distance, levels, the API's damage values, the talent both ways, spell
-- amp in its parts, the attack, Keen Scope and Headshot values, Take Aim,
-- items, and the target's resistances, barriers and regen. With the
-- framework's unsafe mode on, OnEntityHurt gives each hit (probe_shot_hit)
-- with the barriers left after it: the order of the two hits, crits, and
-- how a barrier takes them. Without it the target's health is read every
-- update (probe_shot_hp). Sniper modifiers that land on the target during
-- the shot (Headshot's slow, for one) come as probe_shot_mod. After a kill,
-- probe_r_kill compares the cooldown before and after it: refreshed, or 0,
-- 5 or 10 s off.

local MF = (Enum and Enum.ModifierFunction) or {}

local function amp_parts(u)
    local item = MF.MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE
    local unique = MF.MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE_UNIQUE
    return call(NPC.GetBaseSpellAmp, u),
        item and call(NPC.GetModifierProperty, u, item) or nil,
        unique and call(NPC.GetModifierProperty, u, unique) or nil
end

local function shot_end(s, t)
    P.shot = nil
    local tgt = s.tgt
    local hp = call(Entity.GetHealth, tgt)
    local alive = call(Entity.IsAlive, tgt)
    local r = my_ability(AB.R)
    plog("probe_shot", "n", s.n, "ev", "end", "tgt", uname(tgt),
        "flight", f3(s.impact_t and (s.impact_t - s.t0) or nil),
        "hp0", f0(s.hp0), "hp1", f0(hp),
        "lost", f0((type(s.hp0) == "number" and type(hp) == "number") and (s.hp0 - hp) or nil),
        "hits", s.hits, "alive", yn(alive), "bar", barriers(tgt))
    if s.dead_t ~= nil or alive == false then
        plog("probe_r_kill", "n", s.n, "r_lvl", call(Ability.GetLevel, r), "cd_alive", f2(s.cd_alive),
            "cd_now", f2(cooldown(r)), "cd_len", f2(call(Ability.GetCooldownLength, r)),
            "since_death", f2(s.dead_t and (t - s.dead_t) or nil),
            "cut_value", f0(special(r, "cooldown_reduction_on_kill")))
    end
end

local function shot_start(data, t)
    local me, tgt = P.me, data.target
    if tgt == nil then return end
    if P.shot ~= nil then shot_end(P.shot, t) end
    local r, keen, talent, hs = my_ability(AB.R), my_ability(AB.KEEN), my_ability(AB.R_TALENT), my_ability(AB.HS)
    local hp0 = call(Entity.GetHealth, tgt)
    P.shot_n = P.shot_n + 1
    P.shot = { n = P.shot_n, t0 = t, handle = data.handle, tgt = tgt, hp0 = hp0, last_hp = hp0,
               hits = 0, lines = 0, mod_lines = 0, cd_alive = cooldown(r) }
    local impact = data.maxImpactTime
    local amp_base, amp_item, amp_unique = amp_parts(me)
    plog("probe_shot", "n", P.shot_n, "ev", "launch", "tgt", uname(tgt), "d", f0(dist(me, tgt)),
        "lvl", f0(call(NPC.GetCurrentLevel, me)), "r_lvl", r and call(Ability.GetLevel, r) or nil,
        "dmg_special", f0(special(r, "damage")),
        "dmg_svf", f0(r and call(Ability.GetSpecialValueFor, r, "damage") or nil),
        "dmg_get", f0(r and call(Ability.GetDamage, r) or nil),
        "talent", yn(talent ~= nil and (call(Ability.GetLevel, talent) or 0) > 0),
        "talent_api", yn(call(Hero.TalentIsLearned, me, AB.R_TALENT)),
        "talent_val", talent and f0(special(talent, "value")) or nil,
        "potency", f0(special(r, "bonus_potency")), "atk_factor", f0(special(r, "attack_factor")),
        "amp_base", f2(amp_base), "amp_item", f2(amp_item), "amp_unique", f2(amp_unique),
        "amp_api", f2(call(NPC.GetSpellAmplification, me)),
        "atk_min", f0(call(NPC.GetMinDamage, me)), "atk_bonus", f0(call(NPC.GetBonusDamage, me)),
        "atk_true", f0(call(NPC.GetTrueDamage, me)), "atk_max", f0(call(NPC.GetTrueMaximumDamage, me)),
        "keen", keen and f3(special(keen, "bonus_damage_for_range")) or "none",
        "keen_dist", keen and f0(special(keen, "bonus_damage_distance")) or nil,
        "hs_lvl", hs and call(Ability.GetLevel, hs) or nil,
        "hs_dmg", hs and f0(special(hs, "damage")) or nil,
        "hs_chance", hs and f0(special(hs, "proc_chance")) or nil,
        "take_aim", yn((count_mods(me, TA_ACTIVE) or 0) > 0),
        "items", item_list(me), "hp", f0(hp0), "hp_max", f0(call(Entity.GetMaxHealth, tgt)),
        "mres", f3(call(NPC.GetMagicalArmorValue, tgt)), "armor", f2(call(NPC.GetPhysicalArmorValue, tgt)),
        "mmul", f3(call(NPC.GetMagicalArmorDamageMultiplier, tgt)),
        "pmul", f3(call(NPC.GetArmorDamageMultiplier, tgt)),
        "bar", barriers(tgt), "regen", f2(call(NPC.GetHealthRegen, tgt)),
        "speed", f0(data.moveSpeed), "impact_in", f3(type(impact) == "number" and (impact - t) or nil))
end

local function shot_tick(t)
    local s = P.shot
    if s == nil then return end
    local hp = call(Entity.GetHealth, s.tgt)
    if type(hp) == "number" and type(s.last_hp) == "number" and hp ~= s.last_hp and s.lines < 12 then
        s.lines = s.lines + 1
        plog("probe_shot_hp", "n", s.n, "t_rel", f3(t - s.t0), "hp", f0(hp), "dhp", f0(hp - s.last_hp),
            "hurt", f0(call(Hero.GetHurtAmount, s.tgt)), "hurt_t", f3(call(Hero.GetLastHurtTime, s.tgt)),
            "bar", barriers(s.tgt))
    end
    if type(hp) == "number" then s.last_hp = hp end
    local alive = call(Entity.IsAlive, s.tgt)
    if alive ~= false and s.dead_t == nil then s.cd_alive = cooldown(my_ability(AB.R)) end
    if alive == false and s.dead_t == nil then s.dead_t = t end
    local done = s.impact_t and (s.impact_t + 0.7) or (s.t0 + 4.0)
    if t >= done then shot_end(s, t) end
end

-- A modifier with "sniper" in its name on the shot's target, while the shot
-- is out or just landed.
shot_mod = function(entity, name, created, t)
    local s = P.shot
    if s == nil or s.mod_lines >= 8 or not same(entity, s.tgt) or not name:find("sniper", 1, true) then
        return
    end
    s.mod_lines = s.mod_lines + 1
    plog("probe_shot_mod", "n", s.n, "ev", created and "create" or "destroy", "mod", name,
        "t_rel", f3(t - s.t0), "impact", yn(s.impact_t ~= nil))
end

local function on_projectile(data)
    rate_event("proj")
    if type(data) ~= "table" or P.me == nil then return end
    local me, src = P.me, data.source
    if src ~= nil and same(src, me) then
        if data.isAttack then return end
        local an = data.ability and ab_name(data.ability) or "-"
        if an == AB.R or tostring(data.name or ""):find("assassinate", 1, true) then
            local t = now()
            P.r_launch_t = t
            if P.on.shot then shot_start(data, t) end
        elseif P.on.abilities then
            -- Any other projectile of his: the grenade's speed, for one. A
            -- point cast like the grenade has no target, only target_loc.
            local impact = data.maxImpactTime
            local to = data.target and origin(data.target) or data.target_loc
            plog("probe_proj_me", "name", tostring(data.name), "ab", an, "spd", f0(data.moveSpeed),
                "tgt", data.target and uname(data.target) or "-", "d", f0(d2(origin(me), to)),
                "impact_in", f3(type(impact) == "number" and (impact - now()) or nil))
        end
        return
    end
    if not P.on.threats or data.isAttack or not is_enemy_hero(src) then return end
    local d = dist(me, src)
    if d == nil or d > 3000 then return end
    local tgt = data.target
    local ab = data.ability and ab_name(data.ability) or "-"
    local d_tgt = dist(src, tgt)
    plog("probe_proj", "src", uname(src), "tgt", uname(tgt), "name", tostring(data.name),
        "ab", ab, "spd", f0(data.moveSpeed), "d_src", f0(d), "d_tgt", f0(d_tgt),
        "at_me", yn(tgt ~= nil and same(tgt, me)))
    -- Kept to its end, for how long it flew (Tusk's Snowball, for one). At
    -- most 16 at a time; one whose end never came is dropped after 10 s.
    if data.handle == nil or tgt == nil then return end
    local t, n = now(), 0
    for h, e in pairs(P.eproj) do
        if t - e.t0 > 10 then P.eproj[h] = nil else n = n + 1 end
    end
    if n < 16 then
        P.eproj[data.handle] = { t0 = t, src = uname(src), ab = ab, tgt = tgt, d0 = d_tgt }
    end
end

-- A projectile that flies to a spot comes through its own callback, with
-- sourceLoc and targetLoc and no end event. His own is most likely the
-- grenade; an enemy's is logged like the others, with the spot.
local function on_projectile_loc(data)
    rate_event("proj_loc")
    if type(data) ~= "table" or P.me == nil or data.isAttack then return end
    local me, src = P.me, data.source
    local from = data.sourceLoc or origin(src)
    local ab = data.ability and ab_name(data.ability) or "-"
    if src ~= nil and same(src, me) then
        if P.on.abilities then
            plog("probe_proj_me", "kind", "loc", "name", tostring(data.name), "ab", ab,
                "spd", f0(data.moveSpeed), "tgt", "-", "d", f0(d2(from, data.targetLoc)))
        end
        return
    end
    if not P.on.threats or not is_enemy_hero(src) then return end
    local d = dist(me, src)
    if d == nil or d > 3000 then return end
    plog("probe_proj", "kind", "loc", "src", uname(src), "name", tostring(data.name), "ab", ab,
        "spd", f0(data.moveSpeed), "d_src", f0(d), "d", f0(d2(from, data.targetLoc)),
        "spot_me", f0(d2(data.targetLoc, origin(me))))
end

local function on_projectile_end(data)
    if type(data) ~= "table" or data.handle == nil then return end
    local e = P.eproj[data.handle]
    if e ~= nil then
        P.eproj[data.handle] = nil
        local fl = now() - e.t0
        plog("probe_proj_end", "src", e.src, "tgt", uname(e.tgt), "ab", e.ab, "flight", f3(fl),
            "d0", f0(e.d0), "avg", (type(e.d0) == "number" and fl > 0) and f0(e.d0 / fl) or nil,
            "at_me", yn(same(e.tgt, P.me)))
        return
    end
    local s = P.shot
    if s == nil or data.handle ~= s.handle then return end
    local t = now()
    s.impact_t = t
    local loc = data.location
    plog("probe_shot", "n", s.n, "ev", "impact", "flight", f3(t - s.t0),
        "d", f0(dist(P.me, s.tgt)), "miss", loc and f0(d2(loc, origin(s.tgt))) or nil,
        "hp", f0(call(Entity.GetHealth, s.tgt)), "bar", barriers(s.tgt))
end

-- Shrapnel zones (v7 plan, lobby measures)
-- A zone is counted when a Shrapnel charge goes out; its spot is the one in
-- his last Shrapnel order. Then, for 12.5 s: the modifiers whose name holds
-- "shrapnel" on any unit (which ones, on what, and when, against the cast),
-- entities and particles that appear near the spot (can a live zone be read
-- from the game?), and each health drop of an enemy unit inside a zone, with
-- how many shrapnel modifiers it carries then (do two zones stack?).

local function zone_last() return P.zones[#P.zones] end

zone_mod = function(entity, mod, name, created, t)
    local z = zone_last()
    if z == nil or z.mod_lines >= 40 then return end
    z.mod_lines = z.mod_lines + 1
    local p = origin(entity)
    plog("probe_zone_mod", "n", z.n, "ev", created and "create" or "destroy", "unit", uname(entity),
        "cls", tostring(call(Entity.GetClassName, entity)), "mod", name, "t_rel", f3(t - z.t),
        "d_spot", (p and z.pos) and f0(d2(p, z.pos)) or nil,
        "think", f2(call(Modifier.GetThinkInterval, mod)),
        "prev_tick", f3(call(Modifier.GetPreviousTick, mod)),
        "die_in", f2((call(Modifier.GetDieTime, mod) or t) - t))
end

local function on_entity_create(e)
    rate_event("ent_create")
    if not P.on.zone or e == nil then return end
    local t = now()
    local recent = (P.q_order ~= nil and t - P.q_order.t < 2.0)
        or (zone_last() ~= nil and t - zone_last().t < 2.0)
    if not recent or #P.zone_ents >= 16 then return end
    -- Its spot and modifiers are read 0.2 s later, once the game has set them.
    P.zone_ents[#P.zone_ents + 1] = { e = e, due = t + 0.2 }
end

local function zone_ent_tick(t)
    local i = 1
    while i <= #P.zone_ents do
        local c = P.zone_ents[i]
        if t >= c.due then
            table.remove(P.zone_ents, i)
            local z = zone_last()
            local spot = (z and z.pos) or (P.q_order and P.q_order.pos)
            local p = origin(c.e)
            local d = (p and spot) and d2(p, spot) or nil
            if d == nil or d < 900 then
                plog("probe_zone_ent", "n", z and z.n or nil, "cls", tostring(call(Entity.GetClassName, c.e)),
                    "name", uname(c.e), "d_spot", f0(d), "mods", mod_names(c.e, nil, 6),
                    "owner", uname(call(Entity.GetOwner, c.e)))
            end
        else
            i = i + 1
        end
    end
end

local function on_particle(data)
    rate_event("particle")
    if not P.on.zone or type(data) ~= "table" then return end
    local name = tostring(data.name or data.fullName or "")
    if not name:find("shrapnel", 1, true) then return end
    local z = zone_last()
    P.zone_particles[data.index or -1] = 0
    plog("probe_zone_particle", "n", z and z.n or nil, "idx", tostring(data.index), "name", name,
        "full", tostring(data.fullName), "ent", uname(data.entity),
        "t_rel", z and f3(now() - z.t) or nil)
end

local function on_particle_update(data)
    rate_event("particle_upd")
    if type(data) ~= "table" or data.index == nil then return end
    local seen = P.zone_particles[data.index]
    if seen == nil or seen >= 4 then return end
    P.zone_particles[data.index] = seen + 1
    local p, z = data.position, zone_last()
    plog("probe_zone_particle_cp", "idx", tostring(data.index), "cp", tostring(data.controlPoint),
        "x", p and f0(p.x) or "?", "y", p and f0(p.y) or "?",
        "d_spot", (p and z and z.pos) and f0(d2(p, z.pos)) or nil)
end

local function zone_tick(t)
    local q = P.q_ab
    if q ~= nil then
        local ch = charges(q)
        if type(ch) == "number" and type(P.q_charges) == "number" and ch < P.q_charges then
            local o = P.q_order
            local pos = (o ~= nil and t - o.t < 1.5) and o.pos or nil
            P.zone_n = P.zone_n + 1
            local z = { n = P.zone_n, t = t, pos = pos, drops = 0, lines = 0, mod_lines = 0 }
            P.zones[#P.zones + 1] = z
            plog("probe_zone", "n", z.n, "ev", "cast", "x", pos and f0(pos.x) or "?",
                "y", pos and f0(pos.y) or "?", "charges", ch, "live", #P.zones,
                "lvl", call(Ability.GetLevel, q), "radius", f0(special(q, "radius")),
                "delay", f2(special(q, "damage_delay")), "dmg", f0(special(q, "shrapnel_damage")),
                "dur", f2(special(q, "duration")))
        end
        P.q_charges = ch
    end
    if #P.zones == 0 then return end
    -- Enemy units inside any live zone, once each, with the zones they are in.
    local inside = {}
    for i = #P.zones, 1, -1 do
        local z = P.zones[i]
        if t - z.t > 12.5 then
            table.remove(P.zones, i)
            plog("probe_zone", "n", z.n, "ev", "end", "drops", z.drops)
        elseif z.pos ~= nil then
            local list = call(NPCs.InRadius, z.pos, 650, team(P.me), TT.TEAM_ENEMY)
            if type(list) == "table" then
                for j = 1, #list do
                    local u = list[j]
                    local k = idx(u)
                    if k ~= nil then
                        local w = inside[k]
                        if w == nil then
                            w = { u = u, zs = {} }
                            inside[k] = w
                        end
                        w.zs[#w.zs + 1] = z
                    end
                end
            end
        end
    end
    local seen = {}
    for k, w in pairs(inside) do
        seen[k] = true
        local hp = call(Entity.GetHealth, w.u)
        local last = P.zone_hp[k]
        P.zone_hp[k] = hp
        if type(hp) == "number" and type(last) == "number" and hp < last then
            -- Every zone he stands in counts the drop; the line goes on the
            -- newest one's budget and gives each zone's distance and age.
            for _, z in ipairs(w.zs) do z.drops = z.drops + 1 end
            local z = w.zs[1]
            if z.lines < 60 then
                z.lines = z.lines + 1
                local spots, ages = {}, {}
                for _, zz in ipairs(w.zs) do
                    spots[#spots + 1] = tostring(zz.n) .. "@" .. f0(d2(origin(w.u), zz.pos))
                    ages[#ages + 1] = f2(t - zz.t)
                end
                local sm = nil
                local list = call(NPC.GetModifiers, w.u)
                if type(list) == "table" then
                    for i = 1, #list do
                        local n = call(Modifier.GetName, list[i])
                        if type(n) == "string" and n:find("shrapnel", 1, true) then
                            sm = list[i]
                            break
                        end
                    end
                end
                plog("probe_zone_hp", "unit", uname(w.u), "zones", table.concat(spots, ","),
                    "ages", table.concat(ages, ","), "dhp", f0(hp - last), "hp", f0(hp),
                    "smods", count_mods(w.u, "shrapnel"),
                    "prev_tick", sm and f3(call(Modifier.GetPreviousTick, sm)) or nil,
                    "mres", f3(call(NPC.GetMagicalArmorValue, w.u)))
            end
        end
    end
    for k in pairs(P.zone_hp) do
        if not seen[k] then P.zone_hp[k] = nil end
    end
end

local function on_hurt(data)
    rate_event("hurt")
    if type(data) ~= "table" or P.me == nil then return end
    local s = P.shot
    if s ~= nil and P.on.shot and data.target ~= nil and same(data.target, s.tgt)
       and data.source ~= nil and same(data.source, P.me) then
        s.hits = s.hits + 1
        plog("probe_shot_hit", "n", s.n, "hit", s.hits, "dmg", f2(data.damage),
            "ab", data.ability and ab_name(data.ability) or "-", "t_rel", f3(now() - s.t0),
            "d", f0(dist(P.me, s.tgt)), "hp", f0(call(Entity.GetHealth, s.tgt)), "bar", barriers(s.tgt))
        return
    end
    if P.on.zone and data.ability ~= nil and ab_name(data.ability) == AB.Q then
        local z = zone_last()
        plog("probe_zone_hit", "n", z and z.n or nil, "unit", uname(data.target), "dmg", f2(data.damage),
            "t_rel", z and f3(now() - z.t) or nil)
    end
end

local function on_dying(npc)
    rate_event("dying")
    local s = P.shot
    if s ~= nil and npc ~= nil and same(npc, s.tgt) and s.dead_t == nil then s.dead_t = now() end
end

-- Fog (Q-10)
-- Sniper.lua reads Hero.GetLastVisibleTime for the fog age and treats nil
-- as zero. One line per enemy hero when it goes into or comes out of the
-- fog, and every 2 s while it stays there: the raw value, its type, and its
-- age on the brain's clock (GlobalVars.GetCurTime) and on the game time.

local function fog_tick(t)
    if t < P.fog_next then return end
    P.fog_next = t + 0.25
    local all = call(Heroes.GetAll)
    if type(all) ~= "table" then return end
    for i = 1, #all do
        local e = all[i]
        if is_enemy_hero(e) then
            local key = idx(e)
            local dorm = call(Entity.IsDormant, e) == true
            local w = P.fog[key]
            if w == nil then
                w = { dorm = dorm, next = 0 }
                P.fog[key] = w
            end
            if dorm ~= w.dorm or (dorm and t >= w.next) then
                w.dorm, w.next = dorm, t + 2.0
                local lv = call(Hero.GetLastVisibleTime, e)
                local gt = call(GameRules.GetGameTime)
                plog("probe_fog", "unit", uname(e), "dormant", yn(dorm), "lvt", f3(lv), "lvt_type", type(lv),
                    "age_cur", f2(type(lv) == "number" and (t - lv) or nil),
                    "age_gt", f2((type(lv) == "number" and type(gt) == "number") and (gt - lv) or nil),
                    "visible", yn(call(NPC.IsVisible, e)))
            end
        end
    end
end

local function on_dormant(npc, kind)
    rate_event("dormant")
    if not P.on.fog or not is_enemy_hero(npc) then return end
    plog("probe_dormant", "unit", uname(npc), "type", tostring(kind))
end

-- Load and the update tick

local function boot_report()
    local me = P.me
    local rows, counter = "?", "?"
    local okt, TD = pcall(require, "lib.threat_data")
    if okt and type(TD) == "table" then
        rows, counter = count_keys(TD.THREATS_ON_SELF), count_keys(TD.THREAT_COUNTER)
    end
    local brain = "?"
    local oks, Signal = pcall(require, "lib.signal")
    if oks and type(Signal) == "table" and type(Signal.Get) == "function" then
        brain = yn(call(Signal.Get, "Sniper") ~= nil)
    end
    local native = "?"
    local okn, Native = pcall(require, "lib.native")
    if okn and type(Native) == "table" then
        local r = call(Native.Resolve, "Sniper")
        if type(r) == "table" then
            local parts = {}
            for _, k in ipairs({ "hr_en", "hr_ov", "hr_ki", "ow_en", "ow_ov" }) do
                parts[#parts + 1] = k .. ":" .. yn(r[k])
            end
            native = table.concat(parts, ",")
        end
    end
    plog("probe_boot", "ver", VERSION, "map", tostring(call(GlobalVars.GetMapName)), "hero", uname(me),
        "lvl", f0(call(NPC.GetCurrentLevel, me)), "threat_rows", rows, "threat_counter", counter,
        "brain_registered", brain, "native", native, "hr", native_state("Hit & Run"),
        "ow", native_state("Orb Walker"), "menu", yn(W.master ~= nil), "verbosity", P.verbosity)
end

-- A line each time the brain's verbosity changes, checked once a second.
local function verbosity_watch(t)
    if t < P.verbosity_next then return end
    P.verbosity_next = t + 1
    local v = brain_verbosity()
    if v == P.verbosity then return end
    plog("probe_verbosity", "v", v, "was", P.verbosity)
    P.verbosity = v
end

-- Each group runs under its own pcall, so one group's error costs that
-- group's lines and not the others'.
local function step(where, fn, t)
    local ok, err = pcall(fn, t)
    if not ok then report_error(where, err) end
end

local function orders_step(t)
    orders_flush(t)
    sweep_prepared(t)
    if P.on.orders then run_cast_checks(t) end
end

local function threats_step(t)
    hp_me_tick()
    immune_tick(t)
    mover_tick(t)
end

local function abilities_step(t)
    r_tick(t)
    take_aim_tick(t)
end

local function zone_step(t)
    zone_tick(t)
    zone_ent_tick(t)
end

local function tick()
    local t = now()
    P.me = find_me()
    if P.me == nil then return end
    P.calls = P.calls + 1
    if not P.booted then
        P.booted = true
        refresh_switches(t)
        rate_reset(t)
        P.verbosity, P.verbosity_next = brain_verbosity(), t + 1
        step("boot", boot_report, t)
        step("take_aim_load", take_aim_report, "load")
    end
    refresh_switches(t)
    step("verbosity", verbosity_watch, t)
    rate_updex(t)
    if t >= P.ab_next then
        P.ab_next = t + 1
        P.r_ab, P.q_ab = my_ability(AB.R), my_ability(AB.Q)
    end
    step("rate", rate_flush, t)
    step("orders", orders_step, t)
    if P.on.threats then step("threats", threats_step, t) end
    if P.on.turn then step("turn", turn_tick, t) end
    if P.on.abilities then step("abilities", abilities_step, t) end
    if P.on.shot then step("shot", shot_tick, t) end
    if P.on.zone then step("zone", zone_step, t) end
    if P.on.fog then step("fog", fog_tick, t) end
end

local function on_game_end()
    local L = P.lines
    plog("probe_end", "lines", L.total, "shots", P.shot_n, "zones", P.zone_n)
end

setup_menu()
LOG:info("probe_loaded | ver=" .. VERSION .. " | menu=" .. yn(W.master ~= nil))

local callbacks = {}
callbacks.OnUpdate = function() Rate.upd = Rate.upd + 1 end
callbacks.OnUpdateEx = guard("update", tick)
callbacks.OnPrepareUnitOrders = function(data)
    local ok, err = pcall(on_order, "prep", data)
    if not ok then report_error("prep", err) end
    return true
end
callbacks.OnAddUnitOrder = function(data)
    local ok, err = pcall(on_order, "add", data)
    if not ok then report_error("add", err) end
    return true
end
callbacks.OnUnitOrderAdded = guard("added", function(data) on_order("added", data) end)
callbacks.OnKeyEvent = function()
    P.input_t = now()
    return true
end
callbacks.OnModifierCreate = guard("mod_create", function(e, m) on_mod(e, m, true) end)
callbacks.OnModifierDestroy = guard("mod_destroy", function(e, m) on_mod(e, m, false) end)
callbacks.OnUnitAnimation = guard("anim", function(d) on_anim("anim", d) end)
callbacks.OnUnitAddGesture = guard("gesture", function(d) on_anim("gesture", d) end)
callbacks.OnProjectile = guard("proj", on_projectile)
callbacks.OnProjectileLoc = guard("proj_loc", on_projectile_loc)
callbacks.OnTargetProjectileDestroy = guard("proj_end", on_projectile_end)
callbacks.OnLinearProjectileCreate = guard("linear", on_linear)
callbacks.OnEntityCreate = guard("ent_create", on_entity_create)
callbacks.OnParticleCreate = guard("particle", on_particle)
callbacks.OnParticleUpdate = guard("particle_upd", on_particle_update)
callbacks.OnEntityHurt = guard("hurt", on_hurt)
callbacks.OnNpcDying = guard("dying", on_dying)
callbacks.OnSetDormant = guard("dormant", on_dormant)
callbacks.OnGameEnd = guard("game_end", on_game_end)

return callbacks
