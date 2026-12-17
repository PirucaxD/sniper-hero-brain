-- tools/r_gate_report.lua: why Assassinate did not fire, counted from the
-- debug.log the brain already writes. Nothing in the brain changes.
--
--   lua5.4 tools/r_gate_report.lua C:\Umbrella\debug.log [more logs]
--   lua5.4 tools/r_gate_report.lua --buffer=100 debug.log
--   lua5.4 tools/r_gate_report.lua --self-test
--
-- While the combo key is held, every evaluation of the starter and the
-- teamfight tick writes one line with the gates of the R decision:
--
--   starter   | decision=fire|idle | archetype=r|dr|chip | ready_r | r_kill
--             | r_safe | r_need | r_range | r_leak | r_block | r_danger
--             | ta_left | force | eff_hp | r_dmg
--   teamfight | decision=... | archetype=tf_r|dr|tf_q|tf_e|tf_focus
--             | ready_r | r_alone | r_range | r_block | r_danger
--
-- The starter picks R when
--
--   (force or (r_kill and r_safe and r_need)) and ready_r
--     and (r_range or force) and not r_leak
--     and r_block == "-" and r_danger == "-"
--
-- (Sniper.lua, starter_tick), and the `dr` combo carries R too. From
-- v6.15.289 r_block names what on the target stops an R (Linken's, Lotus,
-- magic immunity, the back-off after an abort, ...) or is "-", and a dr
-- line with a block fires its other steps without R. From v6.15.291
-- r_danger closes the list: the aim safety test, "-" or the read that
-- failed (interrupt:<hero>:<spell or item>, reach:<hero>, hit, armed:<threat>).
-- The dr combo asks that test again when its R step fires, measured after
-- the push, and an r_aim_hold line with combo=dr then means the dr went on
-- without R. So a dr line counts as R when ready_r=y and r_block is "-",
-- whatever its r_danger says (that is the finisher's read, made before the
-- push), until an r_aim_hold combo=dr takes it back. Every r_aim_hold line
-- is counted by combo and read. A build that does not log a gate leaves it
-- open.
--
-- From v6.15.304 r_need=n also holds R while Take Aim's buff is up and its
-- autos should kill a hero beyond Sniper's own range before the buff ends.
-- ta_left is the buff's time left, "-" when it is down, so an r_need hold
-- with a number there is counted apart, as one made with the buff up.
--
-- For each evaluation where R was not picked, the report names the first
-- gate that failed in that order and also counts the evaluations where one
-- gate alone stood in the way. For r_kill=n with every other gate open, it
-- gives how far the kill was: eff_hp + buffer - r_dmg, where the buffer is
-- the brain's 100 HP overkill margin (state.OVERKILL_BUFFER_HP). A miss
-- smaller than the buffer is an R the buffer alone held back.
--
-- An evaluation repeats every tick while the key is down, so raw counts
-- weigh long holds heavily. The report also counts holds: a hold starts at
-- each combo_classify line, and it either saw R picked or it did not.
--
-- Idle starter lines are written at verbosity 3 only. At verbosity 1 the
-- log holds the evaluations where something fired (chip, for one) but not
-- those where nothing did; the report says so when it sees no idle line.

local DEFAULT_LOG = [[C:\Umbrella\debug.log]]

-- Parsing

-- "[INFO] [Sniper] starter | decision=fire | archetype=r | ..." -> event, kv
local function parse_line(line)
    line = line:gsub("^\239\187\191", "")
    local hero, body = line:match("^%[%w+%]%s*%[([^%]]+)%]%s*(.+)$")
    if hero ~= "Sniper" then return nil end
    local event, rest = body:match("^(%S+)%s*|?%s*(.*)$")
    if not event then return nil end
    local kv = {}
    for k, v in rest:gmatch("([%w_]+)=([^|%s]+)") do kv[k] = v end
    return event, kv
end

-- The starter's gates, in the order the decision reads them.
local STARTER_GATES = {
    { key = "ready_r", bad = "n", label = "R not ready (cooldown, mana or level)" },
    { key = "r_kill",  bad = "n", label = "R alone does not kill (with the buffer)", force_skips = true },
    { key = "r_safe",  bad = "n", label = "unsafe: magic immune, or an escape item ready", force_skips = true },
    { key = "r_need",  bad = "n", label = "autos expected to finish first", force_skips = true,
      buff_label = "autos expected to finish first, Take Aim's buff up" },
    { key = "r_range", bad = "n", label = "target inside the minimum range", force_skips = true },
    { key = "r_leak",  bad = "y", label = "target will leave cast range during the aim" },
    -- Logged after the force key has had its say: force skips the soft
    -- reasons and the back-off, never a dead or invulnerable target.
    { key = "r_block", open = "-", label = "target blocks R" },
    -- From v6.15.291. Asked only when R is ready and nothing blocks it, and
    -- "-" when the force key sent the R.
    { key = "r_danger", open = "-", label = "aim not safe" },
}

