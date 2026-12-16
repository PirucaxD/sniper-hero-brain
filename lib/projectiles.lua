---@meta
---lib/projectiles.lua - the projectiles in flight, by handle.
---
---Wire(callbacks) chains the five projectile callbacks of the API
---(uczone-api-v2.0-2026-11-06/cheats-types-and-callbacks/callbacks.md):
---OnProjectile and OnTargetProjectileDestroy for projectiles that follow a
---unit, OnLinearProjectileCreate and OnLinearProjectileDestroy for the ones
---that fly in a line, and OnProjectileLoc for the ones that fly to a spot
---(no destroy event: such a record ends with GC). Each projectile is kept in
---a table by its handle from its creation to its end, and the probe and the
---subscribers, when there are any, are called on both. In the API, source,
---target and ability of a projectile can be nil (a cast from the fog, a
---projectile with no ability).
---
---What the game sends (Bex's field tests 8 to 10, plan 2 of 14 Dec, 3.1):
---  F6  a unit-target spell that flies arrives as OnProjectile with its source
---      and its ability: Tusk's Snowball (speed 625, dodgeable=false,
---      isAttack=false, name nil), ending on its target 2.5 to 2.75 s later.
---      Attacks arrive too (name "sniper_base_attack", isAttack=true,
---      dodgeable=true, ability nil, speed 3000). That stun bolts arrive the
---      same way is likely and not yet shown.
---  F7  maxImpactTime and expireTime were 0 on those events: the landing time
---      comes from distance and speed (Eta).
---  F8  the global LinearProjectiles exists in the game; GetAll() gives each
---      row's handle, position, velocity, start_position, max_dist, max_speed
---      and source (may be nil), and no name (Poll).
---
---Written 12 Dec 2026 for Bex.lua v0.3.0 (ledger L-010): records and a probe,
---logging only. Completed 14 Dec 2026 for Bex.lua v0.6.0 (ledger L-039):
---the source's position, ability name and team at create, records of kind
---"loc", the landing time (Eta), the incoming list, the line list, the line
---poll and subscribers. No export of L-010 changed.
---
---  local Projectiles = require("lib.projectiles")
---  Projectiles.Init { now = fn() -> seconds, probe = fn(event, rec, data) }
---  Projectiles.Wire(callbacks)          -- before the hero gate wraps them
---  Projectiles.SetProbe(fn or nil)
---  Projectiles.Subscribe(fn, key)       -- fn(event, rec, data); a key replaces
---                                       -- the earlier subscriber with that key
---  Projectiles.Get(handle) -> rec | nil,  Projectiles.Count() -> n
---  Projectiles.GC(now)                  -- drops records past their time
---  Projectiles.Eta(rec, now, pos) -> seconds | nil, second value (see Eta)
---  Projectiles.Incoming(unit, { attacks = true | false | nil }) -> { rec, ... }
---  Projectiles.Linear() -> { rec, ... }
---  Projectiles.Poll(now) -> true when LinearProjectiles was read
---
---  rec = { kind = "target" | "line" | "loc", handle, t0, name, source, target,
---          ability, ab_name, src_team, p0, speed, dodgeable, is_attack,
---          expire, max_impact, target_loc, origin, velocity, distance,
---          pos, pos_t, adopted }   (fields the event did not carry are nil)
---  probe and subscriber events: "create", "destroy" (rec is nil for the
---  destroy of a handle never seen)

local Projectiles = {}

Projectiles.live = {}          -- handle -> rec
Projectiles.subscribers = {}   -- { fn, key } in the order they came; Init leaves them
Projectiles.MAX_AGE_S = 12     -- a record whose destroy was missed is dropped after this long
Projectiles.POLL_GAP_S = 0.05  -- Poll reads LinearProjectiles at most this often
Projectiles.POS_FRESH_S = 0.2  -- Eta uses a polled position of a line this young [GUESS]
Projectiles.LOC_SLACK_S = 1.0  -- a "loc" record lives this long past its flight

local cfg = { now = nil, probe = nil }
local last_poll = nil

local function now_t()
    if cfg.now then return cfg.now() end
    if GameRules and GameRules.GetGameTime then return GameRules.GetGameTime() end
    return 0
end

