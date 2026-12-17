#!/usr/bin/env lua
-- tools/verify_scenarios.lua: check a debug.log for the lines a demo
-- scenario should leave behind.
--
--   lua5.4 tools/verify_scenarios.lua                      (lists the scenarios)
--   lua5.4 tools/verify_scenarios.lua <scenario> [debug.log]
--
-- Workflow: play the scenario in a demo or lobby, then run the tool on
-- C:\Umbrella\debug.log (the default). Each assertion greps the log for an
-- event line and reports PASS or FAIL. The game has no test runner of its
-- own, so a person plays the scenario and the tool reads what it left.
--
-- Two families of scenarios live here:
--
--   * Regression scenarios for the brain (bara_charge_1v1, combo_starter,
--     ...). When a fix lands, the log line that proves it goes here, and a
--     later demo that stops producing it fails loudly.
--   * One scenario per lobby probe (q01_rate ... q24_ally_disable, shot_*,
--     zone_*). These pair with probes/SniperProbe.lua and the lobby sheet.
--     They check that the run produced the lines the question needs, and
--     print those lines, so the answer can be read right below the result.
--
-- Assertion kinds:
--   has_event    at least min_count lines of the event (default 1), each
--                holding every kv fragment and matching `pattern` if given
--   has_any      at least one line of any of the listed events
--   count        never fails: prints how many lines matched. For questions
--                where either outcome is the answer (does he see the Hook?)
--   no_event     no line of the event
--   no_event_raw no line holding this text anywhere but in the brain's
--                load banner (Lua errors are not event lines, so they are
--                matched as plain text)
--   timeline     never fails: the lines of all the listed events in log
--                order, for reading what the brain did against what the
--                probe saw (brain lines carry no clock, so order is all
--                there is)
--   between      never fails: for each line of `last`, whether a line of
--                `mid` came after the nearest line of `first` before it.
--                Did the brain see a modifier between the cast it saw and
--                the hit? Log order again, for the same reason
-- `show = N` prints up to N of the matching lines under the result.

local DEFAULT_LOG = [[C:\Umbrella\debug.log]]

