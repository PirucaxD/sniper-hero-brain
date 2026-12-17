---@meta
---lib/armed.lua - one scheduler for threats that land later.
---
---A hit that is seen before it lands is ARMED: kept as a row, given a
---landing time on every tick, and answered when that time comes down to
---the lead of the first save that is ready. Three kinds are built in:
---
---  cast_point  a spell aimed at the hero whose cast point is running
---              (Assassinate, Finger of Death, Laguna Blade ...). The
---              landing time is the cast point left plus the projectile's
---              flight when its speed is known.
---  arrival     an enemy on his way to the hero: a charge (Charge of
---              Darkness), a carry (Snowball) or a leap (Life Break, Pounce,
---              Grappling Claw, Blast Off). The landing time comes from
---              ThreatData.ComputeArrivalTime.
---  projectile  a projectile flying at the hero (a stun bolt): a record of
---              lib/projectiles by its handle. The landing time is that
---              module's Eta (ledger L-040).
---
---A projectile in a line is answered by lib/defense's HandleLineProjectile,
---not here. A hero can add or replace kinds through cfg.kinds.
---
---The logic was written three times before this module: in Lina (her armed
---tick), in Sniper, and in Bex.lua (arm_cast_point, first_ready_save and
---cast_point_tick, v0.2.3 to v0.2.10). This is Bex's, moved here without a
---change in what it does, because it is the smallest and every branch of it
---has an offline sim. The retry gap and the give-up time are Lina's
---(armed_post_fire): a row whose dispatch found no save is tried again after
---the gap, and dropped after 4 s.
---
---Written 12 Dec 2026 for Bex.lua v0.3.0 (ledger L-008). New module: no
---other lib file changed for it. 14 Dec 2026, Bex.lua v0.6.0 (ledger
---L-040): the projectile kind, cfg.projectiles and the row field
---caster_optional.
---
---  local Armed = require("lib.armed")
---  local sched = Armed.New {
---      rows      = state.armed_threats, -- the hero's own table, keyed by string. It stays
---                                       -- the same table: lib/defense counts it with
---                                       -- CountConcurrentExcluding.
---      now       = fn() -> seconds,
---      me        = fn() -> the hero,
---      tlog      = fn(level, event, kv),          (optional)
---      head_save = fn(row, t_imp) -> save name or nil  (the first save of the chain that is ready)
---      lead_of   = fn(save, row) -> seconds before the hit at which that save goes
---      fire      = fn(row, t_imp, key) -> true when a save went out (the hero's dispatch)
---      kinds     = { [kind] = fn(row, now, sched) -> t_imp|nil, drop|nil, extra_log|nil }  (optional)
---      retry_gap = seconds between attempts after a fire that found nothing (default 0.1)
---      give_up_s = seconds after the first attempt at which the row is dropped (default 4.0)
---      events    = { [kind] = log event prefix }  (optional; see Armed.EVENTS)
---      dist      = fn(unit) -> distance from the hero  (optional)
---      origin    = fn(unit) -> position                (optional)
---      alive     = fn(unit) -> boolean                 (optional; lib/target IsAlive)
---      kv_lookup = fn(ability, key, fallback) -> value (arrival: speeds from the game data)
---      TD        = lib/threat_data                     (optional; required when missing)
---      projectiles = lib/projectiles                   (optional; required when missing)
---  }
---  sched:Arm(key, row)            -> true, or false when the key is already armed
---  sched:Disarm(key, why)         -> true when a row was removed
---  sched:DisarmWhere(pred, why)   -> how many rows were removed
---  sched:Tick()                   -- per row: landing time, then drop, wait or fire
---  sched:Get(key), sched:Count()
---
---Any row: caster_optional = true skips the caster_gone drop (a bolt from
---the fog has no caster, and a bolt outlives a caster who dies).
---Rows of kind cast_point (the default when row.kind is nil):
---  caster, mod, ability, category, max_dist, cp, arm_t, speed, marker_seen
---  Dropped, in this order: caster_gone, out_of_range, cast_broken (a stun or
---  hex during the cast point), cast_cancelled (the mark on the hero went away,
---  or the ability phase ended early), landed, fired, gave_up.
---Rows of kind arrival:
---  caster, mod (the threat the save chain is resolved for), travel_mod (the
---  THREAT_ARRIVAL_TIMING key: the mark the caster carries while he travels),
---  ability, category, arm_t, cp (cast point still to run at arm time),
---  mod_handle (optional: a modifier whose ability gives the speed),
---  timeout (optional, seconds)
---  Dropped, in this order: caster_gone, ended (the caster carried travel_mod
---  and no longer does), timeout, landed (he is within CONTACT_R of her: a
---  caster who stands next to her after the hit would otherwise keep a small
---  landing time for ever), not_aimed (a leap whose caster faces more than 30
---  degrees away from the hero), moving_away (a leap whose caster went away
---  from her over the last 0.2 s), no_timing, landed (time 0), fired, gave_up.
---Rows of kind projectile:
---  handle (the lib/projectiles record), caster (with caster_optional, may be
---  nil), mod, ability, category, eta_unknown (optional, seconds: the landing
---  time to use when Eta gives none)
---  Dropped, in this order: caster_gone (not with caster_optional), ended (no
---  record: it landed, was dodged or expired), no_timing (no Eta and no
---  eta_unknown), landed (time 0), fired, gave_up. Its fire line adds handle
---  and speed.
---
---Log lines (through cfg.tlog): "<prefix>_fire" (level 1: mod, save, t_imp,
---and what the kind adds) before each attempt, "<prefix>_end" (level 2: mod,
---why) when a row is dropped. Prefixes: Armed.EVENTS.

local Armed = {}

Armed.RETRY_GAP_S = 0.1      -- Lina's armed_post_fire
Armed.GIVE_UP_S   = 4.0      -- Lina's armed_post_fire
Armed.LEAP_TIMEOUT_S = 1.5   -- Lina's LINA_ARM_KIND_DEFAULT.leap: a leap sends no end event
Armed.FACING_DEG  = 30       -- the cone lib/anim uses for "aimed at me"
Armed.AWAY_WINDOW_S = 0.2    -- implementation plan 2.4, step 4
Armed.AWAY_TOL    = 40       -- units; more than this away from her in the window [GUESS]
Armed.CONTACT_R   = 150      -- units; an approach this close has landed [GUESS]
Armed.CP_PHASE_MIN_LEFT = 0.15  -- Bex v0.2.10: the ability phase is read only while this much cast point is left

Armed.EVENTS = { cast_point = "cast_point_threat", arrival = "arrival_threat",
                 projectile = "projectile_threat" }   -- projectile: L-040

-- Approaches that take time, by THREAT_ARRIVAL_TIMING kind. The others
-- (cast points, channels, instant jumps such as Phantom Strike) are not
-- arrival rows.
Armed.ARRIVAL_KINDS = { homing_charge = true, homing_carry = true, leap = true }

---The arrival entries of a threat catalog, indexed two ways: by the entry's
---key (the mark the caster travels with) and by its kv_ability. Pure.
---Find an entry by its ability through by_ability, not through
---ABILITY_TO_THREAT: kez_grappling_claw maps to the slow there, and the
---timing entry is keyed by modifier_kez_grappling_claw_movement.
---@param TD table lib/threat_data
---@return table { by_key = { [travel_mod] = entry }, by_ability = { [ability] = travel_mod } }
function Armed.ArrivalIndex(TD)
    local by_key, by_ability = {}, {}
    local cat = TD and TD.THREAT_ARRIVAL_TIMING
    if type(cat) == "table" then
        for key, e in pairs(cat) do
            if type(e) == "table" and Armed.ARRIVAL_KINDS[e.kind] then
                by_key[key] = e
                if type(e.kv_ability) == "string" then by_ability[e.kv_ability] = key end
            end
        end
    end
    return { by_key = by_key, by_ability = by_ability }
end

local function fmt2(x) return string.format("%.2f", x) end

local function hexed(u)
    local ms = Enum and Enum.ModifierState
    local st = ms and ms.MODIFIER_STATE_HEXED
    return st ~= nil and NPC.HasState(u, st)
end

----------------------------------------------------------------------------
-- built-in kinds: fn(row, now, sched) -> t_imp | nil, drop | nil, extra | nil
----------------------------------------------------------------------------
Armed.KINDS = {}

-- Bex.lua v0.2.10's cast_point_tick, the part between "the caster is alive"
-- and "the hit landed", in the same order and with the same side effects.
function Armed.KINDS.cast_point(a, t, s)
    local c = a.caster
    local d = s:Dist(c)
    local cp_left = (a.cp or 0) - (t - (a.arm_t or t))
    -- After the cast point the projectile has flown for -cp_left seconds,
    -- so the same sum keeps counting down.
    local t_imp = cp_left + (a.speed and d / a.speed or 0)
    local marker = NPC.HasModifier(s.cfg.me(), a.mod)
    if marker then a.marker_seen = true end
    local phase_over = false
    if cp_left > Armed.CP_PHASE_MIN_LEFT then
        local cab = NPC.GetAbility(c, a.ability)
        local okp, ph = false, nil
        if cab then okp, ph = pcall(Ability.IsInAbilityPhase, cab) end
        phase_over = okp and ph == false
    end
    if a.max_dist and d > a.max_dist then
        return nil, "out_of_range"
    elseif cp_left > 0 and (NPC.IsStunned(c) or hexed(c)) then
        return nil, "cast_broken"                 -- a stun or hex cancels his cast point
    elseif cp_left > 0 and ((a.marker_seen and not marker) or phase_over) then
        return nil, "cast_cancelled"              -- he called it off (a fake cast)
    end
    return t_imp
end

-- An enemy on his way. Implementation plan 2.4, steps 3 and 4.
function Armed.KINDS.arrival(a, t, s)
    local c = a.caster
    local me = s.cfg.me()
    if not me then return nil, "no_self" end
    local TD = s:TD()
    local entry = TD and TD.THREAT_ARRIVAL_TIMING and TD.THREAT_ARRIVAL_TIMING[a.travel_mod]
    if not entry then return nil, "no_timing" end
    -- The mark he travels with. The names are the catalogue's and were not
    -- all seen in game, so "it went away" counts only once it was seen.
    local h
    if a.travel_mod then
        local okm, mh = pcall(NPC.GetModifier, c, a.travel_mod)
        if okm and mh then h = mh end
    end
    if h then
        a.mark_seen = true
    elseif a.mark_seen then
        return nil, "ended"
    end
    local el = t - (a.arm_t or t)
    if a.timeout and el > a.timeout then return nil, "timeout" end
    if s:Dist(c) <= Armed.CONTACT_R then return nil, "landed" end
    if entry.kind == "leap" then
        local mp, cpos = s:Origin(me), s:Origin(c)
        if mp and cpos then
            local oka, ang = pcall(NPC.FindRotationAngle, c, mp)
            if oka and type(ang) == "number" and math.deg(math.abs(ang)) > Armed.FACING_DEG then
                return nil, "not_aimed"
            end
            -- Did he go away from where she is now? Her own steps do not
            -- count: both distances are taken from her present spot.
            local hist = a._hist
            if not hist then hist = {}; a._hist = hist end
            hist[#hist + 1] = { t = t, x = cpos.x or 0, y = cpos.y or 0 }
            while #hist > 2 and (t - hist[2].t) >= Armed.AWAY_WINDOW_S do table.remove(hist, 1) end
            local old = hist[1]
            if (t - old.t) >= Armed.AWAY_WINDOW_S - 1e-9 then
                local mx, my = mp.x or 0, mp.y or 0
                local d_old = math.sqrt((old.x - mx) ^ 2 + (old.y - my) ^ 2)
                local d_now = math.sqrt(((cpos.x or 0) - mx) ^ 2 + ((cpos.y or 0) - my) ^ 2)
                if d_now > d_old + Armed.AWAY_TOL then return nil, "moving_away" end
            end
        end
    end
    local cp_row = a.cp or 0
    local ok, t_imp, _, _, speed = pcall(TD.ComputeArrivalTime, a.travel_mod, c, me, h or a.mod_handle,
        s.cfg.kv_lookup, { elapsed_s = math.max(0, el - cp_row) })
    if not ok or type(t_imp) ~= "number" then return nil, "no_timing" end
    -- ComputeArrivalTime adds the entry's whole cast point on every call:
    -- count only what is left of the row's own cast point.
    t_imp = t_imp - (entry.cast_point or 0) + math.max(0, cp_row - el)
    return t_imp, nil, { speed = string.format("%.0f", speed or 0), caster_mark = a.mark_seen and "seen" or "-" }
end

-- A projectile flying at the hero, by its lib/projectiles record (ledger
-- L-040; implementation plan 2 of 14 Dec, 4.4 step 2).
function Armed.KINDS.projectile(a, t, s)
    local P = s:Projectiles()
    local rec = P and P.Get and P.Get(a.handle)
    if not rec then return nil, "ended" end        -- it landed, was dodged or expired
    local me = s.cfg.me()
    local pos = me and s:Origin(me) or nil
    local ok, eta = pcall(P.Eta, rec, t, pos)
    if not ok or type(eta) ~= "number" then
        if type(a.eta_unknown) ~= "number" then return nil, "no_timing" end
        eta = a.eta_unknown
    end
    return eta, nil, { handle = tostring(a.handle), speed = string.format("%.0f", tonumber(rec.speed) or 0) }
end

----------------------------------------------------------------------------
-- the scheduler
----------------------------------------------------------------------------
local Scheduler = {}
Scheduler.__index = Scheduler

---@param cfg table see the header
function Armed.New(cfg)
    assert(type(cfg) == "table", "Armed.New: cfg must be a table")
    assert(type(cfg.rows) == "table", "Armed.New: cfg.rows must be the hero's table")
    local s = setmetatable({}, Scheduler)
    s.cfg = cfg
    s.rows = cfg.rows
    s.retry_gap = cfg.retry_gap or Armed.RETRY_GAP_S
    s.give_up_s = cfg.give_up_s or Armed.GIVE_UP_S
    s.kinds = {}
    for k, fn in pairs(Armed.KINDS) do s.kinds[k] = fn end
    for k, fn in pairs(cfg.kinds or {}) do s.kinds[k] = fn end
    s.events = {}
    for k, v in pairs(Armed.EVENTS) do s.events[k] = v end
    for k, v in pairs(cfg.events or {}) do s.events[k] = v end
    return s
end

function Scheduler:_log(level, event, kv)
    local f = self.cfg.tlog
    if f then pcall(f, level, event, kv) end
end

function Scheduler:_prefix(row)
    local k = row.kind or "cast_point"
    return self.events[k] or (tostring(k) .. "_threat")
end

---The lib/projectiles module (cfg.projectiles, else required once). L-040.
function Scheduler:Projectiles()
    if self.cfg.projectiles then return self.cfg.projectiles end
    if self._proj == nil then
        local ok, p = pcall(require, "lib.projectiles")
        self._proj = ok and type(p) == "table" and p or false
    end
    return self._proj or nil
end

---The lib/threat_data module (cfg.TD, else required once).
function Scheduler:TD()
    if self.cfg.TD then return self.cfg.TD end
    if self._td == nil then
        local ok, td = pcall(require, "lib.threat_data")
        self._td = ok and td or false
    end
    return self._td or nil
end

function Scheduler:Origin(u)
    if self.cfg.origin then return self.cfg.origin(u) end
    if not (u and Entity.IsEntity(u)) then return nil end
    return Entity.GetAbsOrigin(u)
end

---Distance from the hero to u (cfg.dist when given).
function Scheduler:Dist(u)
    if self.cfg.dist then return self.cfg.dist(u) end
    local a, b = self:Origin(self.cfg.me()), self:Origin(u)
    if not (a and b) then return math.huge end
    return math.sqrt(((a.x or 0) - (b.x or 0)) ^ 2 + ((a.y or 0) - (b.y or 0)) ^ 2)
end

function Scheduler:_Alive(u)
    if self.cfg.alive then return self.cfg.alive(u) == true end
    if not (u and Entity.IsEntity(u)) then return false end
    if self._target == nil then
        local ok, tg = pcall(require, "lib.target")
        self._target = ok and tg or false
    end
    if self._target and self._target.IsAlive then return self._target.IsAlive(u) == true end
    return Entity.IsAlive(u) == true
end

---Arm a row under key. A key that is already armed keeps its first row.
---@return boolean armed
function Scheduler:Arm(key, row)
    if type(key) ~= "string" or type(row) ~= "table" then return false end
    if self.rows[key] then return false end
    row.kind = row.kind or "cast_point"
    row.arm_t = row.arm_t or self.cfg.now()
    row._try_first, row._try_last = nil, nil   -- a re-armed row starts its retry clock again
    self.rows[key] = row
    return true
end

function Scheduler:Get(key) return self.rows[key] end

function Scheduler:Count()
    local n = 0
    for _ in pairs(self.rows) do n = n + 1 end
    return n
end

---@return boolean removed
function Scheduler:Disarm(key, why)
    local a = self.rows[key]
    if not a then return false end
    self.rows[key] = nil
    self:_log(2, self:_prefix(a) .. "_end", { mod = a.mod, why = why or "disarmed" })
    return true
end

---Disarm every row for which pred(row, key) is true.
---@return integer removed
function Scheduler:DisarmWhere(pred, why)
    local keys = {}
    for k, a in pairs(self.rows) do
        local ok, hit = pcall(pred, a, k)
        if ok and hit then keys[#keys + 1] = k end
    end
    for i = 1, #keys do self:Disarm(keys[i], why) end
    return #keys
end

function Scheduler:_TickRow(key, a, t)
    local cfg = self.cfg
    local fn = self.kinds[a.kind or "cast_point"]
    local drop
    if not fn then
        drop = "unknown_kind"
    elseif not a.caster_optional and not self:_Alive(a.caster) then   -- caster_optional: L-040
        drop = "caster_gone"
    else
        local t_imp, why, extra = fn(a, t, self)
        if why then
            drop = why
        elseif type(t_imp) ~= "number" then
            drop = "no_timing"
        elseif t_imp <= 0 then
            drop = "landed"
        else
            a.t_imp = t_imp
            local head = cfg.head_save(a, t_imp)
            local lead = head and (cfg.lead_of(head, a) or 0)
            if head and t_imp <= lead then
                if a._try_last and (t - a._try_last) < self.retry_gap then
                    return                                -- wait for the retry gap
                end
                a._try_first = a._try_first or t
                if (t - a._try_first) > self.give_up_s then
                    drop = "gave_up"
                else
                    a._try_last = t
                    local kv = { mod = a.mod, save = head, t_imp = fmt2(t_imp) }
                    if extra then for k, v in pairs(extra) do kv[k] = v end end
                    self:_log(1, self:_prefix(a) .. "_fire", kv)
                    if cfg.fire(a, t_imp, key) then drop = "fired" end
                end
            end
        end
    end
    if drop then
        if self.rows[key] == a then self.rows[key] = nil end
        self:_log(2, self:_prefix(a) .. "_end", { mod = a.mod, why = drop })
    end
end

---One pass over the rows: landing time, then drop, wait or fire.
function Scheduler:Tick()
    if next(self.rows) == nil then return end
    local t = self.cfg.now()
    local keys = {}
    for k in pairs(self.rows) do keys[#keys + 1] = k end
    for i = 1, #keys do
        local a = self.rows[keys[i]]
        if a then self:_TickRow(keys[i], a, t) end
    end
end

return Armed