local function call_probe(event, rec, data)
    local p = cfg.probe
    if not p then return end
    pcall(p, event, rec, data)
end

---The probe, then every subscriber, each in pcall.
local function notify(event, rec, data)
    call_probe(event, rec, data)
    local list = Projectiles.subscribers
    for i = 1, #list do pcall(list[i].fn, event, rec, data) end
end

local function safe(f, ...)
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, ...)
    if ok then return v end
    return nil
end

---x, y of a vector or a { x, y } table; nil when it has none.
local function xy(v)
    if v == nil then return nil end
    local ok, x, y = pcall(function() return v.x, v.y end)
    if ok and type(x) == "number" and type(y) == "number" then return x, y end
    return nil
end

local function dist(ax, ay, bx, by) return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2) end

---Where the source stands now, only when it is an entity that is not
---dormant: a dormant hero's position is where he was last seen.
local function source_pos(src)
    if src == nil or not Entity then return nil end
    if not safe(Entity.IsEntity, src) then return nil end
    if safe(Entity.IsDormant, src) then return nil end
    return safe(Entity.GetAbsOrigin, src)
end

local function ability_name(ab)
    if ab == nil or not Ability then return nil end
    local n = safe(Ability.GetName, ab)
    if type(n) == "string" and n ~= "" then return n end
    return nil
end

local function team_of(src)
    if src == nil or not Entity then return nil end
    return safe(Entity.GetTeamNum, src)
end

---@param c table|nil { now = fn, probe = fn(event, rec, data) }
function Projectiles.Init(c)
    c = c or {}
    cfg.now = c.now
    cfg.probe = c.probe
    Projectiles.live = {}
    last_poll = nil
end

function Projectiles.SetProbe(fn) cfg.probe = fn end