-- The teamfight lines log the kill math as r_alone, without the safety and
-- leak tests tf_r also runs, so an evaluation can show every gate open.
-- r_danger is the aim safety test for the line's own target; tf_r asks it
-- of each candidate (r_aim_hold combo=teamfight_tf_r).
local TF_GATES = {
    { key = "ready_r", bad = "n", label = "R not ready" },
    { key = "r_alone", bad = "n", label = "R alone does not kill (with the buffer)" },
    { key = "r_range", bad = "n", label = "target inside the minimum range" },
    { key = "r_block", open = "-", label = "target blocks R" },
    { key = "r_danger", open = "-", label = "aim not safe" },
}

-- A gate with `open` is closed by any other value and names it; a key the
-- line does not carry (an older build) leaves its gate open.
local function closed_label(kv, g)
    local v = kv[g.key]
    if v == nil then return nil end
    if g.open then
        if v == g.open then return nil end
        return g.label .. ": " .. v
    end
    if v == g.bad then
        if g.buff_label and (kv.ta_left or ""):match("^%d") then return g.buff_label end
        return g.label
    end
    return nil
end

local function failing(kv, gates)
    local out = {}
    local force = kv.force == "y"
    for _, g in ipairs(gates) do
        local label = closed_label(kv, g)
        if label and not (force and g.force_skips) then
            out[#out + 1] = { key = g.key, label = label }
        end
    end
    return out
end

-- Counting

local function new_report(buffer)
    return {
        buffer = buffer,
        lines = 0, sniper = 0,
        classify = { starter = 0, teamfight = 0 },
        starter = { evals = 0, r = 0, idle_seen = 0, no_target = 0, by_arch = {},
                    first = {}, only = {}, none_failed = 0, shortfall = {} },
        tf = { evals = 0, r = 0, no_target = 0, by_arch = {}, first = {}, only = {}, none_failed = 0 },
        heavy = {},
        aborts = {},
        fog = {},
        aim_holds = {},
        holds = {},
        -- The last dr counted as R, until an r_aim_hold combo=dr says its R
        -- step was held.
        last_dr = nil,
    }
end

local function bump(t, k) t[k] = (t[k] or 0) + 1 end

local BINS = { { 0, "at or below 0 (logged values disagree)" }, { 50, "1 to 50" }, { 100, "51 to 100" },
               { 200, "101 to 200" }, { 400, "201 to 400" }, { math.huge, "over 400" } }

local function shortfall_bin(s)
    for _, b in ipairs(BINS) do
        if s <= b[1] then return b[2] end
    end
end

local function current_hold(R)
    return R.holds[#R.holds]
end

-- A hold counts the evaluations that picked R, so a dr whose R step was
-- held later can be taken back.
local function hold_r(hold, n)
    if not hold then return end
    hold.r_n = hold.r_n + n
    hold.r = hold.r_n > 0
end

local function add_line(R, line)
    R.lines = R.lines + 1
    local event, kv = parse_line(line)
    if not event then return end
    R.sniper = R.sniper + 1
    if event == "combo_classify" then
        bump(R.classify, kv.mode == "teamfight" and "teamfight" or "starter")
        R.holds[#R.holds + 1] = { mode = kv.mode or "?", r = false, r_n = 0, evals = 0, first = {} }
        return
    end
    if event == "heavy_starter" then
        bump(R.heavy, (kv.decision or "?") .. (kv.reason and (": " .. kv.reason) or ""))
        return
    end
    if event == "r_abort" then
        -- From v6.15.289: forced=y when the force key sent the R.
        bump(R.aborts, (kv.reason or "?") .. (kv.forced == "y" and " (forced)" or ""))
        return
    end
    if event == "fog_snipe" then
        -- From v6.15.291 block= can also be an aim safety read.
        if kv.fired == "n" then bump(R.fog, kv.block or "?") end
        return
    end
    if event == "r_aim_hold" then
        local why = kv.why or "?"
        bump(R.aim_holds, (kv.combo or "?") .. ": " .. why)
        local d = R.last_dr
        if kv.combo == "dr" and d then
            R.last_dr = nil
            local label = "dr fired without R, aim not safe: " .. why
            d.S.r = d.S.r - 1
            bump(d.S.first, label)
            bump(d.S.only, label)
            if d.hold then
                hold_r(d.hold, -1)
                bump(d.hold.first, label)
            end
        end
        return
    end
    if event ~= "starter" and event ~= "teamfight" then return end

    local S = (event == "starter") and R.starter or R.tf
    if kv.reason == "no_target" or kv.target == "<nil>" then
        S.no_target = S.no_target + 1
        return
    end
    S.evals = S.evals + 1
    if kv.decision == "idle" then S.idle_seen = (S.idle_seen or 0) + 1 end
    local arch = kv.archetype or (kv.decision == "idle" and "nothing") or "?"
    bump(S.by_arch, arch)
    local hold = current_hold(R)
    if hold then hold.evals = hold.evals + 1 end

    -- A dr fires its peel whatever R does: its R step needs R ready and,
    -- from v6.15.289, no block (teamfight dr lines carry no r_block, so
    -- they count as R). From v6.15.291 the step can still be held by the
    -- aim test, which r_aim_hold combo=dr takes back. The r_danger of a dr
    -- line is the finisher's read, made before the push, so it is ignored.
    if arch == "dr" then
        local why
        if kv.ready_r == "n" then
            why = "R not ready"
        elseif kv.r_block ~= nil and kv.r_block ~= "-" then
            why = "target blocks R: " .. kv.r_block
        end
        if why then
            R.last_dr = nil
            local label = "dr fired without R, " .. why
            bump(S.first, label)
            bump(S.only, label)
            if hold then bump(hold.first, label) end
            return
        end
    end
    local fired = (event == "starter" and (arch == "r" or arch == "dr"))
        or (event == "teamfight" and (arch == "tf_r" or arch == "dr"))
    if fired then
        S.r = S.r + 1
        hold_r(hold, 1)
        R.last_dr = (arch == "dr") and { S = S, hold = hold } or nil
        return
    end
    -- The other lines carry the gate fields.
    local gates = (event == "starter") and STARTER_GATES or TF_GATES
    local bad = failing(kv, gates)
    if #bad == 0 then
        S.none_failed = S.none_failed + 1
        if hold then bump(hold.first, "no gate shown closed") end
        return
    end
    bump(S.first, bad[1].label)
    if hold then bump(hold.first, bad[1].label) end
    if #bad == 1 then bump(S.only, bad[1].label) end
    if event == "starter" and #bad == 1 and bad[1].key == "r_kill" then
        local eff, dmg = tonumber(kv.eff_hp), tonumber(kv.r_dmg)
        if eff and dmg then bump(S.shortfall, shortfall_bin(eff + R.buffer - dmg)) end
    end
end

-- Printing

local function sorted_counts(t)
    local list = {}
    for k, v in pairs(t) do list[#list + 1] = { k = k, v = v } end
    table.sort(list, function(a, b) if a.v ~= b.v then return a.v > b.v end return a.k < b.k end)
    return list
end

local function pct(n, d)
    if type(d) ~= "number" or d <= 0 then return "    " end
    return string.format("%3.0f%%", 100 * n / d)
end

local function print_counts(title, t, total)
    print(title)
    local list = sorted_counts(t)
    if #list == 0 then print("    (none)") end
    for _, e in ipairs(list) do
        print(string.format("    %6d  %s  %s", e.v, pct(e.v, total), e.k))
    end
end

local function print_report(R)
    local st, tf = R.starter, R.tf
    print(string.format("Lines read: %d, Sniper lines: %d", R.lines, R.sniper))
    print(string.format("Combo holds: %d starter, %d teamfight", R.classify.starter, R.classify.teamfight))
    print("")
    print(string.format("STARTER: %d evaluations with a target (%d without one)", st.evals, st.no_target))
    print(string.format("  R picked (archetype r or dr): %d  %s", st.r, pct(st.r, st.evals)))
    print_counts("  Archetype picked:", st.by_arch, st.evals)
    local not_r = st.evals - st.r
    print_counts(string.format("  R not picked (%d): first closed gate, in the decision's order", not_r),
        st.first, not_r)
    print_counts("  R not picked because of one gate alone:", st.only, not_r)
    if st.none_failed > 0 then
        print(string.format("    %6d  every logged gate open, yet no R (check the line by hand)", st.none_failed))
    end
    print_counts(string.format("  One gate alone, r_kill=n: how far from a kill (eff_hp + %d - r_dmg, HP)",
        R.buffer), st.shortfall, nil)
    if (st.idle_seen or 0) == 0 and st.evals > 0 then
        print("  Note: no idle starter line in this log. It was written below verbosity 3, so")
        print("  evaluations where nothing fired are missing from these counts.")
    end
    print("")
    print(string.format("TEAMFIGHT: %d evaluations with a target (%d without one)", tf.evals, tf.no_target))
    print(string.format("  R picked (archetype tf_r or dr): %d  %s", tf.r, pct(tf.r, tf.evals)))
    print_counts("  Archetype picked:", tf.by_arch, tf.evals)
    local tf_not = tf.evals - tf.r
    print_counts(string.format("  R not picked (%d): first closed gate", tf_not), tf.first, tf_not)
    if tf.none_failed > 0 then
        print(string.format("    %6d  every logged gate open, yet no tf_r (another candidate, or a",
            tf.none_failed))
        print("            test these lines do not log, such as the leak test)")
    end
    print("")
    local with_r, without, reasons = 0, 0, {}
    for _, h in ipairs(R.holds) do
        if h.evals > 0 then
            if h.r then
                with_r = with_r + 1
            else
                without = without + 1
                local top = sorted_counts(h.first)[1]
                bump(reasons, top and top.k or "?")
            end
        end
    end
    print(string.format("HOLDS with at least one evaluation: %d. R picked in %d, never in %d.",
        with_r + without, with_r, without))
    print_counts("  Holds without R, by their most frequent first closed gate:", reasons, without)
    print("")
    print_counts("HEAVY STARTER (tap):", R.heavy, nil)
    print_counts("R ABORTS (r_abort):", R.aborts, nil)
    print_counts("FOG SNIPE held R (fog_snipe fired=n), by block:", R.fog, nil)
    print_counts("AIM SAFETY held R (r_aim_hold, from v6.15.291), by combo and read:", R.aim_holds, nil)
end

-- Self-test

local SAMPLE = {
    "[INFO] [Sniper] combo_classify | enemies=1 | mode=starter",
    "[INFO] [Sniper] starter | decision=fire | archetype=chip | target=axe | ready_r=y | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | force=n | eff_hp=480 | r_dmg=520",
    "[DEBUG] [Sniper] starter | target=axe | decision=idle | ready_r=y | r_kill=n | r_safe=y"
        .. " | r_need=y | r_range=y | r_leak=n | eff_hp=700 | r_dmg=520",
    "[INFO] [Sniper] starter | decision=fire | archetype=r | target=axe | ready_r=y | r_kill=y"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | force=n | eff_hp=300 | r_dmg=520",
    "[INFO] [Sniper] combo_classify | enemies=2 | mode=starter",
    "[DEBUG] [Sniper] starter | decision=idle | target=lina | ready_r=n | r_kill=n | r_safe=n"
        .. " | r_need=y | r_range=y | r_leak=n | eff_hp=900 | r_dmg=400",
    "[DEBUG] [Sniper] starter | decision=idle | target=lina | ready_r=y | r_kill=y | r_safe=n"
        .. " | r_need=y | r_range=y | r_leak=n | eff_hp=200 | r_dmg=400",
    "[DEBUG] [Sniper] starter | decision=idle | reason=no_target",
    "[INFO] [Sniper] starter | decision=fire | archetype=chip | target=lina | force=y | ready_r=y"
        .. " | r_kill=n | r_safe=n | r_need=n | r_range=n | r_leak=y | eff_hp=900 | r_dmg=400",
    "[INFO] [Sniper] combo_classify | enemies=4 | mode=teamfight",
    "[INFO] [Sniper] teamfight | decision=fire | archetype=tf_q | target=cm | ready_r=y | r_alone=n"
        .. " | r_range=y",
    "[INFO] [Sniper] teamfight | decision=fire | archetype=tf_r | target=cm | ready_r=y | r_alone=y"
        .. " | r_range=y",
    "[INFO] [Sniper] heavy_starter | decision=refuse | reason=out_of_range | target=cm",
    "[INFO] [Sniper] r_abort | reason=linkens | target=cm",
    "[INFO] [Bex] starter | decision=fire | archetype=r",
    "not a log line",
    -- v6.15.289 lines: the r_block gate, a dr held back, a forced abort, a
    -- fog snipe that held R.
    "[INFO] [Sniper] combo_classify | enemies=1 | mode=starter",
    "[DEBUG] [Sniper] starter | decision=idle | target=sven | ready_r=y | r_kill=y | r_safe=y"
        .. " | r_need=y | r_range=y | r_leak=n | r_block=linkens | eff_hp=300 | r_dmg=520",
    "[INFO] [Sniper] starter | decision=fire | archetype=dr | target=sven | ready_r=y | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | r_block=backoff | force=n",
    "[INFO] [Sniper] starter | decision=fire | archetype=dr | target=sven | ready_r=y | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | r_block=- | force=n",
    "[INFO] [Sniper] teamfight | decision=fire | archetype=tf_focus | target=cm | ready_r=y"
        .. " | r_alone=y | r_range=y | r_block=lotus",
    "[INFO] [Sniper] r_abort | reason=magic_immune | forced=y | target=sven",
    "[INFO] [Sniper] fog_snipe | target=sven | fired=n | block=linkens",
    -- v6.15.291 lines: the aim safety gate, a dr whose R step the test held
    -- (logged twice, taken back once), holds of other combos, and a fog
    -- snipe held by the same test.
    "[INFO] [Sniper] combo_classify | enemies=2 | mode=starter",
    "[DEBUG] [Sniper] starter | decision=idle | target=sven | ready_r=y | r_kill=y | r_safe=y"
        .. " | r_need=y | r_range=y | r_leak=n | r_block=- | r_danger=reach:axe | eff_hp=300 | r_dmg=520",
    "[INFO] [Sniper] starter | decision=fire | archetype=dr | target=axe | ready_r=y | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | r_block=- | r_danger=- | force=n",
    "[DEBUG] [Sniper] r_aim_hold | combo=dr | target=axe | why=interrupt:lion:lion_impale | gap=420"
        .. " | push=0.15",
    "[DEBUG] [Sniper] r_aim_hold | combo=dr | target=axe | why=interrupt:lion:lion_impale | gap=380"
        .. " | push=0.10",
    "[DEBUG] [Sniper] r_aim_hold | combo=channel_punish_15 | target=lion | why=hit",
    "[DEBUG] [Sniper] r_aim_hold | combo=teamfight_tf_r | target=cm | why=armed:bara_charge",
    "[INFO] [Sniper] teamfight | decision=fire | archetype=tf_focus | target=cm | ready_r=y"
        .. " | r_alone=y | r_range=y | r_block=- | r_danger=armed:bara_charge",
    "[INFO] [Sniper] fog_snipe | target=sven | fired=n | block=reach:axe",
    -- dr lines: one with R on cooldown, one whose r_danger (the finisher's
    -- read) is ignored, and a teamfight dr whose R step the test held.
    "[INFO] [Sniper] combo_classify | enemies=1 | mode=starter",
    "[INFO] [Sniper] starter | decision=fire | archetype=dr | target=axe | ready_r=n | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | r_block=- | r_danger=- | force=n",
    "[INFO] [Sniper] starter | decision=fire | archetype=dr | target=axe | ready_r=y | r_kill=n"
        .. " | r_safe=y | r_need=y | r_range=y | r_leak=n | r_block=- | r_danger=hit | force=n",
    "[INFO] [Sniper] combo_classify | enemies=4 | mode=teamfight",
    "[INFO] [Sniper] teamfight | decision=fire | archetype=dr | target=pa | ready_r=y | r_alone=n"
        .. " | r_range=y",
    "[DEBUG] [Sniper] r_aim_hold | combo=dr | target=pa | why=reach:pa | gap=310 | push=0.20",
    -- v6.15.304 lines: r_need holds with Take Aim's buff up and down.
    "[INFO] [Sniper] combo_classify | enemies=1 | mode=starter",
    "[DEBUG] [Sniper] starter | decision=idle | target=axe | ready_r=y | r_kill=y | r_safe=y"
        .. " | r_need=n | r_range=y | r_leak=n | r_block=- | r_danger=- | ta_left=2.4 | eff_hp=300 | r_dmg=520",
    "[DEBUG] [Sniper] starter | decision=idle | target=axe | ready_r=y | r_kill=y | r_safe=y"
        .. " | r_need=n | r_range=y | r_leak=n | r_block=- | r_danger=- | ta_left=- | eff_hp=300 | r_dmg=520",
}

local function self_test()
    local R = new_report(100)
    for _, l in ipairs(SAMPLE) do add_line(R, l) end
    local checks = {
        { "starter evaluations", R.starter.evals, 15 },
        { "starter without a target", R.starter.no_target, 1 },
        { "starter R picked", R.starter.r, 3 },
        { "first gate: not a kill", R.starter.first["R alone does not kill (with the buffer)"], 2 },
        { "first gate: not ready", R.starter.first["R not ready (cooldown, mana or level)"], 1 },
        { "first gate: unsafe", R.starter.first["unsafe: magic immune, or an escape item ready"], 1 },
        { "force skips the kill, safety, need and range gates",
          R.starter.first["target will leave cast range during the aim"], 1 },
        { "kill alone: inside the buffer", R.starter.shortfall["51 to 100"], 1 },
        { "kill alone: far", R.starter.shortfall["201 to 400"], 1 },
        { "teamfight evaluations", R.tf.evals, 5 },
        { "teamfight R picked", R.tf.r, 1 },
        { "teamfight first gate", R.tf.first["R alone does not kill (with the buffer)"], 1 },
        { "teamfight blocked target", R.tf.first["target blocks R: lotus"], 1 },
        { "r_block closes the last starter gate", R.starter.first["target blocks R: linkens"], 1 },
        { "r_block alone", R.starter.only["target blocks R: linkens"], 1 },
        { "a blocked dr is not R", R.starter.first["dr fired without R, target blocks R: backoff"], 1 },
        { "holds", #R.holds, 8 },
        { "hold 1 saw R", R.holds[1].r, true },
        { "hold 2 did not", R.holds[2].r, false },
        { "hold 4 saw R through the open dr", R.holds[4].r, true },
        { "heavy starter refusal", R.heavy["refuse: out_of_range"], 1 },
        { "aborts", R.aborts.linkens, 1 },
        { "forced abort", R.aborts["magic_immune (forced)"], 1 },
        { "fog snipe held", R.fog.linkens, 1 },
        { "r_danger closes the last starter gate", R.starter.first["aim not safe: reach:axe"], 1 },
        { "r_danger alone", R.starter.only["aim not safe: reach:axe"], 1 },
        { "a dr whose R step was held is not R",
          R.starter.first["dr fired without R, aim not safe: interrupt:lion:lion_impale"], 1 },
        { "hold 5 saw no R", R.holds[5].r, false },
        { "aim holds by combo", R.aim_holds["dr: interrupt:lion:lion_impale"], 2 },
        { "channel punish held", R.aim_holds["channel_punish_15: hit"], 1 },
        { "tf_r candidate held", R.aim_holds["teamfight_tf_r: armed:bara_charge"], 1 },
        { "teamfight aim gate", R.tf.first["aim not safe: armed:bara_charge"], 1 },
        { "fog snipe held by the aim test", R.fog["reach:axe"], 1 },
        { "a dr with R on cooldown is not R", R.starter.first["dr fired without R, R not ready"], 1 },
        { "a dr's r_danger is not its gate", R.holds[6].r, true },
        { "a teamfight dr held by the aim test", R.tf.first["dr fired without R, aim not safe: reach:pa"], 1 },
        { "hold 7 saw no R", R.holds[7].r, false },
        { "an r_need hold with Take Aim's buff up",
          R.starter.first["autos expected to finish first, Take Aim's buff up"], 1 },
        { "an r_need hold with the buff down", R.starter.first["autos expected to finish first"], 1 },
        { "other heroes ignored", R.sniper, 39 },
    }
    local fails = 0
    for _, c in ipairs(checks) do
        if c[2] ~= c[3] then
            fails = fails + 1
            print(string.format("FAIL  %s: got %s, want %s", c[1], tostring(c[2]), tostring(c[3])))
        end
    end
    print(string.format("r_gate_report self-test: %d passed, %d failed", #checks - fails, fails))
    return fails == 0
end

-- Main

local paths, buffer = {}, 100
for _, a in ipairs(arg or {}) do
    if a == "--self-test" then
        os.exit(self_test() and 0 or 1)
    elseif a:match("^%-%-buffer=") then
        buffer = tonumber(a:sub(10)) or buffer
    elseif a:match("^%-%-") then
        io.stderr:write("unknown option " .. a .. "\n")
        os.exit(2)
    else
        paths[#paths + 1] = a
    end
end
if #paths == 0 then paths[1] = DEFAULT_LOG end

local R = new_report(buffer)
for _, p in ipairs(paths) do
    local f = io.open(p, "r")
    if not f then
        io.stderr:write("cannot open " .. p .. "\n")
        os.exit(2)
    end
    for line in f:lines() do add_line(R, line) end
    f:close()
end
print_report(R)
