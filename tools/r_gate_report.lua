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
--             | r_safe | r_need | r_range | r_leak | r_block | force
--             | eff_hp | r_dmg
--   teamfight | decision=... | archetype=tf_r|dr|tf_q|tf_e|tf_focus
--             | ready_r | r_alone | r_range | r_block
--
-- The starter picks R when
--
--   (force or (r_kill and r_safe and r_need)) and ready_r
--     and (r_range or force) and not r_leak and r_block == "-"
--
-- (Sniper.lua, starter_tick), and the `dr` combo carries R too. From
-- v6.15.289 one more gate closes the list: r_block names what on the target
-- stops an R (Linken's, Lotus, magic immunity, the back-off after an abort,
-- ...) or is "-", and a dr line with a block fires its other steps without
-- R. Builds before 289 do not log r_block, and the report then skips that
-- gate. For each evaluation where R was not picked, the report names the
-- first gate that failed in that order and also counts the evaluations
-- where one gate alone stood in the way. For r_kill=n with every other gate open, it gives
-- how far the kill was: eff_hp + buffer - r_dmg, where the buffer is the
-- brain's 100 HP overkill margin (state.OVERKILL_BUFFER_HP). A miss smaller
-- than the buffer is an R the buffer alone held back.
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
    { key = "r_need",  bad = "n", label = "autos expected to finish first", force_skips = true },
    { key = "r_range", bad = "n", label = "target inside the minimum range", force_skips = true },
    { key = "r_leak",  bad = "y", label = "target will leave cast range during the aim" },
    -- Logged after the force key has had its say: force skips the soft
    -- reasons and the back-off, never a dead or invulnerable target.
    { key = "r_block", open = "-", label = "target blocks R" },
}

-- The teamfight lines log the kill math as r_alone, without the safety and
-- leak tests tf_r also runs, so an evaluation can show every gate open.
local TF_GATES = {
    { key = "ready_r", bad = "n", label = "R not ready" },
    { key = "r_alone", bad = "n", label = "R alone does not kill (with the buffer)" },
    { key = "r_range", bad = "n", label = "target inside the minimum range" },
    { key = "r_block", open = "-", label = "target blocks R" },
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
    if v == g.bad then return g.label end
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
        holds = {},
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

local function add_line(R, line)
    R.lines = R.lines + 1
    local event, kv = parse_line(line)
    if not event then return end
    R.sniper = R.sniper + 1
    if event == "combo_classify" then
        bump(R.classify, kv.mode == "teamfight" and "teamfight" or "starter")
        R.holds[#R.holds + 1] = { mode = kv.mode or "?", r = false, evals = 0, first = {} }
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
        if kv.fired == "n" then bump(R.fog, kv.block or "?") end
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

    -- From v6.15.289 a starter dr fires R only when nothing blocks it.
    -- Teamfight dr lines carry no r_block, so they still count as R.
    local blocked = kv.r_block ~= nil and kv.r_block ~= "-"
    if event == "starter" and arch == "dr" and blocked then
        local label = "dr fired without R, target blocks R: " .. kv.r_block
        bump(S.first, label)
        bump(S.only, label)
        if hold then bump(hold.first, label) end
        return
    end
    local fired = (event == "starter" and (arch == "r" or arch == "dr"))
        or (event == "teamfight" and (arch == "tf_r" or arch == "dr"))
    if fired then
        S.r = S.r + 1
        if hold then hold.r = true end
        return
    end
    -- A teamfight dr line has no gate fields; the others carry them.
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
        print(string.format("    %6d  every logged gate open, yet no tf_r (another candidate, or the",
            tf.none_failed))
        print("            safety or leak test, which these lines do not log)")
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
}

local function self_test()
    local R = new_report(100)
    for _, l in ipairs(SAMPLE) do add_line(R, l) end
    local checks = {
        { "starter evaluations", R.starter.evals, 9 },
        { "starter without a target", R.starter.no_target, 1 },
        { "starter R picked", R.starter.r, 2 },
        { "first gate: not a kill", R.starter.first["R alone does not kill (with the buffer)"], 2 },
        { "first gate: not ready", R.starter.first["R not ready (cooldown, mana or level)"], 1 },
        { "first gate: unsafe", R.starter.first["unsafe: magic immune, or an escape item ready"], 1 },
        { "force skips the kill, safety, need and range gates",
          R.starter.first["target will leave cast range during the aim"], 1 },
        { "kill alone: inside the buffer", R.starter.shortfall["51 to 100"], 1 },
        { "kill alone: far", R.starter.shortfall["201 to 400"], 1 },
        { "teamfight evaluations", R.tf.evals, 3 },
        { "teamfight R picked", R.tf.r, 1 },
        { "teamfight first gate", R.tf.first["R alone does not kill (with the buffer)"], 1 },
        { "teamfight blocked target", R.tf.first["target blocks R: lotus"], 1 },
        { "r_block closes the last starter gate", R.starter.first["target blocks R: linkens"], 1 },
        { "r_block alone", R.starter.only["target blocks R: linkens"], 1 },
        { "a blocked dr is not R", R.starter.first["dr fired without R, target blocks R: backoff"], 1 },
        { "holds", #R.holds, 4 },
        { "hold 1 saw R", R.holds[1].r, true },
        { "hold 2 did not", R.holds[2].r, false },
        { "hold 4 saw R through the open dr", R.holds[4].r, true },
        { "heavy starter refusal", R.heavy["refuse: out_of_range"], 1 },
        { "aborts", R.aborts.linkens, 1 },
        { "forced abort", R.aborts["magic_immune (forced)"], 1 },
        { "fog snipe held", R.fog.linkens, 1 },
        { "other heroes ignored", R.sniper, 21 },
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