---Call fn(event, rec, data) on every create and destroy, after the probe,
---in pcall. Any number of subscribers; Init leaves them. With a key, a later
---call with the same key replaces that subscriber (a brain that loads again
---without clearing this module keeps one).
---@return boolean subscribed
function Projectiles.Subscribe(fn, key)
    if type(fn) ~= "function" then return false end
    local list = Projectiles.subscribers
    if key ~= nil then
        for i = 1, #list do
            if list[i].key == key then
                list[i].fn = fn
                return true
            end
        end
    end
    list[#list + 1] = { fn = fn, key = key }
    return true
end

function Projectiles.Get(handle)
    if handle == nil then return nil end
    return Projectiles.live[handle]
end

function Projectiles.Count()
    local n = 0
    for _ in pairs(Projectiles.live) do n = n + 1 end
    return n
end

---Seconds a "loc" record flies, from its start spot to its target spot.
local function loc_flight(r)
    local sx, sy = xy(r.p0)
    local tx, ty = xy(r.target_loc)
    if not (sx and tx) or type(r.speed) ~= "number" or r.speed <= 0 then return nil end
    return dist(sx, sy, tx, ty) / r.speed
end

---Drop records older than MAX_AGE_S (their destroy event was missed), past
---their own expire time, or (kind "loc", which has no destroy event) past
---their flight plus LOC_SLACK_S.
function Projectiles.GC(t)
    t = t or now_t()
    for h, r in pairs(Projectiles.live) do
        local age = t - (r.t0 or t)
        local fl = (r.kind == "loc") and loc_flight(r) or nil
        if age > Projectiles.MAX_AGE_S
           or (type(r.expire) == "number" and r.expire > 0 and t > r.expire + 1)
           or (fl and age > fl + Projectiles.LOC_SLACK_S) then
            Projectiles.live[h] = nil
        end
    end
end

function Projectiles.OnProjectile(data)
    if type(data) ~= "table" then return end
    local src = data.source
    local rec = {
        kind = "target", handle = data.handle, t0 = now_t(), name = data.name,
        source = src, target = data.target, ability = data.ability,
        speed = data.moveSpeed, dodgeable = data.dodgeable, is_attack = data.isAttack,
        expire = data.expireTime, max_impact = data.maxImpactTime,
        -- L-039: read once, at create
        p0 = source_pos(src), ab_name = ability_name(data.ability), src_team = team_of(src),
        target_loc = data.target_loc,
    }
    if data.handle ~= nil then Projectiles.live[data.handle] = rec end
    notify("create", rec, data)
end

function Projectiles.OnTargetProjectileDestroy(data)
    if type(data) ~= "table" then return end
    local rec = Projectiles.Get(data.handle)
    if data.handle ~= nil then Projectiles.live[data.handle] = nil end
    notify("destroy", rec, data)
end

function Projectiles.OnLinearProjectileCreate(data)
    if type(data) ~= "table" then return end
    local rec = {
        kind = "line", handle = data.handle, t0 = now_t(), name = data.name,
        source = data.source, origin = data.origin, velocity = data.velocity,
        speed = data.maxSpeed, distance = data.distance,
        src_team = team_of(data.source),
    }
    if data.handle ~= nil then Projectiles.live[data.handle] = rec end
    notify("create", rec, data)
end

function Projectiles.OnLinearProjectileDestroy(data)
    if type(data) ~= "table" then return end
    local rec = Projectiles.Get(data.handle)
    if data.handle ~= nil then Projectiles.live[data.handle] = nil end
    notify("destroy", rec, data)
end

---A projectile flying to a spot (L-039). The API sends no destroy event for
---it: GC ends the record after its flight.
function Projectiles.OnProjectileLoc(data)
    if type(data) ~= "table" then return end
    local src = data.source
    local rec = {
        kind = "loc", handle = data.handle, t0 = now_t(), name = data.name,
        source = src, target = data.target, p0 = data.sourceLoc, target_loc = data.targetLoc,
        speed = data.moveSpeed, dodgeable = data.dodgeable, is_attack = data.isAttack,
        expire = data.expireTime, src_team = team_of(src),
    }
    if data.handle ~= nil then Projectiles.live[data.handle] = rec end
    notify("create", rec, data)
end

---Seconds until the front of a line record is level with (tx, ty), and the
---distance of that spot from the line. Its front: a polled position younger
---than POS_FRESH_S moved on by the time since, else origin plus speed times
---the record's age. nil when the front is past that level or the level lies
---beyond the end of the flight.
local function line_eta(rec, t, tx, ty)
    local vx, vy = xy(rec.velocity)
    if not vx then return nil end
    local vl = math.sqrt(vx * vx + vy * vy)
    if vl <= 0 then return nil end
    local speed = rec.speed
    if type(speed) ~= "number" or speed <= 0 then speed = vl end
    local dx, dy = vx / vl, vy / vl
    local ox, oy = xy(rec.origin)
    -- level with a point past the end of its flight: never
    if ox and type(rec.distance) == "number" and rec.distance > 0
       and (tx - ox) * dx + (ty - oy) * dy > rec.distance then
        return nil
    end
    local fx, fy
    local px, py = xy(rec.pos)
    if px and type(rec.pos_t) == "number" and (t - rec.pos_t) <= Projectiles.POS_FRESH_S then
        local lag = math.max(0, t - rec.pos_t)
        fx, fy = px + dx * speed * lag, py + dy * speed * lag
    elseif ox then
        local age = math.max(0, t - (rec.t0 or t))
        fx, fy = ox + dx * speed * age, oy + dy * speed * age
    else
        return nil
    end
    local rx, ry = tx - fx, ty - fy
    local along = rx * dx + ry * dy
    if along < 0 then return nil end   -- its front is already past that spot
    return along / speed, math.abs(rx * dy - ry * dx)
end

---When the projectile arrives, in seconds from `t` (default: this module's
---clock, the one its records' t0 use).
---  target: the distance from where its source stood at create (p0) to
---          `pos` (where its target is now), minus speed times the record's
---          age, never below 0, over the speed. nil without p0 or a positive
---          speed. A max_impact later than t is used instead (F7: it was 0
---          in every probed event).
---  loc:    the same from its start spot to its target spot; second value:
---          `pos`'s distance from that target spot.
---  line:   the time until its front is level with `pos`; second value:
---          `pos`'s distance from the line. nil when its front is already
---          past that level, or when that level lies beyond the end of its
---          flight (origin plus distance): it will never be level with it.
---@return number|nil seconds
---@return number|nil second
function Projectiles.Eta(rec, t, pos)
    if type(rec) ~= "table" then return nil end
    t = t or now_t()
    local hx, hy = xy(pos)
    if rec.kind == "line" then
        if not hx then return nil end
        return line_eta(rec, t, hx, hy)
    end
    if rec.kind ~= "loc" and type(rec.max_impact) == "number" and rec.max_impact > t then
        return rec.max_impact - t
    end
    local speed = rec.speed
    if type(speed) ~= "number" or speed <= 0 then return nil end
    local sx, sy = xy(rec.p0)
    if not sx then return nil end
    local tx, ty
    if rec.kind == "loc" then tx, ty = xy(rec.target_loc) else tx, ty = hx, hy end
    if not tx then return nil end
    local left = dist(sx, sy, tx, ty) - speed * math.max(0, t - (rec.t0 or t))
    local eta = math.max(0, left) / speed
    if rec.kind == "loc" then return eta, hx and dist(hx, hy, tx, ty) or nil end
    return eta
end

---The live target records whose target is `unit`. opts.attacks: true, only
---attacks; false, only the others; nil, both.
---@return table list
function Projectiles.Incoming(unit, opts)
    local out = {}
    if unit == nil then return out end
    local want = opts and opts.attacks
    for _, r in pairs(Projectiles.live) do
        if r.kind == "target" and r.target ~= nil and (rawequal(r.target, unit) or r.target == unit) then
            local atk = r.is_attack == true
            if want == nil or atk == want then out[#out + 1] = r end
        end
    end
    return out
end

---The live line records.
---@return table list
function Projectiles.Linear()
    local out = {}
    for _, r in pairs(Projectiles.live) do
        if r.kind == "line" then out[#out + 1] = r end
    end
    return out
end

---Read LinearProjectiles.GetAll() (F8), at most every POLL_GAP_S, in pcall:
---a line record of the same handle gets pos and pos_t; a line with no record
---(its create event was missed) is adopted (adopted = true, no name) and the
---probe and subscribers get a "create" for it. Without the global: nothing.
---@return boolean read
function Projectiles.Poll(t)
    t = t or now_t()
    if last_poll and t >= last_poll and (t - last_poll) < Projectiles.POLL_GAP_S then return false end
    last_poll = t
    if type(LinearProjectiles) ~= "table" or type(LinearProjectiles.GetAll) ~= "function" then return false end
    local ok, list = pcall(LinearProjectiles.GetAll)
    if not ok or type(list) ~= "table" then return false end
    for _, row in pairs(list) do
        if type(row) == "table" and row.handle ~= nil then
            local rec = Projectiles.live[row.handle]
            if rec then
                if rec.kind == "line" then rec.pos, rec.pos_t = row.position, t end
            else
                local vx, vy = xy(row.velocity)
                local speed = row.max_speed
                if (type(speed) ~= "number" or speed <= 0) and vx then speed = math.sqrt(vx * vx + vy * vy) end
                -- t0 such that origin + speed * age is where it is now
                local t0 = t
                local sx, sy = xy(row.start_position)
                local px, py = xy(row.position)
                if sx and px and type(speed) == "number" and speed > 0 then t0 = t - dist(sx, sy, px, py) / speed end
                rec = {
                    kind = "line", handle = row.handle, t0 = t0, adopted = true,
                    source = row.source, origin = row.start_position or row.position, velocity = row.velocity,
                    speed = speed, distance = row.max_dist, pos = row.position, pos_t = t,
                    src_team = team_of(row.source),
                }
                Projectiles.live[row.handle] = rec
                notify("create", rec, row)
            end
        end
    end
    return true
end

---Chain the five callbacks: the hero's own callback first, then ours (the
---same order as lib/anim and lib/damage). Ours runs in pcall: an error here
---must not break the hero's callback.
---@param callbacks table
function Projectiles.Wire(callbacks)
    local function chain(name, ours)
        local prev = callbacks[name]
        callbacks[name] = function(...)
            if prev then prev(...) end
            pcall(ours, ...)
        end
    end
    chain("OnProjectile",              Projectiles.OnProjectile)
    chain("OnTargetProjectileDestroy", Projectiles.OnTargetProjectileDestroy)
    chain("OnLinearProjectileCreate",  Projectiles.OnLinearProjectileCreate)
    chain("OnLinearProjectileDestroy", Projectiles.OnLinearProjectileDestroy)
    chain("OnProjectileLoc",           Projectiles.OnProjectileLoc)      -- L-039
end

return Projectiles
