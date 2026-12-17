---@meta
---Sniper/zone.lua - where a Shrapnel zone does the most, as plain math.
---
---v6 placed every zone by one rule: aim where the target will be 1.5 s from
---now. That lead went from 1.5 s to 0.5 s and back to 1.5 s over three
---builds, because each value suits one way of moving and fails the others.
---The rebuild decision's check (a target at 350 speed, level 3 Shrapnel,
---four placements against five things he can do) showed it plainly: every
---rule wins one column and loses another. The lead was never the problem.
---The right spot depends on what he is doing.
---
---So this module does not pick a lead. It scores a candidate spot by what it
---delivers over the zone's life, in damage ticks and seconds slowed, over
---several ways the target may move, weighted by what he is doing now. Then it
---returns the best spot and says why.
---
---HOW IT FINDS THE SPOT
---  1. It lists candidates: for each way he may move, where that path is at
---     and after arming and the spot he enters at its near edge; spots that
---     hold two of his ways at arming; a ring around where he may be. A
---     fight adds every place anyone may be at arming and the spots that
---     hold two of those places, then keeps the 16 that cover the most.
---  2. It scores each one by walking every way he may move through the
---     zone's life, event by event (see deliver below).
---  3. It climbs from the best three that are apart, in eight directions,
---     halving the step until no step helps.
---  tools/run_kernel_tests.lua holds the result against a grid search over
---  the whole cast range. It costs about 1 ms for one target and 2 to 5 ms
---  in a five-hero fight, so ask it on the tick a cast is decided, not on
---  every frame.
---
---None of this makes Shrapnel automatic. The planner answers "where" when a
---combo the player triggered asks for a zone, and Zone.Worth says whether the
---answer is worth a charge.
---
---It makes no engine calls. The brain hands it positions, speeds and states
---as plain numbers, which is what lets it run, and be tested, without the
---game.
---
---THE RULES OF THE ZONE (the `rules` argument; the brain reads the first six
---live from the ability, Zone.RULE_KEYS names the keys)
---  radius    400/425/450/475 by level                         7.42a data
---  slow      10/15/20/25, percent                             7.42a data
---  dps       30/45/60/75 damage a second (shrapnel_damage)    7.42a data
---  duration  10 s                                             7.42a data
---  linger    2 s: the slow stays this long after he leaves    7.42a data
---  delay     1.2 s from the end of the cast to arming         7.42a data
---            (the caller adds it to the cast point and Sniper's turn and
---            passes the total as q.arm)
---  The rest are how the game ticks a zone, not ability values. Zone.RULES
---  holds the measured ones; a rules table passed in overrides them.
---  Measured in the 16 Dec 2026 Hero Demo run (49 ticks on two heroes, who
---  stood in the zones, or died in one and came back on the same spot; no
---  hero crossed a rim):
---  tick      1 s between one hero's ticks. The zone keeps no clock of its
---            own: his beat starts when his slow lands, with a tick in
---            that frame. That was at arming for a hero on the spot, and
---            the frame his slow landed again for a hero back in a live
---            zone after dying in it, on a new beat (see deliver below).
---  first_tick  0: from his being in the armed zone to his slow landing
---            (in the game a frame or two, 0.03 to 0.07 s after arming).
---  tail      0.2 s: the zone still ticks this long past arming + duration,
---            then the slow comes off at once, with no linger. One run put
---            the end between 0.17 and 0.27 s.
---  Not measured yet (the lobby sheet's "Walk in, step out and back" run):
---  A hero who walks in. The walk ticks him as he crosses the rim, the way
---            a hero is ticked when his slow lands at arming or on his
---            return. The slow reads as due to expire 0.05 s after it
---            lands, which suggests the zone renews it every frame or two
---            and would catch a walk-in as fast; but no walk-in was seen.
---            If his slow lands late, the walk counts at most one tick too
---            many per entry. [VERIFY]
---  Ticks outside. The walk counts none while he is out of the zone, even
---            with the slow still on him: the cautious reading. [VERIFY]
---  keep      seconds a hero's clock outlives his stepping out. Back sooner
---            and his ticks keep their old beat; later and he ticks as he
---            steps in. A death takes the slow off, so the run's returns
---            do not bear on this. nil means `linger`, as if the slow
---            carried the clock, which is also the cautious reading. 0:
---            every entry ticks at once. [VERIFY]
---  stack     true: a second zone over the same spot adds its own ticks.
---            Leave it nil until measured: the planner then counts no tick
---            from the new zone while he stands in a live one. That much
---            the owner saw in the v6.15.82 demo: three zones on one spot
---            dealt what one did (v6.15.84's notes). Still open is the beat
---            he is on once the old zone ends: the walk keeps the one the
---            new zone started on him. [VERIFY]
---  A tick deals dps * tick before his magic resistance (measured: 60 at
---  0.659 took 40). The zone reads its damage after the cast: one cast at
---  level 3, with Shrapnel leveled 0.28 s later, before it armed, ticked
---  at level 4's. Whether it reads at each tick or when the slow lands,
---  that run cannot tell.
---
---  Zone.Plan(q) -> plan or nil
---    q.purpose  "chase"   he is running: ahead on his way out, so he crosses
---                         the whole zone
---               "hold"    he is stunned, rooted or committed: on him, with
---                         room for where he walks once he can
---               "fight"   the most enemies for the most seconds
---               "finish"  he is low: where he will be when the zone arms
---    q.me       { x, y } Sniper's spot
---    q.range    cast range, bonuses included (1800 in the 7.42a data)
---    q.arm      seconds from now until the zone arms
---    q.rules    the table above
---    q.targets  list of { x, y, vx, vy, speed, state, hold, away, w, need, main }
---                 vx, vy   his velocity (Zone.Velocity), nil or 0 when still
---                 speed    his move speed now
---                 state    "moving", "fleeing", "held" or "standing"
---                          (nil: moving when he has a velocity, else standing)
---                 hold     seconds he cannot walk yet (held)
---                 away     { x, y } a unit vector toward his way out, used as
---                          his heading when he stands (default: away from
---                          Sniper)
---                 w        his weight in a fight (default 1)
---                 need     ticks that finish him (finish)
---                 main     the target the combo is about (default: the first)
---    q.live     zones already live, from Zone.Live
---    q.blur     seconds of doubt on each tick (default Zone.BLUR, see deliver)
---  plan
---    x, y       where to cast
---    value      what the spot is worth, in tick-equivalents (Zone.PURPOSE)
---    ticks, slow   expected damage ticks and seconds slowed, summed over the
---               targets that count for the purpose
---    damage     ticks * dps * tick, before magic resistance
---    per        per target { ticks, slow, damage }
---    label      the candidate the spot came from, and how far the climb
---               moved it
---    why        one line for the panel and the log
---    tried, evals  candidates simulated, spots scored in all
---
---MARKS
---  [GUESS]   a weight or a time that is reasoned, not measured. The ways he
---            may move and their weights are the planner's beliefs about
---            players, and field tests 3 and 4 are where they get tuned.
---  [VERIFY]  a game rule that one lobby measurement settles.

local Zone = {}
do
    local sqrt, cos, sin, max, min, huge, pi = math.sqrt, math.cos, math.sin, math.max, math.min, math.huge, math.pi

    -- The ability's own keys for the rules above (sniper_shrapnel in the
    -- 7.42a data), so the brain can read them live and fall back to the
    -- generated data. slow_movement_speed is negative in the data.
    Zone.RULE_KEYS = {
        radius = "radius", slow = "slow_movement_speed", dps = "shrapnel_damage",
        duration = "duration", linger = "slow_duration", delay = "damage_delay",
    }

    -- The rules that are no ability value, how the game ticks a zone, as the
    -- 16 Dec 2026 Hero Demo run measured them. A rules table passed in
    -- overrides any of them. `keep` and `stack` are left out on purpose: see
    -- the header.
    Zone.RULES = {
        tick = 1,          -- 1.000 s between one hero's ticks
        first_tick = 0,    -- his slow, and its tick, a frame or two after arming
        tail = 0.2,        -- a tick 0.17 s past arming + duration, none 0.27 s past
    }

    ------------------------------------------------- velocity over a window ---
    -- v6 kept the last 5 positions it had sampled and read a velocity from
    -- them. Its comment assumed 15 calls a second, which makes 5 samples a
    -- third of a second. At 60 calls a second the same 5 samples span 67 ms,
    -- and one side step swings the "smoothed" velocity. Keeping samples by
    -- time instead of by count gives the same window at any call rate. The
    -- slope is a least squares fit, so one noisy sample moves it less than a
    -- first-to-last difference would.
    --
    -- Kept from v6, where each one was learned: a gap in the samples (he left
    -- vision) restarts the track; a jump faster than anyone walks (Blink, a
    -- teleport, a knockback) restarts it; under 60 units a second he stands.
    Zone.TRACK = {
        window = 0.3,     -- seconds of samples the fit uses (v6's intent, [GUESS])
        gap = 0.25,       -- a longer silence restarts the track (v6.15.127)
        foot = 700,       -- units a second no walk can reach (v6.15.194)
        still = 60,       -- below this he is standing (v6.15.197)
        min_span = 0.08,  -- the fit needs at least this much time
    }

    ---Add one sample to a hero's track: a plain list the caller keeps per hero
    ---({} to start). Returns the track.
    function Zone.Track(track, t, x, y, o)
        o = o or Zone.TRACK
        local n = #track
        if n > 0 then
            local last = track[n]
            local dt = t - last.t
            if dt <= 0 then return track end         -- the same moment twice
            local dx, dy = x - last.x, y - last.y
            local cap = o.foot * (dt + 0.05)
            if dt > o.gap or dx * dx + dy * dy > cap * cap then
                for i = n, 1, -1 do track[i] = nil end
                n = 0
            end
        end
        track[n + 1] = { t = t, x = x, y = y }
        while track[1].t < t - o.window do table.remove(track, 1) end
        return track
    end

    ---His velocity from the last `window` seconds of the track. Returns vx, vy
    ---(0, 0 when he stands), or nil when the track is too short or too old.
    function Zone.Velocity(track, now, o)
        o = o or Zone.TRACK
        local n = #track
        if n < 2 or now - track[n].t > o.gap then return nil end
        local t0 = track[n].t
        local m, st, sx, sy, stt, stx, sty = 0, 0, 0, 0, 0, 0, 0
        local oldest = t0
        for i = n, 1, -1 do
            local s = track[i]
            if s.t < now - o.window then break end
            local tt = s.t - t0
            m = m + 1
            st, sx, sy = st + tt, sx + s.x, sy + s.y
            stt, stx, sty = stt + tt * tt, stx + tt * s.x, sty + tt * s.y
            oldest = s.t
        end
        if m < 2 or t0 - oldest < o.min_span then return nil end
        local den = m * stt - st * st
        if den <= 0 then return nil end
        local vx = (m * stx - st * sx) / den
        local vy = (m * sty - st * sy) / den
        if vx * vx + vy * vy < o.still * o.still then return 0, 0 end
        return vx, vy
    end

    ------------------------------------------------------ ways he may move ---
    -- A way of moving is four numbers: does he walk before `at`, does he walk
    -- after it, and by how much he turns at `at`. Turns are relative to his
    -- heading: his velocity when he walks, his way out when he stands.
    Zone.TURN_AT = 0.5   -- [GUESS] when a walking hero changes his mind (the decision doc's check used 0.5 s)

    -- The mix of ways he may move, by what he is doing now. [GUESS] all of it.
    -- "go" is standing until he can (held) or until the zone arms (standing),
    -- then walking off.
    Zone.MOVES = {
        moving   = { { "on", 0.40 }, { "stop", 0.15 }, { "left", 0.15 }, { "right", 0.15 }, { "back", 0.15 } },
        fleeing  = { { "on", 0.60 }, { "left", 0.15 }, { "right", 0.15 }, { "stop", 0.05 }, { "back", 0.05 } },
        held     = { { "go", 0.50 }, { "go_left", 0.25 }, { "go_right", 0.25 } },
        standing = { { "still", 0.40 }, { "go", 0.30 }, { "go_left", 0.15 }, { "go_right", 0.15 } },
    }

    -- name -> walks before, walks after, turn (radians), change at TURN_AT
    -- (true) or at his go time (false), or never (nil)
    local SHAPES = {
        on       = { true,  true,  0,       nil },
        stop     = { true,  false, 0,       true },
        left     = { true,  true,  pi / 2,  true },
        right    = { true,  true,  -pi / 2, true },
        back     = { true,  true,  pi,      true },
        go       = { false, true,  0,       false },
        go_left  = { false, true,  pi / 2,  false },
        go_right = { false, true,  -pi / 2, false },
        still    = { false, false, 0,       nil },
    }
    Zone.SHAPES = SHAPES

    -- The ways of moving for one target, as { w, pre, post, at, rot }.
    local function moves_of(tg, arm)
        local list = Zone.MOVES[tg.state] or Zone.MOVES.standing
        local go_at = (tg.state == "held") and (tg.hold or 0) or arm
        local out = {}
        for i = 1, #list do
            local sh = SHAPES[list[i][1]]
            local at = huge
            if sh[4] == true then at = Zone.TURN_AT elseif sh[4] == false then at = go_at end
            out[i] = { w = list[i][2], pre = sh[1], post = sh[2], at = at, rot = sh[3], name = list[i][1] }
        end
        return out
    end

    -- Heading, speed and state of one target, filled in once per plan.
    local function prepare(tg, me)
        local vx, vy = tg.vx or 0, tg.vy or 0
        local v = sqrt(vx * vx + vy * vy)
        local hx, hy
        if v > 1e-6 then
            hx, hy = vx / v, vy / v
        elseif tg.away then
            local a = sqrt(tg.away.x ^ 2 + tg.away.y ^ 2)
            if a > 1e-9 then hx, hy = tg.away.x / a, tg.away.y / a end
        end
        if not hx then
            local dx, dy = tg.x - me.x, tg.y - me.y
            local d = sqrt(dx * dx + dy * dy)
            if d > 1e-9 then hx, hy = dx / d, dy / d else hx, hy = 1, 0 end
        end
        local state = tg.state or ((v > 1e-6) and "moving" or "standing")
        return { x = tg.x, y = tg.y, hx = hx, hy = hy, speed = tg.speed or v, state = state,
                 hold = tg.hold, w = tg.w or 1, need = tg.need, src = tg }
    end

    ------------------------------------------- one spot, one target, one move ---
    -- What one zone does to one target walking one way, from now until the
    -- zone ends: the damage ticks it adds and the seconds of slow it adds.
    -- The slow follows the game's rule as the 7.42a data gives it: inside the
    -- zone he is slowed, and the slow stays `linger` seconds after he leaves.
    -- A slowed hero walks slower, which keeps him inside longer; that
    -- feedback is why this walks his path instead of intersecting one line
    -- with one circle.
    --
    -- The ticks follow what the 16 Dec 2026 Hero Demo run measured (49
    -- ticks on two heroes): the zone keeps no clock of its own. Each hero
    -- has one, and it starts when his slow lands: he takes a tick then and
    -- one every `tick` seconds while he stays. The run saw that at arming
    -- and on heroes who came back into a live zone after dying in it;
    -- nobody walked in. The walk takes a walk-in the same way: his clock
    -- starts as he steps in, so he is hit at once, where a clock kept by
    -- the zone would make him wait up to a second [VERIFY]. Stepping out
    -- stops his ticks, and whether a hero who steps back in soon keeps his
    -- old beat (`keep`) is not seen yet either.
    --
    -- The walk goes from event to event, not in fixed steps. Between two
    -- events nothing changes: he walks one straight line at one speed, he is
    -- inside or outside every zone the whole time, and his ticks in between
    -- see exactly that. The events are the zone arming, his change of mind,
    -- a rim crossed, a slow wearing off, a live zone starting or ending, and
    -- the end of the zone's life. There are a dozen or two, so the answer is
    -- exact and a spot costs microseconds, which is what lets Zone.Plan
    -- search instead of guessing.
    --
    -- Exact is not what a plan wants, though. With exact ticks a spot can
    -- win by a hair: shift the zone 30 units and his stay is a few
    -- hundredths of a second longer, enough for one more tick before he
    -- steps out. No cast hits that on purpose; our arming time and his
    -- reactions are both off by more. So the walk can blur the ticks: a
    -- tick counts by the share of the moments around it, `blur` seconds
    -- either side, that would still find him inside. A spot that holds him
    -- well past a tick then beats one that lets him out just after it, and
    -- the value changes smoothly as the spot moves, which also helps the
    -- search climb. The zone's end is a moment of doubt too, but only for a
    -- hero who came in after it armed: one whose clock started at arming is
    -- on the zone's own beat, and the two move together. With no blur the
    -- count is exact.

    local EPS = 1e-6     -- units: a rim this close counts as reached
    local MAX_EVENTS = 256   -- a walk needs a few dozen; a game script must never spin

    -- Is he inside the circle (cx, cy, r) just after now, and how many units
    -- of walking until that changes (huge: not while he keeps this line)?
    -- (dx, dy) is his unit heading, nil when he stands.
    local function circle(x, y, dx, dy, cx, cy, r)
        local ex, ey = x - cx, y - cy
        local c = ex * ex + ey * ey - r * r
        if not dx then return c <= 0, huge end
        -- the rim is where |e + l * d| = r, that is l^2 + 2bl + c = 0
        local b = ex * dx + ey * dy
        local disc = b * b - c
        if disc <= 0 then return false, huge end      -- his line misses it
        local q = sqrt(disc)
        local l1, l2 = -b - q, -b + q
        if l2 <= EPS then return false, huge end      -- it is behind him
        if l1 <= EPS then return true, l2 end         -- inside: he leaves at l2
        return false, l1                              -- ahead: he enters at l1
    end

    -- How much of a tick at tk, give or take `blur`, falls before the moment
    -- e he leaves: 1 well before it, a half on it, 0 well after.
    local function share(tk, e, blur)
        return min(1, max(0, (e - tk + blur) / (2 * blur)))
    end

    local function deliver(cx, cy, tg, mv, R, arm, live, blur)
        local x, y = tg.x, tg.y
        local hx, hy = tg.hx, tg.hy
        local c, s = cos(mv.rot), sin(mv.rot)
        local ax, ay = hx * c - hy * s, hx * s + hy * c        -- heading after the change
        local v = tg.speed or 0
        local r = R.radius
        local t_end = arm + R.duration                         -- its life, for the slow
        local tick = R.tick or Zone.RULES.tick
        if not (tick > 0) then tick = Zone.RULES.tick end      -- a zero tick would never end the loops below
        local first = R.first_tick or Zone.RULES.first_tick
        local t_out = t_end + (R.tail or Zone.RULES.tail)      -- its last tick
        local keep = R.keep
        if keep == nil then keep = R.linger or 0 end
        blur = blur or 0
        local slow_f = 1 - (R.slow or 0) / 100
        local linger = R.linger or 0
        local stack = R.stack
        local nlive = live and #live or 0
        local ticks, slowed = 0, 0
        local new_until, old_until = -huge, -huge             -- when each slow wears off

        -- his tick clock
        local stay = false            -- he is in the armed zone and his clock runs
        local locked = false          -- his beat is the zone's own: his clock started at arming
        local due                     -- his next tick
        local last, left              -- his last tick, and when he last stepped out
        local marks, nmarks = {}, 0   -- blurred: this stay's ticks that count, settled at its end
        local counted = false         -- whether his ticks counted in the last stretch

        -- His stay ends at e. Blurred, each of its ticks counts by its share,
        -- and the beats just after e count by theirs: a hair of doubt would
        -- have kept him in for them. When the zone's end closes a stay on
        -- the zone's own beat, there is no doubt and every tick counts.
        local function close(e, by_rim)
            if blur > 0 then
                if by_rim or not locked then
                    for i = 1, nmarks do ticks = ticks + share(marks[i], e, blur) end
                    if counted then
                        local tk = due
                        while tk < e + blur do
                            ticks = ticks + share(tk, e, blur)
                            tk = tk + tick
                        end
                    end
                else
                    ticks = ticks + nmarks
                end
                nmarks = 0
            end
            stay, left = false, e
        end

        local t = 0
        for _ = 1, MAX_EVENTS do
            if t >= t_out then break end
            local after = t >= mv.at
            local walks
            if after then walks = mv.post else walks = mv.pre end
            local dx, dy                                       -- nil: he stands
            if walks and v > 0 then
                if after then dx, dy = ax, ay else dx, dy = hx, hy end
            end

            -- what is true until the next event, and when that comes
            local t_next = t_out
            if t < arm and arm < t_next then t_next = arm end
            if t < t_end and t_end < t_next then t_next = t_end end
            if not after and mv.at < t_next then t_next = mv.at end
            local rim = huge                                   -- units to the nearest rim ahead
            local inside = false
            if t >= arm then
                local l
                inside, l = circle(x, y, dx, dy, cx, cy, r)
                if l < rim then rim = l end
            end
            local in_old = false
            for i = 1, nlive do
                local z = live[i]
                if t < z.from then
                    if z.from < t_next then t_next = z.from end
                elseif t < z.to then
                    if z.to < t_next then t_next = z.to end
                    local zin, l = circle(x, y, dx, dy, z.x, z.y, z.r)
                    in_old = in_old or zin
                    if l < rim then rim = l end
                end
            end
            local by_new = inside or t < new_until
            local by_old = in_old or t < old_until
            if not inside and by_new and new_until < t_next then t_next = new_until end
            if not in_old and by_old and old_until < t_next then t_next = old_until end

            -- his clock: a stay ends when he steps out and starts when he
            -- is in the armed zone. Back within `keep` of stepping out, his
            -- old beat goes on; otherwise he ticks on entry, on a beat of
            -- his own unless this is the moment the zone arms.
            if stay and not inside then close(t, true) end
            if inside and not stay then
                if last and t - left <= keep + 1e-9 then
                    due = last + math.ceil((t - last) / tick - 1e-9) * tick
                else
                    due, locked = t + first, t <= arm + 1e-9
                end
                stay = true
            end

            -- He can never come back: the zone is armed, he is past every
            -- change, its slow has worn off, and he stands or walks away
            -- from its center, so his distance from it only grows.
            if t >= arm and (after or mv.at == huge) and not by_new
               and (not dx or (x - cx) * dx + (y - cy) * dy >= 0) then
                return ticks, slowed
            end

            local sp = 0
            if dx then sp = v * ((by_new or by_old) and slow_f or 1) end
            if sp > 0 and rim < huge and t + rim / sp < t_next then t_next = t + rim / sp end

            -- his ticks up to and including the next event: one on the very
            -- moment he steps out finds him on the rim, and the rim counts
            -- as inside
            counted = inside and (stack or not in_old)
            if inside then
                while due <= t_next + 1e-9 and due <= t_out + 1e-9 do
                    if counted then
                        if blur > 0 then
                            nmarks = nmarks + 1
                            marks[nmarks] = due
                        else
                            ticks = ticks + 1
                        end
                    end
                    last, due = due, due + tick
                end
            end

            local span = t_next - t
            local in_life = min(t_next, t_end) - t
            if in_life > 0 and by_new and not by_old then slowed = slowed + in_life end
            if sp > 0 then x, y = x + dx * sp * span, y + dy * sp * span end
            if inside then new_until = t_next + linger end
            if in_old then old_until = t_next + linger end
            t = t_next
        end
        if stay then close(min(t, t_out), false) end
        return ticks, slowed
    end

    ---What a zone at (cx, cy) does to one target, for one way of moving or
    ---averaged over his mix. Returns expected ticks and seconds slowed.
    ---  o.move   a name from Zone.SHAPES, or nil for the mix of his state
    ---  o.live   zones already live (Zone.Live)
    ---  o.blur   seconds of blur on each tick (default 0: the exact count)
    ---  o.me     Sniper's spot, for a target who stands with no way out
    function Zone.Deliver(cx, cy, target, rules, arm, o)
        o = o or {}
        local me = o.me or { x = target.x - 1, y = target.y }
        local tg = prepare(target, me)
        local list = moves_of(tg, arm)
        if o.move then
            local sh = SHAPES[o.move]
            local at = huge
            if sh[4] == true then at = Zone.TURN_AT
            elseif sh[4] == false then at = (tg.state == "held") and (tg.hold or 0) or arm end
            list = { { w = 1, pre = sh[1], post = sh[2], at = at, rot = sh[3] } }
        end
        local ticks, slow = 0, 0
        for i = 1, #list do
            local a, b = deliver(cx, cy, tg, list[i], rules, arm, o.live, o.blur)
            ticks, slow = ticks + list[i].w * a, slow + list[i].w * b
        end
        return ticks, slow
    end

    ------------------------------------------------------------ purposes ---
    -- What a tick and a second of slow are worth, by purpose. [GUESS] all.
    -- A runner kept slow is worth as much as damage; a held hero is there to
    -- be hurt; a finish wants enough ticks and nothing past them.
    Zone.PURPOSE = {
        chase  = { tick = 1.0, slow = 1.0 },
        hold   = { tick = 1.0, slow = 0.25 },
        fight  = { tick = 1.0, slow = 0.5, everyone = true },
        finish = { tick = 1.0, slow = 0.1, cap = true },
    }
    Zone.FIGHT_SHORTLIST = 16   -- candidates a fight simulates, after a cheap first sort
    Zone.FIGHT_MOMENTS = { 0, 1, 3, 6 }   -- seconds after arming that the cheap sort looks at
    Zone.EDGE = 50              -- [GUESS] how far inside the rim "the near edge" aims
    Zone.BLUR = 0.15            -- [GUESS] seconds of doubt about when he is where (see deliver)
    Zone.TODAY_LEAD = 1.5       -- v6's rule: aim where he will be this many seconds from now

    ---------------------------------------------------------- candidates ---
    -- Two spots in the same 20 by 20 square are the same spot. The squares
    -- are kept in out.seen, so listing a spot costs the same however many
    -- are listed.
    local function add(out, x, y, label)
        local key = math.floor(x / 20) * 4096 + math.floor(y / 20)
        if out.seen[key] then return end
        out.seen[key] = true
        out[#out + 1] = { x = x, y = y, label = label, n = #out + 1 }
    end

    -- Both crossing points of two circles (x, y, r), as in lib/aim's BestCircle.
    local function crossings(ax, ay, bx, by, r, out, label)
        local dx, dy = bx - ax, by - ay
        local d = sqrt(dx * dx + dy * dy)
        if d < 1e-6 or d > 2 * r then return end
        local l = d / 2
        local h = sqrt(max(0, r * r - l * l))
        local px, py = ax + dx * l / d, ay + dy * l / d
        add(out, px - dy / d * h, py + dx / d * h, label)
        add(out, px + dy / d * h, py - dx / d * h, label)
    end

    -- Where one way of moving puts him at time t, ignoring the zone's slow,
    -- and the way he faces then (0, 0 when he stands).
    local function path_at(tg, mv, t)
        local v = tg.speed or 0
        local c, s = cos(mv.rot), sin(mv.rot)
        local ax, ay = tg.hx * c - tg.hy * s, tg.hx * s + tg.hy * c
        local t1 = min(t, mv.at)
        local x, y = tg.x, tg.y
        if mv.pre then x, y = x + tg.hx * v * t1, y + tg.hy * v * t1 end
        if t <= mv.at then
            if mv.pre then return x, y, tg.hx, tg.hy end
            return x, y, 0, 0
        end
        if mv.post then return x + ax * v * (t - mv.at), y + ay * v * (t - mv.at), ax, ay end
        return x, y, 0, 0
    end

    -- Spots worth simulating for one target. For every way he may move: where
    -- that path is when the zone arms and a little later, and the spot he
    -- enters at its near edge as it arms, so he crosses the whole zone. Then
    -- his own spot, v6's spot, the middle of where the mix puts him at
    -- arming, a ring around that middle, and the spots that hold two of his
    -- ways at once. v6's spot is there so the planner, judged by its own
    -- beliefs, never does worse than today's rule.
    local function around(out, tg, R, arm)
        add(out, tg.x, tg.y, "his spot")
        local vx, vy = tg.src.vx or 0, tg.src.vy or 0
        add(out, tg.x + vx * Zone.TODAY_LEAD, tg.y + vy * Zone.TODAY_LEAD,
            string.format("today's rule, where he is %.1f s from now", Zone.TODAY_LEAD))
        local mx, my = 0, 0
        for j = 1, #tg.moves do
            local mv = tg.moves[j]
            local name = mv.name or "move"
            local times = { arm * 0.5, arm, arm + 0.75, arm + 1.5, arm + 3 }
            for i = 1, #times do
                local x, y = path_at(tg, mv, times[i])
                add(out, x, y, string.format("%s, where he is %.1f s from now", name, times[i]))
            end
            local t0 = max(arm, (mv.at < huge) and mv.at or 0)
            local x, y, dx, dy = path_at(tg, mv, t0)
            if dx ~= 0 or dy ~= 0 then
                local e = R.radius - Zone.EDGE
                add(out, x + dx * e, y + dy * e, name .. ", he crosses it from the near edge")
            end
            local ax, ay = path_at(tg, mv, arm)
            mx, my = mx + mv.w * ax, my + mv.w * ay
        end
        add(out, mx, my, "the middle of where he may be at arming")
        for k = 0, 7 do
            for _, f in ipairs({ 0.5, 1 }) do
                add(out, mx + cos(k * pi / 4) * f * R.radius, my + sin(k * pi / 4) * f * R.radius,
                    "near where he may be at arming")
            end
        end
        -- spots that hold two of his ways at once: where both are at
        -- arming sits just inside the rim
        for i = 1, #tg.moves do
            local ix, iy = path_at(tg, tg.moves[i], arm)
            for j = i + 1, #tg.moves do
                local jx, jy = path_at(tg, tg.moves[j], arm)
                local label = tg.moves[i].name .. " or " .. tg.moves[j].name .. ", both inside at arming"
                crossings(ix, iy, jx, jy, R.radius - Zone.EDGE, out, label)
            end
        end
    end

    -- Pull a spot inside the cast range, along the line from Sniper.
    local function clamp(c, me, range)
        local dx, dy = c.x - me.x, c.y - me.y
        local d = sqrt(dx * dx + dy * dy)
        if d > range and d > 1e-9 then
            c.x, c.y = me.x + dx / d * range, me.y + dy / d * range
            c.label = c.label .. ", pulled into range"
        end
    end

    ---------------------------------------------------------------- plan ---

    -- Score one spot: every target that counts, every way he may move.
    local function score(cx, cy, list, P, R, arm, live, blur, per)
        local value = 0
        for i = 1, #list do
            local tg = list[i]
            local et, es = 0, 0
            local mv = tg.moves
            for j = 1, #mv do
                local a, b = deliver(cx, cy, tg, mv[j], R, arm, live, blur)
                if P.cap and tg.need then a = min(a, tg.need) end
                et, es = et + mv[j].w * a, es + mv[j].w * b
            end
            value = value + tg.w * (P.tick * et + P.slow * es)
            if per then per[i] = { ticks = et, slow = es } end
        end
        return value
    end

    -- The candidates above are where good spots usually are, not where the
    -- best one is: the best zone for a hero who may turn sits between his
    -- paths, at a spot no single path names. So the planner climbs from the
    -- best few candidates: it tries a step in eight directions, moves to the
    -- best one while that helps, and halves the step when none does. The
    -- climbs start from different spots because a turning hero leaves more
    -- than one hill.
    Zone.SEARCH = {
        starts = 3,                              -- climbs, from the best candidates that are apart
        apart = 0.5,                             -- starts at least this many radii apart
        steps = { 0.5, 0.25, 0.125, 0.0625 },    -- step sizes, in radii
        moves = 6,                               -- most moves at one step size
    }
    local DIRS = {}
    for i = 0, 7 do DIRS[i + 1] = { cos(i * pi / 4), sin(i * pi / 4) } end

    local function climb(x, y, value, eval, me, range, radius)
        local S = Zone.SEARCH
        for k = 1, #S.steps do
            local step = radius * S.steps[k]
            for _ = 1, S.moves do
                local bx, by, bv = nil, nil, value
                for d = 1, 8 do
                    local nx, ny = x + DIRS[d][1] * step, y + DIRS[d][2] * step
                    local ex, ey = nx - me.x, ny - me.y
                    local dd = sqrt(ex * ex + ey * ey)
                    if dd > range then nx, ny = me.x + ex / dd * range, me.y + ey / dd * range end
                    local v = eval(nx, ny)
                    if v > bv + 1e-9 then bx, by, bv = nx, ny, v end
                end
                if not bx then break end
                x, y, value = bx, by, bv
            end
        end
        return x, y, value
    end

    ---The best spot for one zone, inside the cast range, or nil when the
    ---question is missing a part. See the header for q and the plan.
    function Zone.Plan(q)
        local P = Zone.PURPOSE[q.purpose or "fight"]
        local R, arm, me = q.rules, q.arm, q.me
        if not (P and R and arm and me and q.targets and #q.targets > 0) then return nil end

        local all, main = {}, nil
        for i = 1, #q.targets do
            local tg = prepare(q.targets[i], me)
            tg.moves = moves_of(tg, arm)
            all[i] = tg
            if q.targets[i].main then main = tg end
        end
        main = main or all[1]
        local counted = P.everyone and all or { main }

        -- candidates: around the main target
        local range = q.range or huge
        local cand = { seen = {} }
        around(cand, main, R, arm)
        local places
        if P.everyone then
            -- A fight adds every place anyone may be when it arms, weighted
            -- by how likely it is, and every spot that holds two of those
            -- places just inside its rim. A disc that covers the most points
            -- can always be slid until two of them sit on its rim, so the
            -- best cover at arming is among these spots. lib/aim's
            -- BestCircle rests on the same fact.
            places = {}
            for i = 1, #all do
                local tg = all[i]
                for j = 1, #tg.moves do
                    local x, y = path_at(tg, tg.moves[j], arm)
                    places[#places + 1] = { x = x, y = y, w = tg.w * tg.moves[j].w }
                end
            end
            for i = 1, #places do
                local a = places[i]
                add(cand, a.x, a.y, "where one of them may be at arming")
                for j = i + 1, #places do
                    local b = places[j]
                    add(cand, (a.x + b.x) / 2, (a.y + b.y) / 2, "between two of them")
                    crossings(a.x, a.y, b.x, b.y, R.radius - Zone.EDGE, cand, "holding two of them")
                end
            end
        end
        for i = 1, #cand do clamp(cand[i], me, range) end

        -- Hundreds of fight spots are too many to simulate. A cheap count of
        -- who each one covers, at arming and at a few moments after, picks
        -- the ones worth it: a hero who stays inside counts at every moment,
        -- one who walks through counts once.
        if places and #cand > Zone.FIGHT_SHORTLIST then
            local r2 = R.radius * R.radius
            local later = {}
            for i = 1, #all do
                local tg = all[i]
                for j = 1, #tg.moves do
                    for k = 1, #Zone.FIGHT_MOMENTS do
                        local x, y = path_at(tg, tg.moves[j], arm + Zone.FIGHT_MOMENTS[k])
                        later[#later + 1] = { x = x, y = y, w = tg.w * tg.moves[j].w }
                    end
                end
            end
            for i = 1, #cand do
                local c, n = cand[i], 0
                for j = 1, #later do
                    local p = later[j]
                    if (p.x - c.x) ^ 2 + (p.y - c.y) ^ 2 <= r2 then n = n + p.w end
                end
                c.quick = n
            end
            table.sort(cand, function(a, b)
                if a.quick ~= b.quick then return a.quick > b.quick end
                return a.n < b.n
            end)
            for i = #cand, Zone.FIGHT_SHORTLIST + 1, -1 do cand[i] = nil end
        end

        if #cand == 0 then return nil end
        local live, blur = q.live, q.blur or Zone.BLUR
        local evals = 0
        local function eval(x, y)
            evals = evals + 1
            return score(x, y, counted, P, R, arm, live, blur)
        end
        for i = 1, #cand do cand[i].value = eval(cand[i].x, cand[i].y) end
        -- ties keep the listing order, so the same question gets the same spot
        table.sort(cand, function(a, b)
            if a.value ~= b.value then return a.value > b.value end
            return a.n < b.n
        end)

        -- climb from the best few that are apart, keep the best summit
        local apart2 = (Zone.SEARCH.apart * R.radius) ^ 2
        local starts, best = {}, nil
        for i = 1, #cand do
            if #starts >= Zone.SEARCH.starts then break end
            local c, near = cand[i], false
            for j = 1, #starts do
                if (starts[j].x - c.x) ^ 2 + (starts[j].y - c.y) ^ 2 < apart2 then near = true; break end
            end
            if not near then
                starts[#starts + 1] = c
                local x, y, v = climb(c.x, c.y, c.value, eval, me, range, R.radius)
                if best == nil or v > best.value + 1e-9 then
                    best = { x = x, y = y, value = v, label = c.label, moved = sqrt((x - c.x) ^ 2 + (y - c.y) ^ 2) }
                end
            end
        end
        if best.moved >= 1 then best.label = string.format("%s, moved %.0f by the search", best.label, best.moved) end
        local best_value = best.value

        local per = {}
        score(best.x, best.y, counted, P, R, arm, live, blur, per)
        local plan = { x = best.x, y = best.y, value = best_value, ticks = 0, slow = 0, per = {},
                       purpose = q.purpose, label = best.label, tried = #cand, evals = evals }
        local per_tick = (R.dps or 0) * (R.tick or Zone.RULES.tick)
        for i = 1, #counted do
            local idx
            for k = 1, #all do if all[k] == counted[i] then idx = k end end
            plan.per[idx] = { ticks = per[i].ticks, slow = per[i].slow, damage = per[i].ticks * per_tick }
            plan.ticks = plan.ticks + per[i].ticks
            plan.slow = plan.slow + per[i].slow
        end
        plan.damage = plan.ticks * per_tick
        plan.why = string.format("%s: %s, ticks %.1f, slow %.1f s, value %.2f",
            q.purpose or "fight", best.label, plan.ticks, plan.slow, best_value)
        return plan
    end

    ---What the planner thinks a zone at (x, y) is worth, for the field-probe
    ---log (the plan against today's rule, side by side) and for tests that
    ---hold the planner against a grid search.
    function Zone.Score(q, x, y)
        local P = Zone.PURPOSE[q.purpose or "fight"]
        local all, main = {}, nil
        for i = 1, #q.targets do
            local tg = prepare(q.targets[i], q.me)
            tg.moves = moves_of(tg, q.arm)
            all[i] = tg
            if q.targets[i].main then main = tg end
        end
        main = main or all[1]
        return score(x, y, P.everyone and all or { main }, P, q.rules, q.arm, q.live, q.blur or Zone.BLUR)
    end

    ---------------------------------------------------------- live zones ---
    -- The zones on the ground, kept from casts the brain verified (a read of
    -- the charges after the cast point, never the order it sent). v6's
    -- coverage list recorded where it meant to cast, so a cast that failed
    -- still blocked the next charge. Times are game times.

    ---Remember one verified zone. `ledger` is a plain list ({} to start).
    ---`ends_at` is when it stops ticking, armed_at + duration + the tail
    ---(Zone.RULES.tail): a new zone's ticks wait until then.
    function Zone.Remember(ledger, x, y, radius, armed_at, ends_at)
        ledger[#ledger + 1] = { x = x, y = y, r = radius, armed_at = armed_at, ends_at = ends_at }
        return ledger
    end

    ---The zones still live at `now`, with times made relative to now, as
    ---Zone.Plan wants them in q.live. Forgets the ones that ended.
    function Zone.Live(ledger, now)
        local out = {}
        for i = #ledger, 1, -1 do
            local z = ledger[i]
            if z.ends_at <= now then
                table.remove(ledger, i)
            else
                out[#out + 1] = { x = z.x, y = z.y, r = z.r, from = z.armed_at - now, to = z.ends_at - now }
            end
        end
        return out
    end

    --------------------------------------------------------- worth a charge ---
    -- [GUESS] a zone that delivers less than one tick-equivalent is not worth
    -- a charge; `keep` charges stay in the pouch for the next fight. Both are
    -- the author's call; these are starting points.
    Zone.WORTH = { min_value = 1.0, keep = 0 }

    ---True when the plan is worth one of `charges`.
    function Zone.Worth(plan, charges, o)
        o = o or Zone.WORTH
        if not plan or (charges or 0) <= (o.keep or 0) then return false end
        return plan.value >= (o.min_value or 0)
    end
end

return Zone