local function read_log(path)
    local f = io.open(path, "r")
    if not f then return nil, "cannot open " .. path end
    local lines = {}
    -- A log copied off Windows keeps its CRs on other systems.
    for line in f:lines() do lines[#lines + 1] = line:gsub("\r$", "") end
    f:close()
    return lines
end

-- An event line reads `[LEVEL] [Script] event | k=v | ...`, or ends right
-- after the event name. The event is the first word after the two tags and
-- must equal the name asked for, so `smoke_alert` never matches
-- `smoke_alert_disable`. Matching anywhere in the line is not enough: the
-- brain's load banner is one line of changelog text that names events. Up
-- to v6.15.300 it quoted the whole changelog; from v6.15.301 it holds the
-- newest build's entry only, and old logs keep the long one.
local function is_event(line, event)
    return line:match("^%[[^%]]*%] %[[^%]]*%] ([^%s|]+)") == event
end

-- The brain's load banner, `[INFO] [Sniper] Sniper brain v6.15.x loaded ...`.
-- Plain-text checks skip it: its changelog text can name events and quote
-- Lua errors.
local function is_banner(line)
    return line:find("^%[[^%]]*%] %[[^%]]*%] %S+ brain v%d") ~= nil
end

local function line_matches(line, a)
    if not is_event(line, a.event) then return false end
    for _, frag in ipairs(a.kv or {}) do
        if not line:find(frag, 1, true) then return false end
    end
    if a.pattern and not line:find(a.pattern) then return false end
    return true
end

local function matching(log, a)
    local out = {}
    for _, line in ipairs(log) do
        if line_matches(line, a) then out[#out + 1] = line end
    end
    return out
end

-- Lines of any of the listed events, in log order.
local function matching_any(log, events)
    local out = {}
    for _, line in ipairs(log) do
        for _, e in ipairs(events) do
            if line_matches(line, e) then out[#out + 1] = line; break end
        end
    end
    return out
end

local function describe(a)
    local s = a.event
    if a.kv and #a.kv > 0 then s = s .. " [" .. table.concat(a.kv, ", ") .. "]" end
    if a.pattern then s = s .. " ~" .. a.pattern end
    return s
end

local function show_lines(lines, n)
    for i = 1, math.min(n or 0, #lines) do
        local l = lines[i]
        if #l > 220 then l = l:sub(1, 217) .. "..." end
        print("         " .. l)
    end
end

-- Scenarios
-- Each scenario is { setup = "...", asserts = { ... } }. `setup` says what
-- to play. Probe scenarios assume SniperProbe.lua sits next to Sniper.lua
-- with its switches on, and the brain's verbosity at 3 unless they say 1.

local NO_LUA_ERROR = { kind = "no_event_raw", event = "attempt to call a nil value" }

-- The brain's modseen line for Slark's leap. Its keys come in any order, so
-- the name can end the line; the frontier keeps modifier_slark_pounce_leash
-- out.
local POUNCE_SEEN = "mod=modifier_slark_pounce%f[^%w_]"

local scenarios = {

    bara_charge_1v1 = {
        setup = [[
1v1 demo, Sniper vs Spirit Breaker. Build Sniper with Pike and BKB.
Let SB charge once into Sniper. Wait for the response, then leave the demo.
Checks that armed_threats_tick fires for the charge and that the modseen
diagnostic captures the charge modifier.
]],
        asserts = {
            { kind = "has_event", event = "armed_threat_fire" },
            NO_LUA_ERROR,
            { kind = "has_event", event = "modseen", kv = { "mod=modifier_spirit_breaker_charge_of_darkness" } },
        },
    },

    panic_key_smoke = {
        setup = [[
Demo, Sniper alone. Bind the Panic Save key in the Brain menu. Press it once
with no active threat: the save fires or stops early, with no Lua error.
]],
        asserts = {
            { kind = "has_event", event = "panic_save_user_pressed" },
            NO_LUA_ERROR,
        },
    },

    -- This one used to assert `layer1_dispatch`, a line the brain stopped
    -- writing when the combo key was split into starter, teamfight and the
    -- heavy starter, so it could not pass on any current build.
    combo_dispatch_basic = {
        setup = [[
Demo, Sniper vs one bot. Hold the combo key on the bot for a few seconds,
release, then tap the key once. The hold runs the starter, the tap the
heavy starter (Take Aim and Assassinate on command).
]],
        asserts = {
            { kind = "has_event", event = "combo_classify", kv = { "mode=starter" } },
            { kind = "has_event", event = "starter", kv = { "decision=fire" }, show = 3 },
            { kind = "has_event", event = "heavy_starter", show = 2 },
            NO_LUA_ERROR,
        },
    },

    combo_teamfight = {
        setup = [[
Demo, Sniper vs three or more bots close together. Hold the combo key for a
few seconds while they are in range.
]],
        asserts = {
            { kind = "has_event", event = "combo_classify", kv = { "mode=teamfight" } },
            { kind = "has_event", event = "teamfight", kv = { "decision=fire" }, show = 3 },
            NO_LUA_ERROR,
        },
    },

    smoke_alert_visibility = {
        setup = [[
Demo, with smoke detection on in the menu. Have two enemy bots come within
1,500 and then go into the fog. Within 30 s the panel shows "alert" and, if
health is under 60%, BKB goes out first.
]],
        asserts = {
            { kind = "has_event", event = "smoke_alert" },
        },
    },

    match_summary_at_end = {
        setup = [[
Play any bot match to the end. After the Ancient falls, the match_summary
line appears once.
]],
        asserts = {
            { kind = "has_event", event = "match_summary" },
            { kind = "has_event", event = "modseen_summary" },
        },
    },

    -- Lobby probes

    probe_boot = {
        setup = [[
Any lobby with SniperProbe.lua next to Sniper.lua and the whole lib/ from the
branch, and the brain's Log verbosity (Brain > Diagnostics) at 3. Pick Sniper
and wait until the game clock runs. A probe_boot without verbosity=3 means
the brain writes few or none of the lines most runs read: set the slider
before going on. probe_verbosity lines show each change during the session.
A probe_boot without ver=3 is an older copy of the probe: version 1 took
Take Aim's passive modifier for Take Aim running, and version 2 does not log
the attack range Q-17 reads.
]],
        asserts = {
            { kind = "has_event", event = "probe_loaded", show = 1 },
            { kind = "has_event", event = "probe_boot", kv = { "threat_rows=238", "threat_counter=264" }, show = 1 },
            { kind = "has_event", event = "probe_boot", kv = { "ver=3" } },
            { kind = "has_event", event = "probe_boot", kv = { "verbosity=3" } },
            { kind = "count", event = "probe_verbosity", show = 6 },
            { kind = "no_event", event = "probe_error" },
            NO_LUA_ERROR,
        },
    },

    q01_rate = {
        setup = [[
Brain verbosity 1. A bot game with a real teamfight of 30 s or more, the
combo key held through part of it. Read upd/updex (calls a second),
step_min/step_max (frame counter step), cur_n (distinct clock values) and
tick_d (server ticks) from the probe_rate lines of the fight.
]],
        asserts = {
            { kind = "has_event", event = "probe_rate", min_count = 30, show = 3 },
            { kind = "has_event", event = "combo_classify", kv = { "mode=teamfight" } },
        },
    },

    q02_no_target_items = {
        setup = [[
Own BKB, Manta, Satanic, Ghost Scepter, Blade Mail and Crimson Guard, one at a
time. Each time, press the panic key or take a targeted disable. Read
cast_verify fired=y or fired=n for the item, and the probe_cast line beside it.
Up to v6.15.298 these go out aimed at Sniper (probe_cast ord=cast_target) and
do nothing: fired=n, cooldown unchanged (Manta twice in the 298 test run).
From v6.15.299 they go out with no target (ord=cast_none) and each press
should show fired=y.
]],
        asserts = {
            { kind = "has_event", event = "cast_verify", show = 6 },
            { kind = "has_event", event = "probe_cast", kv = { "ab=item_" }, show = 6 },
            { kind = "count", event = "cast_verify", kv = { "fired=n" }, show = 3 },
            { kind = "count", event = "probe_cast", kv = { "ab=item_", "ord=cast_target", "fired=n" }, show = 3 },
            { kind = "count", event = "probe_cast", kv = { "ab=item_", "ord=cast_none" }, show = 6 },
        },
    },

    q03_aeon_disk = {
        setup = [[
Own only an Aeon Disk, off cooldown. Press the panic key, or take Dismember
with every other save spent. Look for a layer2_save or issued line for it.
]],
        asserts = {
            { kind = "count", event = "layer2_save", kv = { "aeon_disk" }, show = 2 },
            { kind = "count", event = "issued", kv = { "aeon_disk" }, show = 2 },
            { kind = "count", event = "probe_mod_me", kv = { "aeon" }, show = 2 },
        },
    },

    q04_global_silence = {
        setup = [[
Manta Style and Eul's ready. An enemy Silencer casts Global Silence while no
enemy hero is within 1,200 of Sniper (Silencer about 1,500 away, in sight).
Then, still silenced, walk toward him until he is within 1,200. Up to
v6.15.296 the cast draws layer2_save item=eul. From v6.15.297 it draws
near_wait and save_skip_gate why=no_enemy_near, no layer2_save, and Eul's is
never used; the walk draws near_answer, then layer2_save item=manta with
intent=near_modifier_silencer_global_silence. A silence with under 1 s left
ends the watch instead (near_wait_end why=short).
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_me", kv = { "global_silence" }, show = 1 },
            { kind = "count", event = "threat_on_self", kv = { "mod=modifier_silencer_global_silence" }, show = 1 },
            { kind = "count", event = "near_wait", show = 2 },
            { kind = "count", event = "save_skip_gate", kv = { "why=no_enemy_near" }, show = 2 },
            { kind = "count", event = "near_answer", show = 2 },
            { kind = "count", event = "near_wait_end", show = 2 },
            { kind = "count", event = "layer2_save", show = 3 },
        },
    },

    q05_hexed = {
        setup = [[
Get hexed with a save item ready and a threat on him. Up to v6.15.287 the
brain books a layer2_save the game refuses (cast_verify fired=n). From
v6.15.288 it skips the item instead: save_chain_skip reason=items_unusable.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_mod_me", kv = { "ev=create", "sheep" } },
                                           { event = "probe_mod_me", kv = { "ev=create", "voodoo" } },
                                           { event = "probe_mod_me", kv = { "ev=create", "hex" } } }, show = 2 },
            { kind = "count", event = "layer2_save", show = 2 },
            { kind = "count", event = "cast_verify", kv = { "fired=n" }, show = 2 },
            { kind = "count", event = "save_chain_skip", kv = { "reason=items_unusable" }, show = 2 },
            { kind = "count", event = "probe_cast", kv = { "hexed" }, show = 2 },
        },
    },

    q06_slow_at_full_health = {
        setup = [[
Drow Ranger or Viper attacks him at full health, Eul's or Pike ready.
From v6.15.299 a low-severity threat above 75% health holds Eul's, Wind
Waker, Glimmer, Lotus, BKB, Pipe, Aeon, Manta and Satanic: expect
save_chain_skip reason=low_severity_high_hp (save=, hp=, threshold=0.75) and
no Eul's. A cheap save such as Pike can still go for Frost Arrows, and
no_effective_save_for_threat names what was held (held=). Up to 298 nothing
holds them at full health.
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_me", kv = { "ev=create" }, show = 4 },
            { kind = "count", event = "threat_on_self", show = 2 },
            { kind = "count", event = "save_chain_skip", kv = { "reason=low_severity_high_hp" }, show = 4 },
            { kind = "count", event = "no_effective_save_for_threat", show = 2 },
            { kind = "count", event = "layer2_save", show = 4 },
        },
    },

    q07_charge = {
        setup = [[
Spirit Breaker charges an ally past Sniper, then charges Sniper out of the fog.
Up to v6.15.295 the Charge at the ally arms a save too (bara_charge_armed),
and the marks on Sniper print threat_unrecognized. From v6.15.296 the Charge
at the ally shows bara_charge_seen and no bara_charge_armed; the Charge at
him shows bara_charge_armed (fog=y while Spirit Breaker is in the fog) and
threat_on_self with the Charge as canon=, then a save once he is seen. A
threat_unrecognized for a mark from 296 on is a mark name the brain lacks.
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_hero", kv = { "charge_of_darkness" }, show = 4 },
            { kind = "count", event = "bara_charge_seen", show = 2 },
            { kind = "count", event = "bara_charge_armed", show = 2 },
            { kind = "count", event = "threat_on_self", kv = { "canon=modifier_spirit_breaker_charge_of_darkness" },
              show = 3 },
            { kind = "count", event = "armed_threat_wait_visible", show = 2 },
            { kind = "count", event = "armed_threat_fire", show = 2 },
            { kind = "count", event = "threat_unrecognized", show = 4 },
        },
    },

    q08_hook = {
        setup = [[
Pudge throws Meat Hook at Sniper in plain sight, then along his line from
beyond hook range. Neither brain line may appear: then he does not see it.
From v6.15.305 the brain also reads gestures, so if the hook reaches the
client as one (probe_gesture unit=pudge), anim_gap_close_on_me can show for
it where 304 showed none.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_gesture", kv = { "unit=pudge" } },
                                           { event = "probe_anim", kv = { "unit=pudge" } } }, show = 4 },
            { kind = "count", event = "pudge_hook_intercepted", show = 2 },
            { kind = "count", event = "anim_gap_close_on_me", kv = { "hook" }, show = 2 },
            { kind = "count", event = "probe_linear", kv = { "src=pudge" }, show = 2 },
        },
    },

    -- Swift Slash left the game in 7.42. The animation the brain mapped to
    -- it is Blade Fury's, so Q-09 now asks whether a spin still reads as a
    -- gap closer.
    q09_blade_fury = {
        setup = [[
An enemy Juggernaut spins (Blade Fury) within 1,200 of him. Up to v6.15.282
the brain reads the spin as a gap closer: anim_gap_close_on_me, Take Aim
(issued intent=take_aim_reactive) and a save. From v6.15.283, none of them.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_mod_hero", kv = { "blade_fury" } },
                                           { event = "probe_anim", kv = { "unit=juggernaut" } },
                                           { event = "probe_gesture", kv = { "unit=juggernaut" } } }, show = 4 },
            { kind = "count", event = "anim_gap_close_on_me", kv = { "juggernaut" }, show = 2 },
            { kind = "count", event = "issued", kv = { "take_aim_reactive" }, show = 2 },
            { kind = "count", event = "layer2_save", show = 2 },
        },
    },

    q10_fog = {
        setup = [[
Any enemy hero walks into the fog and stays there for 10 s. Read lvt_type:
nil means the brain's fog veto has never applied.
]],
        asserts = {
            { kind = "has_event", event = "probe_fog", kv = { "dormant=y" }, show = 4 },
        },
    },

    q11_native_orders = {
        setup = [[
Load into a game with Hit & Run and Orb Walker on, then walk and attack by
hand for a minute. Read native= and hr=/ow= in probe_boot, and look for
added orders nobody prepared.
]],
        asserts = {
            { kind = "has_event", event = "probe_boot", show = 1 },
            { kind = "count", event = "probe_order", kv = { "cb=add", "prepared=n", "src=none" }, show = 4 },
            { kind = "has_event", event = "probe_orders", show = 3 },
        },
    },

    q12_cast_guard = {
        setup = [[
Brain verbosity 2 or more. From v6.15.291, turn off Brain > Core > Safe aim
only for this run and back on after it, or the aim safety test may hold the
channel punish R (r_aim_hold combo=channel_punish_15). Let channel punish cast
R with no key held and right-click away during the aim. Then tap the combo
key for an R and right-click during its cast. From v6.15.285 the first click
goes through and only the tapped R refuses it; up to v6.15.284 both are
refused. From v6.15.300 a channel gets one answer: when the pre-channel save
wakes in the same tick as the punish, channel_answer_skip names the route
that stood down (route=, by=).
]],
        asserts = {
            { kind = "has_event", event = "probe_r_cast", kv = { "ev=start" }, show = 2 },
            { kind = "count", event = "r_aim_hold", kv = { "combo=channel_punish_15" }, show = 2 },
            { kind = "count", event = "cast_protect_veto", show = 3 },
            { kind = "count", event = "order_inspect", kv = { "action=veto" }, show = 3 },
            { kind = "count", event = "order_inspect", kv = { "action=pass" }, show = 3 },
            { kind = "count", event = "probe_order_not_added", show = 3 },
            { kind = "count", event = "channel_answer_skip", show = 3 },
        },
    },

    q13_linkens = {
        setup = [[
1v1 against a bot with Linken's Sphere. Hold the combo key for 10 s, then tap
it once. Up to v6.15.288 the brain starts R into the ready Linken's and
aborts, over and over. From v6.15.289 no gate starts it: the starter lines
carry r_block=linkens and the tap logs heavy_starter reason=linkens.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_r_cast", kv = { "ev=start" } },
                                           { event = "starter", kv = { "r_block=linkens" } },
                                           { event = "heavy_starter", kv = { "reason=linkens" } } }, show = 2 },
            { kind = "count", event = "probe_r_cast", kv = { "ev=start" }, show = 4 },
            { kind = "count", event = "r_abort", kv = { "reason=linkens" }, show = 3 },
            { kind = "count", event = "starter", kv = { "r_block=linkens" }, show = 2 },
            { kind = "count", event = "heavy_starter", kv = { "reason=linkens" }, show = 2 },
        },
    },

    q14_bkb = {
        setup = [[
An enemy uses BKB in view. Read mi= and di= of the probe_immune line.
]],
        asserts = {
            { kind = "has_event", event = "probe_immune", kv = { "mi=y" }, show = 2 },
        },
    },

    q15_turn = {
        setup = [[
Stand still, order a move straight behind him, wait, repeat. Five times with
Hit & Run and Orb Walker on, five times with both off.
]],
        asserts = {
            { kind = "has_event", event = "probe_turn", min_count = 6, show = 10 },
        },
    },

    q16_rooted_push = {
        setup = [[
Sniper with Aghanim's Shard (it gives the grenade). Get rooted. Cast the
grenade at his own feet, then Force Staff on himself. Read moved= of each
probe_cast line.
]],
        asserts = {
            { kind = "has_event", event = "probe_cast", kv = { "rooted=y" }, show = 4 },
        },
    },

    q17_take_aim_stop = {
        setup = [[
Cast Take Aim, then press its stop ability while it runs. Before that, with
no attack range item, learn or level Take Aim once. The same lines give
Take Aim's slow on him: ms= with why=on against why=off. Probe version 1 said
why=on when the skill was learned (its passive modifier) and never why=off;
version 2 follows the active modifier only.
From version 3 they also carry his attack range as the API gives it (rng=,
rng_bonus=) and Take Aim's two range values from its data (kv_passive=,
kv_active=). rng_bonus at why=on against why=off says whether the API's
range holds the active's bonus, which v6.15.303's stable range subtracts. Its
change on the why=level line, against the line before, says whether it holds
the passive's, which take_aim_attack_range leaves unsettled.
]],
        asserts = {
            { kind = "has_event", event = "probe_take_aim", kv = { "why=on" }, show = 4 },
            { kind = "has_event", event = "probe_take_aim", kv = { "why=off" } },
            { kind = "has_event", event = "probe_take_aim", kv = { "why=on", "rng_bonus=" } },
            { kind = "has_event", event = "probe_take_aim", kv = { "why=level", "rng_bonus=" }, show = 4 },
            { kind = "count", event = "probe_order", kv = { "sniper_take_aim_stop" }, show = 2 },
        },
    },

    q18_duel = {
        setup = [[
Get duelled by Legion Commander with Pike and Satanic ready.
]],
        asserts = {
            { kind = "has_event", event = "probe_cast", kv = { "duel=y" }, show = 4 },
            { kind = "count", event = "cast_verify", show = 4 },
        },
    },

    q19_r_runner = {
        setup = [[
Cast R on a target 2,900 away that runs straight away from him.
]],
        asserts = {
            { kind = "has_event", event = "probe_r_cast", kv = { "ev=end" }, show = 4 },
        },
    },

    q20_laguna = {
        setup = [[
Take a Laguna Blade, then a Finger of Death. Compare the t= of the caster's
probe_anim line, the modifier line (if there is one at all) and the
probe_hp_me line of the hit.
]],
        asserts = {
            { kind = "has_event", event = "probe_hp_me", show = 4 },
            { kind = "count", event = "probe_mod_me", kv = { "laguna" }, show = 2 },
            { kind = "count", event = "probe_mod_me", kv = { "finger_of_death" }, show = 2 },
            { kind = "count", event = "probe_anim", kv = { "unit=lina" }, show = 2 },
            { kind = "count", event = "probe_anim", kv = { "unit=lion" }, show = 2 },
        },
    },

    q21_menu_labels = {
        setup = [[
Close the menu during a game and look: are the brain's status labels visible
anywhere on screen? Nothing in the log answers this one.
]],
        asserts = {},
    },

    q22_queue_rate = {
        setup = [[
Hold the combo key through a real fight. Divide the queue_observed lines by
the seconds the key was held (combo= in probe_rate is the held share).
]],
        asserts = {
            { kind = "count", event = "queue_observed", show = 3 },
            { kind = "has_event", event = "probe_rate", show = 3 },
        },
    },

    q23_puck = {
        setup = [[
An enemy Puck uses Phase Shift facing Sniper within 1,200, then again facing
away from him. From v6.15.300 each Phase Shift reaches one route: a
channel_answer_skip line names the one that stood down.
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_hero", kv = { "phase_shift" }, show = 4 },
            { kind = "count", event = "probe_anim", kv = { "unit=puck" }, show = 4 },
            { kind = "count", event = "layer2_save", kv = { "puck" }, show = 2 },
            { kind = "count", event = "issued", kv = { "puck" }, show = 2 },
            { kind = "count", event = "channel_answer_skip", show = 2 },
        },
    },

    q24_ally_disable = {
        setup = [[
An enemy within 1,200 of Sniper casts a unit-target disable, or Dismember, on
an ally.
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_ally", show = 4 },
            { kind = "count", event = "anim_hard_disable_on_me", show = 2 },
            { kind = "count", event = "channel_layer15_skipped_target_self", show = 2 },
            { kind = "count", event = "layer2_save", show = 2 },
        },
    },

    -- Facts the v7 playbook needs, from the same probe groups.

    headshot_timing = {
        setup = [[
Headshot learned. Press Take Aim, then within half a second cast R on a
target about 3,000 away, so Take Aim (3 s) runs out while the bullet flies
(2 s aim, 1.2 s flight). Three times or more. Headshot's slow at impact on
every shot, with Take Aim already off, means the launch decides the Headshot;
at its normal 40% chance, three in a row would happen about one time in 16.
Needs probe version 2 or later (ver= on probe_boot): version 1 took Take
Aim's passive modifier for the active one and marked every shot take_aim=y.
]],
        asserts = {
            { kind = "has_event", event = "probe_shot", kv = { "ev=launch", "take_aim=y" }, min_count = 3,
              show = 3 },
            { kind = "has_event", event = "probe_take_aim", kv = { "why=off" }, show = 3 },
            { kind = "count", event = "probe_shot", kv = { "ev=impact" }, show = 3 },
            { kind = "count", event = "probe_shot_mod", kv = { "headshot" }, show = 3 },
        },
    },

    mask_of_madness = {
        setup = [[
Own Mask of Madness and press it, then try Shrapnel while Berserk runs:
fired=n with silenced in st= confirms the silence the item text promises.
Then look in the framework's item settings for a Mask entry that can be
switched off: a look, no log line.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_mod_me", kv = { "ev=create", "madness" } },
                                           { event = "probe_mod_me", kv = { "ev=create", "berserk" } } },
              show = 2 },
            { kind = "count", event = "probe_cast", kv = { "mask_of_madness" }, show = 2 },
            { kind = "count", event = "probe_cast", kv = { "silenced" }, show = 2 },
        },
    },

    grenade_speed = {
        setup = [[
Aghanim's Shard gives the grenade. Cast it at a spot in range, a few times,
and nothing else that flies. Whether it flies to the spot (kind=loc), at a
unit or as a line, its line gives spd=, and d= how far it went.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_proj_me", kv = { "grenade" } },
                                           { event = "probe_proj_me", kv = { "kind=loc" } },
                                           { event = "probe_linear_me" } }, show = 3 },
            { kind = "count", event = "probe_cast", kv = { "sniper_concussive_grenade" }, show = 2 },
        },
    },

    charge_speed = {
        setup = [[
An enemy Spirit Breaker with no speed items charges Sniper from 2,500 or
more, in sight, once for each Charge level (1 to 4). spd= every half second
by lvl=: the charge speeds up over its first 1.5 s, so the speed is where
spd= levels off, and avg= at the end mixes in the ramp. A line with
dormant=y (in the fog) and the first line after it are not speeds.
]],
        asserts = {
            { kind = "has_event", event = "probe_mover", kv = { "ev=end" }, show = 4 },
            { kind = "count", event = "probe_mover", kv = { "ev=move" }, show = 6 },
        },
    },

    tusk_snowball = {
        setup = [[
Enemy Tusk. One Snowball at Sniper from about 1,100, one from inside 600, and
one at an ally standing next to him; let one windup run its full 3 s and
launch one early. Again at another Snowball level for the speed by level, if
the setup allows (lvl= on the lines). Read the t= of each mark on the target
(probe_mod_me on him, probe_mod_hero on the ally) against the cast
(probe_anim unit=tusk), the launch (probe_proj) and the hit (probe_proj_end);
when Tusk gets modifier_tusk_snowball_movement (probe_mod_hero unit=tusk);
and the roll's speed: spd= at the launch, spd= every half second on
probe_mover, avg= on probe_proj_end.
The 298 test run showed the mark and Tusk's roll modifier both start at the
cast, so the launch is where probe_mover's spd leaves 0.
From v6.15.298 the mark on Sniper arms one save (tusk_snowball_armed). The
save goes as the ball arrives (armed_threat_fire key=tusk_snowball, its dist=
timed at v6's 1,200 a second, then layer2_save intent=armed_tusk_snowball and
save_outcome). On 298 to 301 the ball counts as rolling from the cast, so
from about 500 away the save goes at the cast, and rolling= on
tusk_snowball_armed means nothing. From v6.15.302 the entry waits for the
launch: armed_threat_wait_start (verbosity 3) while Tusk gathers, then
armed_threat_started with moved= (units Tusk has left his gather spot, over
50) and after= (seconds from the mark), or armed_threat_start_unseen after
3.5 s. The mark's t= plus that after= should land where probe_mover's spd
leaves 0. The Snowball at the ally shows tusk_snowball_seen mark=n and no
save. Up to 297 the save went at the cast (layer2_save
intent=gap_close_tusk_snowball or threat_modifier_tusk_snowball_target), for
the ally's Snowball too when Tusk faced Sniper. The timeline at the end puts
both in log order.
]],
        asserts = {
            { kind = "has_any", events = { { event = "probe_mod_me", kv = { "snowball" } },
                                           { event = "probe_mod_hero", kv = { "snowball" } } }, show = 8 },
            { kind = "has_event", event = "probe_proj", kv = { "ab=tusk_snowball" }, show = 4 },
            { kind = "count", event = "probe_proj_end", kv = { "ab=tusk_snowball" }, show = 4 },
            { kind = "count", event = "probe_anim", kv = { "unit=tusk" }, show = 4 },
            { kind = "count", event = "probe_mover", kv = { "unit=tusk" }, show = 8 },
            -- v6.15.298 and later
            { kind = "count", event = "tusk_snowball_armed", show = 6 },
            { kind = "count", event = "tusk_snowball_seen", show = 6 },
            { kind = "count", event = "armed_threat_wait_start", kv = { "key=tusk_snowball" }, show = 4 },
            { kind = "count", event = "armed_threat_started", kv = { "key=tusk_snowball" }, show = 4 },
            { kind = "count", event = "armed_threat_start_unseen", kv = { "key=tusk_snowball" }, show = 2 },
            { kind = "count", event = "armed_threat_fire", kv = { "key=tusk_snowball" }, show = 4 },
            { kind = "count", event = "layer2_save", kv = { "intent=armed_tusk_snowball" }, show = 4 },
            { kind = "count", event = "save_outcome", kv = { "threat=modifier_tusk_snowball_target" }, show = 4 },
            { kind = "count", event = "snowball_waits_for_mark", show = 2 },
            { kind = "count", event = "tusk_snowball_wait_caster", show = 2 },
            { kind = "count", event = "tusk_snowball_mark_after_save", show = 2 },
            { kind = "count", event = "tusk_snowball_cleared", show = 4 },
            -- v6.15.302 and later: started once Tusk leaves his gather spot
            { kind = "count", event = "armed_threat_started", kv = { "key=tusk_snowball", "moved=" }, show = 4 },
            -- v6.15.298 to 301: started at the cast
            { kind = "count", event = "tusk_snowball_armed", kv = { "rolling=" }, show = 2 },
            -- up to v6.15.297
            { kind = "count", event = "layer2_save", kv = { "intent=gap_close_tusk_snowball" }, show = 3 },
            { kind = "count", event = "layer2_save", kv = { "intent=threat_modifier_tusk_snowball_target" },
              show = 3 },
            { kind = "timeline", show = 160, events = {
                { event = "probe_anim", kv = { "unit=tusk" } },
                { event = "probe_mod_me", kv = { "snowball" } },
                { event = "probe_mod_hero", kv = { "snowball" } },
                { event = "probe_mover", kv = { "unit=tusk" } },
                { event = "probe_proj", kv = { "ab=tusk_snowball" } },
                { event = "probe_proj_end", kv = { "ab=tusk_snowball" } },
                { event = "tusk_snowball_armed" },
                { event = "tusk_snowball_seen" },
                { event = "armed_threat_wait_start", kv = { "key=tusk_snowball" } },
                { event = "armed_threat_started", kv = { "key=tusk_snowball" } },
                { event = "armed_threat_start_unseen", kv = { "key=tusk_snowball" } },
                { event = "armed_threat_fire", kv = { "key=tusk_snowball" } },
                { event = "layer2_save" },
                { event = "save_outcome", kv = { "snowball" } },
                { event = "tusk_snowball_cleared" },
            } },
        },
    },

    pounce_leash = {
        setup = [[
An enemy Slark Pounces onto Sniper from within 820 and the leash holds him.
While it holds, Force Staff himself; on later Pounces, Pike on Slark, then
a Blink Dagger away, once each. probe_mod_me shows the leash
(modifier_slark_pounce_leash: dur= at create, since= at destroy), and
probe_cast the item (fired=, and moved=, his distance 0.35 s after the cast
point). A destroy right after the item, well before dur= ran out, means the
move broke the leash; moved= says how far he got. A save after the leash is
worth building only if it does. From v6.15.305 the Pounce reaches the brain
as a gesture: anim_gap_close_on_me ability=slark_pounce and a save
(layer2_save intent=gap_close_slark_pounce); up to 304 nothing. The leash
itself still draws only threat_unrecognized. Slark's own modifier in the
air, modifier_slark_pounce, reaches the brain if its modseen line shows
(verbosity 3). The between line says, for each leash, whether one came
after Slark's Pounce gesture. Brain lines carry no clock: one just above
the gesture in the timeline may be the same frame, logged first.
]],
        asserts = {
            { kind = "has_event", event = "probe_mod_me", kv = { "ev=create", "mod=modifier_slark_pounce_leash" },
              show = 4 },
            { kind = "count", event = "probe_mod_me", kv = { "ev=destroy", "mod=modifier_slark_pounce_leash" },
              show = 4 },
            { kind = "count", event = "probe_cast", kv = { "ab=item_force_staff" }, show = 3 },
            { kind = "count", event = "probe_cast", kv = { "ab=item_hurricane_pike" }, show = 3 },
            { kind = "count", event = "probe_cast", kv = { "ab=item_blink" }, show = 3 },
            -- v6.15.305 and later
            { kind = "count", event = "anim_gap_close_on_me", kv = { "ability=slark_pounce" }, show = 3 },
            { kind = "count", event = "layer2_save", kv = { "intent=gap_close_slark_pounce" }, show = 3 },
            { kind = "count", event = "threat_unrecognized", kv = { "slark_pounce_leash" }, show = 2 },
            -- Slark's leap as the brain sees it, at verbosity 3
            { kind = "count", event = "modseen", pattern = POUNCE_SEEN, show = 3 },
            { kind = "between", show = 8,
              first = { event = "probe_gesture", kv = { "unit=slark", "seq=pounce_anim" } },
              mid = { event = "modseen", pattern = POUNCE_SEEN },
              last = { event = "probe_mod_me", kv = { "ev=create", "mod=modifier_slark_pounce_leash" } } },
            { kind = "timeline", show = 80, events = {
                { event = "probe_gesture", kv = { "unit=slark" } },
                { event = "probe_anim", kv = { "unit=slark" } },
                { event = "modseen", pattern = POUNCE_SEEN },
                { event = "probe_mod_me", kv = { "pounce" } },
                { event = "probe_cast", kv = { "ab=item_" } },
                { event = "anim_gap_close_on_me", kv = { "slark_pounce" } },
                { event = "layer2_save" },
                { event = "threat_unrecognized", kv = { "pounce" } },
            } },
        },
    },

    shot_distances = {
        setup = [[
Assassinate a target dummy or a standing bot from 700, 1,500, 2,400 and
3,000, with each build: no crit item, Daedalus, Daedalus with the +150 talent.
Headshot not learned. Turn on the framework's unsafe mode for the per-hit lines.
]],
        asserts = {
            { kind = "has_event", event = "probe_shot", kv = { "ev=launch" }, min_count = 12, show = 2 },
            { kind = "has_event", event = "probe_shot", kv = { "ev=end" }, min_count = 12 },
            { kind = "count", event = "probe_shot_hit", show = 4 },
            { kind = "count", event = "probe_shot_mod", show = 2 },
        },
    },

    shot_steps = {
        setup = [[
Sniper at level 30 with about +100 agility from items, no crit or on-hit item,
Headshot not learned, Take Aim off, both units standing still. 14 to 16 shots
spread evenly from 1,300 to 1,500. The attack hit against d= shows a step
(per full 100) or a slope (smooth).
]],
        asserts = {
            { kind = "has_event", event = "probe_shot", kv = { "ev=launch", "take_aim=n" }, min_count = 14,
              show = 16 },
            { kind = "count", event = "probe_shot_hit", show = 32 },
        },
    },

    shot_barriers = {
        setup = [[
Assassinate a target that carries a magic barrier (Pipe of Insight), then one
with an all-damage barrier, with unsafe mode on.
]],
        asserts = {
            { kind = "count", event = "probe_shot", kv = { "ev=launch" }, pattern = "bar=p%d+/m[1-9]", show = 2 },
            { kind = "count", event = "probe_shot", kv = { "ev=launch" }, pattern = "bar=p%d+/m%d+/a[1-9]", show = 2 },
            { kind = "count", event = "probe_shot_hit", show = 4 },
        },
    },

    kill_refund = {
        setup = [[
With cooldowns on, kill a bot hero with Assassinate at R level 1, 2 and 3.
]],
        asserts = {
            { kind = "has_event", event = "probe_r_kill", min_count = 3, show = 3 },
        },
    },

    zone_ticks = {
        setup = [[
Cast one Shrapnel on a target dummy or a bot that stands still, and let it
run out. The t= of probe_zone_hp lines gives the tick spacing and the first
tick after arming.
]],
        asserts = {
            { kind = "has_event", event = "probe_zone", kv = { "ev=cast" }, show = 1 },
            { kind = "has_event", event = "probe_zone_hp", min_count = 5, show = 6 },
            { kind = "count", event = "probe_zone_mod", show = 3 },
            { kind = "count", event = "probe_zone_ent", show = 3 },
            { kind = "count", event = "probe_zone_particle", show = 2 },
        },
    },

    zone_stack = {
        setup = [[
Cast two Shrapnels on the same spot over a standing target, the second 1.5 s
after the first, and leave the target inside until the second one ends.
While both are live, compare dhp with one zone's. Then the first tick after
zone 1's last own one tells whose clock ticks him: ages= lists each live
zone's age, newest first, and zone 1's age at that tick is about 12.25 if
zone 1's clock carried on, about 11.75 on zone 2's own beat, and about 11.4
for a fresh clock. A 1 s gap puts both zones on the same beat and cannot
tell these apart. probe_zone ev=end comes 12.5 s after the cast, after the
zone is gone: read the ages, not that line.
]],
        asserts = {
            { kind = "has_event", event = "probe_zone", kv = { "ev=cast" }, min_count = 2 },
            { kind = "has_event", event = "probe_zone_hp", pattern = "zones=%d+@%d+,", show = 6 },
            -- The ticks of a target in two zones, with the casts, in log order.
            { kind = "timeline", show = 120, events = {
                { event = "probe_zone", kv = { "ev=cast" } },
                { event = "probe_zone_hp", pattern = "zones=%d+@%d+," },
            } },
        },
    },

    zone_keep = {
        setup = [[
One Shrapnel and one enemy hero you move, with no other zone live. Start him
outside the circle and walk him in once the zone is up (1.2 s after the
cast): the 298 test run never saw a walk-in, since its late ticks were all
heroes who died in a zone and came back on the spot. After a few ticks, walk
him well out and back in after about 0.5 s, then after about 1.5 s, each gap
twice. For each entry, probe_zone_mod ev=create gives the frame the slow
lands and how deep he is then (d_spot, against radius= on the cast line). A
probe_zone_hit or probe_zone_hp in that frame is a tick on entry; ticks 1 s
apart from it are his own clock. For each exit, ev=destroy gives when the
slow comes off and how far out he is. A hit after he left the circle and
before that destroy is a tick outside while the slow lingers:
probe_zone_hp's zones=n@d puts him past the radius then. A return with no
destroy before it, and his next tick on the old beat, means the clock was
kept while he was out; a return that happens to land on the old beat reads
as kept, hence two of each gap. Keep Sniper's attacks off him, since
probe_zone_hp logs every health drop within 650 of the center (with unsafe
mode, probe_zone_hit logs each Shrapnel hit alone).
]],
        asserts = {
            { kind = "has_event", event = "probe_zone", kv = { "ev=cast" } },
            { kind = "has_event", event = "probe_zone_hp", min_count = 4 },
            -- The walk-in and at least one return
            { kind = "has_event", event = "probe_zone_mod",
              kv = { "ev=create", "cls=C_DOTA_Unit_Hero_", "mod=modifier_sniper_shrapnel_slow" }, min_count = 2,
              show = 6 },
            { kind = "timeline", show = 400, events = {
                { event = "probe_zone", kv = { "ev=cast" } },
                { event = "probe_zone_mod", kv = { "cls=C_DOTA_Unit_Hero_", "mod=modifier_sniper_shrapnel_slow" } },
                { event = "probe_zone_hp" },
                { event = "probe_zone_hit" },
            } },
        },
    },
}

-- Main

local function usage()
    print("Usage: lua5.4 tools/verify_scenarios.lua <scenario> [log_path]")
    print("")
    print("Scenarios:")
    local names = {}
    for k in pairs(scenarios) do names[#names + 1] = k end
    table.sort(names)
    for _, k in ipairs(names) do
        local first = (scenarios[k].setup or ""):match("^%s*(.-)\n") or "(no description)"
        print(string.format("  %-24s %s", k, first))
    end
end

local sname = arg[1]
local lpath = arg[2] or DEFAULT_LOG
local scenario = sname and scenarios[sname]
if not scenario then usage(); os.exit(1) end

local log, err = read_log(lpath)
if not log then io.stderr:write(err .. "\n"); os.exit(2) end

print("Scenario: " .. sname)
print("Setup:\n" .. scenario.setup)
print("Asserts:")
local fail = 0
for _, a in ipairs(scenario.asserts) do
    if a.kind == "has_event" then
        local got = matching(log, a)
        local need = a.min_count or 1
        local ok = #got >= need
        if not ok then fail = fail + 1 end
        print(string.format("  [%s] has_event %s (count=%d, need>=%d)", ok and "PASS" or "FAIL",
            describe(a), #got, need))
        show_lines(got, a.show)
    elseif a.kind == "has_any" then
        local got, names = matching_any(log, a.events), {}
        for _, e in ipairs(a.events) do names[#names + 1] = describe(e) end
        local ok = #got > 0
        if not ok then fail = fail + 1 end
        print(string.format("  [%s] has_any %s (count=%d)", ok and "PASS" or "FAIL",
            table.concat(names, " or "), #got))
        show_lines(got, a.show)
    elseif a.kind == "count" then
        local got = matching(log, a)
        print(string.format("  [INFO] count %s: %d", describe(a), #got))
        show_lines(got, a.show)
    elseif a.kind == "no_event" then
        local got = matching(log, a)
        local ok = #got == 0
        if not ok then fail = fail + 1 end
        print(string.format("  [%s] no_event %s (count=%d)", ok and "PASS" or "FAIL", describe(a), #got))
        show_lines(got, 3)
    elseif a.kind == "no_event_raw" then
        local got = {}
        for _, line in ipairs(log) do
            if line:find(a.event, 1, true) and not is_banner(line) then got[#got + 1] = line end
        end
        local ok = #got == 0
        if not ok then fail = fail + 1 end
        print(string.format("  [%s] no_event_raw %s", ok and "PASS" or "FAIL", a.event))
        show_lines(got, 3)
    elseif a.kind == "timeline" then
        local got = matching_any(log, a.events)
        print(string.format("  [INFO] timeline of %d events: %d lines%s", #a.events, #got,
            #got > (a.show or 0) and string.format(", the first %d", a.show or 0) or ""))
        show_lines(got, a.show)
    elseif a.kind == "between" then
        -- A `first` line opens a span and the next `last` line closes it. A
        -- later `first` reopens it, so each `last` pairs with the nearest
        -- `first` before it; a `last` with no open span is not counted.
        local open, seen, spans, hits, rows = nil, false, 0, 0, {}
        for _, line in ipairs(log) do
            if line_matches(line, a.first) then
                open, seen = line, false
            elseif open ~= nil and line_matches(line, a.mid) then
                seen = true
            elseif open ~= nil and line_matches(line, a.last) then
                spans = spans + 1
                if seen then hits = hits + 1 end
                rows[#rows + 1] = string.format("%s: t=%s to t=%s", seen and "yes" or "no",
                    open:match("| t=([%d.]+)") or "?", line:match("| t=([%d.]+)") or "?")
                open = nil
            end
        end
        print(string.format("  [INFO] between %s and %s: %s in %d of %d", describe(a.first),
            describe(a.last), describe(a.mid), hits, spans))
        for i = 1, math.min(a.show or 0, #rows) do print("         " .. rows[i]) end
    end
end
print(string.format("\n%d assertions, %d failures.", #scenario.asserts, fail))
os.exit(fail == 0 and 0 or 3)
