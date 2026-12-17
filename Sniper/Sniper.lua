---@meta
---Sniper brain — augmentation companion script.
---
---Pattern: baseline UCZone Sniper stays enabled. This script adds three
---decisions baseline can't make (Phase 0 gaps):
---  G1. Assassinate decisions (dead in baseline combo + kill-stealer)
---  G2. Save items wired to threat (BKB / Pike / Glimmer / Grenade-self)
---  G3. Fog / predictive Shrapnel + Assassinate
---
---Two layers:
---  Layer 1 — aggressive, key-activated via CMenuBind
---  Layer 2 — defensive, always-on, fires after framework Dodger

-- v6.15.281: clear the require cache before the libs load.
-- Umbrella runs this file again on a script reload, but Lua keeps every
-- module it has loaded in package.loaded. Without this block a reload after
-- a lib edit keeps running the old lib until Dota restarts, so a field test
-- can measure the wrong code without anyone noticing.
-- The list is every module Sniper requires below, plus lib.item_data, which
-- lib.threat_data reads when it loads. lib.signal is left out on purpose:
-- it is a registry the brains share across scripts, and clearing it would
-- put Sniper in a new, empty registry while the other brains keep the old.
-- With the cache cleared, the two things taken from threat_data once at
-- load (THREAT_COUNTER and SaveCounters, below) are read again on reload.
if package and package.loaded then
    for _, name in ipairs({ "lib.order", "lib.damage", "lib.anim", "lib.target",
                            "lib.threat_data", "lib.item_data", "lib.geometry",
                            "lib.npc", "lib.dedup" }) do
        package.loaded[name] = nil
    end
end

local Order  = require("lib.order")
local Damage = require("lib.damage")
local Anim   = require("lib.anim")
local Target = require("lib.target")
local TD     = require("lib.threat_data")
local Signal = require("lib.signal")    -- v6.15 A4
-- v6.15.237: the `local Timing = require("lib.timing")` import was removed.
-- lib/timing.lua's predictive-invuln helpers were never wired into Sniper
-- (it `require`d the module but called nothing from it); dropping the dead
-- import reclaims a main-chunk local slot. lib/timing.lua itself is kept
-- as a built, tested Tier-2 lib for a future hero to adopt.
-- v6.15.112 + v6.15.113 (Lua 5.4 200-locals refactor): extracted small
-- generic helpers to lib so future hero brains can reuse + Sniper main
-- chunk frees slots. Dedup helpers attempted v6.15.112 but reverted —
-- entangled with state.responded_threats / state.anim_log_dedup which
-- have 5+ external readers in Sniper.lua. Will redesign lib/dedup.lua
-- with passed-in-state pattern for v6.15.114+.
local Geom   = require("lib.geometry")  -- distance + lead-target prediction
local NPCLib = require("lib.npc")       -- has_shard / has_scepter / item / item_ready
local Dedup  = require("lib.dedup")     -- v6.15.115: anim-log + threat-response dedup
                                        -- (state-container API — Sniper still owns the tables)

-- Local re-bindings so call sites stay short. ThreatData owns these as
-- universal Dota-side facts (Tier 2 data-only extraction); the logic that
-- consumes them stays in this hero file. That logic now exists as
-- `lib/defense.lua`, which Lina and Bex use; Sniper has not moved to it
-- (the unified review's LIB-01).
local SAVE_KIND               = TD.SAVE_KIND
local THREAT_COUNTER          = TD.THREAT_COUNTER
local SAVE_PUSH_DISTANCE      = TD.SAVE_PUSH_DISTANCE
local THREAT_TETHER_RANGE     = TD.THREAT_TETHER_RANGE
local THREATS_ON_SELF         = TD.THREATS_ON_SELF
local LOTUS_WORTHY_INCOMING   = TD.LOTUS_WORTHY_INCOMING
local ENEMY_CHANNEL_MODIFIERS = TD.ENEMY_CHANNEL_MODIFIERS
local WORTHY_CHANNEL_ABILITIES = TD.WORTHY_CHANNEL_ABILITIES
local ABILITY_TO_THREAT       = TD.ABILITY_TO_THREAT
local ENEMY_BUFF_THREATS      = TD.ENEMY_BUFF_THREATS

-- Forward-declared module state. Telemetry below reads it, but `state` is
-- assigned the actual table further down.
local state = {}

-- Forward declarations of functions used by callbacks before they're defined.
-- Lua resolves names at function-definition time, so a callback that calls
-- `refresh_status_panel()` before that local exists would resolve to the
-- (nil) global and crash at first call. Declaring them here gives the locals
-- a slot in the upvalue chain that later assignments fill in.
local refresh_status_panel
local damage_rate_panic_check
local ally_save_scan
local SafePushDestination       -- used by grenade_self_cast_point (defined earlier
                                -- than SafePushDestination's body)
local take_aim_range_bonus      -- v6.15.79 (LIQUIPEDIA_REF.md Take Aim levels):
                                -- live attack-range bonus 160/240/320/400 by E
                                -- level. Forward-declared because build_layer1_ctx
                                -- and project_target_state reference it but the
                                -- assignment lives below them (near shrap_radius).
                                -- The closure resolves to THIS local at call time.
local self_take_aim_state       -- v6.15.81: forward-decl for the same reason.
                                -- build_layer1_ctx exposes c.self_take_aim_active
                                -- from this helper.
local commit_floor              -- v6.14.1 H2: ScoreUltTarget reads commit_floor()
                                -- but its assignment lives further down the file.
local _persist_state            -- v6.15 E1: defined after setup_menu(); referenced
                                -- from OnUpdateEx earlier in the file.
local r_kill_prediction         -- v6.15.172: damage-model back-check. Snapshots
                                -- the brain's predicted R damage at cast time so
                                -- cast_outcome can log predicted-vs-actual. The
                                -- order-issue choke point references it but the
                                -- assignment lives below the R-damage helpers.

----------------------------------------------------------------------------
-- Telemetry — Logger-based, no on-screen draw.
--
-- Verbosity slider (Diag menu): 0 = errors only · 1 = key decisions (default)
-- 2 = info (every save / cast / dispatch) · 3 = trace (every score, every
-- candidate poll, every queue-dedup skip).
--
-- Levels are coarse so the user can crank verbosity for investigation and
-- drop to 1 in normal play. The log line format is `[INFO] [Sniper] <event> |
-- k=v ...` (Logger adds the [LEVEL] [name] prefix) so a future log parser can
-- split on the pipe.
----------------------------------------------------------------------------

local LOG = Logger("Sniper")

local function v_level()
    if state.menu and state.menu.diag then return state.menu.diag:Get() end
    return 1
end

local function tlog(level, event, kv)
    if level > v_level() then return end
    local parts = { event }
    if kv then
        for k, v in pairs(kv) do
            parts[#parts + 1] = tostring(k) .. "=" .. tostring(v)
        end
    end
    local msg = table.concat(parts, " | ")
    if     level == 0 then LOG:error(msg)
    elseif level == 1 then LOG:info(msg)
    elseif level == 2 then LOG:info(msg)
    else                   LOG:debug(msg)
    end
end

local function uname(e)
    if not e then return "<nil>" end
    -- v6.15.207: NPC.GetUnitName throws on a valid-but-non-NPC entity (rune /
    -- ground item / building hit by an order). Gate behind Entity.IsNPC so this
    -- diagnostic helper can never crash its caller.
    if Entity.IsNPC(e) then
        local n = NPC.GetUnitName(e)
        if n then return n:gsub("^npc_dota_hero_", "") end
    end
    return tostring(e)
end

-- v6.15.115: anim-log + threat-response dedup helpers extracted to
-- lib/dedup.lua via the state-container redesign. The lib functions take
-- the caller-owned table as their first argument, so Sniper's
-- state.responded_threats / state.anim_log_dedup tables (and the 5+
-- external iterators / GC passes that read them) keep working — Sniper
-- still owns the data, the lib just provides the read/write API.
-- See lib/dedup.lua for the API. Frees 6 local slots (4 functions +
-- 2 constants); net +5 slots after the Dedup import.

local HERO_KEY  = "sniper"
local CAST_R    = 3000
local GRENADE_R = 600

local MS = Enum.ModifierState
local DT = Enum.DamageTypes
local UO = Enum.UnitOrder

-- ability names, single source of truth
local A = {
    Q  = "sniper_shrapnel",
    W  = "sniper_headshot",
    E  = "sniper_take_aim",
    D  = "sniper_concussive_grenade",
    KS = "sniper_keen_scope",
    R  = "sniper_assassinate",
}

-- Universal threat / save tables now live in `lib/threat_data.lua` and are
-- re-bound at the top of this file (THREATS_ON_SELF, LOTUS_WORTHY_INCOMING,
-- ENEMY_CHANNEL_MODIFIERS, ABILITY_TO_THREAT, SAVE_KIND, THREAT_COUNTER,
-- SAVE_PUSH_DISTANCE, THREAT_TETHER_RANGE). Pure helpers (save_counters,
-- displacement_will_break_tether) are below as thin Sniper-side adapters.

-- save_counters: thin alias over the module's pure helper.
local save_counters = TD.SaveCounters

-- displacement_will_break_tether is declared lower — it needs `dist_to` which
-- isn't in scope yet. Forward-declared here so call sites bind to the slot.
local displacement_will_break_tether

----------------------------------------------------------------------------
-- module-local state
----------------------------------------------------------------------------

-- Populate the forward-declared `state` table (don't re-declare with `local`).
state.self_npc       = nil
state.last_score_t   = 0
state.last_save_t    = 0
-- v6.15.251: per-target stamp paired with last_save_t. Set when a defensive
-- save fires against a specific caster; checked by starter_tick to suppress
-- same-tick offensive combo dispatch on the same target (the D+R double-fire
-- on PA was both save grenade and combo R hitting PA in the same frame).
state.last_save_target = nil
-- v6.15.251: window during which starter_tick skips combo dispatch on
-- the same target a defensive save just fired on. Short on purpose --
-- catches strict same-tick double-fire (D + R combined on PA per the
-- v6.15.250 log) without suppressing the legitimate next-blink combo
-- (PA 2-blink charges, ~5s recharge).
state.STARTER_SAVE_SUPPRESS_S = 0.1
state.candidates     = {}     -- last computed valuation list (visible only)
state.fog_cache      = {}     -- entity_idx → {target, score, t} (recently high-score, lost-vision)
state.last_layer1_t  = 0
state.pending_steps  = {}  -- v6.11 Tier 2: step scheduler. List of pending step records:
                            -- { fire_at, combo_name, short, ability_key, kind,
                            --   arg_fn, cond_fn, target } — fired by
                            -- pending_steps_tick() from OnUpdateEx when now>=fire_at.
state.r_cast_protect_until_t = 0   -- v6.15.86: order-veto window during R cast.
state.save_cast_protect_until_t = 0 -- v6.15.139: order-veto window after a Layer-2 self-save dispatches. Same mechanism as r_cast_protect.
state.SAVE_CAST_PROTECT_S    = 0.4 -- v6.15.139: length of the save-cast-protect veto window.
state.combo_cast_protect_until_t = 0 -- v6.15.231: order-veto window after a deferred Layer-1 combo no-target cast (Take Aim) issues. Same mechanism as r_cast_protect.
state.COMBO_CAST_PROTECT_S   = 0.35 -- v6.15.231: length of the combo-cast-protect veto window. Take Aim is an instant cast; this only needs to cover the dispatch-to-execution gap.
-- What the three windows above can and cannot hold back. OnPrepareUnitOrders
-- only ever sees the player's own orders: the framework's Hit & Run and Orb
-- Walker issue theirs with the callback off (lib/native.lua says the same),
-- so no window can stop those. Refusing orders is therefore a choice about
-- the player, and the veto makes it only while the player has handed the
-- hero to the brain: the combo key is held, or an R the player tapped is in
-- its cast. Stop and Hold always pass.
state.VETO_KEY_GRACE_S       = 0.2 -- combo_key:IsDown() flickers between ticks, so the key counts as held for this long after it was last seen down.
state.r_phase_seen           = false -- v6.15.141: set true once R is observed in its cast phase after a dispatch; lets r_abort_tick tell a cancelled-on-receipt R from one that simply has not started yet.
state.R_PHASE_START_DEADLINE = 1.5 -- v6.15.229: R-cast give-up cap. r_abort_tick waits this many seconds for R to enter its cast phase after dispatch; if it never does, R is given up as cancelled. The give-up stops the instant R locks.
state.R_REISSUE_MAX          = 2   -- v6.15.230: max bounded R re-issues per attempt. The per-frame re-issue (v6.15.228, and once before as v6.15.217) restarted R's own pre-cast wind-up every tick so R never reached its ability phase; a bounded count of spaced retries only ever lands as a real retry of a lost cast.
state.R_REISSUE_SPACING      = 0.25 -- v6.15.230: minimum seconds between R re-issues. The Nth re-issue cannot fire before N*this after dispatch, so a retry never stomps an in-progress cast.
state.r_reissue_count        = 0   -- v6.15.228: R re-issues on the current attempt; for the r_cast_locked / r_cast_never_started log lines, reset on lock or give-up.
state.last_shrap_on_target_t = {}  -- v6.15.90: target_idx → last Q cast time on that target. Used by q_stack_attacker / q_corridor_finisher triggers to refuse re-dispatch within ~9s of prior Q (zone lifetime).
state.starter_q_track        = {}  -- v6.15.131: LIST of recent Starter chip-Q placements {x,y,t} for the GLOBAL zone-coverage re-Q gate (was a per-target-idx map in v6.15.122-.130).
state.vel_hist               = {}  -- v6.15.127: target_idx → ring buffer of {t,x,y} position samples, for smoothed-velocity prediction.
state.VEL_HIST_N             = 5   -- v6.15.127: position-history ring buffer size (~0.33s window at ~15Hz).
state.last_r_target     = nil  -- v6.12 Tier 3 #8: most-recent R cast target.
state.last_r_combo_name = nil  -- combo name that committed R, for pending_steps cleanup on abort.
state.last_r_forced     = false -- whether the R in flight was forced (force key or forced tap); r_abort_tick then cancels it only for a hard reason.
state.r_phase_start_t   = 0    -- when the R in flight entered its cast phase; r_abort_tick works out the cast point left from it.
state.r_backoff_until   = {}   -- target_idx -> time before which no gate starts R on that target; set by an abort, read through state.r_allowed.
state.R_ABORT_BACKOFF_S = 1.0  -- how long an aborted target is left alone: a short safety net, so a state that flickers cannot start a cast-and-cancel loop.
state.engaged_target    = nil  -- v6.15.50 (G6): last target a combo/sequence dispatched on.
state.engaged_target_t  = 0    -- timestamp of that dispatch — drives 2.0s target stickiness.
-- v6.15.62 / v6.15.184: brain-side orbwalk removed — native Hit & Run owns
-- attack cadence; the no-op orbwalk_cancel_tick was deleted in v6.15.184.
state.kinetic_fields    = {}      -- v6.15.58 (G12): index → { thinker, mod_name, caster }
                                  -- Tracks active Disruptor Kinetic Field thinkers so
                                  -- the per-tick poll fires the save when Sniper WALKS
                                  -- INTO a field that existed before Sniper got close.
                                  -- OnModifierCreate only catches the at-cast case.
state.last_q_t       = 0
state.last_e_t       = 0
state.last_d_t       = 0
state.last_r_t       = 0
state.menu           = nil    -- table of widget handles
state.last_save_intent = "—"  -- string, last Layer 2 save fired
state.last_layer1_intent = "—" -- string, last Layer 1 dispatch
state.skip_counter   = 0      -- queue-dedup skip count (proof of Gate 3 fix firing)
state.l1_counter     = 0      -- Layer 1 dispatch count
state.l2_counter     = 0      -- Layer 2 save count
state.modcreate_counter = 0   -- OnModifierCreate threat-hit count
state.armed_threats   = {}    -- threat-key → {caster, threat_mod, eta_speed, eta_trigger}
                              -- ETA-armed homing threats; fire when impact ETA < eta_trigger
state.anim_log_dedup  = {}    -- "<caster_idx>:<ability_name>" → last_log_time
                              -- Anim events loop during channels; rate-limit
                              -- their log output to once per (caster,ability)
                              -- per Dedup.ANIM_WINDOW seconds. Behavior is
                              -- unchanged — only the log line is suppressed.
state.responded_threats = {}  -- "<caster_idx>:<mod_name>" → last_response_time
                              -- Threat-response dedup: a single threat
                              -- instance (Bane casting Nightmare once)
                              -- should produce at most one save action,
                              -- not stack across multiple paths.

-- v6.13 Cross F#14: ability-slot reservations. When offense schedules a
-- delayed step (e.g. snipe_standard's D at +1.5s), the underlying ability
-- slot is "reserved" until the step fires. Defense's save chain checks
-- reservations before considering D-using saves (grenade_self,
-- grenade_at_caster) — without this, defense fires the grenade now and
-- offense's scheduled D silently fails when the step time arrives.
-- Keyed by ability constant (A.D / A.E / A.Q / A.R), value is the time
-- the reservation expires. Cleared by pending_steps_tick when the step
-- fires or aborts.
state.reservations = {}

-- v6.13 Cross F#19: displacement-in-flight window. When a save fires Pike
-- on an enemy (425u airborne ~0.5s) or grenade-self / Force-self (Sniper
-- airborne / moving), set the end-time here so offense's commit_pred can
-- refuse R during the airborne window. Keyed by entity-index of the
-- displaced unit (or `0` for self), value is the time the displacement
-- ends.
state.displacements = {}

-- v6.14: playability state.
state.last_refusal       = nil   -- { combo, target_name, reason, t }
state.last_score_breakdown = nil -- string formatted for status label
state.combo_key_was_down = false -- for tap-mode + release-cancel edge detection
-- v6.15.118: runtime tap/hold detection replaces the v6.14 combo_tap menu
-- toggle. combo_press_t marks when the combo key went down; a release within
-- COMBO_TAP_MAX_S is a TAP (Heavy Starter), a longer press is a HOLD (the
-- adaptive Starter / Team Fight loop). combo_hold_active latches once a press
-- crosses the tap threshold so the release edge knows it was a HOLD, not a TAP.
state.combo_press_t          = 0
state.combo_hold_active      = false
-- v6.15.194 (audit #6): latched dispatch mode for the current HOLD ("tf" |
-- "starter"). Captured ONCE on hold-start in the OnUpdateEx classifier and
-- held until release. Without the latch the routing flipped per tick on
-- the 1500u radius boundary, so an enemy crossing the line for a single
-- tick could route one frame to teamfight_tick and the next to
-- starter_tick mid-combo (an open issue from the polish audit).
state.combo_hold_active_mode = nil
state.COMBO_TAP_MAX_S        = 0.18  -- press shorter than this = TAP
state.COMBO_CLASSIFY_RADIUS  = 1500  -- enemy-hero scan radius for the HOLD classifier (3+ = Team Fight)
-- v6.15.199 (audit C4): TF coordination-radius constant. Used by
-- tf_q_pos (enemy scan), tf_team_focus (ally scan), teamfight_tick
-- outer enemy scan. 1800u is the engagement-footprint radius — wider
-- than COMBO_CLASSIFY_RADIUS (1500u, the in/out gate) so transient
-- enemies don't drop out of the TF picture between classify and
-- archetype dispatch. Different semantic from state.q_cast_range()
-- (which happens to also be 1800 at current KV but is the Shrapnel
-- cast-range live read).
state.TF_SCAN_RADIUS         = 1800
-- v6.15.200 (audit C12): "close enough to count as in attack
-- engagement" — used by `target_attacking_us` (Sniper-to-target close
-- gate) and `tf_team_focus` (ally-to-enemy pairing). Same numeric
-- value, same intent (attack reach is typically 550 + bonuses, 700
-- gives a small buffer for projectile/range fluctuation).
state.ATTACK_ENGAGE_RADIUS   = 700
state.last_combo_key_down_t  = 0     -- v6.15.129: last time the combo key was down (combo_key:IsDown flickers — use a window, not 1 tick)
state.pike_primed            = false -- v6.15.222: Hurricane Pike confirmed-fired (cooldown observed > 0) at least once — the engine's fresh-item first-cast quirk is spent.
state.pike_prime_done        = false -- v6.15.222: a one-shot throwaway prime cast has been issued (guards against re-priming every tick).
state.pike_reissue           = nil   -- v6.15.222: {caster,t} — a real Pike save fired an un-primed Pike; pike_prime_tick re-issues next frame (double-issue).
state.AUTO_GRENADE_COMBO_SUPPRESS_S = 2.5 -- auto-grenade D stays suppressed this long after the combo key was last down
state.BLINK_ARRIVE_TIMEOUT_S       = 2.0 -- v6.15.143: drop an instant-blink armed threat that never arrived (caster valid but never entered range) after this long, so a stale key cannot block re-arming the next blink
state.BLINK_ARRIVE_DIST_U          = 250 -- v6.15.149 (D5): an instant blink (PA Phantom Strike) lands the caster at melee (~150-250u). Firing the save as soon as d<=425 caught the caster mid-blink-settle (a demo logged a fire at d~256). Wait until the caster has settled inside this distance so the Pike push acts on a settled target
state.BLINK_SETTLE_S               = 0.05 -- v6.15.253: after blink_arrived detection, wait one settle window before dispatching save. PA's network position can lag the actual teleport by ~1-2 ticks; pike fire's dist_to(caster) <= 425u check then refuses (engine sees stale far position) and the cast_verify reports fired=n / cd_after=0. 50ms ~ 1.5 ticks at 30Hz. Tight enough to keep save inside PA's ~0.5s+attack_point auto window.
state.AUTO_GRENADE_SAVE_SUPPRESS_S  = 0.6 -- v6.15.140: auto-grenade D stays suppressed this long after a Layer-2 self-save dispatched, so D does not double up on a rusher the defense layer just peeled
state.FOG_SNIPE_COMBO_SUPPRESS_S    = 1.0 -- v6.15.152: speculative fog-R stays suppressed this long after the combo key was last down, so it never steals R from a combo the user is running
state.FOG_SNIPE_RETRY_S             = 0.5 -- v6.15.152: fog-R self-throttle (L20 — a per-tick check that may fire nothing must self-throttle)
-- v6.15.121-.124: Starter per-tick adaptive loop tunables.
state.STARTER_R_MIN_RANGE_FRAC = 0.70 -- fleeing-R only commits at ≥70% of (Take-Aim) attack range
state.STARTER_Q_ZONE_LIFE      = 11.0  -- Shrapnel KV: 10s zone + 0.3s cast point. Was 9.0 — sporadic stacking (full-match: zones 307u apart cast just after the brain forgot the first). 11.0 covers actual ground-life + safety.
state.STARTER_Q_COVER_R        = 400  -- v6.15.195 (audit A5): superseded at the squared-form call sites by a live shrap_radius() read (KV per-Q-level 400/425/450/475). Kept as a doc / safety fallback only.
state.D_PEEL_OFFSET            = 300  -- v6.15.128: dr-combo D lands this far inward from the attacker (Sniper side) so the knockback shoves them outward
state.D_PEEL_LEAD_S            = 0.3  -- v6.15.161: optimal_d_pos leads the attacker's movement by this long (D cast point 0.1s + humanizer delay + short projectile travel) so the grenade lands on the attacker's PREDICTED position, not a stale dispatch-time snapshot
state.COMMITTED_ATTACK_WINDOW_S = 1.6 -- v6.15.135: `committed` latches NPC.IsAttacking over this window (~one attack cycle) so the flickering poll doesn't drop `dr` to `chip`
state.DMG_PANIC_RETRY_S  = 1.0   -- v6.15.144: min interval between damage-rate-panic save attempts (the check runs every tick; without this it re-runs the whole save chain every frame while taking damage with no save available)
state.last_dmg_panic_t   = 0     -- v6.15.144: last damage-rate-panic save attempt time
state.last_panic_key_down = false
state.last_smoke_warn_t  = 0
state.smoke_state        = "ok"  -- "ok" / "watch" / "alert" / "off" — HUD
state.last_layer15_t     = 0     -- v6.14.1 H4: separate throttle so L1.5
                                 -- auto-fires don't block user combo dispatch
-- v6.14.1 lows: removed state.last_force_key_down (was dead — never read).

-- v6.15.10: pre-face tick state. Pre-emptive ATTACK_TARGET on the most
-- imminent threat (time-to-impact = dist / move_speed) overrides whatever
-- the user is doing so Sniper is already aimed when the threat casts —
-- recovers the turn-time budget the engine would otherwise eat during the
-- save's cast point. Cooldown prevents per-frame re-issue.
state.last_preface_t     = 0
-- v6.15 B3: deduped modifier-name observations for end-of-match summary.
-- Each unique <unit>:<modifier> first-seen timestamp + count.
state.seen_modifiers     = {}
-- v6.15 B1: end-of-match telemetry flag + counters.
state.match_summary_dumped = false
state.abort_counter        = 0    -- r_abort fires
state.panic_counter        = 0    -- panic-key fires
state.force_counter        = 0    -- force-commit dispatches
-- v6.15 C1: postmortem — track last save fire kind + threat for death analysis.
state.last_save_kind       = nil
state.last_save_threat_mod = nil

local FOG_CACHE_TTL = 1.5     -- seconds a fog candidate remains castable

local function now() return GlobalVars.GetCurTime() end

-- Reservation primitives. ability_key is one of the A.* constants.
local function reserve_ability(ability_key, expires_at, by)
    state.reservations[ability_key] = { expires_at = expires_at, by = by or "?" }
end
local function is_reserved(ability_key)
    local r = state.reservations[ability_key]
    if not r then return false end
    if now() >= r.expires_at then
        state.reservations[ability_key] = nil
        return false
    end
    return true
end
local function clear_reservation(ability_key)
    state.reservations[ability_key] = nil
end

-- Displacement primitives. unit_idx == 0 for self.
local function record_displacement(unit_idx, ends_at)
    state.displacements[unit_idx] = ends_at
end
local function is_displaced(unit_idx)
    local t = state.displacements[unit_idx]
    if not t then return false end
    if now() >= t then state.displacements[unit_idx] = nil; return false end
    return true
end
local function f_idx() return GlobalVars.GetFrameCount() end

----------------------------------------------------------------------------
-- helpers — predicates / utilities
----------------------------------------------------------------------------

local function self_alive_ok()
    local me = state.self_npc
    if not me or not Entity.IsAlive(me) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_STUNNED) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_HEXED) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_SILENCED) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_NIGHTMARED) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_TAUNTED) then return false end
    -- v6.15.107 (audit-derived from klc9r4n + Axe Auto Call): COMMAND_RESTRICTED
    -- prevents most player orders from reaching the engine. Sniper's brain
    -- orders go through the same pipeline so they're also blocked. Adding the
    -- check here saves a wasted dispatch attempt + cast_verify cycle.
    --
    -- ROOTED is INTENTIONALLY NOT added (klc9r4n includes it but for Sniper
    -- it would be wrong). ROOTED only prevents movement; Sniper can cast Q,
    -- W, E, R, D, items normally while rooted. A rooted Sniper is in danger
    -- and NEEDS to fire saves and Assassinate — refusing to cast would be a
    -- regression.
    -- v6.15.108 (defensive): explicit nil check rather than `if X and ...`
    -- short-circuit. Lua treats 0 as truthy (unlike most languages), so a
    -- hypothetical engine build where the enum value is 0 would slip past
    -- the truthy short-circuit and call NPC.HasState(me, 0) — undefined.
    -- Dota's modifier-state enums are never 0 in practice, but `~= nil` is
    -- the unambiguously-correct guard. Found in the v6.15.107 review.
    if MS.MODIFIER_STATE_COMMAND_RESTRICTED ~= nil and NPC.HasState(me, MS.MODIFIER_STATE_COMMAND_RESTRICTED) then return false end
    -- v6.13 Cross F#15+F#20: refuse to dispatch / fire scheduled steps when
    -- Sniper is mid-Eul/Manta-cyclone or otherwise out-of-game (defense fired
    -- an invuln save while offense had pending D/Q1/Q2/Q3 steps). Without
    -- these checks, scheduled steps fire pointlessly during cyclone.
    if NPC.HasState(me, MS.MODIFIER_STATE_INVULNERABLE) then return false end
    if NPC.HasState(me, MS.MODIFIER_STATE_OUT_OF_GAME) then return false end
    return true
end

-- v6.2: Concussive Grenade is granted by Aghs Shard in 7.41C (not base kit).
-- NPC.GetAbility still returns a handle for the unlearned slot when shard
-- isn't owned, so the multi-slot scan is kept as a defensive fallback (in
-- case future patches reintroduce a second slot via shard or talent). The
-- level-gate in ability_ready is the actual safety net — find_ability just
-- returns a handle; downstream callers must check Ability.GetLevel > 0.
local function find_ability(name)
    local me = state.self_npc
    if not me then return nil end
    -- Fast path: single-slot abilities use the named lookup
    local first = NPC.GetAbility(me, name)
    if name ~= A.D then return first end
    -- Multi-slot scan for grenade: walk every slot, return any LEARNED-and-ready
    -- instance; fall back to any learned slot; finally any slot at all.
    local fallback_learned = nil
    local fallback_any = first
    for i = 0, 23 do
        local a = NPC.GetAbilityByIndex(me, i)
        if a and Ability.GetName(a) == name then
            local learned = Ability.GetLevel(a) > 0
            if learned and Ability.IsReady(a) then return a end
            if learned then fallback_learned = fallback_learned or a end
            fallback_any = fallback_any or a
        end
    end
    return fallback_learned or fallback_any
end

local function ability(name)
    return find_ability(name)
end

-- v6.2: gate on Ability.GetLevel > 0. In 7.41C, Concussive Grenade is
-- granted by Aghs Shard (not base kit). Without shard, NPC.GetAbility still
-- returns a handle for the unlearned slot, and Ability.IsReady returns true
-- (no CD on unlearned). Without this check the chain "fires" grenade_at_caster
-- against Pudge Dismember, the in-game cast silently fails (unlearned), the
-- chain stops, and Pike never falls through. User-reported "Pike doesn't fire
-- without shard" symptom.
local function ability_ready(name)
    local a = ability(name)
    return a ~= nil and Ability.GetLevel(a) > 0 and Ability.IsReady(a)
end

local function shrap_charges()
    local a = ability(A.Q)
    return a and Ability.GetCurrentCharges(a) or 0
end

-- v6.15.105: live R cast point with 2.0 fallback. Talent-aware via
-- Ability.GetCastPoint's second arg (true = include talents/aspects).
-- Replaces 7 inline duplicates of the same `(ability(A.R) and
-- Ability.GetCastPoint and Ability.GetCastPoint(ability(A.R), true)) or 2.0`
-- pattern (plus one hardcoded 2.0 in r_will_range_leak that previously
-- ignored Scepter). Returns 2.0 when R isn't available or the API isn't.
local function r_cast_point()
    local r_ab = ability(A.R)
    if r_ab and Ability.GetCastPoint then
        return Ability.GetCastPoint(r_ab, true) or 2.0
    end
    return 2.0
end

-- v6.15.106 + v6.15.109: lead time for Q-cast position prediction.
--
-- LIQUIPEDIA Shrapnel pipeline = cast animation 0.3s + effect delay
-- (zone arms after) 1.2s = 1.5s total from cast issue to zone active.
-- v6.15.106 used 1.5s here as the "physics-correct" lead — but that
-- assumed CONSTANT target velocity over the entire 1.5s flight. In
-- practice target velocity drops mid-flight (Headshot procs slow them,
-- attack-animations freeze them, stuns lock them, channels glue them,
-- they decide to attack Sniper instead of fleeing). User feedback on
-- v6.15.107 demo: "Q1 prediction is off, not using enemy as center
-- point" — Q was landing AHEAD of where target ended up.
--
-- v6.15.109: drop lead to 0.5s. At v=300:
--   - Q placed +150u ahead of target's current position
--   - If target maintains velocity for full 1.5s arm time → ends up at
--     +450u (+300u from Q center, well inside 450u radius)
--   - If target stops at any point during flight → ends up between +0
--     (back-edge -150u from Q center) and +450u (+300u from center)
--   - In ALL velocity-profile cases, target is INSIDE Q at arm time
-- For v=400: target ends up at most +400u from Q center (just inside
--   L4's 475u radius). For v=200: target ends up at most +200u from
--   center (well inside).
--
-- This trades "perfect center placement at constant velocity" for
-- "target always inside Q regardless of velocity changes". User-
-- preferred per "use enemy as center point" feedback.
--
-- Used by: snipe_e_r / snipe_q_r / snipe_standard / q_e_sustained /
-- q_stack_attacker / q_refresh / corridor_pos_q1 / q_corridor_finisher
-- Q2 + Q3 (v6.15.109 changed Q2/Q3 from corridor offset to lead_target_pos
-- with this same lead — see q_corridor_finisher steps).
-- v6.15.123: back to 1.5s — the full LIQUIPEDIA Shrapnel pipeline (0.3s cast
-- animation + 1.2s effect delay before the zone strikes). v6.15.109 dropped it
-- to 0.5s on a constant-velocity argument; the v6.15.122 demo disproved that —
-- moving-target Q landed mispositioned. Q must lead by the time it takes the
-- zone to actually strike so the target walks into it as it arms. Stationary
-- targets are unaffected (lead_target_pos' <200-mvspeed gate → current pos).
local function q_arm_lead_s()
    return 1.5
end

-- v6.15.114: item / item_ready extracted to lib/npc.lua. Sniper callers now
-- use NPCLib.item(state.self_npc, name) / NPCLib.item_ready(state.self_npc, name).
-- Frees 2 local slots (no new import — NPCLib already imported in v6.15.113).

-- Distance from Sniper to target world position
local function dist_to(target)
    local me = state.self_npc
    -- v6.15.236: a stale handle (a destroyed entity left in a HUD or
    -- candidate cache) is a non-nil number that passes `not target` but
    -- throws arg-is-not-an-Entity inside GetAbsOrigin -- observed from
    -- refresh_status_panel. Entity.IsEntity rejects the garbage handle;
    -- the a/b nil guard then covers a valid-but-dead entity (GetAbsOrigin
    -- returns nil mid-respawn, lesson #124).
    if not me or not target
       or not Entity.IsEntity(me) or not Entity.IsEntity(target) then
        return math.huge
    end
    local a = Entity.GetAbsOrigin(me)
    local b = Entity.GetAbsOrigin(target)
    if not a or not b then return math.huge end
    return a:Distance2D(b)
end

-- v6.15.17: NPC.GetAttackRange returns the BASE attack range per LuaCATS
-- (Npc.lua:296: "Returns the base attack range"). Item bonuses (Pike +75,
-- Dragon Lance +120, Hurricane Pike +75, etc.), talents, and active buffs
-- live in NPC.GetAttackRangeBonus. The brain previously read only the
-- base everywhere — causing:
--   • snipe_r_only's "out of RC range" gate to fire R on targets that were
--     actually inside the effective autos range (user observation, Pugna).
--   • setup_killable to refuse setups that were in real RC range.
--   • snipe_e_r's atk_range_with_e to be 140u short of reality.
-- All four call sites now go through this helper.
function effective_attack_range(npc)
    if not npc then return 550 end
    local base  = NPC.GetAttackRange(npc) or 550
    local bonus = NPC.GetAttackRangeBonus(npc) or 0
    return base + bonus
end

-- v6.15.18: same pattern for cast range. Ability.GetCastRange returns the
-- ability's level-specific BASE cast range; NPC.GetCastRangeBonus returns
-- the unit-wide cast range bonus (Aether Lens +250, talents, etc.). The
-- brain had hardcoded constants (CAST_R=3000, GRENADE_R=600, SHRAP_R=1800)
-- that ignored bonuses — Sniper with Aether Lens has effective R range
-- 3250 but the brain refused R commits beyond 3000u.
function effective_cast_range(npc, ability_handle)
    if not npc or not ability_handle then return 0 end
    local base  = Ability.GetCastRange(ability_handle) or 0
    local bonus = NPC.GetCastRangeBonus(npc) or 0
    return base + bonus
end

-- v6.15.170 (KV-hardcode migration A8): live R / grenade cast ranges. The
-- module constants CAST_R=3000 / GRENADE_R=600 were hardcoded KV mirrors
-- (sniper_assassinate cast range / sniper_concussive_grenade cast range)
-- that IGNORED cast-range bonuses — a Sniper with Aether Lens (+250) or a
-- cast-range talent has 3250 R / 850 grenade reach, but the range gates
-- still using these raw constants refused valid casts. These helpers derive
-- the live effective range; the constant is the no-handle fallback (the KV
-- base). build_layer1_ctx already migrated the combo paths to
-- effective_cast_range — this finishes the job for the candidate-scan and
-- save-range gates.
state.r_cast_range = function()
    local me = state.self_npc
    local v  = me and effective_cast_range(me, ability(A.R))
    return (v and v > 0) and v or CAST_R
end
state.grenade_cast_range = function()
    local me = state.self_npc
    local v  = me and effective_cast_range(me, ability(A.D))
    return (v and v > 0) and v or GRENADE_R
end
-- v6.15.197 (audit B9): Q effective cast range. Mirrors r_cast_range /
-- grenade_cast_range above. Replaces two duplicated inline fallbacks
-- (the legacy `cast_q = 1800` setup at the top of tf_q_pos, and the
-- ctx.cast_q-or-1800 ternary in the teamfight ap_ok path). 1800u
-- matches sniper_shrapnel KV `AbilityCastRange` base; live reads add
-- cast-range bonuses (Aether Lens / talent).
state.q_cast_range = function()
    local me = state.self_npc
    local v  = me and effective_cast_range(me, ability(A.Q))
    return (v and v > 0) and v or 1800
end
-- v6.15.199 (audit C6): per-frame cache of OUR allies (TEAM_FRIEND
-- from me-POV). The ScoreUltTarget far-shot has-ally-near check used
-- to do `Entity.GetHeroesInRadius(target, 800, TEAM_ENEMY)` per
-- candidate inside `recompute_candidates` (10 Hz × N candidates that
-- hit the far-shot path → up to ~50 redundant ally scans/sec). One
-- me-POV scan per frame replaces all of them; the per-candidate check
-- becomes an O(allies) distance filter against the cached list.
-- Scan radius = r_cast_range() + 800 so any ally that could pass the
-- "within 800 of a candidate at edge of R range" check is captured.
state.cached_allies_f = state.cached_allies_f or -1
state.cached_allies   = state.cached_allies   or {}
state.get_cached_allies = function(me)
    local cur_f = f_idx()
    if state.cached_allies_f == cur_f then return state.cached_allies end
    local radius = (state.r_cast_range() or 3000) + 800
    local list   = me and Entity.GetHeroesInRadius(me, radius,
        Enum.TeamType.TEAM_FRIEND) or {}
    state.cached_allies   = list
    state.cached_allies_f = cur_f
    return list
end
-- v6.15.204 (audit C9): is an enemy's in-progress Teleport still
-- INTERRUPTIBLE by Sniper's R? ScoreUltTarget's +50 TP-interrupt bonus
-- (stacked on the +200 channel bonus → +250, the highest score in the
-- system) should only apply when R can actually land before the TP
-- channel completes. R's cast point is r_cast_point() — ~2.0s base,
-- ~0.5s with Scepter; a base TP is a 3.0s channel. If the modifier
-- has less than r_cast_point() + 0.3s margin left, R cannot finish in
-- time and the +50 is awarding a chase the brain can't cash in.
-- Returns true (award the bonus) when the timer shows enough margin,
-- OR when the timer can't be read at all (default to the prior
-- always-on behaviour rather than silently dropping the bonus on a
-- missing-API path).
state.tp_interruptible = function(target)
    if not (target and NPC.GetModifier and Modifier.GetDieTime) then
        return true
    end
    local mod = NPC.GetModifier(target, "modifier_teleporting")
    if not mod then return true end
    local die = Modifier.GetDieTime(mod)
    if not die then return true end
    local remaining = die - GlobalVars.GetCurTime()
    return remaining > (r_cast_point() + 0.3)
end

-- v6.15.18: total spell amp. NPC.GetBaseSpellAmp returns the BASE amp from
-- the hero's intelligence (per Dota's stat conversion); item amp lives in
-- NPC.GetModifierProperty(MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE) and
-- the unique-amp slot (Kaya/Yasha-Kaya/Octarine) goes in
-- MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE_UNIQUE. Combining additively
-- approximates Dota's actual multiplicative-with-unique stacking close
-- enough for kill-budget math. assassinate_damage uses this so R damage
-- estimates include Octarine etc.
function effective_spell_amp_pct(npc)
    if not npc then return 0 end
    local base = (NPC.GetBaseSpellAmp and NPC.GetBaseSpellAmp(npc)) or 0
    local item_amp, unique_amp = 0, 0
    if NPC.GetModifierProperty and Enum.ModifierFunction then
        item_amp = NPC.GetModifierProperty(npc,
            Enum.ModifierFunction.MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE) or 0
        unique_amp = NPC.GetModifierProperty(npc,
            Enum.ModifierFunction.MODIFIER_PROPERTY_SPELL_AMPLIFY_PERCENTAGE_UNIQUE) or 0
    end
    return base + item_amp + unique_amp
end

-- Sniper-side adapter for the module's pure-math tether predicate. Turns a
-- caster entity into a sniper→caster distance, then defers to TD.WillTetherBreak.
displacement_will_break_tether = function(save_kind_key, threat_mod, threat_caster)
    if not threat_caster or not Entity.IsEntity(threat_caster) then return true end
    return TD.WillTetherBreak(save_kind_key, threat_mod, dist_to(threat_caster))
end

-- Hero-specific (but generalizable): Blink escape destination 1200u opposite
-- the threat. Uses the same threat-priority SafePushDestination check so a
-- valid blink point in a multi-enemy scenario considers only the immediate
-- threat. Returns nil if no threat direction or destination unsafe.
local function blink_escape_position(threat_caster_hint)
    local me = state.self_npc
    if not me then return nil end
    -- v6.15.238: NPCLib.origin guards the stale-handle throw; the nil-check
    -- covers a mid-respawn self.
    local me_pos = NPCLib.origin(me)
    if not me_pos then return nil end

    local toward_threat
    if threat_caster_hint and Entity.IsEntity(threat_caster_hint)
       and Target.IsAlive(threat_caster_hint) then
        local cp = NPCLib.origin(threat_caster_hint)
        if cp then
            local diff = cp - me_pos
            if diff:Length2DSqr() > 1 then toward_threat = diff:Normalized() end
        end
    end
    if not toward_threat then
        local enemies = NPCs.InRadius(me_pos, 1500, Entity.GetTeamNum(me),
            Enum.TeamType.TEAM_ENEMY, true, true)
        if enemies and #enemies > 0 then
            local centroid = VectorCenter(enemies)
            if centroid then
                local diff = centroid - me_pos
                if diff:Length2DSqr() > 1 then toward_threat = diff:Normalized() end
            end
        end
    end
    if not toward_threat then return nil end

    -- Blink range is 1200u (with manabar slack — most patches allow exact
    -- 1200). Aim a bit shorter to ensure success even if the engine clamps.
    -- v6.15.240 (clue C4) added the 5-angle danger-aware pick here;
    -- v6.15.244 lifted it into state.pick_escape_dir so grenade_self and
    -- pike_self share the same logic. 0deg (straight away) is always a
    -- candidate, so this never does worse than the old single-point
    -- behaviour.
    local _, dest = state.pick_escape_dir(me_pos, toward_threat, 1180, threat_caster_hint)
    return dest
end

-- Hero-specific: optimal grenade-self cast point for `self_push` escape.
--
-- Concussive Grenade pushes affected units RADIALLY AWAY FROM the cast point.
-- For Sniper with self_push=1, casting AT his own feet leaves the push
-- direction undefined (zero vector) — the engine fell back to facing-or-
-- random in observed games, sometimes landing Sniper INTO the enemy.
--
-- Fix: offset the cast point 75u TOWARD the threat (still inside the 375u
-- grenade radius so Sniper is affected by self_push). The resulting push
-- direction is (sniper - cast_point) → -toward_threat → AWAY from threat.
--
-- Returns the cast point Vector, or nil if no usable threat direction or the
-- predicted landing position fails SafePushDestination (cliff, tower-aggro,
-- moving Sniper closer to threat centroid).
local function grenade_self_cast_point(threat_caster_hint)
    local me = state.self_npc
    if not me then return nil end
    -- v6.15.238: NPCLib.origin guards the stale-handle throw; the nil-check
    -- covers a mid-respawn self.
    local me_pos = NPCLib.origin(me)
    if not me_pos then return nil end
    local push_distance = SAVE_PUSH_DISTANCE.grenade_self or 475

    -- Direction TOWARD threat. Prefer the explicit caster hint, else the
    -- centroid of nearby enemies, else Sniper's current facing as last resort.
    local toward_threat
    if threat_caster_hint and Entity.IsEntity(threat_caster_hint)
       and Target.IsAlive(threat_caster_hint) then
        local cp = NPCLib.origin(threat_caster_hint)
        if cp then
            local diff = cp - me_pos
            if diff:Length2DSqr() > 1 then toward_threat = diff:Normalized() end
        end
    end

    if not toward_threat then
        local enemies = NPCs.InRadius(me_pos, 1500, Entity.GetTeamNum(me),
            Enum.TeamType.TEAM_ENEMY, true, true)
        if enemies and #enemies > 0 then
            local centroid = VectorCenter(enemies)
            if centroid then
                local diff = centroid - me_pos
                if diff:Length2DSqr() > 1 then toward_threat = diff:Normalized() end
            end
        end
    end

    if not toward_threat then
        -- No directional info — refuse to fire grenade-self. Falling back
        -- to a cast-at-self would risk pushing Sniper INTO the enemy.
        tlog(3, "grenade_self_skip_no_direction", {})
        return nil
    end

    -- v6.15.44 (user-reported PA bug): cast_offset must keep the threat
    -- on the FAR side of the cast point. Fixed 75u placed cast BEYOND
    -- the threat when the threat was closer than 75u (PA at modifier-
    -- create time is mid-blink, often <75u away). In that case the
    -- engine's radial push from cast point hits BOTH Sniper and threat
    -- in the SAME -toward_threat direction — exactly the v6.15.43 demo
    -- complaint "grenade lands behind her, throwing both of us in the
    -- same direction". Fix: clamp cast_offset so it's always between
    -- Sniper (0u) and threat (dist - 25u of margin). The 25u floor keeps
    -- cast_point clear of Sniper himself (avoiding undefined radial
    -- direction); the upper clamp at 75u preserves the long-range
    -- behavior (Pudge dismember at 200u, Bane grip at 875u tether).
    local cast_offset = 75
    if threat_caster_hint and Entity.IsEntity(threat_caster_hint)
       and Target.IsAlive(threat_caster_hint) then
        local dist = dist_to(threat_caster_hint) or 75
        cast_offset = math.max(25, math.min(75, dist - 25))
    end

    -- Facing-angle gate (background, v6.15.47): the cast point is BETWEEN
    -- Sniper and the threat; if Sniper is currently facing AWAY (kiting,
    -- attacking another target), the engine queues the grenade order but
    -- Sniper has to TURN to face the cast point before the cast animation
    -- can play. At Sniper's 0.7 turn rate, a 180deg turn takes ~0.45s --
    -- longer than Pudge Dismember's 0.3s cast point window, so the grenade
    -- lands AFTER Sniper is already stunned. 120deg threshold ~= 0.3s of
    -- turn at the 0.6 rate; within that window the grenade lands inside
    -- the channel's cast point and breaks it. Threshold tuned against
    -- Pudge Dismember; longer-cast channels (Bane grip 0.6s) tolerate more
    -- turn but are also fine falling to Pike when facing way off.
    --
    -- v6.15.247: the gate is now baked into the danger-aware pick instead
    -- of running AFTER the helper. The v6.15.246 fresh-log test against
    -- Disruptor Kinetic Field showed Sniper back-turned at 142deg; the
    -- 0deg-baseline cast_point fails the 120deg gate, but the +/-90deg
    -- perpendicular candidates (v6.15.245) have cast_points roughly
    -- perpendicular to Sniper's facing -- within the 120deg budget. With
    -- the post-pick gate, the helper happily picked 0deg (lowest danger
    -- in a 1-enemy scenario), the gate then refused, and the chain ran
    -- out with no save fired even though a usable rotated angle existed.
    -- The fix: pass a facing predicate INTO the helper. It now only
    -- considers candidates whose cast_point is already within the 120deg
    -- turn budget, then picks the lowest-danger of THOSE. So in the
    -- back-turned kinetic-field case the helper picks +/-90deg (the only
    -- facing-reachable angles) and the grenade fires.
    local MAX_TURN_FOR_GRENADE_SELF = 120
    local function facing_ok(esc_dir, _landing)
        local cand_cast = me_pos - esc_dir * cast_offset
        local angle = math.deg(math.abs(NPC.FindRotationAngle(me, cand_cast)))
        return angle <= MAX_TURN_FOR_GRENADE_SELF
    end

    -- v6.15.244 (clue C4 finalisation, refined v6.15.245/.247):
    -- danger-aware landing pick, now also facing-aware. Try 7 angles off
    -- straight-away (0, +/-35, +/-65, +/-90); keep the lowest-danger
    -- candidate that passes both SafePushDestination AND the facing gate
    -- above. 0deg ties go to the baseline via strict less-than. If every
    -- candidate fails one of the gates, the helper returns nil and the
    -- chain falls through to the next save.
    local escape_dir, landing = state.pick_escape_dir(me_pos, toward_threat, push_distance, threat_caster_hint, facing_ok)
    if not escape_dir then
        tlog(3, "grenade_self_skip_no_safe_dir", { push = push_distance })
        return nil
    end
    -- cast_point is OPPOSITE the chosen escape direction (offset behind
    -- Sniper). The grenade's radial push at Sniper's feet then points
    -- along escape_dir, so Sniper lands at me_pos + escape_dir * 475.
    -- Equivalent to the historical me_pos + toward_threat * cast_offset
    -- whenever the helper picks 0deg. Facing already validated by
    -- facing_ok inside the helper -- no post-pick gate.
    local cast_point = me_pos - escape_dir * cast_offset

    -- Landing already validated by state.pick_escape_dir above; logged
    -- here for diagnostic visibility (land_x / land_y reveal which of the
    -- 5 candidates won when teamfight positioning matters).
    tlog(3, "grenade_self_cast_plan", {
        offset = cast_offset, push = push_distance,
        land_x = string.format("%.0f", landing.x or 0),
        land_y = string.format("%.0f", landing.y or 0),
    })
    return cast_point
end

-- Gate 3: baseline-dedup against Humanizer.GetOrderQueue(). Returns true iff
-- the humanizer queue already carries an EQUIVALENT order. Match keys:
-- orderType + unit + abilityIndex + targetIndex, and — for position casts —
-- the cast POSITION. Queue entries expose `position` (per the UCZone API).
-- v6.15.155: a CAST_POSITION order has targetIndex 0, so `match_target` was
-- always true — two Shrapnel zones aimed at DIFFERENT spots looked identical
-- and the second was wrongly deduped. That was the "Team Fight Q never
-- spreads" bug: tf_q's spare charges were swallowed because Q1 was still in
-- the humanizer queue and the position was ignored. Now, when the caller
-- passes a position and the queued entry has one, the two must be within
-- 250u to count as the same order. Same-intent re-dispatches land within
-- ~250u (target-prediction jitter); a deliberate spread is 400u+ apart
-- (tf_q_pos / ap_ok never place zones closer than STARTER_Q_COVER_R 400u).
local function queue_has_baseline(order_type, ability_h, target_h, unit_h, position)
    local q = Humanizer.GetOrderQueue()
    if not q then return false end
    local ab_idx = ability_h and Entity.GetIndex(ability_h) or 0
    local tg_idx = target_h  and Entity.GetIndex(target_h)  or 0
    local un_idx = unit_h    and Entity.GetIndex(unit_h)    or 0
    for i = 1, #q do
        local e = q[i]
        if e.orderType == order_type then
            local match_unit    = un_idx == 0 or (e.unit and Entity.GetIndex(e.unit) == un_idx)
            local match_ability = ab_idx == 0 or e.abilityIndex == ab_idx
            local match_target  = tg_idx == 0 or e.targetIndex  == tg_idx
            local match_pos     = true
            if position and e.position then
                local dx = (e.position.x or 0) - (position.x or 0)
                local dy = (e.position.y or 0) - (position.y or 0)
                if (dx * dx + dy * dy) > (250 * 250) then match_pos = false end
            end
            if match_unit and match_ability and match_target and match_pos then
                return true
            end
        end
    end
    return false
end

-- v6.1: detect any save item pending on a specific target. Used to avoid
-- firing grenade when baseline (or anything else) already has a save item
-- queued for the same enemy. Different from queue_has_baseline because we
-- don't match a specific ability — any save item on this target counts.
--
-- Save items considered: Pike, Force, Eul, Manta, Satanic, Glimmer, Disperser,
-- Diffusal, Cyclone, Wind Waker, Solar Crest, Lotus, Blade Mail.
local SAVE_ITEMS_TO_CHECK = {
    "item_hurricane_pike", "item_force_staff", "item_cyclone", "item_wind_waker",
    "item_manta", "item_satanic", "item_glimmer_cape", "item_disperser",
    "item_diffusal_blade", "item_solar_crest", "item_lotus_orb", "item_blade_mail",
}

local function save_item_pending_on_target(target)
    if not target or not Entity.IsEntity(target) then return false, nil end
    local me = state.self_npc
    if not me then return false, nil end
    local q = Humanizer.GetOrderQueue()
    if not q then return false, nil end
    local tg_idx = Entity.GetIndex(target)
    local me_idx = Entity.GetIndex(me)
    -- Resolve item handles to indices once.
    local item_indices = {}
    for _, name in ipairs(SAVE_ITEMS_TO_CHECK) do
        local it = NPC.GetItem(me, name, true)
        if it then item_indices[Entity.GetIndex(it)] = name end
    end
    for i = 1, #q do
        local e = q[i]
        if e.unit and Entity.GetIndex(e.unit) == me_idx
           and e.targetIndex == tg_idx
           and item_indices[e.abilityIndex]
        then
            return true, item_indices[e.abilityIndex]
        end
    end
    return false, nil
end

-- v6.8: Read a hint about what the framework's baseline Target Selection
-- is currently aiming at. There is NO direct API for this; the best signals
-- are (a) the order queue when baseline has just issued an attack-target
-- order, and (b) the cursor proxy. Returns (target, source) where source is
-- "queue" | "cursor" | "none".
--
-- Use as a HINT, not an authority. The brain's own ScoreUltTarget guards
-- (fog age, Linkens, Lotus, invuln-at-impact) take precedence. The hint is
-- folded as a small +score bonus when present AND brain doesn't veto, so
-- baseline's user-facing pick (Locked/Cursor) gets respected when it's safe.
local function read_baseline_target_hint()
    local me = state.self_npc
    if not me then return nil, "none" end
    local me_idx = Entity.GetIndex(me)
    local me_team = Entity.GetTeamNum(me)

    -- (0) v6.15.179: the player's most recent MANUAL attack target, captured
    -- in OnPrepareUnitOrders. The Humanizer order queue (path 1) holds the
    -- BRAIN's orders, not the player's manual right-clicks, and the cursor
    -- proxy (path 2) drifts the moment the player moves the mouse — so
    -- neither tracked a mid-fight target switch (user: "Q sticks to the
    -- first focused target"). The captured attack order is the authoritative
    -- read of who the player is focusing.
    local pat = state.player_attack_target
    if pat and Entity.IsEntity(pat) and Target.IsAlive(pat)
       and state.player_attack_target_t
       and (now() - state.player_attack_target_t) < 8.0
       and Entity.GetTeamNum(pat) ~= me_team
    then
        return pat, "player_order"
    end

    -- (1) Order queue: did baseline issue an attack on a hero recently?
    local q = Humanizer.GetOrderQueue()
    if q and #q > 0 then
        for i = 1, #q do
            local e = q[i]
            if e.orderType == UO.DOTA_UNIT_ORDER_ATTACK_TARGET
               and e.unit and Entity.GetIndex(e.unit) == me_idx
               and e.targetIndex and e.targetIndex ~= 0
            then
                local t = Entity.Get(e.targetIndex)  -- v6.14.1 C2: Entity.GetByIndex doesn't exist
                if t and NPC.IsHero(t) and Entity.GetTeamNum(t) ~= me_team then
                    return t, "queue"
                end
            end
        end
    end

    -- (2) Cursor proxy: nearest enemy hero to the user's cursor.
    local t = Input.GetNearestHeroToCursor(me_team, Enum.TeamType.TEAM_ENEMY)
    if t and Humanizer.IsSafeTarget(t) then return t, "cursor" end

    return nil, "none"
end

-- Keen Scope bonus damage at given distance (additive to attack damage; we
-- fold this only as a small correction to ult kill-confirm).
local function keen_scope_bonus(distance)
    if not distance or distance < 100 then return 0 end
    return math.floor(distance / 100) * 1.5
end

-- v6.15.1 D1 (corrected): no facets in 7.41C — Sniper power scaling comes
-- from Shard, Scepter, and Talents only.
-- v6.15.2 C1 (corrected magnitudes + API): the talent NAMES exist as
-- ability slots (npc_heroes.json Sniper.Ability11/15) but their VALUES live
-- inside the parent ability's AbilityValues. Calling
-- Ability.GetLevelSpecialValueFor on the talent handle itself returns 0.
-- Cleanest: gate on `Ability.GetLevel(talent_handle) > 0` ("is the talent
-- leveled?") and hardcode the verified 7.41C KV values.
--
-- Verified 7.41C values (npc_abilities.json):
--   special_bonus_unique_sniper_headshot_damage = "30" (flat +30 per attack)
--   special_bonus_unique_sniper_shrapnel_damage = "+30%" (multiplicative)
--   Other talents: atk_range / R cooldown / spell-amp fold into base APIs.
-- v6.15.113: has_shard / has_scepter extracted to lib/npc.lua. Sniper
-- callers updated to NPCLib.has_shard(state.self_npc) etc. via replace_all.
-- Frees 2 local slots (net 1 after NPCLib import added in v6.15.113).

local function _talent_leveled(name)
    local me = state.self_npc
    if not me or not NPC.GetAbility then return false end
    local a = NPC.GetAbility(me, name)
    if not a then return false end
    return (Ability.GetLevel(a) or 0) > 0
end
local function talent_headshot_bonus()
    return _talent_leveled("special_bonus_unique_sniper_headshot_damage") and 30 or 0
end
-- v6.15.88 (user directive: real damage including items + talents): Tier 4
-- (level 25) RIGHT talent — "+150 Assassinate Damage" per LIQUIPEDIA_REF.md.
-- v6.15.169 (KV-hardcode migration #3): the talent ability NAME had ROTTED.
-- The brain checked `special_bonus_unique_sniper_5`, but a KV cross-check
-- shows `_5` is the +50 Take Aim range talent (sniper_take_aim
-- `passive_attack_range_bonus` carries `special_bonus_unique_sniper_5: 50`)
-- and the +150 Assassinate-damage talent is `_1` (sniper_assassinate
-- `damage` carries `special_bonus_unique_sniper_1: 150`). The brain was
-- detecting the WRONG talent — corrected to `_1`. The +150 magnitude stays
-- hardcoded: GetLevelSpecialValueFor on a talent handle returns 0, and
-- reading it off the parent ability is unverified live (left as future
-- work). Returns 0 gracefully if the talent is not leveled / not present.
local function talent_assassinate_damage_bonus()
    return _talent_leveled("special_bonus_unique_sniper_1") and 150 or 0
end
-- v6.15.2 C1: shrap talent is +30% MULTIPLICATIVE, not flat. Returns a
-- multiplier (1.0 = no talent, 1.30 = talent taken).
local function talent_shrap_multiplier()
    return _talent_leveled("special_bonus_unique_sniper_shrapnel_damage") and 1.30 or 1.0
end

-- v6.15 D2: game-time-based aggression scaling. Early lane (<6 min, level 1-7)
-- is conservative; mid game (6-25 min) baseline; late game (25+ min) loose.
-- Returns a multiplicative adjustment that wraps commit_floor() — late game
-- subtracts up to 30 from the slider value, early adds 20.
local function game_time_offset()
    if not GameRules or not GameRules.GetGameTime then return 0 end
    local t = GameRules.GetGameTime() or 0  -- seconds since horn (negative pre-horn)
    -- v6.15.2 M4: pre-game (negative t) returns 0 — brain shouldn't fire
    -- pre-horn anyway, and the +20 tighten was misleading in demo/sandbox
    -- runs.
    if t <= 0   then return   0 end
    if t < 360  then return  20 end   -- < 6 min: tighter
    if t < 1500 then return   0 end   -- 6-25 min: baseline
    if t < 2400 then return -15 end   -- 25-40 min: looser
    return -30                         -- 40+ min: late
end

-- v6.15 D4: Roshan pit coordinates (7.41C two-pit version). Tightened
-- radius v6.15.2 M3: 1500u was generous to "fight context" but overlapped
-- multiple jungle camps. 700u keeps the bonus to genuine pit fights.
-- Coordinates are best-guess; verify empirically by standing in the pit
-- with the debug panel toggled (me_pos display) and update if off by >300u.
local ROSHAN_PITS = {
    Vector(-2519, 1934, 256),   -- Radiant pit (verify in demo)
    Vector( 4878, -2300, 256),  -- Dire pit    (verify in demo)
}
local ROSHAN_PIT_R_SQR = 700 * 700
-- v6.15.2 low: cache per-tick result so commit_floor + ScoreUltTarget don't
-- both recompute. The Sniper position doesn't change across a single tick.
local _roshan_cache = { t = -1, val = false }
local function in_roshan_context()
    local me = state.self_npc
    if not me then return false end
    local now_t = GlobalVars.GetCurTime()
    if _roshan_cache.t == now_t then return _roshan_cache.val end
    local p = Entity.GetAbsOrigin(me)
    -- v6.15.201 (audit D4): nil-guard. GetAbsOrigin can return nil on a
    -- dormant / mid-respawn self_npc; the per-tick dx/dy arithmetic
    -- below would crash. Cache the false result so a brief dormant
    -- window doesn't re-run this nil check 10x per tick.
    if not p then
        _roshan_cache.t = now_t; _roshan_cache.val = false
        return false
    end
    local hit = false
    for i = 1, #ROSHAN_PITS do
        local r = ROSHAN_PITS[i]
        local dx = p.x - r.x; local dy = p.y - r.y
        if (dx*dx + dy*dy) < ROSHAN_PIT_R_SQR then hit = true; break end
    end
    _roshan_cache.t = now_t; _roshan_cache.val = hit
    return hit
end

-- v6.15 D4: nearest ally tower attack-range bias. If target is inside any
-- ally tower's attack range, Sniper can safely commit longer R casts (the
-- tower will protect the cast point and finish low-HP runners).
-- v6.15.2 M5: simplified regex (single pattern subsumes the prior three).
-- v6.15.2 low: per-target-per-tick cache so commit-time + score-time don't
-- both fire NPCs.InRadius for the same target.
local _tower_cache = {}      -- target_idx → { t, val }
local _tower_cache_last_t = -1
local function target_in_ally_tower_range(target_pos, target_idx)
    local me = state.self_npc
    if not me or not target_pos then return false end
    local now_t = GlobalVars.GetCurTime()
    if _tower_cache_last_t ~= now_t then
        _tower_cache = {}                     -- drop stale entries each tick
        _tower_cache_last_t = now_t
    end
    if target_idx and _tower_cache[target_idx] ~= nil then
        return _tower_cache[target_idx]
    end
    local towers = NPCs.InRadius(target_pos, 800, Entity.GetTeamNum(me),
        Enum.TeamType.TEAM_FRIEND, true, true)
    local hit = false
    if towers then
        for i = 1, #towers do
            local n = towers[i]
            local name = NPC.GetUnitName(n) or ""
            if name:find("^npc_dota_%w+guys_tower") then hit = true; break end
        end
    end
    if target_idx then _tower_cache[target_idx] = hit end
    return hit
end

-- Estimated Assassinate damage at Sniper's current ult level, factoring spell
-- amplification (Octarine, Kaya, Aether Lens). R stays MAGICAL even under
-- Scepter (verified npc_abilities.json: AbilityUnitDamageType=MAGICAL,
-- scepter_crit=0; Scepter adds stun + faster cast + AoE, NOT crit) so amp is
-- the only multiplier in play. v6.13 Offense F#33.
local function assassinate_damage()
    local a = ability(A.R)
    if not a then return 0 end
    local lvl = Ability.GetLevel(a)
    if lvl <= 0 then return 0 end
    -- v6.15.194 (audit #1): Ability.GetDamage(a) reads the static
    -- `AbilityDamage` KV field, which Assassinate does NOT define — its
    -- base damage lives in `AbilityValues.damage = "250 350 450"` (per
    -- LIQUIPEDIA_REF.md and npc_abilities.json). GetDamage was therefore
    -- returning 0 on every cast and the legacy fallback 200+100*lvl fired,
    -- giving 300/400/500 — off by +50 / +50 / +50 vs the real 250/350/450.
    -- The brain's R-kill grade ran ~50 hot at every R level, R-committing
    -- on targets that R alone could NOT kill. Switched to
    -- GetLevelSpecialValueFor("damage") which auto-resolves to the
    -- ability's current level off the handle (same pattern as the
    -- v6.15.167-.173 KV migration). The 200+100*lvl fallback stays only
    -- for the no-handle / pre-learn edge case where GetLevelSpecialValueFor
    -- itself returns 0.
    local base = 0
    if Ability.GetLevelSpecialValueFor then
        base = Ability.GetLevelSpecialValueFor(a, "damage") or 0
    end
    if base <= 0 then base = 200 + 100 * lvl end   -- fallback
    -- v6.15.88: +150 Assassinate damage at level 25 talent (Tier 4 RIGHT).
    local talent_bonus = talent_assassinate_damage_bonus() or 0
    -- v6.15.18: effective_spell_amp_pct includes item amp (Octarine +25,
    -- Kaya family) + base int-derived amp + unique amp. Previous code used
    -- GetBaseSpellAmp only, missing Octarine / Kaya entirely.
    local amp = effective_spell_amp_pct(state.self_npc)
    return (base + talent_bonus) * (1 + amp / 100)
end

local function full_combo_cost()
    -- Q 75 + E 50 + R 175; read at runtime for safety in case patch changes
    local q, e, r = ability(A.Q), ability(A.E), ability(A.R)
    local c = 0
    if q then c = c + Ability.GetManaCost(q) end
    if e then c = c + Ability.GetManaCost(e) end
    if r then c = c + Ability.GetManaCost(r) end
    return c
end

----------------------------------------------------------------------------
-- shared utility 1 — target valuation for Assassinate
----------------------------------------------------------------------------

-- has-channel test for the +200 score bonus (and +50 if it's a TP)
-- v6.15.199 (audit C7): API-first channel detection.
-- NPC.GetChannellingAbility is modifier-name-free and rot-proof, so a
-- channel-cast on an enemy whose modifier name doesn't match the static
-- ENEMY_CHANNEL_MODIFIERS catalog still scores the +200 bonus. The
-- modifier_teleporting check stays at the front because the +50 TP
-- bonus needs the SPECIFIC modifier name (and TP isn't a "channelling
-- ability" handle anyway; it's an item-triggered modifier). The legacy
-- catalog iteration + MODIFIER_STATE_CHANNELED state check stay as
-- final fallbacks. Returns: "modifier_teleporting" (TP, triggers +50),
-- "live_channel" (generic channel via API, +200 only), the catalog
-- modifier name (legacy match), "state_channeled" (state fallback), or
-- nil.
local function target_in_channel(t)
    if NPC.HasModifier(t, "modifier_teleporting") then
        return "modifier_teleporting"
    end
    -- v6.15.276 (Option A): the v6.15.199 generic GetChannellingAbility
    -- catch awarded the +200 channel-interrupt bonus to ANY channel,
    -- including low-value player-releasable ones (KOTL Illuminate releases
    -- on command and finishes before R's ~2s cast lands -- R wasted). Now
    -- the generic path only scores the bonus when the channelling ability
    -- is in the curated WORTHY_CHANNEL_ABILITIES allowlist. An uncatalogued
    -- channel returns nil (no interrupt bonus); a killable channeler still
    -- draws R via the kill bonus. Returns the ability name (not a real
    -- modifier name) -- downstream only special-cases "modifier_teleporting"
    -- for the +50, so the bare +200 path is unaffected.
    if NPC.GetChannellingAbility then
        local cab = NPC.GetChannellingAbility(t)
        if cab then
            local cn = Ability.GetName(cab)
            if cn and WORTHY_CHANNEL_ABILITIES[cn] then
                return cn
            end
            return nil
        end
    end
    -- Legacy fallback (GetChannellingAbility unavailable): match the curated
    -- modifier catalog directly on the unit. The MODIFIER_STATE_CHANNELED
    -- state check (v6.15.199) is dropped as a +200 source -- it was the same
    -- generic over-catch as the live_channel path.
    for mod, _ in pairs(ENEMY_CHANNEL_MODIFIERS) do
        if NPC.HasModifier(t, mod) then return mod end
    end
    return nil
end

-- v6.15.51 (G1 — hero-role weighting): additive score adjustment per hero
-- role. Carries are Sniper's natural prey (high kill impact; killing the
-- enemy 1 ends most fights); tanks dilute brain's R cast (high effective
-- HP, often refused by commit_pred anyway, and Sniper's autos chip them
-- inefficiently). Additive — not multiplicative — so it interacts cleanly
-- with negative penalty scores (fog, Lotus, Linkens). Heroes not listed
-- get 0 (neutral). Conservative magnitudes — must not outrank a real kill
-- window (commit_pred score 100+) and must not block a confirmed snipe
-- on a tank who happens to be killable right now.
local HERO_ROLE_SCORE = {
    -- Carries (+20) — Sniper's natural prey
    npc_dota_hero_antimage          = 20,
    npc_dota_hero_phantom_assassin  = 20,
    npc_dota_hero_spectre           = 20,
    npc_dota_hero_faceless_void     = 20,
    npc_dota_hero_slark             = 20,
    npc_dota_hero_riki              = 20,
    npc_dota_hero_naga_siren        = 20,
    npc_dota_hero_templar_assassin  = 20,
    npc_dota_hero_drow_ranger       = 20,
    npc_dota_hero_sniper            = 20,
    npc_dota_hero_luna              = 20,
    npc_dota_hero_phantom_lancer    = 20,
    npc_dota_hero_juggernaut        = 20,
    npc_dota_hero_life_stealer      = 20,
    npc_dota_hero_ursa              = 20,
    npc_dota_hero_troll_warlord     = 20,
    npc_dota_hero_morphling         = 20,
    npc_dota_hero_medusa            = 20,
    npc_dota_hero_terrorblade       = 20,
    npc_dota_hero_arc_warden        = 20,
    npc_dota_hero_razor             = 20,
    npc_dota_hero_obsidian_destroyer = 20,
    npc_dota_hero_lone_druid        = 20,
    npc_dota_hero_gyrocopter        = 20,
    npc_dota_hero_skeleton_king     = 20,
    npc_dota_hero_bloodseeker       = 20,
    npc_dota_hero_weaver            = 20,
    -- Cores / mid-game threats (+10)
    npc_dota_hero_storm_spirit      = 10,
    npc_dota_hero_queenofpain       = 10,
    npc_dota_hero_nevermore         = 10,
    npc_dota_hero_invoker           = 10,
    npc_dota_hero_puck              = 10,
    npc_dota_hero_magnataur         = 10,
    npc_dota_hero_lina              = 10,
    npc_dota_hero_death_prophet     = 10,
    npc_dota_hero_necrolyte         = 10,
    npc_dota_hero_pugna             = 10,
    npc_dota_hero_tinker            = 10,
    npc_dota_hero_ember_spirit      = 10,
    npc_dota_hero_void_spirit       = 10,
    -- Supports default to 0 (no entry needed — listed below for clarity)
    -- npc_dota_hero_crystal_maiden, lich, witch_doctor, shadow_shaman,
    -- lion, vengefulspirit, disruptor, treant, oracle, dazzle, warlock,
    -- ogre_magi, rubick, skywrath_mage, silencer, bane, wisp, ancient_apparition,
    -- jakiro, hoodwink ...
    -- Tanks / initiators (-20) — high eff_hp, commit_pred refuses, autos waste
    npc_dota_hero_tidehunter        = -20,
    npc_dota_hero_bristleback       = -20,
    npc_dota_hero_centaur           = -20,
    npc_dota_hero_pudge             = -20,
    npc_dota_hero_spirit_breaker    = -20,
    npc_dota_hero_tusk              = -20,
    npc_dota_hero_axe               = -20,
    npc_dota_hero_mars              = -20,
    npc_dota_hero_abyssal_underlord = -20,
    npc_dota_hero_doom_bringer      = -20,
    npc_dota_hero_sand_king         = -20,
    npc_dota_hero_slardar           = -20,
    npc_dota_hero_earth_spirit      = -20,
    npc_dota_hero_primal_beast      = -20,
    npc_dota_hero_marci             = -20,
    npc_dota_hero_snapfire          = -20,
    npc_dota_hero_beastmaster       = -20,
    npc_dota_hero_brewmaster        = -20,
    npc_dota_hero_dawnbreaker       = -20,
    npc_dota_hero_chaos_knight      = -20,
    npc_dota_hero_night_stalker     = -20,
    npc_dota_hero_legion_commander  = -20,
    npc_dota_hero_pangolier         = -20,
    npc_dota_hero_huskar            = -20,
}

---Returns score for casting Assassinate on `target`, or nil to veto.
---@param target userdata
---@return number|nil
local function ScoreUltTarget(target)
    local me = state.self_npc
    if not me or not target then return nil end

    -- Guard 1: illusion / clone / Arc Warden Tempest Double (v6.13: NotClone
    -- replaces NotIllusion+NotMeepoClone — also vetoes tempest_double which
    -- isn't an illusion and isn't a Meepo clone but is still a fake target).
    if not Target.IsValid(target) then return nil end
    -- v6.15.18 / v6.15.200 (C11) / v6.15.203 (D14): use state.r_cast_range
    -- — single source of truth for effective R cast range (base + Aether
    -- Lens / talents). The helper already collapses the no-handle case
    -- to CAST_R, so the inline fallback is no longer needed.
    local cast_r_live = state.r_cast_range()
    if not Target.IsAlive(target) then return nil end
    if not Target.IsEnemyHero(target, me) then return nil end
    if not Target.NotClone(target) then return nil end

    -- Guard 2: magic-immune at R impact = live R cast point + 1.2s buffer
    -- (~3.2s base / ~1.7s under Scepter; r_cast_point is Scepter-aware).
    local commit_ms = r_cast_point() * 1000 + 1200
    if Target.WillBeInvulnIn(target, commit_ms) then return nil end

    -- Guard 3: Linkens-protected (single-target spell pops Linkens, no kill)
    if Target.HasReadyLinkens(target) then return nil end

    -- Guard 4: Lotus reflects 500 magic back at us
    if Target.HasReadyLotus(target) then return nil end

    -- v6.8.4: Hero.GetLastVisibleTime returns nil for heroes with no
    -- fog-tracking history — applies to demo bots (spawn already visible,
    -- never been in fog) AND to freshly-spawned / freshly-revealed enemies
    -- in real matches before they've gone in-and-out of fog. Treating nil
    -- as a veto vetoed every demo-test target (3/3 in the latest demo log)
    -- and would also veto fresh enemies in real games. Treat nil as
    -- "fog_age = 0" (currently visible / no staleness data) — the actual
    -- stale-fog protection is the >3s check below, plus Layer 1 only fires
    -- when combo key is held by the user who's looking at the target.
    local last_t = Hero.GetLastVisibleTime(target)
    local fog_age = last_t and (now() - last_t) or 0
    if fog_age > 3.0 then return nil end

    -- Distance
    local d = dist_to(target)
    if d > cast_r_live then return nil end

    -- Score
    local score = 0
    if Target.IsKillable(target) then
        local eff_hp = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL)
        -- v6.15.195 (audit A1): Keen Scope is PHYSICAL bonus damage and is
        -- already included inside `rc_attack_damage_with_procs`,
        -- which feeds `r_physical`. Adding `keen_scope_bonus(d)` to the
        -- MAGICAL `assassinate_damage()` here was the double-count flagged
        -- by the v6.15.91 TODO. Removed.
        local nominal = assassinate_damage()
        if nominal >= eff_hp then score = score + 100 end
    end

    local ch = target_in_channel(target)
    if ch then
        score = score + 200
        -- v6.15.204 (audit C9): the +50 TP-interrupt bonus only applies
        -- when R can still land before the TP completes (see
        -- state.tp_interruptible). A TP that finishes before R's cast
        -- point elapses is not worth the highest score in the system.
        if ch == "modifier_teleporting" and state.tp_interruptible(target) then
            score = score + 50
        end
    end

    if Target.HasAegis(target) then score = score - 75 end
    -- v6.15.277: Oracle False Promise and Dazzle Shallow Grave defeat R
    -- commits during their windows. Shallow Grave hard-floors the
    -- target's HP at 1 for 4-5.5s (undispellable, no Sniper-kit way
    -- through); False Promise delays/negates damage and doubles healing
    -- for 7-10s (undispellable, Oracle's heal often saves). Both make R
    -- wasteful for "kill now" -- the cooldown is gone for a kill that
    -- does not materialize. -200 (Option 2) is harsher than Aegis (-75)
    -- because Aegis lets R kill the target temporarily (then respawn);
    -- these two prevent the kill outright. Force key still bypasses
    -- score, so the user can force R if they really want. Modifier names
    -- verified pending live log observation (modseen catalog convention).
    if NPC.HasModifier(target, "modifier_dazzle_shallow_grave") then
        score = score - 200
    end
    if NPC.HasModifier(target, "modifier_oracle_false_promise") then
        score = score - 200
    end
    -- v6.13 Targeting F#7: Wraith King with Reincarnation ready survives R.
    -- Treat like Aegis (-75) rather than full veto — sometimes R to burn the
    -- reincarnation CD is the right call (e.g. setup-kill where ally cleanup
    -- closes the second life).
    -- v6.15.198 (audit round 2, C1): the
    -- `modifier_skeleton_king_reincarnation_active` modifier name was
    -- never observed in any actual modseen log across 3 bot matches;
    -- only `_scepter` (the persistent Scepter passive) was seen. The
    -- HasModifier branch was dead code that misled the HUD into
    -- promising `reinc_active-75` strings that never printed. Dropped
    -- the dead branch — the ability-readiness check below is the only
    -- reliable signal. Same fix family as v6.15.196 A4-r (which used
    -- the same handle pattern, inverted, for the post-fire window).
    if NPC.GetUnitName(target) == "npc_dota_hero_skeleton_king" then
        local reincarnate = NPC.GetAbility(target, "skeleton_king_reincarnation")
        if reincarnate and Ability.GetLevel(reincarnate) > 0
           and Ability.IsReady(reincarnate) then
            score = score - 75
        end
    end
    -- v6.15.50 (G5): graduated fog penalty. Previous flat -30/sec from
    -- 0.3s onward dropped flicker-fogged targets (tree LoS, smoke gust)
    -- below the score floor mid-fight, causing brain churn to other
    -- candidates and breaking engaged_target stickiness. Now:
    --   0.3s..1.0s fog → -3/sec (gentle, accommodates brief flicker)
    --   1.0s..3.0s fog → -30/sec on the remainder (real hiding)
    --   >3.0s → full veto (the fog-age veto above, unchanged).
    if fog_age > 1.0 then
        score = score - math.floor(3 + (fog_age - 1.0) * 30)
    elseif fog_age > 0.3 then
        score = score - math.floor(fog_age * 3)
    end

    -- v6.12 Tier 3 #9: windowed escape-item detection. Sniper R has 2.0s
    -- cast point (0.5s Scepter) — a target with a "ready" or "soon" escape
    -- item will pop dispel/immunity DURING our cast and waste the R. The
    -- old binary HasReadyEscapeItem -15 penalty was too lenient; pro brain
    -- treats this as near-veto.
    --
    -- "active" already caught by HasReadyLotus / HasReadyLinkens / invuln
    -- checks above. "long" / "none" = safe (no penalty).
    local esc_window = Target.EscapeItemWindowState(target,
        NPC.HasScepter(me) and 0.9 or 2.4)
    if esc_window == "ready" then
        score = score - 50   -- near-veto; will pop dispel as R hits
    elseif esc_window == "soon" then
        score = score - 25   -- will pop during cast
    end

    -- v6.9: pro-play R usage. Assassinate has a 2.0s cast point during which
    -- Sniper stands still — during a fight this is a DPS LOSS vs continuing
    -- to right-click. R is the right tool for finishing runners, cancelling
    -- TPs, hitting far-away targets fighting allies, or pre-empting kills.
    -- Mid-fight on a target in our attack range, RC almost always wins.
    -- v6.15.17: include item / talent / buff bonuses — NPC.GetAttackRange
    -- returns BASE ONLY per LuaCATS, bonuses live in GetAttackRangeBonus.
    local atk_range = effective_attack_range(me)
    local target_in_rc_range = d <= atk_range
    local target_fleeing = Target.IsKitingUs(target, me)
    local target_far     = d > atk_range * 1.5
    if target_in_rc_range and not target_fleeing then
        -- "I could just right-click them" — heavy penalty so non-RC-range
        -- targets win the candidate list when one exists.
        -- v6.10 G4: Scepter cuts R cast 2.0s → 0.5s. With Scepter the
        -- DPS-loss from R cast is minimal, so taper the penalty.
        -- v6.14 D1: also taper by Take Aim level — at E lvl 4 the AS+slow
        -- inside the cone makes RC follow-up much more reliable, so the
        -- DPS-loss from R cast is partially recovered. Lvl 4 → -10 of the
        -- penalty; lvl 1 → -0.
        local e_ability = ability(A.E)
        local e_lvl = e_ability and Ability.GetLevel(e_ability) or 0
        local e_taper = math.max(0, e_lvl - 1) * 3   -- 0/3/6/9
        if NPC.HasScepter(me) then
            score = score - math.max(0, 10 - e_taper)
        else
            score = score - math.max(0, 40 - e_taper)
        end
    end
    -- v6.15 D4: target inside an ally tower's attack range → +15. Sniper plays
    -- well from behind tower; commits more safely under tower cover.
    if target_in_ally_tower_range(Entity.GetAbsOrigin(target), Entity.GetIndex(target)) then
        score = score + 15
    end
    -- v6.15 D5: Roshan-pit context — target inside a Rosh pit (everyone is
    -- clustered). +10 score; combo_floor adjustment in commit_floor() handles
    -- the matching commit threshold.
    if in_roshan_context() then
        local p = Entity.GetAbsOrigin(target)
        for i = 1, (p and #ROSHAN_PITS) or 0 do
            local r = ROSHAN_PITS[i]
            local dx = p.x - r.x; local dy = p.y - r.y
            if (dx*dx + dy*dy) < (1500 * 1500) then
                score = score + 10
                break
            end
        end
    end
    -- v6.15.1 D1: facet code removed — 7.41C Sniper has no facets. Talent
    -- bonuses (headshot/shrap damage, atk range, R cd) fold in via talent
    -- helpers + base API reads.
    if target_fleeing then
        -- Finisher on a runner — R catches them.
        score = score + 30
    end
    if target_far then
        -- v6.9.1: far-shot only valuable when we can secure the kill or
        -- assist. (a) R alone kills, (b) ally is near target (they clean up
        -- after R lands), or (c) we can reach for RC follow-up (d <= 1500).
        -- If none, R is just chip — no bonus.
        local kills_with_r = false
        if Target.IsKillable(target) then
            local eff_hp = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL)
            -- v6.15.195 (audit A1): see note at the score-bonus site —
            -- Keen Scope is physical, already in r_physical via
            -- rc_attack_damage_with_procs; removed from r_magical here too.
            local nominal = assassinate_damage()
            kills_with_r = nominal >= eff_hp
        end
        local can_reach = d <= 1500
        local has_ally_near = false
        if not kills_with_r and not can_reach then
            -- v6.15.199 (audit C6): use the per-frame me-POV ally cache
            -- instead of a per-candidate target-POV scan. Each
            -- recompute_candidates tick (10 Hz) used to issue N
            -- redundant Entity.GetHeroesInRadius calls into this branch
            -- (one per "far + not-killable + not-reachable" candidate);
            -- now there's a single cached scan + an O(allies)
            -- distance-to-target filter.
            local allies = state.get_cached_allies(me)
            local me_idx = Entity.GetIndex(me)
            local tp     = Entity.GetAbsOrigin(target)
            if tp and allies then
                local r2 = 800 * 800
                for i = 1, #allies do
                    local a = allies[i]
                    if a and Entity.GetIndex(a) ~= me_idx then
                        local ap = Entity.GetAbsOrigin(a)
                        if ap then
                            local dx, dy = ap.x - tp.x, ap.y - tp.y
                            if (dx * dx + dy * dy) <= r2 then
                                has_ally_near = true; break
                            end
                        end
                    end
                end
            end
        end
        if kills_with_r or can_reach or has_ally_near then
            score = score + 20
        end
    end

    -- v6.8: baseline target-selection hint. v6.13 Targeting F#5: previously
    -- applied unconditionally as +40, which could lift a sub-floor target
    -- (no kill grade, no channel, no fleeing — score 0) above another
    -- candidate sitting just below COMBO_COMMIT_FLOOR (score 80). The hint
    -- shouldn't override brain's better pick; only break near-ties between
    -- candidates that were already in contention.
    --
    -- Constraint: +40 applied only when raw score is already commit-grade
    -- (>= floor - 20). For queue orders we trust the user's direct intent
    -- more than cursor proximity — queue hints get the bonus at a slightly
    -- lower threshold (>= floor - 40).
    local hint, hint_src = read_baseline_target_hint()
    if hint and Entity.GetIndex(hint) == Entity.GetIndex(target) then
        -- v6.14.1 H2: read the commit_floor slider, not the static constant.
        -- Fish-mode (40) and conservative mode (150) both deserve their
        -- proportional hint threshold; the legacy constant locked the hint
        -- behavior at strict-mode levels regardless of slider position.
        local cf = commit_floor()
        local threshold = (hint_src == "queue") and (cf - 40) or (cf - 20)
        if score >= threshold then
            score = score + 40
            tlog(3, "score_baseline_hint", {
                target = uname(target), source = hint_src, bonus = 40,
                raw_score = score - 40,
            })
        else
            tlog(3, "score_baseline_hint_below_threshold", {
                target = uname(target), source = hint_src,
                raw_score = score, threshold = threshold,
            })
        end
    end

    -- v6.15.51 (G1): hero-role adjustment applied AFTER baseline hint so
    -- player cursor's +40 still wins ties. Carries +20, cores +10, tanks
    -- -20, others 0 (HERO_ROLE_SCORE table above). Conservative magnitudes
    -- so a confirmed kill (commit_pred contributes +100 via Target.IsKillable
    -- branch above) outranks the role adjustment — we DON'T refuse
    -- a killable tank just because they're tagged tank.
    local hero_name = NPC.GetUnitName and NPC.GetUnitName(target) or ""
    local role_adj = HERO_ROLE_SCORE[hero_name]
    if role_adj then
        score = score + role_adj
        tlog(3, "score_role_adj", {
            target = uname(target), adj = role_adj, raw_score = score - role_adj,
        })
    end

    -- v6.15.54 (G2): ally focus alignment via Signal.lua. Other hero brains
    -- (when they exist — Pudge / Wisp / Disruptor brains in future) publish
    -- their R / kill-commit target on the "hero_focus_target" channel.
    -- If an ALLY brain published this target within the last 3s, give a
    -- +30 score bonus — Sniper piles on the focused enemy instead of
    -- splitting damage. Filtered by payload.hero ~= "Sniper" so we don't
    -- self-loop on our own broadcasts. Only Sniper today, so this is a
    -- no-op until a second brain registers — but the wiring is in place.
    if Signal and Signal.Last then
        local focus = Signal.Last("hero_focus_target")
        if focus and focus.hero and focus.hero ~= "Sniper"
           and focus.target_idx and focus.t
           and (now() - focus.t) < 3.0
           and focus.target_idx == Entity.GetIndex(target)
        then
            score = score + 30
            tlog(3, "score_ally_focus", {
                target = uname(target), ally = focus.hero,
                age_ms = string.format("%.0f", (now() - focus.t) * 1000),
            })
        end
    end

    return score
end

----------------------------------------------------------------------------
-- shared utility 3 — safe self-push destination
----------------------------------------------------------------------------

---Compute Sniper's post-displacement position given a cast point.
---For Pike-self the direction is Sniper→cast_point with magnitude pike_range.
---For grenade self_push the direction is cast_point→Sniper with magnitude 475.
---Returns nil if the destination fails safety checks (cliff / into-tower /
---closer-to-enemy-centroid). Caller picks the right primitive based on which
---save is being used.
---@param dest_pos userdata  -- Vector
---@return userdata|nil
-- Validate a proposed push destination. Two layers of safety:
--   1. Terrain — destination must be traversable from current position
--   2. Threat positioning — destination must not move Sniper toward the
--      threat. When a specific threat caster is provided, distance from
--      that caster is the primary check (we want to escape THIS threat,
--      even if other enemies happen to be on the other side). When no
--      specific threat is known, fall back to the enemy-centroid check.
SafePushDestination = function(dest_pos, threat_caster_hint)
    if not dest_pos then return nil end
    local me = state.self_npc
    if not me then return nil end
    local me_pos = Entity.GetAbsOrigin(me)
    -- v6.15.201 (audit D7): nil-guard me_pos. GridNav.IsTraversableFromTo
    -- and the DistanceSqr2D calls below all crash on nil.
    if not me_pos then return nil end
    if not GridNav.IsTraversableFromTo(me_pos, dest_pos) then return nil end

    -- Primary check: when escaping a known threat, the only thing that
    -- matters is increasing distance from that threat. Sniper happens to
    -- be in a multi-enemy scrum? Fine — the centroid check would refuse
    -- to fire when pushing away from the primary threat puts Sniper
    -- closer to backliners. That's the wrong choice; the immediate
    -- threat is the one channeling/charging us.
    if threat_caster_hint and Entity.IsEntity(threat_caster_hint)
       and Target.IsAlive(threat_caster_hint) then
        local cp = Entity.GetAbsOrigin(threat_caster_hint)
        -- v6.15.201 (audit D7): nil-guard cp.
        if not cp then return dest_pos end  -- skip threat check; terrain check already passed
        local d_now  = me_pos:DistanceSqr2D(cp)
        local d_dest = dest_pos:DistanceSqr2D(cp)
        if d_dest <= d_now then
            tlog(3, "safe_push_dest_rejects_toward_threat", {
                dist_now = string.format("%.0f", math.sqrt(d_now)),
                dist_dest = string.format("%.0f", math.sqrt(d_dest)),
            })
            return nil
        end
        return dest_pos
    end

    -- Centroid fallback: no specific threat known. v6.15.240 (clue C4): the
    -- crude enemy-centroid check is replaced by danger_at_pos, which weights
    -- each visible enemy by proximity -- it refuses a destination
    -- meaningfully more dangerous than where Sniper stands now (the +12
    -- margin, against a ~30/enemy scale, avoids flapping on a marginal diff).
    if state.danger_at_pos(dest_pos) > state.danger_at_pos(me_pos) + 12 then
        return nil
    end
    return dest_pos
end

-- v6.15.240 (JppsTech clue C4): stateless danger score at a world position
-- -- the proximity-weighted count of visible enemy heroes near `pos`. Used
-- ONLY to rank escape destinations (blink_escape_position, and the
-- SafePushDestination centroid fallback) so a save does not push Sniper
-- out of one threat and into a second. Called on demand at save-fire time,
-- never per-tick; no event store, no veto. Towers are intentionally not
-- counted -- there is no clean enemy-tower-in-radius API and the
-- enemy-hero term alone closes the documented blind spot.
state.danger_at_pos = function(pos)
    if not pos then return 0 end
    local me = state.self_npc
    if not me then return 0 end
    local list = Heroes.InRadius(pos, 1400, Entity.GetTeamNum(me),
                                 Enum.TeamType.TEAM_ENEMY)
    if not list then return 0 end
    local score = 0
    for i = 1, #list do
        local e = list[i]
        if e and Target.IsAlive(e) and Target.NotIllusion(e) then
            local ep = NPCLib.origin(e)
            if ep then
                local d = pos:Distance2D(ep)
                if d < 1400 then
                    local base = (1 - d / 1400) * 30
                    -- v6.15.251: turn-cost factor. Landings that force the
                    -- enemy to TURN far from her current facing have less
                    -- effective chase time (turn rate ~0.8 = ~0.4s per
                    -- 90deg). The chase delay during the turn is "free"
                    -- distance for Sniper. Bias the danger score so picks
                    -- forcing big enemy turns rank as SAFER than picks
                    -- maintaining linear distance but no turn cost. User
                    -- observation: in 1v1 PA at 56u, +/-90deg landing
                    -- (~478u linear, 83deg PA turn) gives MORE effective
                    -- distance than 0deg (531u linear, 0deg turn) because
                    -- of the ~0.4s turn budget PA must spend before
                    -- closing. BIAS = 0.5 caps the reduction at 50% even
                    -- for a 180deg turn -- the linear distance still
                    -- dominates the ranking, but turn-cost wins ties and
                    -- close calls.
                    local turn_factor = 0
                    if NPC.GetForwardVector then
                        local fwd = NPC.GetForwardVector(e)
                        if fwd then
                            local cdx, cdy = pos.x - ep.x, pos.y - ep.y
                            local clen = math.sqrt(cdx*cdx + cdy*cdy)
                            if clen > 1 then
                                local nx, ny = cdx / clen, cdy / clen
                                -- dot in [-1, 1]; 1 = enemy already faces
                                -- the landing (no turn), -1 = directly
                                -- away (180deg turn). turn_factor = 0..1.
                                local dot = fwd.x * nx + fwd.y * ny
                                turn_factor = (1 - dot) * 0.5
                                if turn_factor < 0 then turn_factor = 0
                                elseif turn_factor > 1 then turn_factor = 1 end
                            end
                        end
                    end
                    score = score + base * (1 - turn_factor * 0.5)
                end
            end
        end
    end
    return score
end

-- v6.15.244 (clue C4 finalisation): shared 5-angle danger-aware escape
-- destination picker. blink_escape_position, grenade_self_cast_point, and
-- self_push_reposition all share the same shape: given "Sniper must move
-- away from THIS threat by N units", pick a landing that is also clear
-- of secondary enemies. v6.15.240 fixed only the blink path; the v6.15.242
-- fresh-log test surfaced a teamfight case where pike-on-self pushed
-- Sniper directly into a backliner (the "TF escape position not
-- calculating the best route" report).
--
-- Algorithm: try 7 angles off the straight-away vector (0, -35, 35, -65,
-- 65, -90, 90 degrees), keep the candidate with the lowest danger_at_pos
-- that still passes SafePushDestination for the given threat hint. Ties
-- go to 0deg (the baseline) via strict less-than, so a marginal angle
-- does not win over the straight-away unless meaningfully safer.
-- Returns (escape_dir, landing) where escape_dir is the unit vector FROM
-- Sniper TO the chosen landing; (nil, nil) if every candidate failed
-- terrain or the threat-distance check.
--
-- v6.15.245 (TF refinement): widened from the original 5 angles to 7 to
-- include perpendicular landings (+/-90deg). The user-observation that
-- triggered it: in a real TF where backliners sit on the straight-away
-- side from threat A, the safest landing is often perpendicular to A,
-- not opposite. The threat-distance gate inside SafePushDestination is
-- preserved -- a +/-90deg landing is still meaningfully farther from A
-- (sqrt(d_AB^2 + push^2) > d_AB for any non-zero push), so the gate
-- passes and the danger-ranker has more room to maneuver. The motivating
-- build context: pike is dropped from Sniper's build when no close-gap
-- heroes are around, so grenade-self must be self-sufficient as the sole
-- displacement save. The widening applies to all three callers via the
-- shared helper, keeping grenade and pike behaviour in lock-step.
-- v6.15.247: optional `filter_fn(esc_dir, landing) -> bool` for callers
-- that have additional per-candidate constraints (e.g. grenade_self's
-- 120deg facing gate to the cast_point). The filter runs AFTER
-- SafePushDestination, so it only sees candidates that already pass the
-- threat-distance / terrain gates. Returning false drops the candidate
-- before it competes for lowest danger. Callers that pass nil get the
-- unchanged v6.15.245 behaviour.
-- v6.15.292: optional `facing`, the unit vector Sniper faces now, for a
-- push that goes along his facing (Pike, Force Staff). He has to turn to
-- the chosen direction before the item fires, and a long turn can run out
-- while the framework's own dodger walks him (Bex's field round D: a
-- 102 degree turn never finished in 0.7 s). So among the
-- landings no more than ESCAPE_TURN_TIE danger points worse than the
-- safest, the one he can face soonest wins. Without `facing` the pick is
-- the lowest danger, as before.
state.ESCAPE_TURN_TIE = 3   -- danger points, about one enemy 140 units nearer [GUESS]
state.pick_escape_dir = function(me_pos, toward_threat, push_distance, threat_caster_hint, filter_fn, facing)
    if not me_pos or not toward_threat or not push_distance then return nil, nil end
    local best_dir, best_landing, best_danger
    local found = facing and {} or nil
    for _, deg in ipairs({ 0, -35, 35, -65, 65, -90, 90 }) do
        local rad     = math.rad(deg)
        local c, s    = math.cos(rad), math.sin(rad)
        -- rotate toward_threat by deg, then negate to get the escape unit
        local rx      = toward_threat.x * c - toward_threat.y * s
        local ry      = toward_threat.x * s + toward_threat.y * c
        local esc_dir = Vector(-rx, -ry, 0)
        local landing = me_pos + esc_dir * push_distance
        if SafePushDestination(landing, threat_caster_hint)
           and (not filter_fn or filter_fn(esc_dir, landing)) then
            local dng = state.danger_at_pos(landing)
            if not best_danger or dng < best_danger then
                best_danger, best_dir, best_landing = dng, esc_dir, landing
            end
            if found then found[#found + 1] = { dir = esc_dir, landing = landing, danger = dng } end
        end
    end
    if found and best_danger then
        -- the turn each landing asks for: the angle between the facing and
        -- the push direction, from their dot product
        local best_turn, pick_danger = math.huge, math.huge
        for i = 1, #found do
            local f = found[i]
            if f.danger <= best_danger + state.ESCAPE_TURN_TIE then
                local dot = f.dir.x * facing.x + f.dir.y * facing.y
                local turn = math.acos(math.max(-1, math.min(1, dot)))
                -- the smaller turn wins; an equal turn goes to the safer one
                if turn < best_turn - 1e-6
                   or (turn <= best_turn + 1e-6 and f.danger < pick_danger) then
                    best_turn, pick_danger = turn, f.danger
                    best_dir, best_landing = f.dir, f.landing
                end
            end
        end
    end
    return best_dir, best_landing
end

----------------------------------------------------------------------------
-- target enumeration (called from OnUpdateEx, ~10Hz)
----------------------------------------------------------------------------

local function recompute_candidates()
    local me = state.self_npc
    if not me then return end
    -- v6.15.34 (user directive: 'combos don't work without force commit'):
    -- previous commit_threshold of 0/-10 rejected every target whose
    -- ScoreUltTarget came back negative (in-RC-range penalty, escape window,
    -- fog, etc.). state.candidates ended up empty, layer1_tick exited at
    -- no_top_candidate, no combo/sequence evaluation happened. The score is
    -- still useful for RANKING candidates (top-K by score), but it
    -- shouldn't VETO eligibility — combos have their own commit_pred (kill
    -- check) and sequences have their own triggers. Both should get to see
    -- in-range enemies regardless of their score sign.
    local commit_threshold = -math.huge
    local fog_threshold = 100   -- high-confidence bar for fog-snipe carryover (unchanged)

    local list = Entity.GetHeroesInRadius(me, state.r_cast_range(), Enum.TeamType.TEAM_ENEMY)
    local scored = {}
    local visible_idx = {}

    -- v6.8.3 diagnostic: per-scan stats. v6.15.184 — these counters are
    -- computed but currently consumed by nothing (an old layer1_no_path log
    -- was removed); kept as cheap scaffolding for ad-hoc debugging. The
    -- `if s == nil` branch below is NOT decorative — it nil-guards the
    -- `elseif s >= commit_threshold` comparison.
    local n_in_range = 0
    local n_vetoed = 0          -- ScoreUltTarget returned nil
    local n_below_threshold = 0 -- score < commit_threshold
    local vetoed_names = {}

    if list then
        n_in_range = #list
        for i = 1, #list do
            local t = list[i]
            local s = ScoreUltTarget(t)
            if s == nil then
                n_vetoed = n_vetoed + 1
                if #vetoed_names < 3 then
                    vetoed_names[#vetoed_names + 1] = uname(t)
                end
            elseif s >= commit_threshold then
                scored[#scored + 1] = { target = t, score = s, t = now() }
            else
                n_below_threshold = n_below_threshold + 1
            end
            if s and s >= fog_threshold then
                state.fog_cache[Entity.GetIndex(t)] = { target = t, score = s, t = now() }
            end
            visible_idx[Entity.GetIndex(t)] = true
        end
    end
    -- v6.13: deterministic tiebreak by entity index so two same-score
    -- candidates don't reorder frame-to-frame (Lua table.sort is unstable).
    -- The 2.5s commit window already suppresses the symptom, but stable
    -- ordering makes the +40 baseline-hint logging consistent.
    table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return Entity.GetIndex(a.target) < Entity.GetIndex(b.target)
    end)
    -- v6.14 B2 / v6.14.1 M5: format a score breakdown for the top candidate.
    -- Mirrors every component that ScoreUltTarget adds/subtracts so the HUD
    -- matches the actual score. Previously omitted WK-reincarnation, far-shot,
    -- Take-Aim taper on rc-penalty, baseline-hint — could diverge by 75+40+9.
    if scored[1] then
        local t = scored[1].target
        local parts = {}
        local d_t = dist_to(t)
        if Target.IsKillable(t) then
            local eff_hp = Target.EffectiveHpVs(t, me, DT.DAMAGE_TYPE_MAGICAL)
            -- v6.15.195 (audit A1): see note at score-bonus site — KS is
            -- physical, already in r_physical; removed from r_magical here.
            local nominal = assassinate_damage()
            if nominal >= eff_hp then parts[#parts + 1] = "kill+100" end
        end
        local ch = target_in_channel(t)
        if ch then
            parts[#parts + 1] = "chan+200"
            -- v6.15.204 (audit C9): mirror the tp_interruptible gate.
            if ch == "modifier_teleporting" and state.tp_interruptible(t) then
                parts[#parts + 1] = "tp+50"
            end
        end
        if Target.HasAegis(t) then parts[#parts + 1] = "aegis-75" end
        -- v6.15.277: mirror Shallow Grave / False Promise penalties.
        if NPC.HasModifier(t, "modifier_dazzle_shallow_grave") then
            parts[#parts + 1] = "shallow_grave-200"
        end
        if NPC.HasModifier(t, "modifier_oracle_false_promise") then
            parts[#parts + 1] = "false_promise-200"
        end
        -- v6.14.1 M5: Wraith King reincarnation veto (matches ScoreUltTarget).
        -- v6.15.198 (audit C1): dropped the dead `_active` HasModifier
        -- branch in lockstep with ScoreUltTarget — only `reinc_ready-75`
        -- now appears, mirroring the actual scoring logic.
        if NPC.GetUnitName(t) == "npc_dota_hero_skeleton_king" then
            local reincarnate = NPC.GetAbility(t, "skeleton_king_reincarnation")
            if reincarnate and Ability.GetLevel(reincarnate) > 0
               and Ability.IsReady(reincarnate) then
                parts[#parts + 1] = "reinc_ready-75"
            end
        end
        -- v6.15.199 (audit C5): 4 HUD parts that ScoreUltTarget already
        -- adds but the prior breakdown silently omitted (potentially +/-75
        -- hidden from the user). Now mirrored 1:1 with the scorer.
        -- (a) ally-tower-cover +15 (v6.15 D4).
        if target_in_ally_tower_range(Entity.GetAbsOrigin(t),
                                       Entity.GetIndex(t)) then
            parts[#parts + 1] = "tower+15"
        end
        -- (b) Roshan-pit context +10 (v6.15 D5). Mirrors the gate's
        -- in_roshan_context() guard + 1500u pit-radius check.
        if in_roshan_context() then
            local tp = Entity.GetAbsOrigin(t)
            if tp then
                for i = 1, #ROSHAN_PITS do
                    local r = ROSHAN_PITS[i]
                    local dx, dy = tp.x - r.x, tp.y - r.y
                    if (dx * dx + dy * dy) < (1500 * 1500) then
                        parts[#parts + 1] = "rosh+10"; break
                    end
                end
            end
        end
        local last_t_v = Hero.GetLastVisibleTime(t)
        local fog_age = last_t_v and (now() - last_t_v) or 0
        -- v6.15.200 (audit C10): mirror the v6.15.50 G6 two-segment fog
        -- penalty (the prior linear `-30/s` formula DIVERGED from the
        -- scorer's actual gentle/steep split, showing up to ~14 drift
        -- at fog_age 0.5s). Now matches ScoreUltTarget's gate exactly.
        if fog_age > 1.0 then
            parts[#parts + 1] = "fog-" .. math.floor(3 + (fog_age - 1.0) * 30)
        elseif fog_age > 0.3 then
            parts[#parts + 1] = "fog-" .. math.floor(fog_age * 3)
        end
        local esc = Target.EscapeItemWindowState(t, NPC.HasScepter(me) and 0.9 or 2.4)
        if esc == "ready" then parts[#parts + 1] = "esc-50"
        elseif esc == "soon" then parts[#parts + 1] = "esc-25"
        end
        local atk_range_b = effective_attack_range(me)
        local target_in_rc = d_t <= atk_range_b
        local fleeing = Target.IsKitingUs(t, me)
        if target_in_rc and not fleeing then
            -- v6.14.1 M5: mirror v6.14 D1's Take-Aim level taper.
            local e_ab = ability(A.E)
            local e_lvl = e_ab and Ability.GetLevel(e_ab) or 0
            local e_taper = math.max(0, e_lvl - 1) * 3
            local rc_pen = NPC.HasScepter(me) and math.max(0, 10 - e_taper)
                                              or  math.max(0, 40 - e_taper)
            parts[#parts + 1] = "rc-" .. rc_pen
        end
        if fleeing then parts[#parts + 1] = "flee+30" end
        -- v6.14.1 M5: far-shot conditional +20.
        if d_t > atk_range_b * 1.5 then parts[#parts + 1] = "far?+20" end
        -- v6.14.1 M5: baseline-hint when this target matches AND raw score
        -- meets the (slider-aware) threshold.
        local hint, hint_src = read_baseline_target_hint()
        if hint and Entity.GetIndex(hint) == Entity.GetIndex(t) then
            parts[#parts + 1] = "hint(" .. (hint_src or "?") .. ")+40?"
        end
        -- v6.15.199 (audit C5): role-adjust + ally-focus bonuses. These two
        -- score components were also silently omitted from the breakdown.
        -- (c) HERO_ROLE_SCORE adjust (carries +20, cores +10, tanks -20).
        local hud_role_name = NPC.GetUnitName and NPC.GetUnitName(t) or ""
        local hud_role_adj  = HERO_ROLE_SCORE[hud_role_name]
        if hud_role_adj and hud_role_adj ~= 0 then
            local sign = (hud_role_adj > 0) and "+" or ""
            parts[#parts + 1] = "role" .. sign .. hud_role_adj
        end
        -- (d) ally-brain Signal +30 — Sniper piles on whatever target an
        -- allied brain published as their focus within the last 3s.
        if Signal and Signal.Last then
            local focus = Signal.Last("hero_focus_target")
            if focus and focus.hero and focus.hero ~= "Sniper"
               and focus.target_idx and focus.t
               and (now() - focus.t) < 3.0
               and focus.target_idx == Entity.GetIndex(t)
            then
                parts[#parts + 1] = "ally_focus+30"
            end
        end
        state.last_score_breakdown = (#parts > 0) and table.concat(parts, " ") or "base+0"
    else
        state.last_score_breakdown = nil
    end
    state.candidates = scored
    -- v6.15.50 (G6 — mid-engagement target stickiness): when brain committed
    -- to a target within the last 2s and that target is still valid + still
    -- in our candidate list, promote them to position 1. Prevents mid-cast
    -- target swap when scoring shifts (autoattacks chip a second enemy,
    -- their score rises, brain would otherwise abandon the engaged target).
    -- Cleared elsewhere on target death (cast_outcome_tick) or invuln.
    -- NOTE: applied BEFORE baseline_hint_promoted below — player cursor
    -- intent (mid-fight redirect) overrides brain's prior commit.
    do
        local et = state.engaged_target
        if et and Entity.IsEntity(et) and Target.IsAlive(et)
           and (now() - (state.engaged_target_t or 0)) < 2.0
           and #state.candidates > 1
        then
            local et_idx = Entity.GetIndex(et)
            for i = 2, #state.candidates do
                local e = state.candidates[i]
                if e.target and Entity.GetIndex(e.target) == et_idx
                   and (e.score or -1) >= 0
                then
                    state.candidates[1], state.candidates[i] = e, state.candidates[1]
                    tlog(2, "engaged_target_sticky", {
                        target = uname(et),
                        age_ms = string.format("%.0f", (now() - state.engaged_target_t) * 1000),
                    })
                    break
                end
            end
        end
    end
    -- v6.15.48 (user directive: subsystem-driven targeting): 'use the
    -- subsystem targeting system with a logic system to choose better
    -- target instead of locking on the one closer to the mouse.' Before
    -- this build, baseline hint was a +40 score bonus inside ScoreUltTarget
    -- — a raw-score-stronger candidate could outrank the hint. Now if the
    -- hint target (cursor proxy / order queue) is in the surviving candidate
    -- list AND has a non-negative score (brain didn't VETO it), promote
    -- it to position 1. Brain's scoring still vetoes invalid targets but
    -- defers to baseline's user-intent pick when both agree the target is
    -- viable.
    do
        local hint, hint_src = read_baseline_target_hint()
        if hint and Entity.IsEntity(hint) and #state.candidates > 1 then
            local hint_idx = Entity.GetIndex(hint)
            for i = 2, #state.candidates do
                local e = state.candidates[i]
                if e.target and Entity.GetIndex(e.target) == hint_idx
                   and (e.score or -1) >= 0
                then
                    state.candidates[1], state.candidates[i] = e, state.candidates[1]
                    -- v6.15.49: clear stale score breakdown after promotion.
                    -- state.last_score_breakdown was computed for the OLD
                    -- top candidate (before swap) earlier in this function;
                    -- leaving it would make the HUD show wrong components
                    -- for the now-promoted target. Replace with a marker
                    -- that names the promotion source so the HUD still has
                    -- something meaningful to render.
                    state.last_score_breakdown = "hint(" .. (hint_src or "?")
                        .. ") promoted score=" .. tostring(e.score or 0)
                    tlog(2, "baseline_hint_promoted", {
                        target = uname(hint),
                        source = hint_src or "?",
                        score  = string.format("%d", e.score or 0),
                    })
                    break
                end
            end
        end
    end

    -- Decay fog_cache entries: drop if expired, alive-target gone, or now visible.
    local t_now = now()
    for idx, entry in pairs(state.fog_cache) do
        local stale = (t_now - entry.t) > FOG_CACHE_TTL
        local dead  = not Target.IsAlive(entry.target)
        if stale or dead or visible_idx[idx] then
            state.fog_cache[idx] = nil
        end
    end

    -- Trace: tick summary at verbosity 3 only.
    if #scored > 0 then
        local top = scored[1]
        tlog(3, "candidates", {
            n = #scored, top = uname(top.target), top_score = top.score,
            fog = (function() local c = 0; for _ in pairs(state.fog_cache) do c = c + 1 end; return c end)(),
        })
    end
end

-- Best fog-snipe candidate: highest-score entry whose unit handle is still
-- valid and that's within R cast range from Sniper's current position.
local function top_fog_candidate()
    local me = state.self_npc
    if not me then return nil end
    local best, best_s = nil, -1
    for _, entry in pairs(state.fog_cache) do
        if Target.IsAlive(entry.target) and dist_to(entry.target) <= state.r_cast_range() then
            if entry.score > best_s then best, best_s = entry, entry.score end
        end
    end
    return best
end

----------------------------------------------------------------------------
-- Layer 1 — aggressive overrides (key-activated)
----------------------------------------------------------------------------

-- v6.15.37: snapshot Humanizer.GetOrderQueue() for self-targeted entries.
-- Used at safe_issue dispatch time AND cast_verify check time so we can
-- correlate: did our order make it into the queue, did it linger, did it
-- disappear without firing? Returns (total_count, self_count).
local function queue_snapshot()
    if not Humanizer or not Humanizer.GetOrderQueue then return 0, 0 end
    local q = Humanizer.GetOrderQueue()
    if not q then return 0, 0 end
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return #q, 0 end
    local me_idx = Entity.GetIndex(me)
    local self_n = 0
    for i = 1, #q do
        local e = q[i]
        if e.unit and Entity.GetIndex(e.unit) == me_idx then
            self_n = self_n + 1
        end
    end
    return #q, self_n
end

-- All issue helpers go through this wrapper so Gate 3 baseline-dedup is
-- enforced uniformly (and the brain never duplicates a pending baseline order).
local function safe_issue(spec)
    if queue_has_baseline(spec.order_type, spec.ability, spec.target, spec.unit, spec.position) then
        state.skip_counter = state.skip_counter + 1
        tlog(3, "queue_dedup_skip", {
            intent = spec.intent, order_type = spec.order_type,
            target = spec.target and uname(spec.target) or "-",
        })
        return false
    end
    -- v6.15.29 / v6.15.34: capture pre-issue ability state for cast
    -- verification. Cooldown alone insufficient for charge-based abilities
    -- (Shrapnel) — Q has 3 charges and GetCooldown only bumps once all
    -- depleted. Also track charges to detect Q firing when charges > 0
    -- post-cast.
    local cd_before = 0
    local charges_before = 0
    if spec.ability and Ability.GetCooldown then
        cd_before = Ability.GetCooldown(spec.ability) or 0
    end
    if spec.ability and Ability.GetCurrentCharges then
        local okc, ch = pcall(Ability.GetCurrentCharges, spec.ability)
        if okc and type(ch) == "number" then charges_before = ch end
    end
    -- v6.15.32: capture Sniper's mana too — cast_verify exposed silent
    -- engine-side rejection of R/Q for insufficient mana.
    local mana_at_issue = (state.self_npc and NPC.GetMana) and NPC.GetMana(state.self_npc) or 0
    local mana_cost = spec.ability and Ability.GetManaCost
                      and (Ability.GetManaCost(spec.ability) or 0) or 0
    local ok = Order.Issue(spec)
    if ok then
        tlog(1, "issued", {
            layer  = spec.layer,
            intent = spec.intent,
            order  = spec.order_type,
            target = spec.target and uname(spec.target) or "-",
            ability = spec.ability and (Ability.GetName(spec.ability) or "?") or "-",
            cd_before = string.format("%.2f", cd_before),
            mana      = string.format("%.0f", mana_at_issue),
            cost      = string.format("%.0f", mana_cost),
        })
        -- v6.15.29 / v6.15.33: schedule cast verification. CRITICAL TIMING
        -- FIX: in Dota 2, an ability's cooldown begins at cast-point END
        -- (when the projectile releases), NOT at cast-point start. My
        -- previous fixed 0.6s check was a FALSE NEGATIVE for cast-point
        -- abilities — it read CD during the cast, before it was set. R
        -- (2s cast point) and Q (1.4s) showed fired=n even when casting
        -- normally; only instant abilities (E, grenade) showed fired=y.
        -- Now: schedule based on ability's own cast point + 0.4s slack.
        if spec.ability then
            local cast_point = 0
            if Ability.GetCastPoint then
                local okcp, cp = pcall(Ability.GetCastPoint, spec.ability, true)
                if okcp and type(cp) == "number" then cast_point = cp end
            end
            local check_delay = cast_point + 0.4
            -- v6.15.37: snapshot queue state at issue time. Pair with the
            -- check-time snapshot inside cast_verify_tick to detect orders
            -- that entered the queue, never fired, and were consumed silently.
            local q_total_at_issue, q_self_at_issue = queue_snapshot()
            -- v6.15.38: pending_cast_verify is keyed by a monotonic counter,
            -- not by intent. The intent-keyed form let a rapid re-dispatch of
            -- the same intent overwrite an in-flight retry — most fired=n
            -- attempt=1 entries in v6.15.37 never produced an attempt=2
            -- because the next dispatch clobbered them. The intent is still
            -- carried as a payload field on each entry for the log line.
            state.pending_cast_verify         = state.pending_cast_verify or {}
            state.pending_cast_verify_counter = (state.pending_cast_verify_counter or 0) + 1
            local pcv_key = state.pending_cast_verify_counter
            state.pending_cast_verify[pcv_key] = {
                intent           = spec.intent,
                ability          = spec.ability,
                target           = spec.target,  -- v6.15.227: lets cast_verify classify a fired=n as target-died vs flood-loss.
                cd_before        = cd_before,
                charges_before   = charges_before,
                t_check          = now() + check_delay,
                t_issued         = now(),
                ability_name     = Ability.GetName(spec.ability) or "?",
                cast_point       = cast_point,
                attempt          = 1,
                q_total_at_issue = q_total_at_issue,
                q_self_at_issue  = q_self_at_issue,
            }
            -- v6.15.40: record brain's last in-flight cast so the interference
            -- detector in brain_native_diagnostic_tick can attribute mid-cast
            -- aborts to specific native subsystems. Only set for abilities
            -- with non-trivial cast points — instant abilities (cast_point=0)
            -- complete before any subsystem can interfere.
            if cast_point > 0.05 then
                state.last_brain_cast = {
                    t            = now(),
                    intent       = spec.intent,
                    ability_name = Ability.GetName(spec.ability) or "?",
                    cast_point   = cast_point,
                }
            end
            -- v6.15.42: track R casts for cast_outcome study. After 5s,
            -- check whether the target died and how much HP the cast
            -- removed. Generates the raw data for aggression efficiency
            -- analysis (R-kill rate, damage-per-R, commit_pred accuracy).
            -- Only track sniper_assassinate — Q's outcome is harder to
            -- attribute (no specific enemy target on position cast).
            local ab_name = Ability.GetName(spec.ability) or ""
            if ab_name == "sniper_assassinate" and spec.target
               and Entity.IsEntity(spec.target)
            then
                state.pending_cast_outcomes = state.pending_cast_outcomes or {}
                state.cast_outcome_counter = (state.cast_outcome_counter or 0) + 1
                -- v6.15.174: if this R belongs to an E+R tap, heavy_starter
                -- left its damage prediction in state.tap_pending. Read it,
                -- clear it (so a stale entry never attaches to a later combo
                -- R), and fold it into the outcome row only if fresh (<1s).
                local tap = state.tap_pending
                state.tap_pending = nil
                if tap and (now() - (tap.t or 0)) > 1.0 then tap = nil end
                -- v6.15.172 / v6.15.176: snapshot the brain's predicted R
                -- damage (raw HP) so cast_outcome can back-check it. Use the
                -- correct Take Aim frame: only a tap that fired E has Take
                -- Aim active at R (100% headshot); every other R cast — the
                -- starter_r / tf_r finishers, dr, fog/channel R — is R-alone,
                -- take-aim inactive (40% headshot). This matches the
                -- v6.15.176 commit-math frame fix, so pred_raw lines up with
                -- the damage the brain actually committed on.
                local r_pred_ta = (tap and tap.e_fires) and true or false
                local pred = r_kill_prediction
                             and r_kill_prediction(spec.target, r_pred_ta)
                state.pending_cast_outcomes[state.cast_outcome_counter] = {
                    intent     = spec.intent,
                    target     = spec.target,
                    tgt_name   = uname(spec.target),
                    hp_before  = Entity.GetHealth(spec.target) or 0,
                    hp_max     = Entity.GetMaxHealth(spec.target) or 1,
                    t_check    = now() + 5.0,
                    t_issued   = now(),
                    pred_raw   = pred and pred.pred_raw or nil,
                    pred_kill  = pred and pred.kill or nil,
                    tap_e_r    = tap and tap.dmg_e_r or nil,
                    tap_r_only = tap and tap.dmg_r_only or nil,
                    tap_e_fires = tap and tap.e_fires or nil,
                    is_tap     = tap and true or nil,
                }
            end
        end
    else
        tlog(3, "issue_rejected", { intent = spec.intent })
    end
    return ok
end

local function issue_cast_target(intent, ab, t)
    -- v6.15.95: execute_fast=true for Assassinate. v6.15.94 demo
    -- cast_verify_double_fail entries showed q_total_at_issue=3,
    -- q_self_at_issue=0 — at the moment we issued R, the queue had 3
    -- non-brain (native subsystem) orders already pending. R then never
    -- enters cooldown (cd_after=0 across both retry attempts) — engine
    -- silently drops R because native orders process first and reset
    -- Sniper's action state. Per player.md:21, execute_fast "bypasses
    -- internal safety delays for immediate execution" — scopes R's
    -- dispatch ahead of the native orders queued the same tick.
    -- Limited to sniper_assassinate so we don't accelerate non-critical
    -- item casts that don't have this same self-cancellation pattern.
    local fast = false
    if ab and Ability.GetName then
        local nm = Ability.GetName(ab) or ""
        if nm == "sniper_assassinate" then fast = true end
    end
    return safe_issue {
        hero        = HERO_KEY,
        layer       = "agg",
        intent      = intent,
        order_type  = UO.DOTA_UNIT_ORDER_CAST_TARGET,
        unit        = state.self_npc,
        ability     = ab,
        target      = t,
        execute_fast = fast,
    }
end

local function issue_cast_position(intent, ab, pos)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = "agg",
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_POSITION,
        unit       = state.self_npc,
        ability    = ab,
        position   = pos,
    }
end

local function issue_cast_notarget(intent, ab, layer)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = layer or "agg",
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_NO_TARGET,
        unit       = state.self_npc,
        ability    = ab,
    }
end

local function issue_item_self(intent, layer, it)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = layer,
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
        unit       = state.self_npc,
        ability    = it,
        target     = state.self_npc,
    }
end

local function issue_item_position(intent, layer, it, pos)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = layer,
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_POSITION,
        unit       = state.self_npc,
        ability    = it,
        position   = pos,
    }
end

-- Cast an item on a specific target unit (Pike-on-enemy, Force-on-ally, etc).
-- Used when the save's geometry is more reliable when applied to the threat
-- itself rather than Sniper (e.g., Pike on enemy pushes them 600u outward
-- from Sniper, deterministic; Pike on self depends on Sniper's facing).
local function issue_item_target(intent, layer, it, target)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = layer,
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
        unit       = state.self_npc,
        ability    = it,
        target     = target,
    }
end

-- Cast an item that takes no target: BKB, Manta, Satanic, Pipe, Crimson
-- Guard, Blade Mail, Ghost Scepter and Phase Boots (behavior no_target in
-- lib/item_data). Items that target a unit, such as Eul's, Glimmer, Lotus,
-- Pike and Force Staff, go through issue_item_self with Sniper as target.
local function issue_item_no_target(intent, layer, it)
    return safe_issue {
        hero       = HERO_KEY,
        layer      = layer,
        intent     = intent,
        order_type = UO.DOTA_UNIT_ORDER_CAST_NO_TARGET,
        unit       = state.self_npc,
        ability    = it,
    }
end

----------------------------------------------------------------------------
-- Commit-floor threshold for R-target valuation.
-- (Historical: the v6.8 COMBOS / SEQUENCES dispatcher this section once
-- headed was retired in v6.15.153 — the combo key now runs the adaptive
-- Starter / Team Fight / Heavy Starter loop. `commit_floor()` below survives
-- because ScoreUltTarget still uses it to rank R targets by valuation.)
--
-- Harass-only modes (just-Q lane poke, just-E auto-attack support) are
-- intentionally NOT modeled here — user feedback: spell harass is too
-- mana-sensitive to automate and is best done by hand. Layer 1 always
-- intends to kill or to pre-position for a kill.
----------------------------------------------------------------------------

local COMBO_COMMIT_FLOOR_DEFAULT = 100
-- v6.14 A4: commit floor is now a slider — heroes who want fish-mode set 40,
-- conservative users set 150. The constant above is the menu default. Reads
-- the slider when available; falls back to the default before menu init.
-- v6.14.1: assigned to the forward-declared local (line 60) so ScoreUltTarget's
-- earlier reference resolves correctly.
commit_floor = function()
    local base = COMBO_COMMIT_FLOOR_DEFAULT
    if state.menu and state.menu.commit_floor then
        base = state.menu.commit_floor:Get()
    end
    -- v6.15 D2: game-time scaling — late game loosens, early tightens.
    -- v6.15 D5: Roshan-pit context — everyone is clustered AoE; loosen by 10.
    -- v6.15 D1: Aghs Scepter sharpens R commits (faster cast = lower DPS-loss
    -- on commit) — loosen by 10. Shard adds scattershot AoE = loosen by 5.
    local adj = game_time_offset()
    if in_roshan_context() then adj = adj - 10 end
    if NPCLib.has_scepter(state.self_npc) then adj = adj - 10 end
    if NPCLib.has_shard(state.self_npc) then adj = adj - 5 end
    return math.max(0, base + adj)
end

-- v6.8.5: Layer 1 commit window. After firing a combo or sequence, suppress
-- re-dispatch for this many seconds. R cast point is 2.0s (0.5s with Scepter)
-- plus 0.4s grenade/0.3s shrap step time. 2.5s lets the cast resolve before
-- re-evaluating. Prevents per-tick log spam (216 dispatches on the same
-- target observed in the v6.8.4 demo) and per-tick chain re-evaluation
-- (cheap but redundant).
-- v6.15.28: split throttle by what was dispatched.
--   R combo → 3.0s (v6.15.220): covers the dr combo's full D-R-Q-E. E is
--     the last step, firing at ~2.8s (r_cast_point+0.8); the prior 2.5s
--     window let a re-dispatch land before E and double-cast Take Aim.
--   Non-R sequence (grenade_self_kite, pike_self_kite, shrap_chase) → 0.4s:
--     just enough to prevent same-frame double-dispatch. With this window,
--     a user tapping the combo key gets a new dispatch each press as soon as
--     the ability comes off CD (grenade 10s, Pike 19s) — instead of being
--     locked out for 2.5s after every sequence.
local LAYER1_COMMIT_WINDOW_R = 3.0
local LAYER1_COMMIT_WINDOW_SEQ = 0.4
-- Kept for legacy reads (e.g. status panel display).
local LAYER1_COMMIT_WINDOW = LAYER1_COMMIT_WINDOW_R

-- v6.10 G9 / v6.11 #5: Sniper per-attack damage including common item procs
-- AND Headshot. Headshot is Sniper's signature passive: 40% proc baseline
-- with ~75 magic damage + 0.5s 100% slow + mini-stun. During Take Aim active,
-- proc rate is 100% inside the 140° view cone. Caller specifies whether to
-- model the Take-Aim-active case (e.g., snipe_e_r setup/stack-kill math)
-- vs baseline (any other context). Headshot bonus damage scales with Q level
-- via talents at level 25, but we use a conservative flat 75 per proc.
--
-- Multiplicative procs (crit) compound base; flat procs (chain/headshot)
-- add on top. All expressed as expected per-attack contribution (chance × proc).

-- v6.15.167: read a live KV special value off an item handle, so the proc
-- damage model tracks Valve's frequent item retunes instead of rotting on
-- hardcoded numbers. `fallback` is the current KV value, used only if the
-- handle or the API is unavailable; a returned 0 counts as unresolved (none
-- of the proc values read through this is ever legitimately 0).
state.item_kv = function(handle, key, fallback)
    if handle and Ability.GetLevelSpecialValueFor then
        local v = Ability.GetLevelSpecialValueFor(handle, key)
        if v and v ~= 0 then return v end
    end
    return fallback
end

-- v6.15.171 (KV-hardcode migration A9): Hurricane Pike enemy-target cast
-- range, read LIVE off the Pike item handle. KV item_hurricane_pike
-- `cast_range_enemy` (snapshot 425). Falls back to 425 when Pike is absent
-- or the API is unavailable. The brain hardcoded 425 at four range gates.
state.pike_enemy_range = function()
    local me   = state.self_npc
    local pike = me and NPC.GetItem and NPC.GetItem(me, "item_hurricane_pike", true)
    return state.item_kv(pike, "cast_range_enemy", 425)
end

local function rc_attack_damage_with_procs(take_aim_active, distance)
    local me = state.self_npc
    if not me then return 0 end
    -- v6.12.1 fix: NPC.GetAttackDamage doesn't exist. GetTrueDamage = min+bonus,
    -- GetTrueMaximumDamage = max+bonus. Average for expected per-attack damage.
    local true_min = NPC.GetTrueDamage(me) or 0
    local true_max = NPC.GetTrueMaximumDamage(me) or true_min
    local base = (true_min + true_max) * 0.5
    -- v6.14 D3: Keen Scope (innate passive) adds physical bonus damage scaling
    -- with distance. Applied to RC autoattacks, not just R. At 2000u this is
    -- ~30 extra per attack — material to setup-kill math. Distance optional
    -- (caller may omit when range isn't known); defaults to attack range.
    local d_for_keen = distance
    if not d_for_keen then
        d_for_keen = effective_attack_range(me)
    end
    base = base + keen_scope_bonus(d_for_keen)
    local mult = 1.0
    local flat = 0
    -- v6.15.167: proc-item contributions read LIVE from each item's KV via
    -- item_kv, so the model tracks Valve's item retunes. Names are the
    -- canonical KV names: Daedalus = item_greater_crit, Crystalys =
    -- item_lesser_crit (the prior item_daedalus / item_crystalys checks were
    -- dead — those are display names, not KV names, so GetItem never matched).
    local item_kv = state.item_kv
    -- Crit items: expected-value multiplier. crit_chance / crit_multiplier are
    -- percent-encoded in KV (30 = 30%, 225 = 2.25x).
    local daedalus = NPC.GetItem(me, "item_greater_crit", true)
    if daedalus then
        local chance = item_kv(daedalus, "crit_chance", 30) / 100
        local cmult  = item_kv(daedalus, "crit_multiplier", 225) / 100
        mult = mult * (1 + chance * (cmult - 1))
    end
    local crystalys = NPC.GetItem(me, "item_lesser_crit", true)
    if crystalys then
        local chance = item_kv(crystalys, "crit_chance", 30) / 100
        local cmult  = item_kv(crystalys, "crit_multiplier", 160) / 100
        mult = mult * (1 + chance * (cmult - 1))
    end
    -- Chain-lightning proc items: expected flat magic per attack =
    -- chain_damage * chain_chance.
    local maelstrom = NPC.GetItem(me, "item_maelstrom", true)
    if maelstrom then
        flat = flat + item_kv(maelstrom, "chain_damage", 110)
                    * (item_kv(maelstrom, "chain_chance", 25) / 100)
    end
    local mjollnir = NPC.GetItem(me, "item_mjollnir", true)
    if mjollnir then
        flat = flat + item_kv(mjollnir, "chain_damage", 180)
                    * (item_kv(mjollnir, "chain_chance", 25) / 100)
    end
    -- Skadi and Revenant's Brooch are intentionally NOT modeled as procs: the
    -- KV exposes no reliable per-attack proc damage for either. Skadi is
    -- +stats and slows; Brooch is +bonus_damage plus a situational charge
    -- mechanic. Both items' static bonus_damage is already inside `base` via
    -- NPC.GetTrueDamage, so a flat proc here would invent damage.
    -- Headshot (W passive): mini-stun and slow aren't damage but help the
    -- target stay in place / break their casts (modeled separately).
    -- v6.15.169 (KV-hardcode migration #3): headshot bonus damage + proc
    -- chance read LIVE off the W handle via state.item_kv. KV
    -- sniper_headshot: `damage` is per-W-level (20/50/80/110), `proc_chance`
    -- is 40. The prior flat 75 mismatched the KV at every W level — this is
    -- a correctness fix, NOT behaviour-neutral. Take Aim active forces a
    -- 100% proc. The +30 headshot-damage talent still folds in via
    -- talent_headshot_bonus().
    local headshot_ab  = ability(A.W)
    local hs_lvl       = (headshot_ab and Ability.GetLevel
                          and Ability.GetLevel(headshot_ab)) or 0
    local HS_DMG_FB    = { 20, 50, 80, 110 }
    local hs_dmg_fb    = HS_DMG_FB[math.max(1, math.min(4, hs_lvl))] or 110
    local headshot_base   = state.item_kv(headshot_ab, "damage", hs_dmg_fb)
    local proc_chance_pct = state.item_kv(headshot_ab, "proc_chance", 40)
    local headshot_chance = take_aim_active and 1.0 or (proc_chance_pct / 100)
    local headshot_dmg    = headshot_base + talent_headshot_bonus()
    flat = flat + headshot_dmg * headshot_chance
    return base * mult + flat
end

-- RC damage over a time window. `take_aim_active` should be true when the
-- caller knows the brain will activate Take Aim within the window (e.g.,
-- snipe_e_r's setup_killable / stack-kill calcs, where E fires before R).
-- For mid-fight estimates outside an E-committing combo, leave nil/false.
-- v6.10 G9 / v6.11 #5.
local function rc_damage_over(seconds, take_aim_active, distance)
    local me = state.self_npc
    if not me then return 0 end
    local dmg = rc_attack_damage_with_procs(take_aim_active, distance)
    local atk_time = NPC.GetAttackTime(me) or 1.7
    if atk_time <= 0 then return 0 end
    return dmg * (seconds / atk_time)
end

-- v6.15.91: Assassinate dual-instance damage. 7.34 added "Sniper's R fires an
-- instant attack at projectile impact in addition to the magical 300/400/500
-- base"; 7.41 only removed the 1/1.1/1.2 level-scaling factor — the instant
-- attack itself remains (verified via Liquipedia main page + 7.34/7.40/7.41
-- changelogs, 2026-05-14 session). Per Liquipedia's "Instant Attacks" article:
-- instant attacks use the hero's regular attack damage as ability damage,
-- proc on-hit modifiers (Headshot, Maelstrom, Daedalus crit, Skadi), have
-- True Strike (no evasion), ignore disarms, and apply physical armor
-- reduction at the target.
--
-- Brain through v6.15.90 missed this whole physical instance. v6.15.90 demo
-- evidence: CM at hp_max 884, combo_dmg_breakdown total=821 gap=63 → refuse.
-- The missing instant attack (Sniper L16 with Daedalus ≈ 130-180 physical
-- after armor) would close that gap and unlock the kill. Recent log shows
-- 14 refuses with gap 100-180 — all the same pattern.
--
-- Function: returns the physical instant-attack damage R adds against
-- `target` at `distance`. `take_aim_active` should be true when caller knows
-- Take Aim will be up at R impact (snipe_e_r casts E before R) → Headshot
-- procs at 100%, otherwise 40%. Caller adds the return value to the magical
-- R component to get total R damage for kill-grade math.
--
-- KEEN SCOPE FRAMING (audit A1, cleaned up in v6.15.195).
-- Keen Scope is PHYSICAL bonus damage scaling with attack range (per the
-- code's intent at keen_scope_bonus). It belongs in
-- `r_physical` only, via rc_attack_damage_with_procs which already adds
-- it inside the per-attack base. The v6.15.91 deferred-cleanup TODO was
-- the five `r_magical = assassinate_damage() + keen_scope_bonus(d)` sites
-- (score functions + r_kill_prediction + the main r_dmg_at_d gate) that
-- ALSO added KS to the magical component, double-counting it in the
-- combined `r_magical + r_physical * magic_inflate` formula.
local function assassinate_instant_attack_damage(target, distance, take_aim_active)
    local me = state.self_npc
    if not me or not target then return 0 end
    local per_attack = rc_attack_damage_with_procs(take_aim_active and true or false, distance)
    local armor_mult = 1.0
    if NPC.GetArmorDamageMultiplier then
        armor_mult = NPC.GetArmorDamageMultiplier(target) or 1.0
    end
    return per_attack * armor_mult
end

-- v6.9.3: estimated Shrapnel damage per cast given current Q level.
-- Conservative: assumes target sits in zone for ~2s (4 ticks at 0.5s). Pro
-- play often gets more — but kill-grade math should err toward "yes the
-- target dies" not "maybe." Stacking multiple Q at the same location
-- overlaps zones; each zone applies its own ticks → total damage =
-- N * shrap_per_q_effective.
-- v6.15.173 (KV-hardcode migration): per-tick damage read LIVE off the Q
-- handle. KV sniper_shrapnel `shrapnel_damage` (base 30/45/60/75 by Q
-- level). GetLevelSpecialValueFor returns the BASE value — talent magnitudes
-- are read separately in the UCZone API (a special_bonus_* key off the
-- parent), so the +30% shrap talent stays applied below via
-- talent_shrap_multiplier(); no double-count. The old formula 30+15*(lvl-1)
-- reproduced the same base table, so the migration is behaviour-neutral;
-- it is kept as the no-handle fallback.
local function shrap_damage_per_q_effective()
    local me = state.self_npc
    if not me then return 0 end
    local a = ability(A.Q)
    if not a or Ability.GetLevel(a) <= 0 then return 0 end
    local lvl = Ability.GetLevel(a)
    local fb = (30 + 15 * (lvl - 1))  -- 30 / 45 / 60 / 75 base
    local per_tick = state.item_kv(a, "shrapnel_damage", fb)
    -- v6.15.2 C1: +30% multiplicative shrap talent (level 25). Scales the
    -- per-tick damage, NOT a flat addition.
    per_tick = per_tick * talent_shrap_multiplier()
    return per_tick * 4  -- 4 ticks ≈ 2s of dwell in zone
end

-- v6.15.172: R-damage back-check snapshot. Reproduces build_layer1_ctx's
-- r_dmg_at_d formula (assassinate magical + keen scope + the instant-attack
-- physical instance) for `target` at the live distance, but expresses the
-- result in RAW HP so it is directly comparable to cast_outcome's hp_delta
-- (the raw HP actually removed). The magical instance is converted out of
-- the magical frame to raw HP via the same magic_inflate factor the kill
-- check uses; the physical instance is already post-armor raw HP.
-- take_aim_active (default true) selects the headshot frame: true = Take Aim
-- active (100% headshot — the combo / E+R-tap case), false = R alone (40%
-- headshot — the tap with E on cooldown). It only affects the physical
-- instance. `kill` = the brain would expect R alone to kill at this
-- snapshot. Diagnostic only — no combat decision reads this; it exists so
-- cast_outcome / tap_combo can log predicted-vs-actual.
r_kill_prediction = function(target, take_aim_active)
    local me = state.self_npc
    if not me or not target or not Entity.IsEntity(target) then return nil end
    if take_aim_active == nil then take_aim_active = true end
    local d = dist_to(target) or effective_attack_range(me)
    -- v6.15.195 (audit A1): KS is PHYSICAL bonus damage, already counted
    -- inside r_physical via rc_attack_damage_with_procs. The
    -- old `+ keen_scope_bonus(d)` here double-counted KS in the combined
    -- r_dmg_at_d formula, ~15-30 HP overshoot at typical R distance.
    local r_magical  = assassinate_damage()
    local r_physical = assassinate_instant_attack_damage(target, d, take_aim_active)
    local raw_hp = Entity.GetHealth(target) or 0
    local eff_hp = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL) or 0
    local magic_inflate = (raw_hp > 0 and eff_hp > 0) and (eff_hp / raw_hp) or 1.0
    local pred_raw = r_magical / magic_inflate + r_physical
    return {
        pred_raw = pred_raw,
        kill     = (raw_hp > 0 and pred_raw >= raw_hp),
    }
end

-- v6.15.239 (JppsTech clue C6-A): kill confidence as a 0-100 probability,
-- derived from the brain's OWN conservative/optimistic damage band -- not a
-- hand-tuned step ladder. dmg_lo is the pessimistic estimate the commit
-- gate is built on (R + the RC_MIN_DAMAGE_FACTOR-haircut autoattack window);
-- dmg_hi swaps the haircut for the full window. p is the fraction of that
-- self-uncertainty band that clears the (regen/barrier-correct) eff_hp kill
-- threshold: band fully lethal -> 100, band fully short -> 0. R + RC only
-- (archetype-agnostic, Q not counted) -- so it reads CONSERVATIVE for a
-- Q-stacking combo. Diagnostic: surfaced in the `starter` R-decision log;
-- it does NOT gate commit (the conservative dmg_lo gate is unchanged).
state.kill_confidence = function(ctx)
    if not ctx then return 0 end
    local eff_hp = (ctx.proj_state_r_impact
                    and ctx.proj_state_r_impact.eff_hp_magical)
                   or ctx.eff_hp or 0
    if eff_hp <= 0 then return 0 end
    local r      = ctx.r_dmg_at_d or 0
    local rc_lo  = ctx.rc_2s or 0
    local factor = state.RC_MIN_DAMAGE_FACTOR or 0.5
    local rc_hi  = (factor > 0) and (rc_lo / factor) or rc_lo
    local dmg_lo = r + rc_lo
    local dmg_hi = r + rc_hi
    if dmg_hi <= dmg_lo then
        return (dmg_lo >= eff_hp) and 100 or 0
    end
    local p = (dmg_hi - eff_hp) / (dmg_hi - dmg_lo)
    return math.floor(math.max(0, math.min(1, p)) * 100 + 0.5)
end

-- v6.9.3: minimum Q charges needed to close the kill, given R + RC follow-up.
-- v6.15.14 Delta A: live re-evaluation of how many more Q's are needed to
-- close the kill, given target's CURRENT effective HP at fire time. Used by
-- pending Q steps' cond closures to skip stacks that no longer matter
-- (target already dead from R, dispelled out of range, or healed past Q's
-- damage potential). Replaces the dispatch-time q_kill_floor snapshot for
-- Q2/Q3 decisions — Q1 still always fires when q_charges available since
-- by Q1's fire time R may have killed and Q would be pure waste.
--
-- Returns:
--   0 — target dead / about to die without more Q (skip).
--   1..3 — that many more Q's needed from this point.
--   4+ — Q won't close it (target too tanky or magic immune; skip stacking).
--
-- Conservative against unknowns: returns 4 (skip) when target invalid /
-- magic immune / no shrap damage estimate, so a missing precondition
-- doesn't cause Q to fire blindly.

-- v6.15.72 (user directive): "improve damage modelation by extrapolation.
-- We know our total minimal damage for auto attack, as we know the abilities
-- damage, we know our total maximum range, we need to understand what we
-- can get of information from the target to add to this model (live data
-- for life, armor, magic resistance, life regeneration, healing items and
-- velocity). With this model we might be able to predict exactly the skills
-- usage and so on."
--
-- project_target_state(target, t_future) — predicts target's state at
-- time t = now() + t_future. Assumes target keeps current velocity vector
-- and current modifier set. Returns a table with predicted fields, or nil
-- if target invalid.
--
-- Live data folded in:
--   - HP: current HP + (regen × t_future) + (Satanic/Bloodthorn heal bonus)
--   - Position: current pos + (velocity × t_future) along facing yaw
--   - Distance: from Sniper to projected pos
--   - Range membership: in_atk_range / in_q_range / in_r_range at projected pos
--   - Effective HP: dispatch-time eff_hp with HP delta adjustment for projected HP
--   - dead: true if target became invalid / dead
--
-- Consumed by:
--   - q_chain_step_cond (live eff_hp projection accounts for healing while
--     autos chip — prevents skipping Q2 prematurely when target heals back)
--   - r_will_range_leak (existing range-leak check; future migration)
--   - commit_pred kill projections (future)
--
-- Cost: ~6 API calls (GetHealth, GetMaxHealth, CalculateHealthRegen,
-- GetMoveSpeed, GetAbsOrigin, GetRotationPYR). Call only when the model
-- output will be consumed; not in hot per-tick loops without a use case.
local function project_target_state(target, t_future)
    local me = state.self_npc
    if not target or not me then return nil end
    if not Entity.IsEntity(target) then return nil end
    if not Target.IsAlive(target) then return { dead = true } end
    t_future = t_future or 0
    local s = {}
    -- HP projection: current HP + regen contribution + active heal bonuses.
    local hp     = Entity.GetHealth(target) or 0
    local hp_max = Entity.GetMaxHealth(target) or 1
    local regen  = 0
    if NPC.CalculateHealthRegen then
        local ok, r = pcall(NPC.CalculateHealthRegen, target)
        if ok and type(r) == "number" then regen = r end
    end
    local heal_bonus = 0
    -- v6.15.208: only Satanic's Unholy Rage is a burst-heal worth projecting.
    -- KV item_satanic carries unholy_lifesteal 175%; KV item_bloodthorn has
    -- NO lifesteal/heal of any kind, so the old elseif (+300 for
    -- modifier_item_bloodthorn_active) was a phantom bonus that made the
    -- brain under-rate kills on Bloodthorn holders. Removed.
    if NPC.HasModifier
       and NPC.HasModifier(target, "modifier_item_satanic_unholy_rage") then
        heal_bonus = 500  -- approx burst-heal contribution over ~3s window
    end
    -- Heal bonus pro-rated to the projection window (max at t≥3s).
    local heal_scaled = heal_bonus * math.min(1.0, t_future / 3.0)
    s.hp_projected = math.min(hp_max, hp + regen * t_future + heal_scaled)
    -- HP delta from now → projected (signed)
    s.hp_delta = s.hp_projected - hp
    -- Position projection: current pos + velocity × t along facing yaw.
    local pos = Entity.GetAbsOrigin(target)
    local mvspeed = (NPC.GetMoveSpeed and NPC.GetMoveSpeed(target)) or 0
    if pos and Entity.GetRotationPYR and mvspeed > 0 then
        local _, yaw_deg = Entity.GetRotationPYR(target)
        if yaw_deg then
            local yaw = math.rad(yaw_deg)
            s.pos_projected = Vector(
                pos.x + math.cos(yaw) * mvspeed * t_future,
                pos.y + math.sin(yaw) * mvspeed * t_future,
                pos.z
            )
        end
    end
    s.pos_projected = s.pos_projected or pos
    -- Distance + range checks at projected position.
    local me_pos = Entity.GetAbsOrigin(me)
    if me_pos and s.pos_projected then
        -- v6.15.197 (audit B1): native Vector arithmetic (v6.15.187 sweep).
        s.dist_projected = s.pos_projected:Distance2D(me_pos)
        local atk_range = effective_attack_range(me) + take_aim_range_bonus()
        s.in_atk_range  = s.dist_projected <= atk_range
        local r_ab = ability(A.R); local q_ab = ability(A.Q)
        s.in_q_range = q_ab and (s.dist_projected <= effective_cast_range(me, q_ab)) or false
        s.in_r_range = r_ab and (s.dist_projected <= effective_cast_range(me, r_ab)) or false
    end
    -- Effective HP at projected state. EffectiveHpVs reads CURRENT target
    -- HP + armor/MR multipliers — we adjust by the projected HP delta so
    -- the result reflects the future HP state (assumes armor/MR static).
    if Target.EffectiveHpVs and DT then
        s.eff_hp_magical = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL)
                         + s.hp_delta
        s.eff_hp_physical = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_PHYSICAL)
                          + s.hp_delta
    end
    return s
end

-- Per-tick context built once and passed to every requires/trigger/score
-- closure so we don't re-introspect on every entry.
local function build_layer1_ctx(target, score_ult)
    local me = state.self_npc
    local d = dist_to(target)
    local t_pos = Entity.GetAbsOrigin(target)
    local mana = NPC.GetMana(me) or 0
    -- v6.9.1: eff_hp + setup_killable for E+R opener detection.
    -- Setup-kill = R damage + ~2s of RC follow-up finishes the target,
    -- AND we have RC range (with Take Aim's +140 atk_range bonus) to
    -- actually deliver the follow-up. Used by snipe_e_r commit_pred.
    local eff_hp_magical = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL)
    -- v6.15.45 (user directive: "account enemy regen ... bottom value of
    -- damage window"): kill predicates were over-committing because the
    -- damage estimate assumed AVG autoattack rolls AND ignored target's HP
    -- regen during R's 2s cast point. Fix two ways in one place so all
    -- commit_preds and setup_killable benefit:
    --   1. eff_hp_magical bumped by 2s of target regen (NPC.CalculateHealthRegen
    --      is bonus-aware per LuaCATS) — target heals while R flies.
    --   2. rc_2s scaled by RC_MIN_DAMAGE_FACTOR (0.5 in v6.15.55+, was 0.85)
    --      conservative value of the autoattack damage window. Avg-vs-min
    --      ratio for Sniper autos is ~1.15:1; using min keeps commits
    --      pessimistic so we don't waste R on a kill that didn't quite
    --      land.
    local target_regen = 0
    if NPC.CalculateHealthRegen then
        local ok, r = pcall(NPC.CalculateHealthRegen, target)
        if ok and type(r) == "number" then target_regen = r end
    end
    -- v6.15.171 (KV-hardcode migration A2): live, Scepter-aware R cast point
    -- via r_cast_point(). The old hardcoded 2.0 ignored Scepter (0.5s cast)
    -- and so 4x over-estimated target regen-during-cast for a Scepter Sniper.
    local R_CAST_S = r_cast_point()
    eff_hp_magical = eff_hp_magical + target_regen * R_CAST_S
    -- v6.15.53 (G8): account for enemy active-heal items during R cast.
    -- Satanic Unholy Rage (~175%% lifesteal × 3 autos over R cast point) +
    -- Bloodthorn equivalent. Conservative flat bumps so commit_pred refuses
    -- when target popped an active heal — wait it out, R commits when the
    -- buff ends.
    -- v6.15.104: barrier-aware kill prediction. NPC.GetBarriers (from
    -- DISCOVERED_APIs.md, used by KotL's Illuminate damage estimator) returns
    -- { magic = {current, max}, all = {current, max} } for absorbing shields
    -- (Aeon Disk, Lotus Orb, Pipe of Insight aura, item_infused_raindrops).
    -- Without this, Sniper R was over-committing on shielded targets — combo
    -- damage hits the shield first and the kill check is wrong.
    --
    -- Magic barriers absorb magical damage (R's primary instance). "All"
    -- barriers absorb everything. Both add to effective HP for our kill math.
    -- Wrapped in pcall for safety per KotL's pattern (the API was undocumented
    -- when the brain was first written; the pcall is defensive).
    if NPC.GetBarriers then
        local ok, barriers = pcall(NPC.GetBarriers, target)
        if ok and barriers then
            if barriers.magic and barriers.magic.current then
                eff_hp_magical = eff_hp_magical + barriers.magic.current
            end
            if barriers.all and barriers.all.current then
                eff_hp_magical = eff_hp_magical + barriers.all.current
            end
        end
    end
    -- The two enemy active-heal modifier checks (Satanic / Bloodthorn),
    -- read once here for the eff_hp_magical bump below.
    local target_has_satanic_active = NPC.HasModifier
        and NPC.HasModifier(target, "modifier_item_satanic_unholy_rage")
        or false
    local target_has_bloodthorn_active = NPC.HasModifier
        and NPC.HasModifier(target, "modifier_item_bloodthorn_active")
        or false
    if target_has_satanic_active then
        eff_hp_magical = eff_hp_magical + 500
    elseif target_has_bloodthorn_active then
        eff_hp_magical = eff_hp_magical + 300
    end
    -- v6.15.17: effective attack range (base + item/talent/buff bonus).
    -- See effective_attack_range() comment — base-only made setup_killable
    -- and snipe_r_only's out-of-RC gate incorrect when Sniper has Pike,
    -- Dragon Lance, or attack range talent.
    local atk_range = effective_attack_range(me)
    -- v6.15.91: R has two damage instances per Liquipedia (7.34+).
    -- Magical component = assassinate_damage() (base + amp + talent).
    -- Physical instant-attack component = assassinate_instant_attack_damage
    -- at target's armor, which itself folds in Keen Scope and other
    -- per-attack procs (Daedalus, Maelstrom chain) via the per-attack
    -- model in rc_attack_damage_with_procs. v6.15.195 (audit A1) removed
    -- the `+ keen_scope_bonus(d)` that was double-applied to the magical
    -- component here — Keen Scope is physical and belongs only in
    -- r_physical.
    -- v6.15.176 FRAME FIX (user demo: the `starter_r` finisher's pred R
    -- damage logged ~530-586 on Primal while R-alone actually does ~468).
    -- r_physical was computed with take_aim_active=TRUE — a leftover from the
    -- deleted snipe_e_r combo, which fired E before R for a 100% headshot. NO
    -- current archetype that consults the R-kill math fires E before R: the
    -- `r` finisher is R-only (E dropped in v6.15.127), `dr` fires E AFTER R,
    -- `tf_r` is R-only. The ONLY take-aim-active R is the heavy_starter TAP,
    -- and the TAP has no kill check. So the kill math must use the R-alone
    -- frame — take_aim_active=false (40% headshot, not 100%). Using true
    -- over-counted r_physical and let the `r` finisher commit on targets R
    -- alone cannot kill.
    --
    -- v6.15.142 FRAME FIX (user, v6.15.141 demo: a Daedalus Sniper refused R
    -- on a 400+ HP target that R alone kills — the "killable" equation
    -- under-counts). The kill check is `eff_hp_magical <= r_dmg_at_d`, so the
    -- two R instances must be summed in the SAME frame as eff_hp_magical.
    -- eff_hp_magical is "magical damage needed to kill" = raw HP inflated by
    -- the target's magic resist. r_magical (assassinate_damage) is already a
    -- magical-damage number → same frame, add directly. But r_physical
    -- (assassinate_instant_attack_damage) is POST-armor damage = the actual
    -- raw HP it removes — a different frame. Summing it raw under-counted the
    -- physical instance by the magic-resist factor (~25% on a typical hero),
    -- so the kill check refused R on targets it would actually kill. Convert:
    -- raw-HP damage P removes P/raw_hp of the target, which in the magical
    -- frame is P × (eff-magical-HP / raw HP). magic_inflate is that factor.
    -- v6.15.195 (audit A1): KS is PHYSICAL bonus damage, already counted
    -- inside r_physical via rc_attack_damage_with_procs. The
    -- old `+ keen_scope_bonus(d)` here double-counted KS in the combined
    -- r_dmg_at_d formula, ~15-30 HP overshoot at typical R distance.
    local r_magical  = assassinate_damage()
    local r_physical = assassinate_instant_attack_damage(target, d, false)
    local magic_inflate = 1.0
    do
        local raw_hp = Entity.GetHealth(target) or 0
        if raw_hp > 0 then
            local ehp_pure = Target.EffectiveHpVs(target, me, DT.DAMAGE_TYPE_MAGICAL)
            if ehp_pure and ehp_pure > 0 then
                magic_inflate = ehp_pure / raw_hp
            end
        end
    end
    local r_dmg_at_d = r_magical + r_physical * magic_inflate
    -- v6.11 #5: setup/stack-kill math assumes E will fire (snipe_e_r is the
    -- combo that uses these), so Take Aim active → 100% headshot proc.
    -- v6.15.55 (N1): dropped from 0.85 to 0.5 after v6.15.54 demo data.
    -- Cast_outcome showed snipe_e_r delivering ~700 dmg per cast (target HP
    -- 1200 → 400) while commit_pred estimated ~1500 (R + RC + Q stacks).
    -- RC autoattacks rarely materialize fully — target moves out of range,
    -- player releases combo key after R, autos miss. Empirical floor of
    -- ~50%% of RC over 2s is closer to reality than 85%% of avg-side.
    -- Effect: commit_pred refuses borderline kills where combo relies on
    -- RC carrying half the damage, escalating to snipe_r_only as finalizer
    -- when target drops below R-alone-kill threshold.
    local rc_2s = rc_damage_over(2, true, d) * state.RC_MIN_DAMAGE_FACTOR
    local shrap_per_q = shrap_damage_per_q_effective()

    -- v6.15.198 (audit C2): memoize the two target-POV ally scans
    -- (`in_teamfight` at 1200u FRIEND-from-target, `ally_cc_lock` at
    -- 1000u ENEMY-from-target). build_layer1_ctx is called up to 3×
    -- per teamfight tick (`tf_r_ctx(r_cand)`, `tf_r_ctx(focus)`,
    -- `build_layer1_ctx(focus, 0)`); without this cache each call did
    -- two fresh `GetHeroesInRadius` scans = up to 6 redundant scans/
    -- tick from the TF path alone. Cache is keyed on (target_idx,
    -- f_idx) so it auto-invalidates on the next frame; behaviour-
    -- equivalent within one frame because engine state cannot change
    -- between same-tick calls.
    state.l1_ctx_cache = state.l1_ctx_cache or {}
    local _ctx_idx = Entity.IsEntity(target) and Entity.GetIndex(target) or 0
    local _ctx_f   = f_idx()
    local _ctx_e   = (_ctx_idx ~= 0) and state.l1_ctx_cache[_ctx_idx] or nil
    local in_teamfight_v, ally_cc_lock_v
    if _ctx_e and _ctx_e.f == _ctx_f then
        in_teamfight_v = _ctx_e.in_teamfight
        ally_cc_lock_v = _ctx_e.ally_cc_lock
    else
        -- in_teamfight: target has >=1 OTHER enemy hero within 1200u of
        -- itself. v6.15.78 (user directive: "snipe_e_r should be done in
        -- middle of TF") — 1200u radius matches TF coordination distance
        -- (R cast range, ult AoEs). From target's POV (enemy of us),
        -- TEAM_FRIEND = the target's allies = our enemies.
        in_teamfight_v = false
        if target and Entity.IsEntity(target) then
            local list = Entity.GetHeroesInRadius(target, 1200,
                                                  Enum.TeamType.TEAM_FRIEND)
            if list then
                local target_idx = Entity.GetIndex(target)
                for i = 1, #list do
                    local h = list[i]
                    if h and Entity.GetIndex(h) ~= target_idx
                       and Target.IsAlive(h) and Target.NotIllusion(h) then
                        in_teamfight_v = true; break
                    end
                end
            end
        end
        -- ally_cc_lock: target currently stunned AND an ally hero of OURS
        -- within 1000u. v6.10 G7 — our grenade-knockback would drag the
        -- target OUT of an ally's CC zone if we fire while they're chain-
        -- locking. From target's POV TEAM_ENEMY = our team.
        ally_cc_lock_v = false
        if NPC.HasState(target, MS.MODIFIER_STATE_STUNNED) then
            local me_idx  = Entity.GetIndex(me)
            local nearby  = Entity.GetHeroesInRadius(target, 1000,
                Enum.TeamType.TEAM_ENEMY)
            if nearby then
                for i = 1, #nearby do
                    if Entity.GetIndex(nearby[i]) ~= me_idx then
                        ally_cc_lock_v = true; break
                    end
                end
            end
        end
        if _ctx_idx ~= 0 then
            state.l1_ctx_cache[_ctx_idx] = {
                f            = _ctx_f,
                in_teamfight = in_teamfight_v,
                ally_cc_lock = ally_cc_lock_v,
            }
        end
    end

    return {
        me                = me,
        target            = target,
        target_pos        = t_pos,
        d                 = d,
        score_ult         = score_ult,
        mana              = mana,
        -- v6.15.94: gate ready_r on "no R cast already in flight." Without
        -- this, ability_ready(A.R) returns true during R's 2s cast point
        -- (Ability.GetCooldown remains 0 until cast END — Ability.IsReady
        -- doesn't know R is mid-cast). v6.15.93 demo: snipe_r_only_r
        -- dispatched DURING snipe_e_r's R cast window because ready_r was
        -- still true. The second R cast replaces the first → cast_verify
        -- fired=n for snipe_e_r_r. Brain was racing itself.
        --
        -- state.r_cast_protect_until_t is set in fire_steps when R issues
        -- (cast point + 0.4s buffer). Clearing it gates all R-using combos
        -- (snipe_e_r, snipe_r_only, snipe_q_r, snipe_d_r, snipe_standard,
        -- snipe_channel_punish) from re-issuing R during the in-flight cast.
        ready_r           = ability_ready(A.R)
                            and not ((state.r_cast_protect_until_t or 0) > now()),
        ready_e           = ability_ready(A.E),
        -- v6.15.79 (LIQUIPEDIA_REF.md): D (Concussive Grenade) is SHARD-
        -- gated entirely. Without shard, D doesn't exist on Sniper. The
        -- prior `ready_d = ability_ready(A.D)` could return true for an
        -- unlearned shard ability (Ability.IsReady gotcha) and lead combos
        -- to attempt D casts that engine drops. Gate explicitly on
        -- NPC.HasShard so all D-using combos (snipe_standard, snipe_d_r,
        -- snipe_channel_punish, grenade_self_kite, grenade_shrap_zone)
        -- correctly require shard ownership.
        ready_d           = ability_ready(A.D) and (NPC.HasShard and NPC.HasShard(me) or false),
        q_charges         = shrap_charges(),
        magic_immune      = NPC.HasState(target, MS.MODIFIER_STATE_MAGIC_IMMUNE),
        target_killable   = Target.IsKillable(target),
        -- v6.12 Tier 3 #9: windowed escape state — "ready" / "soon" / "long"
        -- / "active" / "none". snipe_d_r uses "ready"|"soon" for its +30
        -- interrupt bonus (we'll catch the dispel cast). snipe_e_r commit_pred
        -- refuses setup/stack-killable when "ready"|"soon" (target dispels
        -- during cast). ScoreUltTarget already applies the score penalty.
        -- v6.13: dropped legacy binary `has_escape_item` ctx field; never
        -- consumed by any commit_pred. Saves an 8-slot scan per candidate.
        escape_window     = Target.EscapeItemWindowState(target,
            NPC.HasScepter(me) and 0.9 or 2.4),
        kiting_us         = Target.IsKitingUs(target, me),
        eff_hp            = eff_hp_magical,
        atk_range         = atk_range,
        -- v6.15.41: predict whether target will leave R's cast range during
        -- R's 2.0s cast point. Worst case: target moves at full speed
        -- directly away. Only relevant when target is actively running from
        -- us (kiting_us); a stationary target won't leave range. Applied to
        -- commit_pred of combos that DON'T have a lock step before R
        -- (snipe_e_r / snipe_q_r / snipe_r_only / snipe_standard).
        -- snipe_d_r / snipe_channel_punish keep R-without-leak-check because
        -- D's stun / target's channel already locks them through cast point.
        -- Hoodwink with Scurry, Slark with Pounce, etc. were the v6.15.40
        -- offenders — high speed targets near edge of range = silent R abort.
        r_will_range_leak = (function()
            local mvspeed = NPC.GetMoveSpeed and NPC.GetMoveSpeed(target) or 300
            -- v6.15.203 (audit D14): state.r_cast_range helper.
            local cast_r = state.r_cast_range()
            if not Target.IsKitingUs(target, me) then return false end
            -- v6.15.105: was hardcoded 2.0; now Scepter-aware via r_cast_point()
            -- (Scepter Sniper's R cast is 0.5s — old hardcoded 2.0 over-stated
            -- the range-leak window 4×, falsely refusing R on borderline-kiting
            -- targets at edge of cast range).
            return (d + mvspeed * r_cast_point()) > cast_r
        end)(),
        -- v6.15.68 (user directive): "if enemy is attacking sniper" — Q
        -- should stack on the same place with 1s intervals. Detect target-
        -- attacking-us state. UCZone has no NPC.GetAttackTarget (only
        -- Tower.GetAttackTarget exists per uczone-api-v2.0/game-components/
        -- core/tower.md), so we approximate: target is close AND either
        -- stationary or moving toward us (not kiting). This matches the
        -- existing approximation used in q_e_sustained's score bonus (line
        -- ~3214) for "close non-kiter = engaging us".
        target_attacking_us = (function()
            -- v6.15.200 (audit C12): state.ATTACK_ENGAGE_RADIUS = 700.
            if dist_to(target) > state.ATTACK_ENGAGE_RADIUS then
                return false
            end
            local mvspeed = NPC.GetMoveSpeed and NPC.GetMoveSpeed(target) or 300
            if mvspeed < 150 then return true end  -- stationary close target = attacking
            return not Target.IsKitingUs(target, me)  -- moving toward us = engaging
        end)(),
        -- v6.15.78 (user directive: "snipe_e_r should be done in middle of
        -- TF"): teamfight detection — see the v6.15.198 (audit C2)
        -- memoization comment above. The cached computation is
        -- behaviour-equivalent to the original inline closure.
        in_teamfight = in_teamfight_v,
        -- v6.15.76: target state projected forward by R's live cast point.
        -- Captures target's HP/position/range membership AT R IMPACT.
        -- Replaces the v6.15.45 ad-hoc `eff_hp + target_regen × R_CAST_S`
        -- + flat Satanic/Bloodthorn bumps with the unified projection
        -- model. Combo commit_preds use proj_state_r_impact.eff_hp_magical
        -- as the kill threshold and .in_r_range as the range-leak gate.
        proj_state_r_impact = project_target_state(target, r_cast_point()),
        -- v6.15.81 (LIQUIPEDIA_REF.md Take Aim): self MS-slow state during
        -- Take Aim's 3s active window (45/40/35/30% slow by E level). Sniper
        -- can't kite normally — defense layer and combo timing decisions
        -- can read these fields to bias toward escape-restoring saves
        -- (Pike/Force/Blink) over flat shields. For now this is the data
        -- layer; behavior changes wait for log data showing where saves
        -- are missing during the slow window.
        self_take_aim_active = (function()
            local active, _ = self_take_aim_state()
            return active
        end)(),
        -- v6.15.53 (G7 — BKB-timing exception): remaining seconds on target's
        -- BKB. nil if no BKB modifier present (target not magic immune from
        -- BKB specifically). commit_pred uses this to allow R commit when
        -- BKB will expire BEFORE R's cast completes — R lands on a target
        -- who's just dropped immunity. v6.15.15's strict magic_immune refusal
        -- was over-conservative for the "BKB at 1s remaining + R 2s cast"
        -- case which is a real kill window.
        bkb_remaining_s = (function()
            if not NPC.GetModifier or not Modifier.GetDieTime then return nil end
            local mod = NPC.GetModifier(target, "modifier_item_black_king_bar_active")
            if not mod then return nil end
            local die = Modifier.GetDieTime(mod)
            if not die then return nil end
            return die - GlobalVars.GetCurTime()
        end)(),
        -- v6.15.15: expose damage components so commit_pred can compute the
        -- full combo's damage and gate on a STRICT kill check rather than
        -- the fuzzy score_ult >= commit_floor heuristic.
        r_dmg_at_d        = r_dmg_at_d,
        rc_2s             = rc_2s,
        shrap_per_q       = shrap_per_q,
        -- v6.15.18: effective cast ranges (base + GetCastRangeBonus). Brain
        -- had hardcoded CAST_R=3000, GRENADE_R=600, SHRAP_R=1800; with
        -- Aether Lens / talents those reads were 250+ short. Combos /
        -- requires now compare c.d against these live values.
        cast_r            = effective_cast_range(me, ability(A.R)),
        cast_d            = effective_cast_range(me, ability(A.D)),
        cast_q            = effective_cast_range(me, ability(A.Q)),
        -- v6.13: removed duplicate `bkb_active` ctx field (was the same
        -- NPC.HasState call as magic_immune just above). All commit_preds
        -- now read `c.magic_immune` directly.
        -- v6.14.1 M6: removed `self_displaced` / `target_airborne` ctx fields.
        -- The combo dispatchers gate on is_displaced() themselves and skip
        -- the tick entirely. Target airborne wasn't consumed by any
        -- commit_pred. Saves two is_displaced() calls per ctx-build.
        -- v6.10 G7: ally-CC interference — see the v6.15.198 (audit C2)
        -- memoization comment above. The cached computation is
        -- behaviour-equivalent to the original inline closure.
        ally_cc_lock      = ally_cc_lock_v,
    }
end

-- v6.11 Tier 2: schedule a step for later execution. Captures the full
-- dispatch-time ctx so cond_fn at fire time can still read it; at fire time
-- we override `target_pos` and `q_charges` with live values (cheap
-- re-reads) while keeping the rest as dispatch-time snapshots. Aborts if
-- target died/became invalid.
-- v6.15.69: resolve delay_s — supports either a number (static delay) or
-- a function(ctx) -> number (dynamic delay derived from live ctx state).
-- Used by snipe_standard's D step to scale delay with R's live cast point
-- (Scepter cuts R cast from 2.0s to 0.5s; D delay must follow). nil-safe.
local function resolve_step_delay(step, ctx)
    local d = step.delay_s
    if type(d) == "function" then d = d(ctx) end
    return d or 0
end

-- v6.15.184 (cleanup): combo_target_in_flight removed — a v6.15.70 in-flight
-- sequence-dedup helper that was never wired to any call site (verified
-- zero references). The combo-key redesign's per-tick adaptive loop made it
-- moot. Deleted as dead code.

local function schedule_step(combo_name, step, ctx, resolved_delay)
    -- Shallow-copy the relevant ctx fields. Don't capture closures.
    local ctx_snapshot = {}
    for k, v in pairs(ctx) do ctx_snapshot[k] = v end
    -- v6.15.69: caller passes pre-resolved delay so dynamic delay_s
    -- functions are called only once per dispatch (fire_steps resolves,
    -- schedule_step consumes). Fallback to direct resolve for safety.
    local delay = resolved_delay or resolve_step_delay(step, ctx)
    local fire_at = now() + delay
    state.pending_steps[#state.pending_steps + 1] = {
        fire_at     = fire_at,
        combo_name  = combo_name,
        short       = step.short,
        ability_key = step.ability,
        kind        = step.kind,
        arg_fn      = step.arg,
        cond_fn     = step.cond,
        on_fired    = step.on_fired,
        forced      = step.forced,
        target      = ctx.target,
        ctx_snapshot = ctx_snapshot,
    }
    -- v6.13 Cross F#14: reserve the ability slot until just after fire_at so
    -- defense doesn't burn the same ability between dispatch and scheduled
    -- fire. Currently relevant for D (snipe_standard's delayed grenade); the
    -- mechanism is generic and applies to any future delayed step too.
    reserve_ability(step.ability, fire_at + 0.5, combo_name)
end

local function pending_steps_tick()
    if #state.pending_steps == 0 then return end
    local me = state.self_npc
    if not me then return end
    local now_t = now()
    local kept = {}
    for i = 1, #state.pending_steps do
        local p = state.pending_steps[i]
        if now_t < p.fire_at then
            kept[#kept + 1] = p
        elseif not p.target or not Entity.IsEntity(p.target)
               or not Target.IsAlive(p.target) then
            tlog(2, "scheduled_step_aborted", {
                combo = p.combo_name, step = p.short, reason = "target_invalid",
            })
            clear_reservation(p.ability_key)
        elseif not self_alive_ok() then
            -- v6.13 Cross F#20: defense fired an invuln save (Eul/Manta/Aeon)
            -- on Sniper mid-combo; firing D/Q1/Q2/Q3 during cyclone is wasted
            -- mana/CDs. self_alive_ok now includes INVULNERABLE + OUT_OF_GAME.
            tlog(2, "scheduled_step_aborted", {
                combo = p.combo_name, step = p.short, reason = "self_not_ok",
            })
            clear_reservation(p.ability_key)
        else
            -- Build live ctx: dispatch snapshot as base, override volatile fields.
            local live = p.ctx_snapshot
            live.target_pos = Entity.GetAbsOrigin(p.target)
            live.q_charges  = shrap_charges()
            live.me         = me   -- re-pin (handle may have refreshed)
            -- v6.15.71: refresh eff_hp at fire time so q_chain_step_cond
            -- can detect that autos+prior-Qs already killed (target's HP
            -- has dropped from dispatch-time value). Without this, q2 at
            -- +1.5s and q3 at +3.0s use dispatch-time eff_hp and over-fire
            -- on a target that's already nearly dead. shrap_per_q is static
            -- per Q level so dispatch-time value is fine; rc_2s only shifts
            -- on Sniper-side buffs (rare mid-engagement) so dispatch-time
            -- is acceptable. eff_hp is the high-frequency mover that
            -- matters for the q_chain_step_cond pipeline check.
            if Target and Target.EffectiveHpVs and DT and p.target
               and Entity.IsEntity(p.target) and Target.IsAlive(p.target) then
                local fresh_eff_hp = Target.EffectiveHpVs(p.target, me,
                                                          DT.DAMAGE_TYPE_MAGICAL)
                if fresh_eff_hp and fresh_eff_hp > 0 then
                    live.eff_hp = fresh_eff_hp
                end
            end
            -- target itself stays the original reference.
            if p.cond_fn and not p.cond_fn(live) then
                tlog(3, "scheduled_step", {
                    combo = p.combo_name, step = p.short, ok = "skip", reason = "cond_false",
                })
                clear_reservation(p.ability_key)
            else
                local arg = p.arg_fn and p.arg_fn(live) or nil
                local intent = p.combo_name .. "_" .. (p.short or "s")
                local ok = false
                if p.kind == "ut" then
                    ok = issue_cast_target(intent, ability(p.ability_key), arg)
                    -- v6.15.96: parity with fire_steps for R cast
                    -- protect window. snipe_e_r now defers R by 50ms so R
                    -- issues from this path, not from fire_steps. Without
                    -- this block the veto window never opens for the
                    -- deferred R cast.
                    if ok and p.ability_key == A.R then
                        state.last_r_target     = arg
                        state.last_r_combo_name = p.combo_name
                        state.last_r_forced     = p.forced == true
                        state.last_r_dispatch_t = now()
                        state.r_cast_protect_until_t = now() + r_cast_point() + 0.4
                        state.r_phase_seen = false  -- v6.15.141: arm the fast-cancel detector
                    end
                elseif p.kind == "pt" then
                    ok = issue_cast_position(intent, ability(p.ability_key), arg)
                    -- v6.15.82: same diagnostic as fire_steps for deferred
                    -- pt steps (q_corridor_finisher q2/q3, q_stack_attacker
                    -- q2/q3 fire from here at scheduled delays).
                    if ok and arg then
                        tlog(3, "step_cast_pos", {
                            intent = intent,
                            x      = string.format("%.0f", arg.x or 0),
                            y      = string.format("%.0f", arg.y or 0),
                        })
                    end
                elseif p.kind == "nt" then
                    ok = issue_cast_notarget(intent, ability(p.ability_key), "agg")
                    -- v6.15.231: a deferred no-target cast (Take Aim in the
                    -- dr / chip combos) had no cast-protect window, unlike
                    -- the deferred R in the `ut` branch above. A native
                    -- queue=false MOVE/ATTACK arriving the same frame
                    -- replaces the issued cast before the engine runs it:
                    -- the v6.15.230 log showed chip Take Aim cleanly issued
                    -- (ready, mana, no CC) but fired=n 2 of 7. Open a short
                    -- veto window so OnPrepareUnitOrders holds the native
                    -- order off until the instant cast resolves.
                    if ok then
                        state.combo_cast_protect_until_t =
                            now() + state.COMBO_CAST_PROTECT_S
                    end
                elseif p.kind == "item_target" then
                    -- v6.15.52 (G10): scheduled item-on-enemy step (Pike).
                    -- p.ability_key is the item name string. arg is the unit.
                    local it = NPCLib.item(state.self_npc,p.ability_key)
                    if it and arg then
                        ok = safe_issue {
                            hero = HERO_KEY, layer = "agg", intent = intent,
                            order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
                            unit = state.self_npc, ability = it,
                            target = arg,
                        }
                    end
                elseif p.kind == "item_self" then
                    -- v6.15.52 (G10): scheduled item-on-self step (parity with
                    -- item_target). Not currently used by any combo but
                    -- present for symmetry — if pike_self_kite ever wants a
                    -- delayed self-cast it'll work via this path.
                    local it = NPCLib.item(state.self_npc,p.ability_key)
                    if it then
                        ok = safe_issue {
                            hero = HERO_KEY, layer = "agg", intent = intent,
                            order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
                            unit = state.self_npc, ability = it,
                            target = state.self_npc,
                        }
                    end
                end
                -- v6.15.107: per-ability fire-time tracking for deferred steps.
                -- Mirror of the fire_steps per-ability fire-time update. Skips item
                -- branches because p.ability_key for items is a string name,
                -- not an A.X constant — wouldn't match any branch anyway.
                if ok then
                    if     p.ability_key == A.Q then state.last_q_t = now()
                    elseif p.ability_key == A.E then state.last_e_t = now()
                    elseif p.ability_key == A.D then state.last_d_t = now()
                    elseif p.ability_key == A.R then state.last_r_t = now()
                    end
                    if p.on_fired then p.on_fired(live, arg) end
                end
                tlog(3, "scheduled_step", {
                    combo = p.combo_name, step = p.short, kind = p.kind,
                    ok = ok and "y" or "n",
                })
                clear_reservation(p.ability_key)
            end
        end
    end
    state.pending_steps = kept
end

-- Seconds left on a modifier of `t`: nil when it is absent, math.huge when
-- its end cannot be read, so every caller keeps its block.
-- Which clock a die time sits on is not settled: the API reference counts
-- it against GameRules.GetGameTime, Sniper's older reads (G7's BKB timer,
-- tp_interruptible) against GlobalVars.GetCurTime, and the two can differ
-- by the pre-game minutes. Every modifier this is asked about lasts under
-- 30 s, so the clock that answers inside (0, 30] is the right one. A wrong
-- clock reads 90 s or more, or below zero, and is passed over.
state.MOD_LEFT_MAX_S = 30
state.mod_time_left = function(t, name)
    if not NPC.HasModifier(t, name) then return nil end
    local m = NPC.GetModifier and NPC.GetModifier(t, name)
    local die = m and Modifier.GetDieTime and Modifier.GetDieTime(m)
    if type(die) ~= "number" then return math.huge end
    local game_t = GameRules and GameRules.GetGameTime and GameRules.GetGameTime()
    for _, clock in ipairs({ game_t or now(), now() }) do
        local left = die - clock
        if left > 0 and left <= state.MOD_LEFT_MAX_S then return left end
    end
    return math.huge
end

-- Seconds until an R on `t` lands: what is left of the cast point plus the
-- flight (7.42a: 2500 units a second).
state.r_land_in = function(t, cast_left)
    local speed = state.item_kv(ability(A.R), "projectile_speed", 2500)
    return (cast_left or r_cast_point()) + (dist_to(t) or 0) / speed
end

-- Is R blocked on this target? One answer for every R gate and for the
-- abort, so a gate never starts a cast the abort would cancel at once, and
-- the abort never cancels a cast a gate has just allowed. Answers (blocked,
-- why, hard). The hard reasons stop even a forced R, because R cannot hit
-- the target at all: dead, invulnerable, out of the game. The soft ones:
--   magic_immune   R cannot be cast at an immune target, so a BKB has to
--                  end before the cast point does (the G7 exception).
--                  Immunity from anything else has no end this can read.
--   linkens, lotus, spell_deflect
--                  the R is blocked or sent back at Sniper.
--   unkillable     Shallow Grave or False Promise is still up when R lands.
--                  An R that lands after they end is allowed (Vinicius,
--                  2026-12-16: "Yes, if it lands after").
-- `cast_left` is the cast point still to come: all of it for a gate, what
-- is left of it for the abort.
state.r_target_blocked = function(t, cast_left)
    if not (t and Entity.IsEntity(t) and Target.IsAlive(t)) then return true, "target_dead", true end
    if NPC.HasState(t, MS.MODIFIER_STATE_INVULNERABLE) then return true, "invulnerable", true end
    if NPC.HasState(t, MS.MODIFIER_STATE_OUT_OF_GAME) then return true, "out_of_game", true end
    cast_left = cast_left or r_cast_point()
    if NPC.HasState(t, MS.MODIFIER_STATE_MAGIC_IMMUNE) then
        local bkb = state.mod_time_left(t, "modifier_item_black_king_bar_active")
        if not bkb or bkb > cast_left then return true, "magic_immune", false end
    end
    if Target.HasReadyLinkens(t) then return true, "linkens", false end
    if Target.HasReadyLotus(t) then return true, "lotus", false end
    for mod in pairs(TD.SPELL_DEFLECT_MODIFIERS or {}) do
        if NPC.HasModifier(t, mod) then return true, "spell_deflect", false end
    end
    for mod in pairs(TD.UNKILLABLE_MODIFIERS or {}) do
        local left = state.mod_time_left(t, mod)
        if left and left >= state.r_land_in(t, cast_left) then
            return true, "unkillable", false
        end
    end
    return false, nil, false
end

-- (ok, why): may a gate start R on `t` now? Force (the force key, or a
-- forced tap) skips the soft reasons and the back-off an abort leaves.
state.r_allowed = function(t, force)
    local blocked, why, hard = state.r_target_blocked(t)
    if blocked and (hard or not force) then return false, why end
    if not force and now() < (state.r_backoff_until[Entity.GetIndex(t)] or 0) then
        return false, "backoff"
    end
    return true, nil
end

-- The aim safety test (v6.15.291). R aims for 2 s (0.5 s with Scepter) and
-- Sniper stands still the whole time, yet every test above looks at the
-- target. After a match on 2026-12-16 Vinicius said Assassinate "is used on
-- dangerous situations". So an automatic R first asks whether Sniper can
-- afford the aim. Any one of these reads holds it:
--   interrupt  an enemy hero can stun, hex, silence, sleep, fear, taunt,
--              hide or push Sniper before the aim ends. What ends a channel
--              also ends a cast point, so his spells come from threat_data's
--              BREAKS_CHANNEL and his items from R_INTERRUPT_ITEMS. The time
--              is Bex's interrupt window (Bex.lua, Interrupt.hero_window):
--              the longest of the cooldown, the time he cannot cast and his
--              walk into the spell's reach, plus its cast point.
--   reach      an enemy hero can walk into his own attack range of Sniper
--              more than R_SAFE_HIT_SPARE_S before the aim ends. He is taken
--              to walk straight at Sniper at his move speed: what he can do,
--              not what he seems to be doing.
--   hit        Sniper's health fell over the last R_SAFE_HP_WINDOW_S at a
--              rate that takes a quarter of what he has left over the aim,
--              or a dive is armed on him.
-- The R's own target is left out of the reach read when R kills it or it is
-- channelling. The peel's target is measured from where the push leaves it,
-- and the hit read is skipped there because the damage came from him
-- (decision K, 2026-12-16, "Only when the aim is safe": after the grenade
-- or Pike, R only if the pushed attacker cannot get back during the aim and
-- no other enemy can reach Sniper). Heroes in fog are not counted. The test
-- is asked before an R starts; an aim already running is left alone, and a
-- spell cast at Sniper during it is the save layer's to answer. The tap and
-- the force key skip the test, and so does the "Safe aim only" switch. The
-- numbers marked [GUESS] wait for the field test.
state.R_SAFE_SLACK_S     = 0.3   -- turn and order delay ahead of the cast point [GUESS]
state.R_SAFE_SCAN_R      = 1600  -- Bex's INTERRUPT_SCAN_R
state.R_SAFE_HIT_SPARE_S = 0.5   -- reaching him in the last 0.5 s leaves no time for a hit [GUESS]
state.R_SAFE_HP_FRAC     = 0.25  -- [GUESS]
state.R_SAFE_HP_WINDOW_S = 1.5   -- [GUESS]
state.R_SAFE_HULLS       = 50    -- two hull radii between the attacker and Sniper
state.R_SAFE_CACHE_S     = 0.1
state.R_BREAKER_REACH_FALLBACK = 600   -- Bex's fallback when no reach can be read [GUESS]
-- Bex's INTERRUPT_ITEMS less Heaven's Halberd: a disarm does not stop a cast.
state.R_INTERRUPT_ITEMS = {
    "item_sheepstick", "item_abyssal_blade", "item_orchid", "item_bloodthorn",
    "item_cyclone", "item_wind_waker", "item_harpoon",
}
state.R_GLOBAL_BREAKERS = { silencer_global_silence = true }
-- Under Sniper's own BKB only these still land (Bex's PIERCES_BKB).
state.R_PIERCES_BKB = {
    axe_berserkers_call = true, bane_fiends_grip = true, batrider_flaming_lasso = true,
    beastmaster_primal_roar = true, rattletrap_hookshot = true, enigma_black_hole = true,
    faceless_void_chronosphere = true, legion_commander_duel = true,
    magnataur_reverse_polarity = true, primal_beast_pulverize = true, pudge_dismember = true,
    pudge_meat_hook = true, spirit_breaker_nether_strike = true, item_abyssal_blade = true,
}
-- KV keys that give a breaker's area, and for one with no cast range how far
-- ahead of him it goes (Bex's Guard.REACH_* lists, read live off the handle).
state.R_BREAKER_AREA_KEYS = {
    "radius", "crush_radius", "stun_radius", "smash_radius", "swipe_radius",
    "epicenter_radius_base", "first_radius", "echo_slam_damage_range",
    "decoy_detonate_radius", "hit_radius", "pounce_radius", "skewer_radius",
    "knockback_radius", "path_radius", "cogs_radius", "impact_radius", "spear_width",
    "projectile_width", "light_strike_array_aoe", "bolt_aoe", "aoe",
}
state.R_BREAKER_AHEAD_KEYS = {
    "smash_distance_from_hero", "max_distance", "pounce_distance",
    "max_travel_distance", "range", "spear_range", "cast_range",
}
state.R_LOCK_STATE_NAMES = {
    any   = { "MODIFIER_STATE_STUNNED", "MODIFIER_STATE_HEXED", "MODIFIER_STATE_NIGHTMARED",
              "MODIFIER_STATE_FROZEN", "MODIFIER_STATE_FEARED", "MODIFIER_STATE_TAUNTED" },
    spell = { "MODIFIER_STATE_SILENCED" },
    item  = { "MODIFIER_STATE_MUTED" },
    walk  = { "MODIFIER_STATE_ROOTED" },
    hit   = { "MODIFIER_STATE_DISARMED" },
}
state.r_lock_sets = {}
state.r_area_cache = {}
state.r_danger_cache = { t = -1, rows = {} }
state.SELF_HP_SLOTS = 16   -- 1.5 s at 10 Hz with room to spare
state.self_hp_ring = { t = {}, hp = {}, head = 0, n = 0 }

-- Longest time left on the `kind` states of `e` (a key of
-- R_LOCK_STATE_NAMES), 0 when none is on. NPC.GetStatesDuration takes a set
-- keyed by state and answers seconds left per state.
state.states_left = function(e, kind)
    local set = state.r_lock_sets[kind]
    if not set then
        set = {}
        local names = state.R_LOCK_STATE_NAMES[kind] or {}
        for i = 1, #names do
            local v = MS[names[i]]
            if v ~= nil then set[v] = true end
        end
        state.r_lock_sets[kind] = set
    end
    if next(set) == nil or not NPC.GetStatesDuration then return 0 end
    local ok, d = pcall(NPC.GetStatesDuration, e, set)
    local left = 0
    if ok and type(d) == "table" then
        for _, v in pairs(d) do
            if type(v) == "number" and v > left then left = v end
        end
    end
    return left
end

-- How far from where he stands one of `e`'s breakers reaches Sniper: cast
-- range plus his cast range bonus plus its area. With no cast range: what
-- the KV gives ahead of him plus its area (Hoof Stomp, Ravage, Skewer), or
-- anywhere for a unit-target spell (Charge of Darkness). Global Silence
-- reaches anywhere. Nothing readable: R_BREAKER_REACH_FALLBACK. The KV part
-- is kept per name and level for 5 s, so a scan does not read 28 keys each
-- time and a talent that widens an area is picked up soon after.
state.r_breaker_reach = function(e, b, name)
    if state.R_GLOBAL_BREAKERS[name] then return math.huge end
    local okl, lvl = pcall(Ability.GetLevel, b)
    lvl = (okl and lvl) or 0
    local kv = state.r_area_cache[name]
    if not kv or kv.lvl ~= lvl or now() - kv.t > 5 then
        kv = { lvl = lvl, t = now(), area = 0, ahead = 0 }
        for i = 1, #state.R_BREAKER_AREA_KEYS do
            kv.area = math.max(kv.area, state.item_kv(b, state.R_BREAKER_AREA_KEYS[i], 0))
        end
        for i = 1, #state.R_BREAKER_AHEAD_KEYS do
            kv.ahead = math.max(kv.ahead, state.item_kv(b, state.R_BREAKER_AHEAD_KEYS[i], 0))
        end
        state.r_area_cache[name] = kv
    end
    local okr, cr = pcall(Ability.GetCastRange, b)
    cr = (okr and type(cr) == "number") and cr or 0
    if cr > 0 then
        local okb, bonus = pcall(NPC.GetCastRangeBonus, e)
        return cr + ((okb and type(bonus) == "number") and bonus or 0) + kv.area
    end
    local okf, beh = pcall(Ability.GetBehavior, b)
    local bits = okf and type(beh) == "number" and math.tointeger(beh)
    local unit_bit = Enum.AbilityBehavior
                     and Enum.AbilityBehavior.DOTA_ABILITY_BEHAVIOR_UNIT_TARGET
    unit_bit = type(unit_bit) == "number" and math.tointeger(unit_bit)
    if bits and unit_bit and (bits & unit_bit) ~= 0 then
        return math.huge
    end
    if kv.ahead + kv.area > 0 then return kv.ahead + kv.area end
    return state.R_BREAKER_REACH_FALLBACK
end

-- Earliest time one of `e`'s breakers can land on Sniper standing `d` away,
-- and its name. `lock` is time he can do nothing whatever his states say
-- (what is left of the peel's push).
state.r_breaker_window = function(e, d, lock)
    lock = lock or 0
    local any = math.max(state.states_left(e, "any"), lock)
    local no_spell = math.max(any, state.states_left(e, "spell"))
    local no_item  = math.max(any, state.states_left(e, "item"))
    local root     = math.max(state.states_left(e, "walk"), lock)
    local okm, ms = pcall(NPC.GetMoveSpeed, e)
    local speed = (okm and type(ms) == "number" and ms > 0) and ms or 300
    local me = state.self_npc
    local immune = me and NPC.HasState(me, MS.MODIFIER_STATE_MAGIC_IMMUNE)
    local best, best_name = math.huge, nil
    for i = 0, 23 + #state.R_INTERRUPT_ITEMS do
        -- 0 to 23 are his ability slots, the rest walk R_INTERRUPT_ITEMS
        local b, name, unable
        if i < 24 then
            local ok, ab = pcall(NPC.GetAbilityByIndex, e, i)
            name = ok and ab and NPCLib.ability_name(ab)
            if name and TD.BREAKS_CHANNEL[name] and (Ability.GetLevel(ab) or 0) > 0 then
                b, unable = ab, no_spell
            end
        else
            name = state.R_INTERRUPT_ITEMS[i - 23]
            b = NPCLib.item(e, name, true)
            unable = no_item
        end
        if b and not (immune and not state.R_PIERCES_BKB[name]) then
            local okc, cd = pcall(Ability.GetCooldown, b)
            cd = (okc and type(cd) == "number") and cd or 0
            local reach = state.r_breaker_reach(e, b, name)
            local walk = (d > reach) and (root + (d - reach) / speed) or 0
            local okp, cp = pcall(Ability.GetCastPoint, b)
            cp = (okp and type(cp) == "number") and cp or 0
            local t = math.max(cd, unable, walk) + cp
            if t < best then best, best_name = t, name end
        end
    end
    return best, best_name
end

-- Seconds before `e` can be hitting Sniper standing `d` away: his walk into
-- his own attack range (after a root), or the time he cannot attack at all,
-- whichever is longer.
state.r_reach_time = function(e, d, lock)
    lock = lock or 0
    local range = effective_attack_range(e) + state.R_SAFE_HULLS
    local okm, ms = pcall(NPC.GetMoveSpeed, e)
    local speed = (okm and type(ms) == "number" and ms > 0) and ms or 300
    local walk = (d > range)
        and (math.max(state.states_left(e, "walk"), lock) + (d - range) / speed) or 0
    local cannot = math.max(state.states_left(e, "any"), state.states_left(e, "hit"), lock)
    return math.max(walk, cannot)
end

-- The gap between Sniper and `t` once the pushes in flight end, and the
-- seconds until they do. The grenade and the Pike push the two apart along
-- the line between them, so each side still under a knockback adds what is
-- left of it at the grenade's push speed (knockback_distance over
-- knockback_duration, 475 over 0.4 s in 7.42a). A push whose end cannot be
-- read adds nothing: the gap is then the one we see.
state.gap_after_push = function(t)
    local d = dist_to(t)
    local g = ability(A.D)
    local dur = state.item_kv(g, "knockback_duration", 0.4)
    local speed = state.item_kv(g, "knockback_distance", 475) / dur
    local function left(u)
        local l = state.mod_time_left(u, "modifier_knockback")
        return (l and l <= dur) and l or 0
    end
    local lt, lm = left(t), left(state.self_npc)
    return d + speed * (lt + lm), math.max(lt, lm)
end

-- Sniper's own health, sampled at 10 Hz from OnUpdateEx into a ring of
-- SELF_HP_SLOTS, so the sampling makes no garbage. A gap over 0.5 s (a
-- reload, a pause) or a death starts the record over.
state.sample_self_hp = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return end
    local r, t = state.self_hp_ring, now()
    local last_t = r.n > 0 and r.t[r.head] or nil
    if last_t and t - last_t < 0.1 then return end
    if last_t and (t - last_t > 0.5 or not Target.IsAlive(me)) then r.n = 0 end
    r.head = r.head % state.SELF_HP_SLOTS + 1
    r.t[r.head], r.hp[r.head] = t, Entity.GetHealth(me) or 0
    r.n = math.min(r.n + 1, state.SELF_HP_SLOTS)
end

-- Health a second Sniper lost over the last R_SAFE_HP_WINDOW_S, heals
-- netted out: the newest sample against the oldest one inside the window.
-- 0 until the record spans half the window.
state.self_hp_loss_rate = function()
    local r = state.self_hp_ring
    if r.n < 2 then return 0 end
    local new_t, new_hp = r.t[r.head], r.hp[r.head]
    local old_t, old_hp
    local i = r.head
    for _ = 1, r.n do
        if new_t - r.t[i] > state.R_SAFE_HP_WINDOW_S then break end
        old_t, old_hp = r.t[i], r.hp[i]
        i = (i - 2) % state.SELF_HP_SLOTS + 1
    end
    if new_t - old_t < state.R_SAFE_HP_WINDOW_S * 0.5 then return 0 end
    return math.max(0, (old_hp - new_hp) / (new_t - old_t))
end

-- Every visible enemy hero near Sniper with his two times, kept for
-- R_SAFE_CACHE_S: the starter asks every tick and the team fight once per
-- candidate. Illusions cannot cast and hit for little, so they are left out;
-- a Meepo clone or a Tempest Double counts.
state.r_danger_rows = function()
    local c = state.r_danger_cache
    local t = now()
    if t - c.t < state.R_SAFE_CACHE_S then return c.rows end
    local rows = {}
    local me = state.self_npc
    local list = me and Entity.GetHeroesInRadius(me, state.R_SAFE_SCAN_R,
                                                 Enum.TeamType.TEAM_ENEMY)
    for i = 1, list and #list or 0 do
        local e = list[i]
        if e and Entity.IsEntity(e) and Target.IsAlive(e) and Target.NotIllusion(e)
           and not Entity.IsDormant(e) then
            local d = dist_to(e)
            local t_int, int_name = state.r_breaker_window(e, d)
            rows[#rows + 1] = { e = e, d = d, t_int = t_int, int_name = int_name,
                                t_reach = state.r_reach_time(e, d) }
        end
    end
    c.t, c.rows = t, rows
    return rows
end

-- (ok, why): may Sniper stand through an automatic R's aim at `t`? `why`
-- names the read that failed: "interrupt:<hero>:<spell or item>",
-- "reach:<hero>", "hit" or "armed:<threat>". `pushed` is set by the peel.
state.r_aim_safe = function(t, pushed)
    local sw = state.menu and state.menu.r_safe_aim
    if sw and not sw:Get() then return true, nil end
    local key = next(state.armed_threats)
    if key then return false, "armed:" .. tostring(key) end
    local t_need = r_cast_point() + state.R_SAFE_SLACK_S
    local me = state.self_npc
    if not pushed and me then
        local hp = Entity.GetHealth(me) or 0
        if hp > 0 and state.self_hp_loss_rate() * t_need >= state.R_SAFE_HP_FRAC * hp then
            return false, "hit"
        end
    end
    local int_t, int_e, int_name = math.huge, nil, nil
    local reach_t, reach_e = math.huge, nil
    local rows = state.r_danger_rows()
    for i = 1, #rows do
        local r = rows[i]
        local ti, name, tr = r.t_int, r.int_name, r.t_reach
        if r.e == t then
            if pushed then
                local gap, push = state.gap_after_push(t)
                ti, name = state.r_breaker_window(t, gap, push)
                tr = state.r_reach_time(t, gap, push)
            else
                tr = math.huge
            end
        end
        if ti < int_t then int_t, int_e, int_name = ti, r.e, name end
        if tr < reach_t then reach_t, reach_e = tr, r.e end
    end
    if int_t < t_need then
        return false, "interrupt:" .. uname(int_e) .. ":" .. tostring(int_name)
    end
    if reach_t < t_need - state.R_SAFE_HIT_SPARE_S then
        return false, "reach:" .. uname(reach_e)
    end
    return true, nil
end

-- The test as a step condition: logs the hold so the field test shows which
-- read stopped the R. The peel's line adds the gap it measured after the
-- push and the push time it saw left.
state.r_aim_step_ok = function(combo, t, pushed)
    local ok, why = state.r_aim_safe(t, pushed)
    if not ok then
        local kv = { combo = combo, target = uname(t), why = why }
        if pushed then
            local gap, push = state.gap_after_push(t)
            kv.gap  = string.format("%.0f", gap)
            kv.push = string.format("%.2f", push)
        end
        tlog(2, "r_aim_hold", kv)
    end
    return ok
end

-- For decision log lines: "-" when the aim is safe or the R is forced.
state.r_danger_tag = function(t, force)
    if force then return "-" end
    local ok, why = state.r_aim_safe(t)
    return ok and "-" or why
end

-- v6.12 Tier 3 #8: monitor an in-progress R cast and abort via DOTA_UNIT_ORDER_STOP
-- if the target becomes unhitable mid-cast (popped Manta/Aeon/BKB, Linkens up,
-- Lotus up, died, went invuln). Pre-cast-resolution STOP refunds mana and
-- does NOT trigger R cooldown (Dota engine: CD starts on cast completion).
-- Saves R's cooldown (20/15/10 s in 7.42a) and its 175 mana per spurious
-- commit. Polled from OnUpdateEx.
local function r_abort_tick()
    if not state.last_r_target then return end
    local r = ability(A.R)
    if not r then return end
    if not Ability.IsInAbilityPhase(r) then
        -- v6.15.230: bounded, spaced R re-issue. v6.15.228's per-frame
        -- re-issue (modeled on a native-only log of the native Sniper
        -- script) fired a fresh queue=false / execute_fast cast on EVERY
        -- tick while R was out of its ability phase. Each one interrupted
        -- R's own pre-cast wind-up from the prior tick, so R never accrued
        -- enough uninterrupted time to enter the phase: a whole bot match
        -- of 0 locks, R "slower than a manual cast". The same per-tick
        -- approach had already been tried and removed once (v6.15.217 to
        -- v6.15.218, where it cancelled D). Now a re-issue fires only as a
        -- genuine retry of a lost cast: at most R_REISSUE_MAX of them, the
        -- Nth not before N*R_REISSUE_SPACING after dispatch, so a retry
        -- never lands on top of an in-progress cast. The first dispatch is
        -- fire_steps'; this only retries. On lock the slip is re-anchored
        -- (see the r_phase_seen transition below).
        if state.last_r_dispatch_t > 0 and not state.r_phase_seen then
            local age = now() - state.last_r_dispatch_t
            local tgt = state.last_r_target
            local tgt_ok = tgt and Entity.IsEntity(tgt)
                               and Target.IsAlive(tgt)
            if tgt_ok and age < state.R_PHASE_START_DEADLINE then
                local n = state.r_reissue_count or 0
                if n < state.R_REISSUE_MAX
                   and age >= (n + 1) * state.R_REISSUE_SPACING
                   and Ability.CastTarget then
                    Ability.CastTarget(r, tgt, false, false, true)
                    state.r_reissue_count = n + 1
                end
                return
            end
            -- Deadline elapsed (or target gone): R never entered its phase.
            tlog(1, "r_cast_never_started", {
                target   = uname(tgt),
                combo    = state.last_r_combo_name or "?",
                age_ms   = string.format("%.0f", age * 1000),
                reissues = state.r_reissue_count or 0,
            })
            state.last_r_target          = nil
            state.last_r_combo_name      = nil
            state.last_r_dispatch_t      = 0
            state.r_cast_protect_until_t = 0
            state.last_layer1_was_r      = false
            state.r_reissue_count        = 0
            return
        end
        -- v6.13 Offense F#1: cast may have completed normally (we'd never
        -- otherwise clear last_r_target, leaving stale state for the next R).
        -- Detect completion: if enough time has passed since dispatch for
        -- the cast to have started AND IsInAbilityPhase is now false, the
        -- cast resolved one way or another. Cast point 2.0s base / 0.5s
        -- Scepter — give 0.6s of slack for pre-step delays.
        -- v6.15.171 (KV-hardcode migration A3): r_cast_point() already
        -- encapsulates the Scepter-aware live cast point — dedup the literal.
        local cast_point = r_cast_point()
        local slack = 0.6
        if state.last_r_dispatch_t > 0
           and (now() - state.last_r_dispatch_t) > (cast_point + slack) then
            tlog(3, "r_target_cleared_completion", {
                target = uname(state.last_r_target),
                combo = state.last_r_combo_name or "?",
            })
            state.last_r_target     = nil
            state.last_r_combo_name = nil
            state.last_r_dispatch_t = 0
            state.r_reissue_count   = 0
        end
        return
    end

    -- v6.15.141 / v6.15.228: R is confirmed in its cast phase. On the
    -- false-to-true transition R has just locked, so the per-frame re-issue
    -- branch above stops (it is gated on not-in-phase). Re-anchor the combo
    -- deferred Q/E by the slip between first dispatch and lock, so a late
    -- lock (after several re-issues) does not let Shrapnel land mid-cast and
    -- cancel R.
    if not state.r_phase_seen then
        local slip = now() - state.last_r_dispatch_t
        tlog(1, "r_cast_locked", {
            combo    = state.last_r_combo_name or "?",
            reissues = state.r_reissue_count or 0,
            slip_ms  = string.format("%.0f", slip * 1000),
        })
        if slip > 0.05 and state.last_r_combo_name then
            for i = 1, #state.pending_steps do
                local p = state.pending_steps[i]
                if p.combo_name == state.last_r_combo_name then
                    p.fire_at = p.fire_at + slip
                end
            end
        end
        state.r_reissue_count = 0
        state.r_phase_start_t = now()
    end
    state.r_phase_seen = true

    local target = state.last_r_target
    if not target or not Entity.IsEntity(target) then return end

    -- The gates' own test (state.r_target_blocked) with the cast point that
    -- is left, so the abort cancels exactly what a gate would refuse now, and
    -- a forced R only for a hard reason. Before v6.15.289 the abort kept its
    -- own list: it cancelled a forced TAP one tick after the player asked
    -- for it, and every R the BKB exception had allowed.
    local cast_left = math.max(0, r_cast_point() - (now() - state.r_phase_start_t))
    local abort, reason, hard = state.r_target_blocked(target, cast_left)
    if not abort or (state.last_r_forced and not hard) then return end

    state.abort_counter = state.abort_counter + 1
    tlog(1, "r_abort", {
        target = uname(target),
        reason = reason,
        combo  = state.last_r_combo_name or "?",
        forced = state.last_r_forced and "y" or "n",
    })

    -- Issue STOP via the existing safe_issue wrapper. No ability/target —
    -- STOP cancels the current ability cast.
    safe_issue {
        hero       = HERO_KEY,
        layer      = "agg",
        intent     = "abort_r_" .. (state.last_r_combo_name or "unk"),
        order_type = UO.DOTA_UNIT_ORDER_STOP,
        unit       = state.self_npc,
    }

    -- Sweep pending_steps: drop any deferred steps belonging to the aborted
    -- combo (e.g., scheduled D in snipe_standard, Q1/Q2/Q3 in snipe_e_r).
    if state.last_r_combo_name then
        local kept = {}
        for i = 1, #state.pending_steps do
            local p = state.pending_steps[i]
            if p.combo_name ~= state.last_r_combo_name then
                kept[#kept + 1] = p
            end
        end
        state.pending_steps = kept
    end

    -- Back this target off (every gate reads it through state.r_allowed),
    -- then re-open the commit window and end the R window, so the brain can
    -- shoot another target at once. Before v6.15.289 the R window ran out on
    -- its own, which was all that kept the combo ticks from sending R
    -- straight back into the Linken's or Lotus that caused the abort.
    if reason ~= "target_dead" then
        state.r_backoff_until[Entity.GetIndex(target)] = now() + state.R_ABORT_BACKOFF_S
    end
    state.last_layer1_t          = 0
    state.last_r_target          = nil
    state.last_r_combo_name      = nil
    state.r_cast_protect_until_t = 0
end

-- Step kinds: "ut" = unit-target, "pt" = point-target, "nt" = no-target.
-- arg: function(ctx) -> arg_value (entity for ut, Vector for pt, nil for nt).
-- cond (optional): function(ctx) -> bool. If returns false, step skipped.
-- delay_s (optional): if present and > 0, the step is SCHEDULED for delayed
-- execution via pending_steps_tick instead of issued immediately. The arg_fn
-- and cond_fn are re-evaluated at fire time with live ctx (current
-- target_pos, current q_charges). Used for:
--   - snipe_standard's D (delay 1.5s — lands during R cast point for BKB lockout)
--   - snipe_e_r's Q2 (delay 2.5s — after R lands, with live target_pos)
--   - snipe_e_r's Q3 (delay 2.8s — staggered after Q2)
-- Returns count of immediate steps that successfully queued; scheduled steps
-- aren't counted (their result is determined later).
local function fire_steps(name, steps, ctx)
    local ok_count = 0
    for i = 1, #steps do
        local step = steps[i]
        -- v6.15.69: resolve dynamic delays once per dispatch.
        local delay = resolve_step_delay(step, ctx)
        if delay > 0 then
            -- Defer: cond_fn and arg_fn re-evaluated at fire time with live
            -- target_pos and q_charges; rest of ctx is dispatch-time snapshot.
            schedule_step(name, step, ctx, delay)
            tlog(3, "step_fire", {
                combo = name, step = step.short or ("s" .. i),
                kind = step.kind, ok = "deferred",
                delay = string.format("%.2f", delay),
            })
        elseif step.cond and not step.cond(ctx) then
            tlog(3, "step_fire", {
                combo = name, step = step.short or ("s" .. i),
                kind = step.kind, ok = "skip", reason = "cond_false",
            })
        else
            local arg = step.arg and step.arg(ctx) or nil
            local intent = name .. "_" .. (step.short or "s" .. i)
            local ok = false
            -- v6.15.36: same-tick subsequent steps need queue=true so the
            -- engine sequences them properly. Without queue=true, step N+1
            -- REPLACES step N in the unit's intent — step N's cast may
            -- get dropped before completing. Observed: grenade_self_kite's
            -- Q step (after D, same tick) had charges_before=3 /
            -- charges_after=3 / fired=n consistently — D's order replaced
            -- Q's or vice versa. With queue=true on the 2nd+ step the
            -- engine chains them (D fires, then Q fires after D resolves).
            -- The first step still uses queue=false to interrupt any
            -- prior action (orbwalk attack etc.) and begin the combo.
            -- v6.15.120: step.no_queue forces queue=false even for a 2nd+
            -- step. Heavy Starter needs E and R issued SAME-TICK as two fresh
            -- queue=false dispatches — E is an instant cast (0 cast point) that
            -- resolves immediately, then R casts. A queue chain (R queued
            -- behind E) makes the 2nd step unreliable (v6.15.103: E-first
            -- queue chain → R 0/6 fired). Only Heavy Starter sets no_queue;
            -- every legacy combo leaves it nil → unchanged behavior.
            local use_queue = (i > 1) and not step.no_queue
            if step.kind == "ut" then
                -- v6.15.220: an inline ut-step casting Assassinate (the `r`
                -- and `tf_r` single-step R finishers) gets execute_fast,
                -- matching the deferred path's issue_cast_target.
                -- execute_fast bypasses internal safety delays so R's order
                -- is processed ahead of the native subsystem orders queued
                -- the same tick (v6.15.95 rationale). Before this, only the
                -- deferred dr-combo R was protected; the inline `r` kill
                -- finisher and `tf_r` raced the flood unaided (v6.15.219
                -- log: starter_r_r 1/2). Scoped to A.R so non-critical ut
                -- casts are not accelerated.
                ok = safe_issue {
                    hero = HERO_KEY, layer = "agg", intent = intent,
                    order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
                    unit = state.self_npc, ability = ability(step.ability),
                    target = arg, queue = use_queue,
                    execute_fast = (step.ability == A.R),
                }
            elseif step.kind == "pt" then
                ok = safe_issue {
                    hero = HERO_KEY, layer = "agg", intent = intent,
                    order_type = UO.DOTA_UNIT_ORDER_CAST_POSITION,
                    unit = state.self_npc, ability = ability(step.ability),
                    position = arg, queue = use_queue,
                }
                -- v6.15.82: log the actual position passed to the cast so
                -- demo tests can verify Q corridor tiling (T2) and adaptive
                -- direction (T3) geometrically from log data alone.
                if ok and arg then
                    tlog(3, "step_cast_pos", {
                        intent = intent,
                        x      = string.format("%.0f", arg.x or 0),
                        y      = string.format("%.0f", arg.y or 0),
                    })
                end
            elseif step.kind == "nt" then
                ok = safe_issue {
                    hero = HERO_KEY, layer = "agg", intent = intent,
                    order_type = UO.DOTA_UNIT_ORDER_CAST_NO_TARGET,
                    unit = state.self_npc, ability = ability(step.ability),
                    queue = use_queue,
                }
            elseif step.kind == "item_self" then
                -- v6.15.19: item self-cast step. step.ability is the item
                -- name string (e.g. "item_hurricane_pike"); we resolve it
                -- via NPCLib.item(state.self_npc,) and route through safe_issue.
                local it = NPCLib.item(state.self_npc,step.ability)
                if it then
                    ok = safe_issue {
                        hero = HERO_KEY, layer = "agg", intent = intent,
                        order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
                        unit = state.self_npc, ability = it,
                        target = state.self_npc, queue = use_queue,
                    }
                end
            elseif step.kind == "item_target" then
                -- v6.15.52 (G10): item cast on enemy target. step.ability is
                -- the item name string. arg is the unit. Used by snipe_standard's
                -- Pike-during-R step — Pike on enemy locks them in airborne for
                -- ~0.4s, holding them in place during R's 2.0s cast point so R
                -- can't miss to mid-cast Manta / movement.
                local it = NPCLib.item(state.self_npc,step.ability)
                if it and arg then
                    ok = safe_issue {
                        hero = HERO_KEY, layer = "agg", intent = intent,
                        order_type = UO.DOTA_UNIT_ORDER_CAST_TARGET,
                        unit = state.self_npc, ability = it,
                        target = arg, queue = use_queue,
                    }
                end
            end
            -- v6.12 Tier 3 #8: track the R-cast target so the abort tick can
            -- monitor for target dispel/invuln/death mid-cast and issue STOP
            -- to refund mana + skip R cooldown. Only set on R unit-target step.
            -- v6.15.90: track per-target Q cast time. q_stack_attacker
            -- and q_corridor_finisher consult this to refuse re-dispatch
            -- on a target that already has a Q zone in flight (zone
            -- duration ~9s after arming). Prevents the user-reported
            -- "Q still stacking on same spot" pattern where multiple
            -- back-to-back dispatches placed multiple Q1s at the same
            -- target_pos. Tracked per dispatch's TARGET (ctx.target),
            -- not per Q position, since the protect window is about
            -- "don't re-place Q on this target while old zone is active."
            if ok and step.ability == A.Q and step.kind == "pt"
               and ctx and ctx.target and Entity.IsEntity(ctx.target) then
                state.last_shrap_on_target_t[Entity.GetIndex(ctx.target)] = now()
            end
            if ok and step.ability == A.R and step.kind == "ut" then
                state.last_r_target     = arg
                state.last_r_combo_name = name
                state.last_r_forced     = step.forced == true
                state.last_r_dispatch_t = now()
                -- v6.15.86: native subsystem orders (orbwalker ATTACK_TARGET,
                -- Hit & Run MOVE) cancel R cast same-tick. cast_verify shows
                -- fired=n + cd_after=0 every snipe_e_r dispatch. Protect the
                -- cast window via OnPrepareUnitOrders veto of non-brain
                -- unit-disrupting orders. Window = R cast point + 0.4s buffer
                -- (cast point sufficient to lock the cast in engine).
                state.r_cast_protect_until_t = now() + r_cast_point() + 0.4
                state.r_phase_seen = false  -- v6.15.141: arm the fast-cancel detector
            end
            -- v6.15.107: per-ability fire-time tracking. state.last_q/e/d/r_t
            -- are read by auto_grenade_tick to gate "don't re-fire
            -- D within 1.5s of a combo D dispatch". Pre-v6.15.107 these fields
            -- were defined (lines 234-237) but never written — vestigial. QA
            -- against v6.15.107 caught the gap. Updated here on every successful
            -- step fire from fire_steps (eager / same-tick combos). Mirror
            -- update in pending_steps_tick for deferred steps.
            if ok then
                if     step.ability == A.Q then state.last_q_t = now()
                elseif step.ability == A.E then state.last_e_t = now()
                elseif step.ability == A.D then state.last_d_t = now()
                elseif step.ability == A.R then state.last_r_t = now()
                end
                -- v6.15.295: a step can note what it did once its order is
                -- out (step.on_fired(ctx, arg)); pending_steps_tick does the
                -- same for deferred steps.
                if step.on_fired then step.on_fired(ctx, arg) end
            end
            if ok then ok_count = ok_count + 1 end
            tlog(3, "step_fire", {
                combo = name, step = step.short or ("s" .. i),
                kind = step.kind, ok = ok and "y" or "n",
            })
            -- v6.15.37: log Sniper state + target geometry + queue state at
            -- the moment each combo step fires. Surfaces failure modes that
            -- the queue=true same-tick fix doesn't cover: silenced/stunned
            -- at fire moment, stale target_pos, queue collision, etc.
            local me = state.self_npc
            if me and Entity.IsEntity(me) then
                local mana = (NPC.GetMana and NPC.GetMana(me)) or 0
                local silenced = NPC.IsSilenced and NPC.IsSilenced(me) and "1" or "0"
                local stunned = NPC.IsStunned and NPC.IsStunned(me) and "1" or "0"
                local channelling = NPC.IsChannellingAbility and NPC.IsChannellingAbility(me) and "1" or "0"
                local q_total, q_self = queue_snapshot()
                local tgt_x, tgt_y, tgt_dist = "-", "-", "-"
                local me_pos = Entity.GetAbsOrigin(me)
                if step.kind == "pt" and arg and arg.x and arg.y and me_pos then
                    -- v6.15.197 (audit B1): native Vector arithmetic.
                    tgt_x = string.format("%.0f", arg.x)
                    tgt_y = string.format("%.0f", arg.y)
                    tgt_dist = string.format("%.0f", arg:Distance2D(me_pos))
                elseif (step.kind == "ut" or step.kind == "item_self")
                       and arg and Entity.IsEntity(arg) and me_pos then
                    local tpos = Entity.GetAbsOrigin(arg)
                    if tpos then
                        tgt_x = string.format("%.0f", tpos.x)
                        tgt_y = string.format("%.0f", tpos.y)
                        tgt_dist = string.format("%.0f", tpos:Distance2D(me_pos))
                    end
                end
                tlog(1, "combo_fire_state", {
                    intent      = intent,
                    ok          = ok and "y" or "n",
                    step_idx    = tostring(i),
                    kind        = step.kind,
                    same_tick   = use_queue and "y" or "n",
                    mana        = string.format("%.0f", mana),
                    silenced    = silenced,
                    stunned     = stunned,
                    channelling = channelling,
                    tgt_x       = tgt_x,
                    tgt_y       = tgt_y,
                    tgt_dist    = tgt_dist,
                    q_total     = tostring(q_total),
                    q_self      = tostring(q_self),
                    -- v6.15.82: surface atk_range_with_e (live, Take Aim
                    -- range bonus dynamic per v6.15.79) so demo Test 12
                    -- can verify L25 Sniper's +400 range vs prior +140
                    -- without computing it from ctx externally.
                    atk_range_e = string.format("%.0f",
                        effective_attack_range(state.self_npc) + take_aim_range_bonus()),
                })
            end
        end
    end
    return ok_count
end

-- v6.15.110 (user feedback from v6.15.109 demo): "R calculations are usually
-- off and not doing the finalization, missing by 1 auto attack. Usually a
-- low value." The brain over-estimates combo damage (or under-estimates
-- target eff_hp) by ~50-150 HP, fires R, and target survives with a sliver.
-- Wasting R's cooldown.
--
-- Likely sources of over-estimate:
--   - rc_2s assumes 2 full seconds of autos with Take Aim; real attack
--     cycle has variance, target may move out of range mid-window
--   - Headshot proc rate is statistical (40% baseline, 100% with Take Aim
--     active) — over a small sample (4-5 autos in 2s) actual procs vary
--   - q_dmg assumes one Q zone fully ticks; target may leave zone early
--
-- Add a flat HP buffer to the kill-check expression so R refuses when
-- gap < buffer. 100 HP ≈ one Sniper auto with Headshot proc and net armor
-- reduction (~150 raw → ~100 net for typical heroes). Catches the "off
-- by 1 auto" miss. Conservative trade: refuses some borderline kills,
-- but a refused R is reusable; a wasted R is gone. This was written when
-- R's cooldown was counted as 110 s. In 7.42a it is 20/15/10 s, and the
-- data lists cooldown_reduction_on_kill 0/5/10, so a wasted R costs far
-- less than this assumed. Whether the buffer stays is the owner's call
-- (BEH B4).
--
-- Applied to all 6 R-using commit_pred kill checks: snipe_e_r, snipe_d_r,
-- snipe_q_r, snipe_standard, snipe_r_only, snipe_channel_punish — 5 of them
-- via the `(eff_hp_check + OVERKILL_BUFFER_HP) <= combo_dmg` pattern, plus
-- snipe_e_r's `will_fire = ...` form in its combo_dmg_breakdown log path.
-- (v6.15.116 doc fix: the prior comment said "5 sites" and omitted
-- snipe_channel_punish — the code always applied the buffer to all 6.)
--
-- If user feedback says "buffer too aggressive" or "too lax", make this
-- a menu slider in v6.15.111+.
--
-- Stored as a state field rather than a top-level local because the brain's
-- main chunk has accumulated close to Lua 5.4's 200-locals-per-function
-- hard limit; a `local OVERKILL_BUFFER_HP = 100` at this point would push
-- it over and crash with "too many local variables" at parse time. Future
-- additions of module-level constants should use the same pattern.
state.OVERKILL_BUFFER_HP = 100
-- v6.15.239: RC_MIN_DAMAGE_FACTOR -- the conservative (min-side) fraction
-- of the autoattack damage window used in the rc_2s kill estimate. Moved
-- from a build_layer1_ctx local to a state constant so kill_confidence can
-- reconstruct the optimistic (full-window) RC for its damage band.
state.RC_MIN_DAMAGE_FACTOR = 0.5

-- v6.15.48 (user directive): corridor Q placement for fleeing targets.
-- 'the corridor might be made on any direction the target is going and
-- the chances of killing are guaranteed or high; IF there is no chance
-- of killing it is better to just let it go than waisting everything.'
-- Kill-chance gate is handled separately by live_q_kill_floor in step
-- cond; this helper only computes WHERE to place the Q. Behavior:
--   • Target engaging or stationary → stack on current position.
--   • Target kiting us (fleeing) AND moving > 200 MS → lead by
--     (movespeed × lead_s) in target's facing direction. Q lands
--     ahead of target's path so they run into the shrap zone.
-- Different lead_s values across Q1/Q2/Q3 build the corridor: tight
-- stack at first Q, spreading lead at subsequent Qs.
-- v6.15.112: lead_target_pos extracted to lib/geometry.lua (Geom.lead_target_pos).
-- Frees 1 local slot from main chunk. Same signature, no behavior change.
-- Sniper.lua callers updated via replace_all.

-- v6.15.73 (LIQUIPEDIA_REF.md, Q ability section): Shrapnel radius is
-- LEVEL-DEPENDENT — 400/425/450/475 at Q level 1/2/3/4.
-- v6.15.168 (KV-hardcode migration #2): radius read LIVE off the Q handle
-- via state.item_kv — Ability.GetLevelSpecialValueFor auto-resolves Q's
-- level, so the value tracks Valve retunes. KV sniper_shrapnel `radius`
-- (confirmed 400/425/450/475). The BY_LEVEL table is the no-handle
-- fallback, a snapshot of the current KV. Behaviour-neutral.
local SHRAP_RADIUS_BY_LEVEL = { 400, 425, 450, 475 }
local function shrap_radius()
    local q = ability(A.Q)
    if not q or not Ability.GetLevel then return 450 end
    local lvl = Ability.GetLevel(q) or 0
    if lvl < 1 then return 450 end
    local fb = SHRAP_RADIUS_BY_LEVEL[math.max(1, math.min(4, lvl))] or 450
    return state.item_kv(q, "radius", fb)
end

-- v6.15.79 (LIQUIPEDIA_REF.md, Take Aim section): passive attack range
-- bonus is LEVEL-DEPENDENT — 160/240/320/400 at E level 1/2/3/4. v6.11
-- through v6.15.78 used hardcoded +140 which was conservative at L1 but
-- severely under-counted late game (+260u missing at L4). Affects
-- atk_range_with_e in build_layer1_ctx and project_target_state's
-- in_atk_range check. Returns 0 if E is unlearned.
-- take_aim_range_bonus forward-declared at top (line ~55) so callers above
-- this line resolve correctly; this is the assignment.
-- v6.15.168 (KV-hardcode migration #2): bonus read LIVE off the E handle
-- via state.item_kv. KV sniper_take_aim `passive_attack_range_bonus`
-- (confirmed 160/240/320/400). BY_LEVEL is the no-handle fallback.
-- Behaviour-neutral.
local TAKE_AIM_RANGE_BY_LEVEL = { 160, 240, 320, 400 }
take_aim_range_bonus = function()
    local e = ability(A.E)
    if not e or not Ability.GetLevel then return 140 end
    local lvl = Ability.GetLevel(e) or 0
    if lvl < 1 then return 0 end
    local fb = TAKE_AIM_RANGE_BY_LEVEL[math.max(1, math.min(4, lvl))] or 140
    return state.item_kv(e, "passive_attack_range_bonus", fb)
end

-- v6.15.79: overkill margin constant for snipe_e_r's init-bypass gate
-- (v6.15.77 cleanup-vs-initiation hard refusal). Promoted to module-level
-- so future iterations can tune without code archaeology.
local COMBO_OVERKILL_MARGIN = 1.3

-- v6.15.81 (LIQUIPEDIA_REF.md, Take Aim section): self-MS-slow detection.
-- Take Aim active slows Sniper's own movement while up — Sniper loses
-- kiting capability during the active window — saves and positioning
-- decisions should know about this vulnerability. Returns
-- (active_bool, slow_pct_number).
-- v6.15.168 (KV-hardcode migration #2): slow magnitude read LIVE off the
-- E handle via state.item_kv (KV sniper_take_aim `slow`). The old
-- per-level table {45,40,35,30} had ROTTED — the live KV `slow` is now a
-- flat value (snapshot 65). The live read self-corrects to the current
-- patch regardless. slow_pct is informational only — it feeds the
-- save_take_aim_active / self_ms_slow_pct logs, no combat decision — so
-- this is behaviour-neutral in combat (only the logged number changes).
self_take_aim_state = function()
    local me = state.self_npc
    if not me or not NPC.HasModifier then return false, 0 end
    -- v6.15.147 (user confirmed, full-test C2: Take Aim is NEVER up in
    -- teamfights yet the `ta` diagnostic logged y on every tick): the old
    -- check `HasModifier(..._active) OR HasModifier(modifier_sniper_take_aim)`
    -- matched the second name on EVERY tick — `modifier_sniper_take_aim` is
    -- Take Aim's ALWAYS-ON passive (attack-range) modifier, not the active
    -- buff. So self_take_aim_state was stuck true, and the teamfight E
    -- archetypes (the only ones gated on `not self_take_aim_active`) never
    -- fired. Check ONLY the active-buff modifier. If that name is wrong in a
    -- future patch this returns false (E may over-cast — harmless, E's own
    -- cooldown limits it) rather than stuck-true (E never casts at all).
    -- v6.15.303: and it was wrong. The owner's run of v6.15.298 showed the
    -- buff as modifier_sniper_take_aim_bonus, 3 s, at each of the brain's
    -- four Take Aims, and modifier_sniper_take_aim_active never, so this
    -- read false all game. The R finisher's pre-chip then counted Take Aim's
    -- active range as Sniper's own for its 3 s (the flicker v6.15.180 was
    -- written to stop), and the ta= and save_take_aim_active lines never
    -- showed it.
    local active = NPC.HasModifier(me, state.TAKE_AIM_BUFF)
    if not active then return false, 0 end
    return true, state.item_kv(ability(A.E), "slow", 65)
end

-- Take Aim only where it can pay. Its active adds attack range (7.42a:
-- 75/150/225/300) and makes every attack a headshot for 3 s, and it slows
-- Sniper by 65% for those 3 s. Cast at a hero who stays beyond that range,
-- it runs out with no attack landed and leaves Sniper slow, and the native
-- positioning walks him toward the hero (the v6.15.126 demo, see the R
-- finisher in starter_tick). The owner's field report (2026-12-16) was that
-- Take Aim is "mostly lost due the distance". Every Take Aim step now asks
-- state.take_aim_ok (the teamfight steps state.take_aim_reach_any) before
-- it fires.
state.TAKE_AIM_ACTIVE_RANGE_BY_LEVEL = { 75, 150, 225, 300 }
state.TAKE_AIM_BUFF = "modifier_sniper_take_aim_bonus"   -- the 3 s buff, 7.42a
state.TAKE_AIM_LEAD_S     = 2.0   -- the hero must still be in reach this far ahead, most of Take Aim's 3 s
state.TAKE_AIM_R_MARGIN_S = 0.25  -- slack for R's turn and dispatch when Take Aim must outlast R's flight

-- Sniper's attack range once Take Aim's active is up: the range he has now
-- plus the active bonus when it is not up yet. effective_attack_range holds
-- the active bonus while it is up (the v6.15.180 demo saw it jump by 300).
-- Whether it also holds the passive bonus is not settled (older code adds
-- take_aim_range_bonus on top of it), so the range is never taken below
-- base plus passive; when the API does hold it, the max changes nothing.
-- v6.15.303: the side for the active being up never ran before (see
-- self_take_aim_state), and as written it dropped the active bonus from
-- that floor. Up, the floor is base plus passive plus active.
state.take_aim_attack_range = function()
    local me = state.self_npc
    local floor_range = (me and NPC.GetAttackRange(me) or 550)
                        + take_aim_range_bonus()
    local e = ability(A.E)
    local lvl = (e and Ability.GetLevel(e)) or 0
    local active = 0
    if lvl >= 1 then
        local fb = state.TAKE_AIM_ACTIVE_RANGE_BY_LEVEL[math.min(4, lvl)]
        active = state.item_kv(e, "active_attack_range_bonus", fb)
    end
    if self_take_aim_state() then
        return math.max(effective_attack_range(me), floor_range + active)
    end
    return math.max(effective_attack_range(me), floor_range) + active
end

-- (in_reach, why, distance, range): is enemy hero `t` inside that range
-- now, and still inside at its spot predicted TAKE_AIM_LEAD_S ahead? A hero
-- walking out of range is "leaving"; one walking in is let through a later
-- tick, once he is inside. Distance is centre to centre, like every other
-- range test here. A hero in the fog does not count.
state.take_aim_reach = function(t)
    if not (t and Entity.IsEntity(t) and Target.IsAlive(t)) then return false, "no_target" end
    if Entity.IsDormant and Entity.IsDormant(t) then return false, "fogged" end
    local range = state.take_aim_attack_range()
    local d = dist_to(t)
    if not (d and d <= range) then return false, "out_of_reach", d, range end
    local p = state.predict_pos(t, state.TAKE_AIM_LEAD_S)
    local me_pos = Entity.GetAbsOrigin(state.self_npc)
    if p and me_pos and p:Distance2D(me_pos) > range then
        return false, "leaving", d, range
    end
    return true, nil, d, range
end

-- (ok, why, distance, range) for a Take Aim aimed at the combo target `t`:
-- in reach, and no dive armed on Sniper. The dive rule is the teamfight's
-- own (v6.15.158: Take Aim's slow makes the dive land), now asked by every
-- Take Aim step.
state.take_aim_ok = function(t)
    if next(state.armed_threats) then return false, "dive_armed" end
    return state.take_aim_reach(t)
end

-- "y", or why a Take Aim on `t` would not pay now; for the log lines.
state.take_aim_tag = function(t)
    local ok, why = state.take_aim_ok(t)
    return ok and "y" or (why or "n")
end

-- Will Take Aim, cast now, still be up when an R sent `r_delay` seconds
-- later lands on `t`? R's instant attack is then a sure headshot, which the
-- tap's damage model (dmg_e_r) counts on. Without Scepter (2 s cast point)
-- that holds out to about 1600 units; with it, to any R range.
state.take_aim_outlasts_r = function(t, r_delay)
    local dur = state.item_kv(ability(A.E), "duration", 3)
    return (r_delay or 0) + state.r_land_in(t) + state.TAKE_AIM_R_MARGIN_S <= dur
end

-- The condition of a Take Aim step aimed at the combo target `t`. Logs
-- take_aim_skip (verbosity 2) with the reason when it holds a ready E back.
state.take_aim_step_ok = function(combo, t)
    local ok, why, d, range = state.take_aim_ok(t)
    if not ok then
        tlog(2, "take_aim_skip", {
            combo = combo, target = uname(t), reason = why or "?",
            d = d and string.format("%.0f", d) or "?",
            range = range and string.format("%.0f", range) or "?",
        })
    end
    return ok
end

-- (in_reach, hero): the teamfight form. Sniper's autos follow the built-in
-- orb walker, not the brain, so any enemy hero of the fight inside the
-- range will do.
state.take_aim_reach_any = function(heroes)
    for i = 1, #(heroes or {}) do
        local h = heroes[i]
        if h and Target.NotClone(h) and Target.NotIllusion(h)
           and state.take_aim_reach(h) then
            return true, h
        end
    end
    return false, nil
end

-- ─── COMBOS (R-commit) ────────────────────────────────────────────────────

-- v6.10 G4: detect a cluster of enemies near the target (for Scepter AoE R).
-- Scepter R becomes 400-radius AoE crit attack at 0.5s cast. Worth firing
-- when ≥2 enemies are within ~400u of each other AND at most 1 has BKB up.
----------------------------------------------------------------------------
-- v6.15.118 — adaptive-engagement combo-key core
----------------------------------------------------------------------------
-- The combo key classifies the engagement and dispatches an archetype:
--   TAP  (press+release < COMBO_TAP_MAX_S) → Heavy Starter: E+R fire-on-
--         command, minimal gates, no kill check — the player decided.
--   HOLD → Starter (1-2 enemies) or Team Fight (3+) per the classifier.
-- v6.15.118 shipped the tap/hold detection, classifier and routing; the
-- Starter per-tick adaptive loop (v6.15.119+) and Team Fight mode (v6.15.120+)
-- are the HOLD bodies. Entry points use the state.X pattern — no top-level
-- local slots (Lua 5.4 200-locals limit, see lesson 7).

-- v6.15.127: smoothed-velocity target prediction. The v6.15.125 model read
-- the engine's INSTANTANEOUS velocity (m_vecVelocity) — accurate but noisy
-- tick-to-tick (a target mid-turn, attack-move micro-stutter, one jittery
-- sample), so consecutive chip-Q predictions jittered and the zones still
-- overlapped on moving targets. sample_velocities() records each nearby enemy
-- hero's position every tick into a short ring buffer; predict_pos() derives a
-- velocity by averaging the position delta over the whole buffer (~0.33s),
-- which smooths the jitter → steadier Q placement. A filtering improvement,
-- not a different predictor.
state.sample_velocities = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return end
    local list = Entity.GetHeroesInRadius(me, 3200, Enum.TeamType.TEAM_ENEMY)
    if not list then return end
    local t = now()
    state.attacking_seen_t = state.attacking_seen_t or {}
    for i = 1, #list do
        local h = list[i]
        if h and Entity.IsEntity(h) and Target.IsAlive(h) then
            local idx = Entity.GetIndex(h)
            local pos = Entity.GetAbsOrigin(h)
            -- v6.15.135: latch the last tick this enemy was mid-attack-
            -- animation. NPC.IsAttacking is true only for the ~0.3s swing of
            -- each ~1.4s attack cycle, so a single-tick read flickers — the
            -- `committed` classifier in starter_tick latches over
            -- COMMITTED_ATTACK_WINDOW_S using this stamp.
            if idx and NPC.IsAttacking and NPC.IsAttacking(h) then
                state.attacking_seen_t[idx] = t
            end
            if idx and pos then
                local buf = state.vel_hist[idx]
                if buf and #buf > 0 then
                    local last = buf[#buf]
                    local gap_dt = t - last.t
                    -- a >0.25s gap means the target was out of vision/range —
                    -- restart the buffer so velocity isn't computed across it.
                    if gap_dt > 0.25 then
                        buf = nil
                    else
                        -- v6.15.194 (audit #2): per-tick displacement above
                        -- what any hero could traverse on foot = a teleport
                        -- or blink discontinuity (Blink Dagger, TP, Pounce,
                        -- Phantom Strike, Tricks of the Trade, etc.). Without
                        -- this guard the pre-blink sample stays in the buffer
                        -- and predict_pos derives a phantom 3000+ u/s
                        -- velocity for the next ~0.33s — Q/D zones lead 1.5s
                        -- along the bogus vector, well off the target's real
                        -- post-blink position. 700 u/s is a generous foot-
                        -- speed cap (capped MS 550 + Drums/Phase/etc.),
                        -- comfortably under any blink and comfortably over
                        -- any legitimate movement. +0.05s slack absorbs tick
                        -- jitter.
                        local dx, dy = pos.x - last.x, pos.y - last.y
                        local cap = 700 * (gap_dt + 0.05)
                        if (dx * dx + dy * dy) > (cap * cap) then
                            buf = nil
                        end
                    end
                end
                if not buf then buf = {}; state.vel_hist[idx] = buf end
                buf[#buf + 1] = { t = t, x = pos.x, y = pos.y }
                while #buf > state.VEL_HIST_N do table.remove(buf, 1) end
            end
        end
    end
end

-- Predicted target position `lead_s` seconds ahead, using the smoothed
-- velocity from sample_velocities()' buffer. Falls back to the stateless
-- Geom.lead_target_pos (instantaneous m_vecVelocity) when there is no usable
-- history. Returns nil only for an invalid target (callers do `... or fb`).
state.predict_pos = function(target, lead_s)
    if not target or not Entity.IsEntity(target) then return nil end
    local tpos = Entity.GetAbsOrigin(target)
    if not tpos then return nil end
    local idx = Entity.GetIndex(target)
    local buf = idx and state.vel_hist[idx]
    if buf and #buf >= 2 then
        local newest, oldest = buf[#buf], buf[1]
        local dt = newest.t - oldest.t
        if dt >= 0.05 and (now() - newest.t) < 0.25 then
            local vx = (newest.x - oldest.x) / dt
            local vy = (newest.y - oldest.y) / dt
            -- v6.15.197 (audit B5): stationary floor 5 u/s -> 60 u/s.
            -- The 5 u/s gate (25 squared) let path-spline drift on a
            -- held-position hero (idle micro-motion, target-attacking
            -- shuffle) register as movement, so Q led 1.5 s along a
            -- ~5-50 u/s phantom vector and landed tens of units off the
            -- actual stationary target. 60 u/s (3600 squared) cleanly
            -- separates spline drift (well under) from legitimate move
            -- (~200+ u/s base MS).
            if (vx * vx + vy * vy) > 3600 then  -- smoothed speed > 60 u/s
                return Vector(tpos.x + vx * lead_s,
                              tpos.y + vy * lead_s, tpos.z)
            end
            return tpos  -- smoothed velocity ≈ 0 → stationary, no lead
        end
    end
    -- v6.15.197 (audit B6): the first-sight fallback (vel_hist <2 samples)
    -- falls through to Geom.lead_target_pos which uses instantaneous
    -- m_vecVelocity. A target that just entered vision while mid-attack-
    -- shuffle / mid-blink-settle has a non-zero m_vecVelocity and yields
    -- a bad lead exactly when prediction matters (alpha-strike Q). If the
    -- target is currently in a hard-CC state (stunned / rooted / frozen)
    -- its real velocity is zero — return current pos directly. Belt-and-
    -- suspenders after v6.15.194 #2's blink-buffer invalidation, since
    -- this path is the buffer-empty case that #2 doesn't cover.
    if NPC.HasState and (
          NPC.HasState(target, MS.MODIFIER_STATE_STUNNED)
       or NPC.HasState(target, MS.MODIFIER_STATE_ROOTED)
       or NPC.HasState(target, MS.MODIFIER_STATE_FROZEN)) then
        return tpos
    end
    -- v6.15.225: cap the buffer-empty fallback lead at foot speed.
    -- Geom.lead_target_pos reads instantaneous m_vecVelocity; for a target
    -- mid-displacement (Concussive Grenade knockback etc.) that is the
    -- knockback velocity, a 2000+ u/s phantom that threw the dr-combo D
    -- ~600u past the attacker. The vel_hist path is per-tick capped
    -- (v6.15.194); this fallback was not, and v6.15.197's CC-state guard
    -- above covers stun/root/freeze, not forced movement.
    local lp = Geom.lead_target_pos(target, state.self_npc, lead_s)
    if not lp then return tpos end
    local lx, ly = (lp.x or 0) - tpos.x, (lp.y or 0) - tpos.y
    local cap = 700 * lead_s
    if (lx * lx + ly * ly) > cap * cap then return tpos end
    return lp
end

-- v6.15.128 / v6.15.254: optimal Concussive Grenade (D) placement for the
-- dr combo. D knocks units in its blast AWAY from the grenade's centre, so
-- the cast point determines push direction. The right placement depends on
-- target range:
--
-- * Close-range (dist <= 750u, both Sniper and attacker fit in the 375u
--   self-push radius of a midpoint cast): MIDPOINT between Sniper and
--   attacker. Both get knocked back 475u from the midpoint -- attacker
--   pushed away from Sniper, Sniper pushed away from attacker -- total
--   mutual separation ~1000u. Same geometry as auto_grenade close-mode
--   and v6.15.252 grenade_at_caster. Pre-v6.15.254 the 300u-inward
--   formula `g = max(0, dist-300)` clamped to 0 for any dist<300,
--   casting AT Sniper's own position -- both in blast but Sniper push
--   from a zero-vector cast is engine-fallback random/facing. The
--   "weird D position" the user reported for combo D in PA scenarios
--   was this clamp-to-zero.
--
-- * Long-range (dist > 750u, Sniper not in self-push radius of a
--   midpoint): legacy 300u-inward placement. attacker sits at the FAR
--   edge of the blast and is shoved straight away from Sniper. Sniper
--   is outside the blast so not pushed. Clamped to D's cast range.
--
-- Returns target_pos as a safe fallback.
--
-- v6.15.254: removed the v6.15.248 danger-aware rotation block per
-- user direction ("over-engineering: if D is cast on the right position
-- sniper will turn himself alone without intervention"). The midpoint
-- baseline IS the right position; the engine handles Sniper's turn to
-- face cast_pos automatically. The shared turn-cost factor in
-- danger_at_pos was making the helper pick rotated angles even in 1v1,
-- producing "seems random" cast positions. The factor stays in place
-- for blink_escape_position and self_push_reposition where the active
-- direction pick is structurally appropriate.
state.optimal_d_pos = function(c)
    local me = state.self_npc
    local mp = (me and Entity.IsEntity(me)) and NPCLib.origin(me) or nil
    -- v6.15.161: lead the attacker's movement. dr_peel is an IMMEDIATE step,
    -- so c.target_pos is the dispatch-time snapshot — but D has a cast point +
    -- humanizer delay + projectile travel before it lands. Against a moving
    -- attacker (PA chasing a Hit&Run-kited Sniper) the grenade was landing
    -- behind them, so the knockback shoved them sideways / the wrong way.
    -- Predict where the attacker will be at grenade-impact; fall back to the
    -- dispatch snapshot if prediction is unavailable.
    local tp = (c and c.target
                and state.predict_pos(c.target, state.D_PEEL_LEAD_S))
            or (c and c.target_pos)
    if not mp or not tp then return tp end
    local dx, dy = (tp.x or 0) - (mp.x or 0), (tp.y or 0) - (mp.y or 0)
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 1 then return tp end
    local GRENADE_RADIUS = 375
    if d <= GRENADE_RADIUS * 2 then
        -- close-range: midpoint. Both in blast, both pushed apart.
        return Vector((mp.x + tp.x) * 0.5, (mp.y + tp.y) * 0.5, mp.z or 0)
    end
    -- long-range: 300u-inward placement (legacy v6.15.128 geometry).
    local cast_d = (c.cast_d and c.cast_d > 0) and c.cast_d or 600
    local g = d - state.D_PEEL_OFFSET
    if g > cast_d then g = cast_d end
    return Vector(mp.x + dx / d * g, mp.y + dy / d * g, mp.z or 0)
end

-- Classifier: count alive, real enemy heroes within COMBO_CLASSIFY_RADIUS of
-- Sniper. 3+ → Team Fight, 1-2 → Starter.
state.count_engaged_enemies = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return 0 end
    local list = Entity.GetHeroesInRadius(me, state.COMBO_CLASSIFY_RADIUS,
                                          Enum.TeamType.TEAM_ENEMY)
    if not list then return 0 end
    local count = 0
    for i = 1, #list do
        local h = list[i]
        if h and Target.IsAlive(h) and Target.NotClone(h)
           and Target.NotIllusion(h) then
            count = count + 1
        end
    end
    return count
end

-- Heavy Starter (TAP): E first, then R 0.1s later (v6.15.229). This
-- header used to describe the R-first order of v6.15.103, which v6.15.229
-- replaced; the comment on the steps below has that history.
-- With E cast, Take Aim is still active at R impact for the 100% headshot
-- on the physical instance. Fire-on-command: minimal gates only, NO commit_pred kill
-- check — the player tapped, they meant it. force_key bypasses the mana /
-- range / magic-immune gates (R and E still have to be off cooldown).
state.heavy_starter_tick = function(force)
    if not self_alive_ok() then return end
    -- Target: the top valuation candidate (baseline-hint-aware — the player's
    -- cursor target is promoted to slot 1). Fall back to the nearest enemy
    -- hero so a long-range tap past the 1500u candidate scan still initiates.
    local target
    local c1 = state.candidates and state.candidates[1]
    if c1 and c1.target and Entity.IsEntity(c1.target)
       and Target.IsAlive(c1.target) then
        target = c1.target
    else
        local me = state.self_npc
        local list = me and Entity.GetHeroesInRadius(me, 3500,
                                Enum.TeamType.TEAM_ENEMY) or nil
        local best_d
        if list then
            for i = 1, #list do
                local h = list[i]
                if h and Target.IsAlive(h) and Target.NotClone(h)
                   and Target.NotIllusion(h) then
                    local hd = dist_to(h)
                    if hd and (not best_d or hd < best_d) then
                        best_d, target = hd, h
                    end
                end
            end
        end
    end
    if not target then
        tlog(1, "heavy_starter", { decision = "refuse", reason = "no_target" })
        return
    end

    local ctx = build_layer1_ctx(target, 0)
    -- v6.15.174: E+R tap damage-calc log. The TAP fires R on command and
    -- deliberately skips the kill check — the player may tap to poke, to
    -- interrupt a channel, or to secure a kill ("several applications"), so
    -- the brain commits without a kill gate. This logs what the damage model
    -- WOULD predict so the calc can be back-checked: dmg_e_r = R with Take
    -- Aim active (100% headshot — what the tap delivers when E fires),
    -- dmg_r_only = R alone (E on cooldown, 40% headshot). Both raw HP,
    -- comparable to cast_outcome hp_delta. Emitted BEFORE the ready_r gate,
    -- so it appears on every tap attempt regardless of cooldown — ready_r /
    -- ready_e show the live CD state (this is how to confirm the damage calc
    -- runs unconditionally, not only when R is off cooldown).
    local tap_e = r_kill_prediction and r_kill_prediction(target, true)
    local tap_r = r_kill_prediction and r_kill_prediction(target, false)
    -- v6.15.290: the tap's E goes out only where it pays: the target stays
    -- inside Take Aim's attack range (state.take_aim_ok), or R lands while
    -- Take Aim is still up, a sure headshot on R's instant attack. Never
    -- with a dive armed. Otherwise E stays ready and Sniper is not slowed
    -- for nothing. The log, the mana floor, the E step and tap_pending all
    -- read this one answer.
    local e_why = "not_ready"
    if ctx.ready_e then
        local ok, why = state.take_aim_ok(target)
        if ok then
            e_why = "reach"
        elseif why ~= "dive_armed" and state.take_aim_outlasts_r(target, 0.1) then
            e_why = "outlasts_r"
        else
            e_why = why or "n"
        end
    end
    local e_pays = (e_why == "reach" or e_why == "outlasts_r")
    do
        local e_fires = e_pays
        local actual  = e_fires and tap_e or tap_r
        tlog(1, "tap_combo", {
            target     = uname(target),
            tgt_hp     = string.format("%.0f", Entity.GetHealth(target) or 0),
            ready_r    = ctx.ready_r and "y" or "n",
            ready_e    = ctx.ready_e and "y" or "n",
            e_fires    = e_fires and "y" or "n",
            e_why      = e_why,
            dmg_e_r    = tap_e and string.format("%.0f", tap_e.pred_raw) or "?",
            dmg_r_only = tap_r and string.format("%.0f", tap_r.pred_raw) or "?",
            would_kill = actual and (actual.kill and "y" or "n") or "?",
        })
    end
    -- Hard requirement: R must be castable (ready_r accounts for the R-cast-
    -- in-flight protect window). v6.15.135 (user, v6.15.134 demo: "tap combo
    -- to force R took several tries"): E is NO LONGER a hard requirement —
    -- the demo refused the tap 19/20 times with ready_r=y, ready_e=n (E on its
    -- cooldown, 22/20/18/16 s in 7.42a). The TAP is "fire R on command"; E
    -- (Take Aim) is a damage buff, nice-to-have, not mandatory. E is now a
    -- conditional step (fires only if ready); R fires regardless of E.
    if not ctx.ready_r then
        tlog(1, "heavy_starter", {
            decision = "refuse", reason = "not_ready", target = uname(target),
            ready_r = ctx.ready_r and "y" or "n",
            ready_e = ctx.ready_e and "y" or "n",
        })
        return
    end
    -- Minimal gates (skipped on force): mana for R (+E only if E will fire),
    -- in R cast range, not magic-immune.
    if not force then
        -- v6.15.171 (KV-hardcode migration A5): Take Aim KV mana is 50, not
        -- 35 — the old fallback under-budgeted E by 15 mana if GetManaCost
        -- ever returned nil.
        local e_cost = ability(A.E) and (Ability.GetManaCost(ability(A.E)) or 50) or 50
        local r_cost = ability(A.R) and (Ability.GetManaCost(ability(A.R)) or 175) or 175
        -- v6.15.135: E contributes to the mana floor only if it will actually
        -- fire (e_pays since v6.15.290); otherwise the tap is R-only and
        -- needs only r_cost.
        local need = r_cost + (e_pays and e_cost or 0)
        local reason
        if     ctx.mana < need     then reason = "mana"
        elseif ctx.d > ctx.cast_r  then reason = "out_of_range"
        end
        if reason then
            tlog(1, "heavy_starter", {
                decision = "refuse", reason = reason, target = uname(target),
            })
            return
        end
    end
    -- The R-blocked test every R gate asks (state.r_allowed). It holds the
    -- magic-immune check this tap used to make, and a forced tap skips its
    -- soft reasons, so the abort leaves a forced R alone too.
    local r_ok, r_block = state.r_allowed(target, force)
    if not r_ok then
        tlog(1, "heavy_starter", {
            decision = "refuse", reason = r_block, target = uname(target),
        })
        return
    end

    -- v6.15.229: E immediate, R deferred 0.1s, the dr-combo shape. The
    -- same-tick E+R of v6.15.119-.228 was chronically fragile (gotchas #48
    -- and #103, the v6.15.120 saga, v6.15.223 no_fast, and finally
    -- v6.15.228 per-frame re-issue stomping E): a queue=false R issued
    -- alongside E can replace E before it casts. Deferring R ends that
    -- collision class. E fires alone on the tap; R dispatches 0.1s later
    -- (E, an instant cast, is long done by then); the v6.15.228 per-frame
    -- re-issue then makes the deferred R reliable, which is exactly what
    -- v6.15.119 lacked when it found a deferred R got cancelled.
    -- heavy_starter is now structurally identical to the dr combo, so an
    -- R-dispatch change cannot single it out again. E stays cond-gated on
    -- ready_e (v6.15.135): on E cooldown the step skips and R fires alone.
    -- Since v6.15.290 it asks e_pays, which holds ready_e (see above).
    local steps = {
        { ability = A.E, kind = "nt", short = "e",
          cond = function(c) return e_pays end },
        { ability = A.R, kind = "ut", short = "r", delay_s = 0.1,
          forced = force,
          cond = function(c) return state.r_allowed(c.target, force) end,
          arg = function(c) return c.target end },
    }
    tlog(1, "heavy_starter", {
        decision = "fire", target = uname(target),
        force = force and "y" or "n",
    })
    state.last_layer1_intent = "heavy_starter:" .. uname(target)
    state.l1_counter = state.l1_counter + 1
    if force then state.force_counter = state.force_counter + 1 end
    state.last_refusal = nil
    -- v6.15.174: hand the tap damage prediction to the issue choke point so
    -- the TAP R's cast_outcome line carries the predicted E+R damage next to
    -- the HP actually removed. Read-and-cleared by issue on the next R cast.
    state.tap_pending = {
        t          = now(),
        e_fires    = e_pays,
        dmg_e_r    = tap_e and tap_e.pred_raw or nil,
        dmg_r_only = tap_r and tap_r.pred_raw or nil,
    }
    fire_steps("heavy_starter", steps, ctx)
    state.last_layer1_t     = now()
    state.last_layer1_was_r = true   -- R combo → 2.5s commit lock
    state.engaged_target    = target
    state.engaged_target_t  = now()
end

-- HOLD-mode dispatch — the STARTER per-tick adaptive engagement loop
-- (HOLD, 1-2 enemies). v6.15.121. Every tick the key is
-- held, this re-appraises the engaged target (subject to the dispatch
-- throttle) and picks ONE archetype:
--   killable + engaged (committed / in attack range) + R worth it → D+R+E
--   killable + engaged but R unavailable / point-blank            → D (lock)
--   killable + fleeing + R alone kills                            → R
--   not yet killable                                              → Q1+E chip
-- Per-tick re-evaluation IS the state machine: a target that commits mid-chip
-- escalates to D+R on the next off-throttle tick with no explicit phase var.
-- R-range discipline: R only fires at ≥70% of (Take-Aim) attack range — a
-- point-blank target is right-clicked down, not ulted. rc_2s is discounted
-- (user demo: the 2s-of-autos estimate over-counts, R misses by ~1 auto).
-- ========================================================================
-- dr-combo shared helpers (v6.15.221). The D+R+Q+E close-gap "defensive
-- ultimate" runs in BOTH starter_tick (1-2 enemies) and teamfight_tick (3+):
-- in a teamfight the enemy team commonly dives Sniper directly, and the peel
-- combo must answer that, but ONLY for a committed attacker. These helpers
-- are the single source of truth so the two ticks cannot drift.
-- ========================================================================

-- Global chip/dr/tf-Q zone-coverage check. Hoisted to module scope in
-- v6.15.221 (was a local inside starter_tick) so build_dr_steps can use it.
-- Zones do NOT stack (v6.15.79); the gate is GLOBAL (state.starter_q_track,
-- recent Q placements, v6.15.131) and compares the NEW Q's intended spot.
state.q_spot_covered = function(p)
    if not p then return false end
    -- v6.15.195 (audit A5): live Q radius (Q4 KV is 475u; the prior 400u
    -- constant let zones overlap).
    local cr  = shrap_radius() or state.STARTER_Q_COVER_R
    local cr2 = cr * cr
    for i = 1, #state.starter_q_track do
        local trk = state.starter_q_track[i]
        if (now() - trk.t) < state.STARTER_Q_ZONE_LIFE then
            local dx = (p.x or 0) - trk.x
            local dy = (p.y or 0) - trk.y
            if (dx * dx + dy * dy) < cr2 then return true end
        end
    end
    return false
end

-- v6.15.295: add a Shrapnel placement to the coverage list and drop the
-- entries older than a zone's life. The dr's Shrapnel step calls it when its
-- order goes out (build_dr_steps).
state.q_track_add = function(pos)
    if not pos then return end
    local kept = {}
    for i = 1, #state.starter_q_track do
        local e = state.starter_q_track[i]
        if (now() - e.t) < state.STARTER_Q_ZONE_LIFE then kept[#kept + 1] = e end
    end
    kept[#kept + 1] = { x = pos.x or 0, y = pos.y or 0, t = now() }
    state.starter_q_track = kept
end

-- Is `target` a COMMITTED attacker on Sniper: attacking him, close, not
-- kiting. `ectx` is build_layer1_ctx(target). committed = target_attacking_us
-- (within ~700u, not kiting) AND mid-attack, the latter LATCHED over
-- COMMITTED_ATTACK_WINDOW_S because NPC.IsAttacking is true only for the
-- ~0.3s swing of each attack cycle (v6.15.135). The D+R+Q+E combo is the
-- only thing this gates, in both starter and teamfight.
state.is_committed_attacker = function(target, ectx)
    if not (ectx and ectx.target_attacking_us) then return false end
    if not NPC.IsAttacking then return true end
    if target and Entity.IsEntity(target) and NPC.IsAttacking(target) then
        return true
    end
    local tidx = target and Entity.IsEntity(target)
                 and Entity.GetIndex(target)
    local seen = tidx and state.attacking_seen_t
                 and state.attacking_seen_t[tidx]
    return (seen and (now() - seen) < state.COMMITTED_ATTACK_WINDOW_S)
           and true or false
end

-- The dr-combo peel step: D when ready, else Hurricane Pike on the enemy
-- (D's fallback when D is on cooldown, v6.15.130). Returns nil if neither
-- tool is usable, in which case the caller skips the dr combo.
state.resolve_dr_peel = function(ctx)
    if not ctx then return nil end
    if ctx.ready_d then
        return { ability = A.D, kind = "pt", short = "d",
                 arg = function(c) return state.optimal_d_pos(c) end }
    end
    if NPCLib.item_ready(state.self_npc, "item_hurricane_pike")
       and not ctx.magic_immune
       and (dist_to(ctx.target) or math.huge) <= state.pike_enemy_range() then
        return { ability = "item_hurricane_pike", kind = "item_target",
                 short = "pike", arg = function(c) return c.target end }
    end
    return nil
end

-- The dr-combo step table: D (or Pike) then R then Q then E. Timing (see
-- changelog v6.15.218/.219): D-first then deferred R is the proven v6.15.124
-- snipe_d_r pattern; Q and E timings were re-derived. D immediate; R deferred
-- +0.2s (fires after D's 0.1s cast point, so R's queue=false dispatch never
-- cancels D; the deferred path routes R through issue_cast_target, which sets
-- execute_fast for Assassinate). Q deferred +r_cast_point+0.3 (after R's cast
-- point completes; a Shrapnel cast mid-R-cast cancels R). E (Take Aim) LAST,
-- +r_cast_point+0.8, after Q's cast animation (E before Q would burn Take
-- Aim's window on Q's animation). Q, E AND R are all cond-gated (v6.15.151):
-- the only hard requirement is a peel tool.
state.build_dr_steps = function(dr_peel, force)
    return {
        dr_peel,
        { ability = A.R, kind = "ut", short = "r",
          delay_s = 0.2,
          forced = force,
          -- v6.15.291: and only when the aim is safe, the pushed attacker
          -- measured from where the push leaves him (decision K). When it
          -- is not, the combo goes on without R.
          cond = function(c)
              return c.ready_r and state.r_allowed(c.target, force)
                 and (force or state.r_aim_step_ok("dr", c.target, true))
          end,
          arg = function(c) return c.target end },
        { ability = A.Q, kind = "pt", short = "q",
          delay_s = function(c) return r_cast_point() + 0.3 end,
          -- v6.15.133: dr-Q gates on the global Q-coverage list so
          -- back-to-back dr dispatches do not restack zones on one spot.
          -- v6.15.295: and it records its zone when its order goes out.
          -- Both dispatch sites used to record the spot at dispatch, 2.3 s
          -- before this step runs, so the step found its own entry and
          -- skipped whenever the attacker was still near that spot: the dr
          -- never cast its Shrapnel against an attacker who stayed. The
          -- 2.5 s R lock after a dr keeps any other Q from being placed in
          -- between, so nothing restacks for want of the early record.
          cond = function(c)
              return (c.q_charges or 0) >= 1
                 and not state.q_spot_covered(
                     state.predict_pos(c.target, q_arm_lead_s()))
          end,
          arg  = function(c)
              return state.predict_pos(c.target, q_arm_lead_s())
                  or c.target_pos
          end,
          on_fired = function(c, pos) state.q_track_add(pos) end },
        { ability = A.E, kind = "nt", short = "e",
          delay_s = function(c) return r_cast_point() + 0.8 end,
          cond    = function(c)
              return c.ready_e and state.take_aim_step_ok("dr", c.target)
          end },
    }
end

state.starter_tick = function(force)
    if not self_alive_ok() then return end

    -- Dispatch throttle — same windows as layer1_tick (R commit 2.5s, lighter
    -- chip/lock 0.4s) so the loop does not re-fire every frame.
    -- v6.15.180 (user, demo: R fired at wildly inconsistent target HP —
    -- eff_hp 435 one cast, 727 another, same gate): the post-R commit lock
    -- (2.5s) stays a HARD stop — R is in flight, nothing else should run.
    -- But the 0.4s post-chip light lock must NOT delay an R-finish: it only
    -- re-evaluated the loop every 0.4s, and with a fully-itemed Sniper one
    -- autoattack inside that 0.4s window is a huge HP chunk — so the R commit
    -- was quantized to the 0.4s tick and landed at inconsistent HP. During
    -- the light lock the tick now still runs; `r_finish_only` then suppresses
    -- everything EXCEPT the `r` kill finisher, so R fires the instant the
    -- target is killable while chip / dr re-dispatch stays throttled.
    local was_r = state.last_layer1_was_r
    local lock_window = was_r and LAYER1_COMMIT_WINDOW_R or LAYER1_COMMIT_WINDOW_SEQ
    local in_lock = (state.last_layer1_t
                     and (now() - state.last_layer1_t) < lock_window) or false
    if in_lock and was_r then return end
    local r_finish_only = in_lock

    -- Engaged target. v6.15.129: with multiple enemies, focus the one
    -- ACTIVELY ATTACKING Sniper first (user) — scan the candidate list for a
    -- close, mid-attack enemy. Else the top valuation candidate (sticky during
    -- a hold), else the stickiness target, else nearest enemy hero.
    local target
    local cands = state.candidates or {}
    for i = 1, math.min(#cands, 4) do
        local h = cands[i] and cands[i].target
        if h and Entity.IsEntity(h) and Target.IsAlive(h)
           and NPC.IsAttacking and NPC.IsAttacking(h)
           and (dist_to(h) or math.huge) <= 800 then
            target = h
            break
        end
    end
    if not target then
        local c1 = cands[1]
        if c1 and c1.target and Entity.IsEntity(c1.target)
           and Target.IsAlive(c1.target) then
            target = c1.target
        elseif state.engaged_target and Entity.IsEntity(state.engaged_target)
           and Target.IsAlive(state.engaged_target) then
            target = state.engaged_target
        else
            local me = state.self_npc
            local list = me and Entity.GetHeroesInRadius(me, 3500,
                                    Enum.TeamType.TEAM_ENEMY) or nil
            local best_d
            if list then
                for i = 1, #list do
                    local h = list[i]
                    if h and Target.IsAlive(h) and Target.NotClone(h)
                       and Target.NotIllusion(h) then
                        local hd = dist_to(h)
                        if hd and (not best_d or hd < best_d) then
                            best_d, target = hd, h
                        end
                    end
                end
            end
        end
    end
    if not target then
        tlog(3, "starter", { decision = "idle", reason = "no_target" })
        return
    end

    -- v6.15.275: removed the v6.15.251 per-target save-cooldown gate
    -- (STARTER_SAVE_SUPPRESS_S, 100ms). The gate suppressed offensive
    -- starter dispatch for 100ms after any defensive save on the same
    -- target. Its stated purpose (prevent D+R double-fire) was actually
    -- handled elsewhere by the save chain first-success-wins logic
    -- (one defensive save per threat). The gate was blocking the
    -- legitimate D+R+Q+E offensive combo when combo_key was held on a
    -- committed attacker immediately after the defensive pike or
    -- grenade fired, exactly when the user wants R to commit.
    -- STARTER_SAVE_SUPPRESS_S plus state.last_save_t / last_save_target
    -- stamps left in place (cheap, no consumers post-removal; separate
    -- cleanup later if desired).
    local ctx = build_layer1_ctx(target, 0)

    -- Engagement classification.
    --   committed = the target is attacking Sniper, too close for comfort
    --               (target_attacking_us — within ~700u, not kiting).
    --   fleeing   = moving away, not attacking.
    -- committed = close + not kiting (`target_attacking_us`) AND genuinely
    -- mid-attack. v6.15.125 added the `NPC.IsAttacking` requirement (the bare
    -- proxy flagged a target merely standing near Sniper as committed). But
    -- v6.15.135 (user, v6.15.134 demo: "R usage random vs PA on blink"):
    -- NPC.IsAttacking is true only for the ~0.3s swing of each ~1.4s attack
    -- cycle — a single-tick read made `committed` true only on the rare tick
    -- the read landed mid-swing, so a diving attacker mostly routed to `chip`
    -- (Q+E, no R) and R looked random. Fix: LATCH it (lesson L5/89 — gate a
    -- flickering poll on a time window). committed if IsAttacking is true NOW,
    -- or was true within COMMITTED_ATTACK_WINDOW_S (sample_velocities stamps
    -- state.attacking_seen_t every tick). API-guarded — no NPC.IsAttacking →
    -- proxy alone.
    -- v6.15.221: committed detection factored into state.is_committed_attacker
    -- (shared with teamfight_tick's dr path).
    local committed = state.is_committed_attacker(target, ctx)
    local fleeing   = ctx.kiting_us and not committed
    -- R-range discipline: the `r` finalizer commits only when the target is
    -- past ~70% of Sniper's attack range — a closer target dies to autos so
    -- R there is a DPS loss. v6.15.138 (user, v6.15.137 demo): the basis was
    -- `atk_range_with_e` (attack range INCLUDING Take Aim's huge bonus —
    -- 1480-1780u in the demo), so the threshold was 0.70×1780 ≈ 1246u and R
    -- only fired on targets past ~1250u. The v6.15.137 R-gate diagnostic
    -- proved it: every `r_kill=y` target at d=734-1240 logged `r_range=n`.
    -- Fixed: base the gate on `ctx.atk_range` — Sniper's REAL attack range
    -- without the Take Aim bonus (~600-700u) — so the threshold is ~420-490u
    -- and R fires on any R-killable target past comfortable autoattack range.
    -- The D+R+Q+E combo still ignores this entirely (D's knockback makes R's
    -- range).
    -- v6.15.177 (user): the min-range fraction is now a menu slider so the
    -- 1-2 enemy R-finisher trigger distance can be tuned in testing. 70 =
    -- the old default; 100+ reserves R for targets at / past the edge of
    -- autoattack range (escaping targets). Only the Starter `r` archetype
    -- reads the slider — the teamfight finisher keeps the static constant.
    local r_min_frac = state.STARTER_R_MIN_RANGE_FRAC
    if state.menu and state.menu.r_finisher_range then
        r_min_frac = (state.menu.r_finisher_range:Get() or 70) / 100
    end
    local r_ok_range = ctx.d >= r_min_frac * (ctx.atk_range or 1)

    -- R-kill check.
    local eff_hp = (ctx.proj_state_r_impact
                    and ctx.proj_state_r_impact.eff_hp_magical)
                or (ctx.eff_hp or 0)
    local buf          = state.OVERKILL_BUFFER_HP or 0
    local r_alone_kill = (eff_hp + buf) <= (ctx.r_dmg_at_d or 0)

    -- v6.15.181: R-eval read-cadence instrumentation (user: "we are not sure
    -- how many autoattacks we are reading between"). Each starter tick that
    -- reaches the R-kill check logs `dt_ms` (ms since the previous such eval)
    -- and `dhp` (the target's RAW HP drop since it). If `dt_ms` stays well
    -- under Sniper's attack interval the loop reads many times per
    -- autoattack and `dhp` steps down in small increments; a large `dt_ms`,
    -- or a `dhp` worth multiple autoattacks, means the R-kill check is
    -- skipping autoattacks → R commits on a stale HP read. `dhp` is `-1`
    -- when the target changed since the last eval (not comparable).
    local tgt_hp_now = (Entity.IsEntity(target) and Entity.GetHealth(target)) or 0
    local tgt_idx    = Entity.IsEntity(target) and Entity.GetIndex(target) or nil
    local r_eval_dt_ms = state.last_starter_eval_t
        and ((now() - state.last_starter_eval_t) * 1000) or 0
    local r_eval_dhp = (state.last_starter_eval_hp
                        and state.last_starter_eval_idx == tgt_idx)
        and (state.last_starter_eval_hp - tgt_hp_now) or -1
    state.last_starter_eval_t   = now()
    state.last_starter_eval_hp  = tgt_hp_now
    state.last_starter_eval_idx = tgt_idx

    -- v6.15.183: MEASURED HP-loss rate → time-to-kill. A reactive R commit
    -- cannot be tight — the target's HP drops in big discrete chunks (a
    -- Daedalus crit removed 467 raw HP in one 33ms tick, log-confirmed), so
    -- R, firing the first tick the target reads killable, overshoots the
    -- kill threshold by up to a full crit. The v6.15.178 `pre_r` model tried
    -- to PREDICT the chip and failed (armor / frame / crit errors). Instead
    -- MEASURE it: accumulate the target's raw HP loss over a ~1s window and
    -- derive HP/sec. A measured rate is automatically correct for crits,
    -- items, armour and damage-block — there is nothing to predict wrong.
    -- The rate feeds the v6.15.183 R-need check below.
    local R_LOSS_WINDOW = 1.0
    if tgt_idx ~= state.r_loss_idx then
        state.r_loss_idx     = tgt_idx
        state.r_loss_samples = {}
    elseif state.last_starter_eval_hp
           and state.last_starter_eval_idx == tgt_idx then
        -- v6.15.194 (audit #3): accumulate SIGNED dhp — both damage
        -- (positive) and heals/regen (negative) count toward the window's
        -- net HP movement. The prior gate `r_eval_dhp > 0` silently dropped
        -- every heal sample, so a target that received Aphotic Shield /
        -- shrine / salve / lifesteal crit kept its pre-heal HP-loss rate
        -- intact: the brain still thought autos would finish the target
        -- and SUPPRESSED R via r_needed — but the healed target no longer
        -- died to autos in time. With signed accumulation a heal subtracts
        -- from the net loss, the rate drops, ttk_autos rises, and r_needed
        -- re-opens the R fire. (Note: the `r_eval_dhp == -1` sentinel from
        -- the target-changed path is no longer reachable here — that branch
        -- already reset r_loss_samples above.)
        local s = state.r_loss_samples or {}
        s[#s + 1] = { dhp = r_eval_dhp, t = now() }
        state.r_loss_samples = s
    end
    local hp_loss_rate = 0
    do
        local s = state.r_loss_samples or {}
        local kept, sum_dhp, oldest = {}, 0, nil
        for i = 1, #s do
            local e = s[i]
            if (now() - e.t) <= R_LOSS_WINDOW then
                kept[#kept + 1] = e
                sum_dhp = sum_dhp + e.dhp
                if not oldest or e.t < oldest then oldest = e.t end
            end
        end
        state.r_loss_samples = kept
        local span = oldest and (now() - oldest) or 0
        -- v6.15.194 (audit #3): clamp the rate to >=0. A window dominated
        -- by healing has a negative sum_dhp — we never want a negative
        -- rate (would feed back through ttk_autos as a nonsense negative
        -- TTK). Zero means "autos are not net-ahead of regen over this
        -- window", so r_needed treats the target as not auto-killable in
        -- the R-cast horizon and R is free to commit.
        -- v6.15.197 (audit B3): span > 0.2 admitted rates computed from a
        -- single-tick observation window (high variance, sub-attack-cycle
        -- noise). 0.5 covers ~one autoattack at 1.4-1.7 s cycle, giving
        -- the rate a stable read. Cost is a slightly longer ramp-up after
        -- a target switch (reset-on-target-change still correct at line
        -- 4020 above).
        if span > 0.5 then
            hp_loss_rate = math.max(0, sum_dhp / span)
        end
    end
    -- v6.15.178 (user: fire R earlier to guarantee the kill). The `r`
    -- finisher commits the instant R ALONE is lethal — so on an in-range
    -- target the autos chip it well below R's damage before R's 2s cast
    -- finishes, and R lands as overkill (demo: R cast at CM 215, landed at
    -- ~26). Fix: account for the damage that lands DURING R's cast —
    -- Sniper's own autoattacks — counted only when the target is in attack
    -- range AND not fleeing (otherwise the autos do not connect). Adding
    -- that chip lets R commit EARLIER, on a higher-HP target: by the time R
    -- lands the autos have brought it into R's lethal band, so the kill is
    -- locked in before the target can blink / run. pre_r_dmg is deliberately
    -- CONSERVATIVE (a 0.5 haircut; autos only — Q-zone ticks are excluded)
    -- so an over-estimate can never fire R on a target R+chip cannot kill.
    -- A fleeing / out-of-range target has pre_r_dmg = 0 → r_kill_soon falls
    -- back to the R-alone check, exactly as before.
    local R_PRECHIP_FACTOR = 0.5
    -- v6.15.180: gate `autos_hit` on a STABLE attack range. ctx.atk_range
    -- (effective_attack_range) includes Take Aim's transient ACTIVE
    -- range bonus — a 3s buff — so it jumped ~300u as Take Aim cycled,
    -- flipping a mid-range target in / out of "auto range" and making
    -- pre_r_dmg flicker 0 ↔ ~1300. Subtract the active bonus (KV
    -- sniper_take_aim `active_attack_range_bonus`) while Take Aim is up, so
    -- the gate uses the always-on base+passive range and pre_r_dmg is stable.
    -- v6.15.303: with the buff read under its 7.42a name this runs at last;
    -- up to 302 it never did, so the autos Take Aim alone let reach counted.
    -- v6.15.304: the buff is read once, here, with its time left (nil while
    -- it is down); the R-need check below uses that too.
    local ta_left = state.mod_time_left(state.self_npc, state.TAKE_AIM_BUFF)
    local stable_atk_range = ctx.atk_range or 0
    if ta_left then
        stable_atk_range = stable_atk_range
            - state.item_kv(ability(A.E), "active_attack_range_bonus", 300)
    end
    local autos_hit = ((ctx.d or math.huge) <= stable_atk_range)
                      and not fleeing
    local pre_r_dmg = autos_hit
        and (rc_damage_over(r_cast_point(), false, ctx.d) * R_PRECHIP_FACTOR)
        or 0
    local r_kill_soon = (eff_hp + buf) <= ((ctx.r_dmg_at_d or 0) + pre_r_dmg)

    -- v6.15.183: R-finisher NEED check — fire R only when Sniper's own autos
    -- will NOT finish the target in time, so R is never wasted on a target
    -- the autoattacks are already obliterating (the demo's 80-90%-overkill
    -- cases). `not autos_hit` (target fleeing / out of stable auto range) →
    -- autos will not connect → R is needed to secure the kill. Otherwise
    -- project the MEASURED hp_loss_rate to a time-to-kill: if autos kill the
    -- target within r_horizon, autos handle it → suppress R (saves the ult;
    -- the user accepts a Take Aim / autoattack finish). `force` (force-key)
    -- bypasses the whole check.
    -- v6.15.197 (audit B4): r_horizon scales with R cast point. The flat
    -- 1.0 s margin gave Scepter Sniper (~0.5 s cast) a 1.5 s horizon, so
    -- a target dying to autos in 1.4 s suppressed R when Scepter R would
    -- have landed in 0.5 s — wrong direction for Scepter (its whole value
    -- is the fast cast). Proportional formula: r_cast_point() * 1.5 +
    -- 0.3 s irreducible margin. Yields:
    --   normal R (2.0 s cast): 3.3 s horizon (was 3.0 — slightly more
    --     conservative, fine)
    --   Scepter R (0.5 s cast): 1.05 s horizon (was 1.5 — much better,
    --     reflects Scepter's quick commit)
    local r_horizon    = r_cast_point() * 1.5 + 0.3
    local ttk_autos    = (hp_loss_rate > 0)
        and (tgt_hp_now / hp_loss_rate) or math.huge
    -- v6.15.304: one exception to `not autos_hit`. A hero beyond Sniper's
    -- own range but inside Take Aim's buffed range takes the autos only
    -- while the buff lasts. R waits for them when they will kill him before
    -- the buff ends (ta_autos). When the buff would end first, R goes now,
    -- not once the buff is gone with its 2 s cast still to come. A buff
    -- whose end cannot be read counts as lasting; r_horizon caps the wait.
    local ta_autos = (not autos_hit) and ta_left ~= nil and not fleeing
        and (ctx.d or math.huge) <= (ctx.atk_range or 0)
        and ttk_autos <= ta_left
    local r_needed = (not (autos_hit or ta_autos)) or (ttk_autos > r_horizon)
    local ta_left_tag = (ta_left == nil and "-")
        or (ta_left == math.huge and "?") or string.format("%.1f", ta_left)

    -- R-safety (fleeing-R only): refuse R into magic immunity (unless BKB
    -- expires within the 2s cast) or a ready/soon escape item.
    local r_safe = true
    if ctx.magic_immune then
        local b = ctx.bkb_remaining_s
        if not b or b > 2.0 then r_safe = false end
    end
    if ctx.escape_window == "ready" or ctx.escape_window == "soon" then
        r_safe = false
    end

    -- Chip-Q zone coverage: state.q_spot_covered (hoisted to module scope in
    -- v6.15.221 so the dr-combo helper build_dr_steps shares the same gate).

    -- Predicted chip-Q placement. v6.15.175 (user, demo: in a 1-2 enemy fight
    -- the chip-Q landed on the enemy the BRAIN auto-picked, not the one the
    -- PLAYER is attacking). The chip-Q must support the player's target
    -- first, the other enemy after. read_baseline_target_hint() is the
    -- authoritative player-intent read (the queued ATTACK_TARGET order, else
    -- the cursor) — the same source teamfight tf_q already uses. Falls back
    -- to the Starter's own pick when there is no hint.
    local q_primary = target
    do
        local hint = read_baseline_target_hint()
        if hint and Entity.IsEntity(hint) and Target.IsAlive(hint) then
            q_primary = hint
        end
    end
    local q_pos     = state.predict_pos(q_primary, q_arm_lead_s())
                   or ctx.target_pos
    local q_covered = state.q_spot_covered(q_pos)
    local q_aim     = "you"
    -- Secondary-target spread: if the player's target already has a live
    -- chip-Q zone, place this Q on the OTHER enemy instead ("on the secondary
    -- target after" — user). Scan the candidates for an alive enemy that is
    -- not the primary and whose own Q spot is uncovered.
    if q_covered then
        local prim_idx = Entity.IsEntity(q_primary)
                         and Entity.GetIndex(q_primary) or nil
        local cands = state.candidates or {}
        for i = 1, math.min(#cands, 4) do
            local h = cands[i] and cands[i].target
            if h and Entity.IsEntity(h) and Target.IsAlive(h)
               and Entity.GetIndex(h) ~= prim_idx then
                local sp = state.predict_pos(h, q_arm_lead_s())
                if sp and not state.q_spot_covered(sp) then
                    q_pos, q_covered, q_aim = sp, false, "secondary"
                    break
                end
            end
        end
    end

    local archetype, steps

    -- v6.15.130: dr peel tool — D when ready, else Hurricane Pike (D's
    -- fallback when D is on cooldown; user, v6.15.129 demo: "Pike is really
    -- good for this same combo as fallback"). The log confirmed the DEFENSE
    -- layer fires grenade_at_caster (D) as the anti-gap save vs Phantom
    -- Assassin's Phantom Strike — competing with the dr combo for the one
    -- Concussive Grenade; the Pike fallback keeps the combo whole when the
    -- defense layer just spent D. Pike-on-enemy is the brain's standing
    -- Pike-peel pattern (see snipe_standard) — 425u cast range. nil if
    -- neither tool is usable → the dr archetype is skipped.
    -- v6.15.221: resolution factored into state.resolve_dr_peel (shared with
    -- teamfight_tick's dr path).
    local dr_peel = state.resolve_dr_peel(ctx)

    -- The R-blocked test every R gate asks (state.r_allowed); force skips
    -- its soft reasons. The dr archetype asks it again when its deferred R
    -- step fires.
    local r_ok, r_block = state.r_allowed(target, force)
    -- v6.15.291: the aim safety test (state.r_aim_safe) for the `r`
    -- finisher. Its target is left out of the reach read because R kills
    -- it. Force skips the test. The dr archetype asks it in its R step.
    local aim_ok, aim_why = true, nil
    if not force and ctx.ready_r and r_ok then
        aim_ok, aim_why = state.r_aim_safe(target)
    end

    -- ① COMMITTED ATTACKER → D+R+Q+E, the defensive ultimate (user, v6.15.123
    -- demo answer). When an enemy is too close for comfort and committing to
    -- attack Sniper, fire the full combo: D stuns + knocks the attacker away,
    -- R nukes, Q drops a slow zone on their return path, E (Take Aim) buffs.
    -- NOT gated on a kill prediction — it is a defensive peel that also kills
    -- ("perfect TTK") — and NOT gated on r_ok_range (D's knockback creates R's
    -- range). Step ordering: D-first then deferred R is the proven v6.15.124
    -- snipe_d_r pattern; Q and E timings were re-derived in v6.15.218/.219.
    -- D first (immediate); R deferred +0.2s (fires after D's
    -- 0.1s cast point, so R's queue=false dispatch never cancels D); Q
    -- deferred to +r_cast_point+0.3 -- right after R's cast point completes,
    -- since a Shrapnel cast issued mid-R-cast cancels R (v6.15.97-era
    -- snipe_q_r evidence); E (Take Aim) LAST, +r_cast_point+0.8, after Q's
    -- cast animation (v6.15.219 -- E before Q would burn Take Aim window on
    -- Q's animation). Q, E AND R are all cond-gated; the only hard requirement
    -- for dr is a peel tool (D or Pike) — see the v6.15.151 note. v6.15.127: the
    -- `d <= cast_d` gate was DROPPED — D's 600u cast range is shorter than the
    -- ~700u committed radius, so committed attackers in the 600-700u band were
    -- routing to `chip` instead of `dr` (demo: committed=y targets at d=641-661
    -- → chip). dr now fires on any committed attacker; if D is slightly out of
    -- its 600u range the engine walks Sniper the ≤100u to cast it — fine for a
    -- defensive knockback combo that is about to knock the attacker away.
    -- v6.15.130: step 1 is `dr_peel` (D or Hurricane Pike, computed above);
    -- dr fires whenever a peel tool is available, so a committed attacker is
    -- still met with the full combo while D is on cooldown.
    -- v6.15.151 (user regression report): dr selection no longer gates on
    -- ctx.ready_r. A committed attacker must still be met with the peel
    -- (D / Pike) + Q + E when R is on cooldown — previously R was the gate
    -- that kept dr alive, so once R went on CD the peel (e.g. Pike on the
    -- enemy's return attack) stopped firing entirely. R is now a cond-gated
    -- step like Q and E: it fires when ready, and is simply skipped when not.
    if committed and dr_peel then
        archetype = "dr"
        -- v6.15.221: step table factored into state.build_dr_steps (shared
        -- with teamfight_tick's dr path). See that helper for step timing.
        steps = state.build_dr_steps(dr_peel, force)

    -- ② R FINALIZER — R-only, on a killable target at ≥70% attack range (or
    -- out of attack range entirely). Fires whether the target is fleeing or
    -- just standing far — at that range R is the kill tool, not autos.
    -- v6.15.127: E (Take Aim) was DROPPED from this combo. E activating
    -- triggers the native positioning subsystem (v6.15.103) to reposition
    -- Sniper toward the target's optimal attack range — i.e. it walks Sniper
    -- CLOSER (user, v6.15.126 demo: "R is trying to get closer to be used").
    -- R alone reaches 3000u, and r_alone_kill already guarantees R kills
    -- WITHOUT the Take Aim boost — so R-only fires the finalizer from current
    -- range with no closing.
    -- v6.15.182 (user demo: R fired on high-HP targets and MISSED the kill —
    -- CM committed at 920 HP, R + chip delivered only ~641, CM survived at
    -- 279). The `r_kill_soon` gate (v6.15.178) added `pre_r_dmg` so R would
    -- "fire earlier", but `pre_r_dmg` massively over-estimates the chip:
    -- `rc_damage_over` is Sniper's RAW attack output, not reduced by the
    -- target's armor / damage-block (Primal's armor, Crimson Guard), it is a
    -- raw-physical figure added to the MAGICAL-frame `r_dmg_at_d`, and it
    -- assumes the target eats autos for R's full 2 s cast. With items the
    -- raw output balloons while armor stays unsubtracted, so `pre_r_dmg`
    -- (logged 880-998) fired R on targets R+chip could not kill. Reverted
    -- to `r_alone_kill`: R fires only when R ALONE is lethal (`r_dmg_at_d`
    -- is armor- and frame-correct since v6.15.176). R never misses; it may
    -- land as mild overkill (autos chip during the 2 s cast) — the user
    -- accepts that ("a late R, or Take Aim finishing it, is fine — saves
    -- mana"). `pre_r` / `r_soon` stay in the log as diagnostics only.
    elseif (force or (r_alone_kill and r_safe and r_needed))
       and ctx.ready_r and (r_ok_range or force)
       and not ctx.r_will_range_leak and r_ok and aim_ok then
        archetype = "r"
        steps = {
            { ability = A.R, kind = "ut", short = "r", forced = force,
              arg = function(c) return c.target end },
        }

    -- ③ DEFAULT → Q + E chip. Q builds the chip zone NOW (step 1 — fresh
    -- queue=false immediate cast). E (Take Aim) follows as a DEFERRED step
    -- ~1.5s later, timed to the Q zone's arm. Per the user (v6.15.125 demo):
    -- "Q first and E after — E first means losing 1.5s of overlap over both
    -- skills". Casting E at t=0 burns 1.5s of Take Aim's 3s duration before
    -- the zone is even live; deferring E to the arm moment makes Take Aim
    -- fully overlap the armed zone. The deferred E is a fresh dispatch (not a
    -- queue chain), so it is reliable. Both steps are cond-gated.
    -- v6.15.290: Take Aim only where it pays (state.take_aim_ok). The chip
    -- reaches out to Shrapnel's 1800, past any Take Aim range, so a chip
    -- with no Shrapnel to place needs Take Aim to pay now, and the deferred
    -- E asks again when it fires.
    elseif not ctx.magic_immune and ctx.d <= (ctx.cast_q or 0)
       and (((ctx.q_charges or 0) >= 1 and not q_covered)
            or (ctx.ready_e and state.take_aim_ok(target))) then
        archetype = "chip"
        steps = {
            { ability = A.Q, kind = "pt", short = "q",
              cond = function(c)
                  return (c.q_charges or 0) >= 1 and not q_covered
              end,
              arg  = function(c) return q_pos end },
            { ability = A.E, kind = "nt", short = "e",
              delay_s = q_arm_lead_s(),
              cond    = function(c)
                  return c.ready_e and state.take_aim_step_ok("chip", c.target)
              end },
        }
    end

    -- v6.15.137: R-gate diagnostics. The user reports R not firing even when
    -- the target is ≥70% range and R-alone-killable ("it was working in the
    -- past"). The `r` archetype condition is
    --   r_alone_kill and r_safe and ready_r and (r_ok_range or force)
    --     and not r_will_range_leak
    -- The previous `starter` log showed only committed/fleeing/r_kill — not
    -- which of these gates blocked R. These fields expose every gate so the
    -- next demo's `starter | decision=idle` (or `=fire archetype=chip`) line
    -- pinpoints the block: ready_r / r_safe / r_range (r_ok_range) / r_leak
    -- (r_will_range_leak) / esc (escape_window) / m_imm (magic_immune).
    -- v6.15.180: during the light (post-chip) lock the tick still runs so the
    -- `r` kill finisher can commit the instant the target is killable (no
    -- 0.4s quantization) — but chip / dr re-dispatch stays throttled. Returns
    -- silently (no idle-log spam) when the lock holds a non-`r` archetype.
    if r_finish_only and archetype ~= "r" then return end

    if not steps then
        tlog(3, "starter", {
            decision  = "idle", target = uname(target),
            committed = committed and "y" or "n",
            fleeing   = fleeing and "y" or "n",
            r_kill    = r_alone_kill and "y" or "n",
            ready_r   = ctx.ready_r and "y" or "n",
            r_safe    = r_safe and "y" or "n",
            r_range   = r_ok_range and "y" or "n",
            r_leak    = ctx.r_will_range_leak and "y" or "n",
            esc       = ctx.escape_window or "?",
            m_imm     = ctx.magic_immune and "y" or "n",
            d         = string.format("%.0f", ctx.d or 0),
            -- v6.15.182: R-finisher kill math — eff_hp = HP needed to kill,
            -- r_dmg = R-alone damage. r_kill (= the live gate) is now
            -- r_alone_kill. pre_r / r_soon are the retired pre_r model's
            -- estimate + verdict, kept as diagnostics only.
            eff_hp    = string.format("%.0f", eff_hp),
            r_dmg     = string.format("%.0f", ctx.r_dmg_at_d or 0),
            kill_pct  = state.kill_confidence(ctx),
            pre_r     = string.format("%.0f", pre_r_dmg),
            r_soon    = r_kill_soon and "y" or "n",
            -- v6.15.181: read-cadence — tgt_hp raw, dhp raw drop since last
            -- eval, dt_ms eval interval.
            tgt_hp    = string.format("%.0f", tgt_hp_now),
            dhp       = string.format("%.0f", r_eval_dhp),
            dt_ms     = string.format("%.0f", r_eval_dt_ms),
            -- v6.15.183: measured autos kill-rate / TTK and the R-need gate.
            loss      = string.format("%.0f", hp_loss_rate),
            ttk       = string.format("%.1f", math.min(ttk_autos, 99)),
            r_need    = r_needed and "y" or "n",
            -- v6.15.304: seconds left on Take Aim's buff ("-" when down).
            ta_left   = ta_left_tag,
            r_block   = r_block or "-",
            r_danger  = aim_why or "-",
            e_reach   = ctx.ready_e and state.take_aim_tag(target) or "-",
        })
        return
    end

    local is_r = (archetype == "dr" or archetype == "r")
    tlog(1, "starter", {
        decision  = "fire", archetype = archetype, target = uname(target),
        committed = committed and "y" or "n",
        fleeing   = fleeing and "y" or "n",
        r_kill    = r_alone_kill and "y" or "n",
        kill_pct  = state.kill_confidence(ctx),
        d         = string.format("%.0f", ctx.d or 0),
        force     = force and "y" or "n",
        ready_r   = ctx.ready_r and "y" or "n",
        r_safe    = r_safe and "y" or "n",
        r_range   = r_ok_range and "y" or "n",
        r_leak    = ctx.r_will_range_leak and "y" or "n",
        esc       = ctx.escape_window or "?",
        -- v6.15.175: where the chip-Q aimed — `you` = the player's attacked
        -- target, `secondary` = the other enemy (player's target already
        -- zoned). Only meaningful for archetype=chip.
        q_aim     = (archetype == "chip") and q_aim or "-",
        -- v6.15.182: R-finisher kill math — eff_hp = HP needed to kill,
        -- r_dmg = R-alone damage. r_kill (= the live gate) is now
        -- r_alone_kill. pre_r / r_soon are the retired pre_r model's
        -- estimate + verdict, kept as diagnostics only.
        eff_hp    = string.format("%.0f", eff_hp),
        r_dmg     = string.format("%.0f", ctx.r_dmg_at_d or 0),
        pre_r     = string.format("%.0f", pre_r_dmg),
        r_soon    = r_kill_soon and "y" or "n",
        -- v6.15.181: read-cadence — tgt_hp raw, dhp raw drop since last
        -- eval, dt_ms eval interval (ms).
        tgt_hp    = string.format("%.0f", tgt_hp_now),
        dhp       = string.format("%.0f", r_eval_dhp),
        dt_ms     = string.format("%.0f", r_eval_dt_ms),
        -- v6.15.183: measured autos kill-rate / TTK and the R-need gate.
        loss      = string.format("%.0f", hp_loss_rate),
        ttk       = string.format("%.1f", math.min(ttk_autos, 99)),
        r_need    = r_needed and "y" or "n",
        ta_left   = ta_left_tag,
        r_block   = r_block or "-",
        r_danger  = aim_why or "-",
        e_reach   = ctx.ready_e and state.take_aim_tag(target) or "-",
    })
    state.last_layer1_intent = "starter_" .. archetype .. ":" .. uname(target)
    state.l1_counter = state.l1_counter + 1
    if force then state.force_counter = state.force_counter + 1 end
    state.last_refusal = nil
    fire_steps("starter_" .. archetype, steps, ctx)
    -- Record the chip-Q placement in the global coverage list (append
    -- + prune entries older than the zone lifetime). v6.15.175: record the
    -- position the chip actually casts at (q_pos, player-intent / secondary),
    -- and only when its Q step actually fires. v6.15.295: the dr records its
    -- own zone from its Q step when that step fires (build_dr_steps); a
    -- record here, at dispatch, made that step skip itself.
    do
        local rec
        if archetype == "chip" and q_pos and not q_covered then
            rec = q_pos
        end
        if rec and (ctx.q_charges or 0) >= 1 then
            state.starter_q_track[#state.starter_q_track + 1] = {
                x = rec.x or 0, y = rec.y or 0, t = now(),
            }
            local kept = {}
            for i = 1, #state.starter_q_track do
                local e = state.starter_q_track[i]
                if (now() - e.t) < state.STARTER_Q_ZONE_LIFE then
                    kept[#kept + 1] = e
                end
            end
            state.starter_q_track = kept
        end
    end
    state.last_layer1_t     = now()
    state.last_layer1_was_r = is_r
    state.engaged_target    = target
    state.engaged_target_t  = now()
end

-- Best Shrapnel (Q) placement for Team Fight: a cluster-coverage search
-- (the Storm_Vortex.lua pairwise pattern). Candidate centres are each enemy's
-- PREDICTED position (led by the 1.5s Shrapnel pipeline) plus, for every
-- enemy pair within 2·R, the two circle centres that pass through both. The
-- winner covers the most enemies that are NOT already inside a recent Q zone,
-- so successive teamfight ticks spread the 3 charges across the fight instead
-- of restacking. Magic-immune enemies are excluded (Q is magical). Candidates
-- beyond Q's cast range, or within STARTER_Q_COVER_R of a recent zone, are
-- rejected. The recent-zone list is the GLOBAL state.starter_q_track shared
-- with chip-Q (lesson 91) — a tf-Q and a chip-Q never restack either.
-- Returns (pos, covered_count) or (nil, 0).
state.tf_q_pos = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return nil, 0 end
    -- v6.15.199 (audit C4): TF coordination scan radius (state const).
    local list = Entity.GetHeroesInRadius(me, state.TF_SCAN_RADIUS,
                                          Enum.TeamType.TEAM_ENEMY)
    if not list then return nil, 0 end
    local R    = shrap_radius()
    local R2   = R * R
    local lead = q_arm_lead_s()
    local pts  = {}
    for i = 1, #list do
        local h = list[i]
        if h and Target.IsAlive(h) and Target.NotClone(h)
           and Target.NotIllusion(h)
           and not NPC.HasState(h, MS.MODIFIER_STATE_MAGIC_IMMUNE) then
            local p = state.predict_pos(h, lead) or Entity.GetAbsOrigin(h)
            if p then pts[#pts + 1] = p end
        end
    end
    if #pts == 0 then return nil, 0 end

    -- Candidate centres: each enemy position + every pairwise circle centre.
    local cands = {}
    for i = 1, #pts do cands[#cands + 1] = pts[i] end
    local maxD2 = (2 * R) * (2 * R)
    for i = 1, #pts - 1 do
        for j = i + 1, #pts do
            local p1, p2 = pts[i], pts[j]
            local dx, dy = p2.x - p1.x, p2.y - p1.y
            local d2 = dx * dx + dy * dy
            if d2 > 1.0 and d2 <= maxD2 then
                local d  = math.sqrt(d2)
                local mx, my = (p1.x + p2.x) * 0.5, (p1.y + p2.y) * 0.5
                local nx, ny = -dy / d, dx / d
                local hh = math.sqrt(math.max(0.0, R2 - d2 * 0.25))
                cands[#cands + 1] = Vector(mx + nx * hh, my + ny * hh, p1.z or 0)
                cands[#cands + 1] = Vector(mx - nx * hh, my - ny * hh, p1.z or 0)
            end
        end
    end

    local mp = Entity.GetAbsOrigin(me)
    -- v6.15.197 (audit B9): consolidated via state.q_cast_range.
    local cast_q  = state.q_cast_range()
    local cast_q2 = cast_q * cast_q
    -- v6.15.195 (audit A5): live Q radius. KV per-Q-level 400/425/450/475;
    -- the prior constant 400u let zones stack overlap at Q4.
    local cover_r  = shrap_radius() or state.STARTER_Q_COVER_R
    local cover_r2 = cover_r * cover_r
    local t = now()

    local best, best_score, best_total = nil, 0, 0
    for ci = 1, #cands do
        local c = cands[ci]
        local castable = true
        if mp then
            local dx, dy = c.x - mp.x, c.y - mp.y
            if (dx * dx + dy * dy) > cast_q2 then castable = false end
        end
        if castable then
            local on_recent = false
            for ti = 1, #state.starter_q_track do
                local trk = state.starter_q_track[ti]
                if (t - trk.t) < state.STARTER_Q_ZONE_LIFE then
                    local dx, dy = c.x - trk.x, c.y - trk.y
                    if (dx * dx + dy * dy) < cover_r2 then
                        on_recent = true; break
                    end
                end
            end
            if not on_recent then
                local score, total = 0, 0
                for pi = 1, #pts do
                    local dx, dy = pts[pi].x - c.x, pts[pi].y - c.y
                    if (dx * dx + dy * dy) <= R2 then
                        total = total + 1
                        local zoned = false
                        for ti = 1, #state.starter_q_track do
                            local trk = state.starter_q_track[ti]
                            if (t - trk.t) < state.STARTER_Q_ZONE_LIFE then
                                local zx = pts[pi].x - trk.x
                                local zy = pts[pi].y - trk.y
                                if (zx * zx + zy * zy) <= R2 then
                                    zoned = true; break
                                end
                            end
                        end
                        if not zoned then score = score + 1 end
                    end
                end
                if score > best_score then
                    best, best_score, best_total = c, score, total
                end
            end
        end
    end
    if best and best_score >= 1 then return best, best_total end
    return nil, 0
end

-- v6.15.148: Team Fight target priority — the enemy the TEAM is focusing.
-- User directive: in a teamfight, attack the enemy the most allied heroes are
-- attacking TOGETHER; fall back to lowest-HP (TTK) when the team is spread
-- (no enemy has a clear ally consensus). UCZone exposes no NPC.GetAttackTarget
-- for heroes, so "ally A is attacking enemy E" is APPROXIMATED: A is mid-
-- attack (NPC.IsAttacking) and E is the enemy hero nearest A within
-- state.ATTACK_ENGAGE_RADIUS (currently 700u). Returns (enemy,
-- ally_attacker_count) — or (nil, 0) when
-- no ally is attacking any listed enemy (e.g. a solo demo with no allies).
state.tf_team_focus = function(enemy_list)
    -- v6.15.195 (audit A2): throttled instrumentation. Open
    -- issue #1 was `team_n=0` in every real bot match — root cause
    -- unconfirmed because three silent early-return paths and the body
    -- emitted no log. tf_team_focus_debug now distinguishes:
    --   reason=no_self / no_enemies / no_api / no_allies → why we bailed
    --   allies_total / allies_attacking / pairs_found    → why team_n=0
    -- Throttled to ~1Hz so a held combo key does not spam.
    local function dbg(fields)
        local t = now()
        if (t - (state.tf_team_focus_log_t or 0)) < 1.0 then return end
        state.tf_team_focus_log_t = t
        tlog(3, "tf_team_focus_debug", fields)
    end
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then
        dbg({ reason = "no_self" }); return nil, 0
    end
    if not enemy_list or #enemy_list == 0 then
        dbg({ reason = "no_enemies" }); return nil, 0
    end
    if not (NPC.IsAttacking) then
        dbg({ reason = "no_api" }); return nil, 0
    end
    -- v6.15.199 (audit C4): TF coordination scan radius (state const).
    local allies = Entity.GetHeroesInRadius(me, state.TF_SCAN_RADIUS,
                                            Enum.TeamType.TEAM_FRIEND)
    if not allies then
        dbg({ reason = "no_allies" }); return nil, 0
    end
    local me_idx = Entity.GetIndex(me)
    local count = {}                       -- enemy_idx → ally-attacker count
    local allies_total     = 0
    local allies_attacking = 0
    local pairs_found      = 0
    for ai = 1, #allies do
        local a = allies[ai]
        if a and Entity.IsEntity(a) and Target.IsAlive(a)
           and Entity.GetIndex(a) ~= me_idx
           and Target.NotIllusion(a) and Target.NotClone(a) then
            allies_total = allies_total + 1
            if NPC.IsAttacking(a) then
                allies_attacking = allies_attacking + 1
                local ap = Entity.GetAbsOrigin(a)
                local nearest_idx, nd
                for ei = 1, #enemy_list do
                    local e = enemy_list[ei]
                    local ep = e and Entity.IsEntity(e) and Entity.GetAbsOrigin(e)
                    if ap and ep then
                        local dx, dy = ep.x - ap.x, ep.y - ap.y
                        local d2 = dx * dx + dy * dy
                        -- v6.15.200 (audit C12): state.ATTACK_ENGAGE_RADIUS.
                        local r2 = state.ATTACK_ENGAGE_RADIUS
                                 * state.ATTACK_ENGAGE_RADIUS
                        if d2 <= r2 and (not nd or d2 < nd) then
                            nd, nearest_idx = d2, Entity.GetIndex(e)
                        end
                    end
                end
                if nearest_idx then
                    count[nearest_idx] = (count[nearest_idx] or 0) + 1
                    pairs_found = pairs_found + 1
                end
            end
        end
    end
    local best, best_n
    for ei = 1, #enemy_list do
        local e = enemy_list[ei]
        if e and Entity.IsEntity(e) then
            local n = count[Entity.GetIndex(e)] or 0
            if n > 0 and (not best_n or n > best_n) then
                best, best_n = e, n
            end
        end
    end
    dbg({
        reason          = "scanned",
        allies_total    = string.format("%d", allies_total),
        allies_attacking= string.format("%d", allies_attacking),
        pairs_found     = string.format("%d", pairs_found),
        best_n          = string.format("%d", best_n or 0),
    })
    return best, best_n or 0
end

-- v6.15.132 — TEAM FIGHT mode (HOLD, 3+ enemies).
-- The combo-key classifier routes a HOLD with 3+
-- enemy heroes within COMBO_CLASSIFY_RADIUS here. Like starter_tick this is a
-- per-tick situational appraisal — each off-throttle tick picks ONE archetype;
-- the per-tick re-evaluation IS the state machine (no explicit phase var).
--   ① tf_r     — R finalizer on a FLEEING, R-alone-killable enemy. R alone
--                seals a runner — autos can't chase mid-teamfight. Same R
--                gating as starter's `r` archetype (r_alone_kill / r_safe /
--                r_ok_range / not r_will_range_leak).
--   ② tf_q     — one Shrapnel zone. v6.15.146: Q FOLLOWS THE ATTACKED TARGET
--                (the player's cursor / top candidate) — placed to cover him
--                when he is in range and not already zoned. Only when he is
--                already zoned / out of range does Q fall back to tf_q_pos'
--                cluster-coverage spread, which then puts the spare charges
--                on still-uncovered enemies. Take Aim (E) rides along same-
--                tick. The global starter_q_track list stops restacking.
--   ③ tf_e     — Take Aim alone — Q charges spent but Take Aim has dropped
--                and needs refreshing (keeps the 100%-headshot buff up).
--   ④ tf_focus — ATTACK_TARGET on the enemy with the LOWEST CURRENT HP (the
--                one closest to death — v6.15.145, was lowest eff-physical-HP).
--                Native Hit & Run carries the attack rhythm (execute_fast=
--                false yields to it); the brain only sets WHICH enemy.
state.teamfight_tick = function(force)
    if not self_alive_ok() then return end

    -- Dispatch throttle — same windows as starter_tick / layer1_tick (R
    -- commit 2.5s, lighter Q/E/focus 0.4s) so the loop does not re-fire every
    -- frame.
    local lock_window = state.last_layer1_was_r
        and LAYER1_COMMIT_WINDOW_R or LAYER1_COMMIT_WINDOW_SEQ
    if state.last_layer1_t and (now() - state.last_layer1_t) < lock_window then
        return
    end

    -- Single pass over nearby enemy heroes: pick `focus` (LOWEST CURRENT HP —
    -- the enemy closest to death) and `r_cand` (lowest-HP FLEEING enemy = the
    -- R-finalizer candidate). v6.15.145 (user, full-test C4: "not prioritizing
    -- lowest life"): focus was the lowest effective-physical-HP ("fastest
    -- TTK"), but armor inflates eff-physical-HP, so a high-armor enemy at low
    -- raw HP read as a poor focus and the brain skipped the actually-low one.
    -- Raw HP is "who is closest to dying" — that is what focus-autos want.
    local me = state.self_npc
    -- v6.15.199 (audit C4): TF coordination scan radius (state const).
    local list = me and Entity.GetHeroesInRadius(me, state.TF_SCAN_RADIUS,
                            Enum.TeamType.TEAM_ENEMY) or nil
    local focus, focus_hp
    local r_cand, r_cand_hp
    local held_seen = false   -- v6.15.192: is last tick's focus still in this fight
    if list then
        for i = 1, #list do
            local h = list[i]
            if h and Target.IsAlive(h) and Target.NotClone(h)
               and Target.NotIllusion(h) then
                if h == state.tf_focus then held_seen = true end
                local hp = Entity.GetHealth(h) or math.huge
                if not focus_hp or hp < focus_hp then
                    focus, focus_hp = h, hp
                end
                if Target.IsKitingUs(h, me) then
                    local hp = Entity.GetHealth(h) or math.huge
                    if not r_cand_hp or hp < r_cand_hp then
                        r_cand, r_cand_hp = h, hp
                    end
                end
            end
        end
    end
    if not focus then
        tlog(3, "teamfight", { decision = "idle", reason = "no_target" })
        -- v6.15.194 (audit #5): stamp the throttle even on the no_target
        -- early-return. Same L14 shape as the v6.15.134 tf_focus rejected-
        -- dispatch fix: without this, every OnUpdateEx tick of a held combo
        -- key re-runs the 1800u GetHeroesInRadius scan while the brain has
        -- nothing to do. Stamp it so re-appraisal happens at the SEQ cadence
        -- (0.4s) instead of every frame.
        state.last_layer1_t     = now()
        state.last_layer1_was_r = false
        return
    end

    -- v6.15.192: STICKY FOCUS. The raw lowest-HP pick above flips every tick
    -- as HP swings in a fight (full-match finding: "no lock", the focus
    -- jumping between enemies). Hold the previous focus while it is still a
    -- valid target in this fight; switch only when it dies / leaves, or when
    -- another enemy has dropped to finish-it-now HP while the held focus has
    -- not — a stable lock, but the brain still pounces on a secured kill.
    local SNAP_HP = 450
    local held = state.tf_focus
    -- v6.15.196 (audit A4, revised): Aegis / WK Reincarnation guard.
    -- During an aegis respawn or a Wraith King reincarnation, the held
    -- focus entity persists but Target.IsAlive returns false →
    -- held_seen flips false → without the guard, state.tf_focus would
    -- be re-locked on a different enemy this tick, defeating v6.15.192's
    -- sticky focus across the brief death window. v6.15.195's first cut
    -- used three modifier-name guesses; the post-v6.15.195 bot match
    -- log proved one of them was wrong (the actual SK reincarn modifier
    -- never appears as `_active` — only `_scepter` was observed on WK,
    -- and even that was the persistent passive, not a death-window
    -- modifier). Switched to API-based detection — zero new modifier
    -- names, full reuse of paths already proven in the brain:
    --   * Target.HasAegis(held) — UCZone API (alias of NPC.HasAegis per
    --     api/npc.md:442), already used in ScoreUltTarget to drive
    --     ScoreUltTarget's -75 score penalty. Covers the Roshan aegis
    --     case (lib/item_data.lua's item_aegis carries reincarnate_time
    --     = 5 s, matching how long this guard needs to hold).
    --   * WK Reincarnation: detected via the same handle path as line
    --     1234-1240's ScoreUltTarget (NPC.GetUnitName + NPC.GetAbility +
    --     Ability.GetLevel + Ability.IsReady), inverted for the
    --     post-fire case: reincarn LEVELED + currently NOT ready =
    --     reincarn has just fired, WK is in its 3 s revival animation.
    -- Gate tightened with `not Target.IsAlive(held)` so a held one that
    -- is merely OUT OF the 1800 u scan radius (still alive, just far)
    -- doesn't trigger the guard.
    local held_aegis_armed = false
    if held and not held_seen and Entity.IsEntity(held)
       and Target.IsAlive and (Target.IsAlive(held) == false) then
        if Target.HasAegis and Target.HasAegis(held) then
            held_aegis_armed = true
        elseif NPC.GetUnitName and NPC.GetUnitName(held)
                                  == "npc_dota_hero_skeleton_king" then
            local reincarn = NPC.GetAbility
                             and NPC.GetAbility(held, "skeleton_king_reincarnation")
            if reincarn and Ability.GetLevel(reincarn) > 0
               and not Ability.IsReady(reincarn) then
                held_aegis_armed = true
            end
        end
    end
    if held and held_seen and held ~= focus then
        local held_hp = Entity.GetHealth(held) or math.huge
        if not (focus_hp and focus_hp <= SNAP_HP and held_hp > SNAP_HP) then
            focus, focus_hp = held, held_hp   -- keep the lock
        end
    end

    -- v6.15.148 (user directive): in a teamfight, PRIORITISE the enemy the
    -- TEAM is focusing — the one the most allied heroes are attacking
    -- together. The lowest-HP pick above is the TTK fallback for when the
    -- team is spread out (no enemy has ≥2 allied attackers — also the solo-
    -- demo case, where there are no allies at all). ≥2 allies on one enemy =
    -- a real coordinated focus.
    local focus_via = "ttk"
    local team_focus, team_n = state.tf_team_focus(list)
    if team_focus and team_n and team_n >= 2 then
        focus    = team_focus
        focus_hp = Entity.GetHealth(team_focus) or focus_hp
        focus_via = "team"
    end
    -- v6.15.195 (audit A4): don't overwrite tf_focus while the held one
    -- is aegis-armed in its respawn window — on next-tick respawn, the
    -- v6.15.192 sticky lock re-engages on the original target.
    if not held_aegis_armed then
        state.tf_focus = focus   -- v6.15.192: remember the focus for next tick's lock
    end

    local archetype, steps, ctx, fire_target, q_pos, q_cover, q_aim

    -- COMMITTED-ATTACKER PEEL (v6.15.221). The most common Sniper teamfight
    -- pattern is the enemy team diving Sniper directly (his damage output is
    -- too great to ignore). When an enemy is COMMITTED onto Sniper (attacking
    -- him, close, not kiting) the D+R+Q+E peel combo fires -- the SAME
    -- archetype starter_tick runs, via the shared helpers, ONLY for a
    -- committing target. It takes priority over tf_r / tf_q / tf_e: surviving
    -- the dive is the immediate need, and the combo's own R still nukes the
    -- diver. D falls to Hurricane Pike when D is on cooldown (resolve_dr_peel).
    -- No committed enemy -> the normal tf archetypes run unchanged.
    do
        local dr_target, dr_ctx
        if list then
            for i = 1, #list do
                local h = list[i]
                if h and Entity.IsEntity(h) and Target.IsAlive(h)
                   and Target.NotIllusion(h) and Target.NotClone(h)
                   and (dist_to(h) or math.huge) <= 800 then
                    local hctx = build_layer1_ctx(h, 0)
                    if state.is_committed_attacker(h, hctx) then
                        dr_target, dr_ctx = h, hctx
                        break
                    end
                end
            end
        end
        local dr_peel = dr_ctx and state.resolve_dr_peel(dr_ctx)
        if dr_peel then
            tlog(1, "teamfight", {
                decision = "fire", archetype = "dr",
                target   = uname(dr_target),
                d        = string.format("%.0f", dr_ctx.d or 0),
                ready_r  = dr_ctx.ready_r and "y" or "n",
                peel     = dr_ctx.ready_d and "d" or "pike",
            })
            state.last_layer1_intent = "teamfight_dr:" .. uname(dr_target)
            state.l1_counter = state.l1_counter + 1
            state.last_refusal = nil
            -- The dr's Shrapnel step records its own zone when it fires
            -- (v6.15.295, build_dr_steps), so nothing is recorded here.
            fire_steps("teamfight_dr", state.build_dr_steps(dr_peel, force), dr_ctx)
            state.last_layer1_t     = now()
            state.last_layer1_was_r = true
            state.engaged_target    = dr_target
            state.engaged_target_t  = now()
            return
        end
    end

    -- ① R FINALIZER — R secures a kill the autos cannot close. Two
    -- DESIGNATED targets, evaluated in order (this is NOT a multi-target
    -- "find any killable" scan — R only ever considers these two enemies):
    --   (a) a FLEEING enemy (r_cand) — autos can't chase a runner, R can.
    --   (b) the teamfight FOCUS — R finishes the indicated kill the team is
    --       committed to. v6.15.157 (user-approved): securing the indicated
    --       target is good behaviour, not kill-stealing. Low-risk — if the
    --       team kills the focus first, r_abort_tick cancels R mid-cast and
    --       refunds the mana (no CD spent).
    -- tf_r_ctx returns a ready-to-fire ctx for `cand` or nil if R is not a
    -- viable finisher on it. v6.15.138: r_ok_range uses rc.atk_range (the
    -- real attack range), NOT atk_range_with_e (Take-Aim-boosted) — see the
    -- starter_tick r_ok_range comment.
    local function tf_r_ctx(cand)
        if not (cand and Entity.IsEntity(cand) and Target.IsAlive(cand)) then
            return nil
        end
        local rc = build_layer1_ctx(cand, 0)
        local eff_hp = (rc.proj_state_r_impact
                        and rc.proj_state_r_impact.eff_hp_magical)
                    or (rc.eff_hp or 0)
        local r_alone_kill = (eff_hp + (state.OVERKILL_BUFFER_HP or 0))
                             <= (rc.r_dmg_at_d or 0)
        local r_ok_range = rc.d >= state.STARTER_R_MIN_RANGE_FRAC
                                   * (rc.atk_range or 1)
        local r_safe = true
        if rc.magic_immune then
            local b = rc.bkb_remaining_s
            if not b or b > 2.0 then r_safe = false end
        end
        if rc.escape_window == "ready" or rc.escape_window == "soon" then
            r_safe = false
        end
        -- v6.15.291: and the aim safety test, the candidate left out of
        -- the reach read because R kills it. Force skips the test.
        if (force or (r_alone_kill and r_safe))
           and rc.ready_r and (r_ok_range or force)
           and not rc.r_will_range_leak and state.r_allowed(cand, force)
           and (force or state.r_aim_step_ok("teamfight_tf_r", cand)) then
            return rc
        end
        return nil
    end

    local rc        = tf_r_ctx(r_cand)
    local r_target  = r_cand
    if not rc and focus ~= r_cand then
        rc = tf_r_ctx(focus)
        if rc then r_target = focus end
    end
    if rc then
        archetype, ctx, fire_target = "tf_r", rc, r_target
        steps = {
            { ability = A.R, kind = "ut", short = "r", forced = force,
              arg = function(c) return c.target end },
        }
    end

    -- ②/③ build the focus ctx (also the autos / engaged target).
    if not steps then
        ctx, fire_target = build_layer1_ctx(focus, 0), focus

        if (ctx.q_charges or 0) >= 1 then
            -- v6.15.156 (user, Test 1: "Q spreads but not applied first on
            -- who we are attacking"). The FIRST Q of a teamfight must land on
            -- the enemy the PLAYER is attacking; the spare charges then
            -- spread via tf_q_pos. v6.15.146 used state.candidates[1] for the
            -- attacked enemy, but that slot is SCORE-ranked — a low-HP kill
            -- target outranks the focus, so Q1 kept missing who the player
            -- was actually hitting. read_baseline_target_hint() is the
            -- authoritative player-intent read: the queued ATTACK_TARGET
            -- order first, the cursor proxy as fallback. Q goes on this enemy
            -- when it is in Q cast range and not already under a fresh zone;
            -- otherwise Q falls to tf_q_pos' cluster spread.
            local attacked = read_baseline_target_hint() or focus
            -- v6.15.195 (audit A8): when read_baseline_target_hint falls
            -- back to its cursor proxy (Input.GetNearestHeroToCursor), it
            -- returns the nearest enemy on the WHOLE map. If the user's
            -- cursor sits on a teammate during a TF, that can be a far-
            -- back enemy unrelated to this fight, leaking Q out of the
            -- engagement. Filter by membership in the 1800u TF scan list
            -- (the same `list` that picked the focus and r_cand); on a
            -- non-member, fall back to focus.
            if attacked and attacked ~= focus and list then
                local att_idx = Entity.GetIndex(attacked)
                local in_fight = false
                for li = 1, #list do
                    if Entity.GetIndex(list[li]) == att_idx then
                        in_fight = true; break
                    end
                end
                if not in_fight then attacked = focus end
            end
            local ap
            if attacked and Entity.IsEntity(attacked)
               and Target.IsAlive(attacked) then
                ap = state.predict_pos(attacked, q_arm_lead_s())
            end
            local ap_ok = false
            if ap then
                local me_pos = Entity.GetAbsOrigin(state.self_npc)
                -- v6.15.197 (audit B9): consolidated via state.q_cast_range.
                local cast_q = (ctx.cast_q and ctx.cast_q > 0)
                               and ctx.cast_q or state.q_cast_range()
                if me_pos then
                    local dx, dy = ap.x - me_pos.x, ap.y - me_pos.y
                    if (dx * dx + dy * dy) <= cast_q * cast_q then
                        ap_ok = true
                        -- v6.15.195 (audit A5): live Q radius (was the
                        -- constant 400u that under-counted at Q4 = 475u).
                        local cr  = shrap_radius() or state.STARTER_Q_COVER_R
                        local cr2 = cr * cr
                        for i = 1, #state.starter_q_track do
                            local trk = state.starter_q_track[i]
                            if (now() - trk.t) < state.STARTER_Q_ZONE_LIFE then
                                local zx, zy = ap.x - trk.x, ap.y - trk.y
                                if (zx * zx + zy * zy) < cr2 then
                                    ap_ok = false; break
                                end
                            end
                        end
                    end
                end
            end
            if ap_ok then
                q_pos, q_cover, q_aim = ap, 1, "attacked"
            else
                q_pos, q_cover = state.tf_q_pos()
                q_aim = "spread"
            end
        end

        if q_pos then
            archetype = "tf_q"
            steps = {
                { ability = A.Q, kind = "pt", short = "q",
                  arg = function() return q_pos end },
                -- v6.15.158: do not cast Take Aim while a gap-closer is
                -- armed. Take Aim slows Sniper 65% (7.42a), so casting it into a
                -- dive makes the dive land. next(state.armed_threats) is the
                -- pre-event diver signal (Bara charge / Tusk / PA blink etc.,
                -- same gate auto_grenade uses). Keep full move speed to kite
                -- / let the Layer-2 save resolve instead.
                -- v6.15.290: and only with an enemy hero of the fight
                -- inside Take Aim's attack range.
                { ability = A.E, kind = "nt", short = "e",
                  cond = function(c)
                      return c.ready_e and not c.self_take_aim_active
                             and not next(state.armed_threats)
                             and state.take_aim_reach_any(list)
                  end },
            }
        elseif ctx.ready_e and not ctx.self_take_aim_active
           and not next(state.armed_threats)
           and state.take_aim_reach_any(list) then
            archetype = "tf_e"
            steps = {
                { ability = A.E, kind = "nt", short = "e" },
            }
        end
    end

    -- ④ FOCUS AUTOS — nothing else to do this tick: point Sniper at the
    -- fastest-TTK enemy. Native Hit & Run carries the attack rhythm.
    if not steps then
        local ok = safe_issue {
            hero = HERO_KEY, layer = "agg",
            intent = "tf_focus_" .. uname(focus),
            order_type = UO.DOTA_UNIT_ORDER_ATTACK_TARGET,
            unit = state.self_npc, target = focus,
            execute_fast = false,
        }
        -- v6.15.145: diagnostics for the full-test Team Fight issues —
        -- C1 (Q not spreading) and C2 (Take Aim not used). `ready_e` / `ta`
        -- show why the E archetypes were gated off; `q_chg` / `q_pos` show
        -- why tf_q did not place a zone (no charges vs tf_q_pos found no
        -- uncovered cluster spot).
        -- v6.15.194 (audit #7): r_alone here must mirror tf_r_ctx's gate
        -- so the diagnostic does not lie about whether R would
        -- have killed the focus. The gate reads proj_state_r_impact's
        -- magical-frame eff_hp and adds OVERKILL_BUFFER_HP; the prior
        -- diagnostic used ctx.eff_hp (which includes physical barriers and
        -- shields) and omitted the buffer, so it under-reported `y` on
        -- shielded targets and over-reported `y` on raw-low-HP targets.
        local diag_r_eh = (ctx.proj_state_r_impact
                           and ctx.proj_state_r_impact.eff_hp_magical)
                       or (ctx.eff_hp or 0)
        local diag_r_alone = (diag_r_eh + (state.OVERKILL_BUFFER_HP or 0))
                             <= (ctx.r_dmg_at_d or 0)
        tlog(1, "teamfight", {
            decision = ok and "fire" or "idle", archetype = "tf_focus",
            target  = uname(focus),
            hp      = string.format("%.0f", focus_hp or 0),
            via     = focus_via,
            -- v6.15.190 diagnostics: why no via=team and no tf_r this tick.
            team_n  = string.format("%d", team_n or 0),
            ready_r = ctx.ready_r and "y" or "n",
            r_alone = diag_r_alone and "y" or "n",
            r_range = ((ctx.d or 0) >= state.STARTER_R_MIN_RANGE_FRAC
                       * (ctx.atk_range or 1)) and "y" or "n",
            r_block = select(2, state.r_allowed(focus, force)) or "-",
            r_danger = state.r_danger_tag(focus, force),
            ready_e = ctx.ready_e and "y" or "n",
            ta      = ctx.self_take_aim_active and "y" or "n",
            e_reach = state.take_aim_reach_any(list) and "y" or "n",
            q_chg   = string.format("%d", ctx.q_charges or 0),
            q_pos   = q_pos and "y" or "n",
        })
        if ok then
            state.last_layer1_intent = "tf_focus:" .. uname(focus)
            state.l1_counter = state.l1_counter + 1
        end
        -- v6.15.134: stamp the throttle UNCONDITIONALLY — even when safe_issue
        -- rejected the ATTACK_TARGET. A rejection is almost always the order-
        -- dedup catching a focus target that is ALREADY set; without the
        -- throttle, teamfight_tick re-appraises and re-issues every tick,
        -- producing the v6.15.133-demo log spam (258 issue_rejected /
        -- teamfight decision=idle). Stamping it here re-appraises every 0.4s
        -- (LAYER1_COMMIT_WINDOW_SEQ) instead, same cadence as a successful
        -- tf_focus. engaged_target is set regardless — focus IS the engaged
        -- target whether or not this particular re-issue deduped.
        state.last_layer1_t     = now()
        state.last_layer1_was_r = false
        state.engaged_target    = focus
        state.engaged_target_t  = now()
        return
    end

    local is_r = (archetype == "tf_r")
    -- v6.15.195 (audit A9): mirror the autos-only-path diagnostic field set
    -- onto the fire log too. Without this, a post-mortem on a fire log
    -- can't answer "why didn't R fire here" — ready_r / r_alone / r_range
    -- were absent on the fire path, only present on idle/autos lines. The
    -- r_alone here uses the same gate-mirroring computation as v6.15.194
    -- audit #7 (proj_state_r_impact.eff_hp_magical + OVERKILL_BUFFER_HP
    -- vs r_dmg_at_d) so the field cannot drift from the actual gate.
    local fire_r_eh = (ctx.proj_state_r_impact
                       and ctx.proj_state_r_impact.eff_hp_magical)
                   or (ctx.eff_hp or 0)
    local fire_r_alone = (fire_r_eh + (state.OVERKILL_BUFFER_HP or 0))
                         <= (ctx.r_dmg_at_d or 0)
    tlog(1, "teamfight", {
        decision  = "fire", archetype = archetype,
        target    = uname(fire_target),
        hp        = string.format("%.0f", focus_hp or 0),
        d         = string.format("%.0f", ctx.d or 0),
        q_cover   = q_cover and string.format("%d", q_cover) or "-",
        q_aim     = q_aim or "-",
        force     = force and "y" or "n",
        -- v6.15.145 diagnostics (full-test C1/C2) + v6.15.148 focus_via.
        via       = focus_via,
        team_n    = string.format("%d", team_n or 0),   -- v6.15.190
        -- v6.15.195 (audit A9) R-gate parity with the autos-only line.
        ready_r   = ctx.ready_r and "y" or "n",
        r_alone   = fire_r_alone and "y" or "n",
        r_range   = ((ctx.d or 0) >= state.STARTER_R_MIN_RANGE_FRAC
                     * (ctx.atk_range or 1)) and "y" or "n",
        r_danger  = state.r_danger_tag(fire_target, force),
        ready_e   = ctx.ready_e and "y" or "n",
        ta        = ctx.self_take_aim_active and "y" or "n",
        e_reach   = state.take_aim_reach_any(list) and "y" or "n",
        q_chg     = string.format("%d", ctx.q_charges or 0),
    })
    state.last_layer1_intent = "teamfight_" .. archetype .. ":" .. uname(fire_target)
    state.l1_counter = state.l1_counter + 1
    if force then state.force_counter = state.force_counter + 1 end
    state.last_refusal = nil
    fire_steps("teamfight_" .. archetype, steps, ctx)
    -- Record the Q placement into the global coverage list (append + prune).
    if archetype == "tf_q" and q_pos then
        state.starter_q_track[#state.starter_q_track + 1] = {
            x = q_pos.x or 0, y = q_pos.y or 0, t = now(),
        }
        local kept = {}
        for i = 1, #state.starter_q_track do
            local e = state.starter_q_track[i]
            if (now() - e.t) < state.STARTER_Q_ZONE_LIFE then
                kept[#kept + 1] = e
            end
        end
        state.starter_q_track = kept
    end
    state.last_layer1_t     = now()
    state.last_layer1_was_r = is_r
    state.engaged_target    = fire_target
    state.engaged_target_t  = now()
end

----------------------------------------------------------------------------
-- Layer 1.5 — channel-punish / TP-interrupt (auto, no key)
----------------------------------------------------------------------------

-- SAVE_FIRE, the table of save bodies, is filled in further down (Layer 2).
-- It is declared here because on_enemy_channel_start below reads it, and a
-- Lua local is only in scope from the line that declares it onward. Before
-- v6.15.282 the declaration sat below this function, so the name here meant
-- a global that nothing ever sets: it was always nil, and the channel-break
-- grenade skipped the save body, its midpoint aim and its checks, for a raw
-- cast on the caster's feet. `luac -l` shows that kind of slip as a
-- GETTABUP _ENV "SAVE_FIRE" line in the listing.
local SAVE_FIRE

-- v6.15.300 (B2 of the owner's run of v6.15.298): one answer per enemy
-- channel. A channel near Sniper can reach the brain by two routes in one
-- tick: its modifier on the caster runs the channel punish below, and its
-- cast animation, aimed at Sniper, runs the pre-channel save in
-- on_channel_start. Each pressed, and the game keeps only the later order.
-- Against Freezing Field the save's self grenade replaced the punish's
-- grenade at the midpoint: it landed 75 from Sniper and 382 from Crystal
-- Maiden, just outside its 375 radius, so her channel most likely went on.
-- With R ready the save would have cancelled the punish's R. Now the first
-- route to press stamps the caster, and the other stands down while the
-- stamp holds. An animation not aimed at Sniper runs the punish a second
-- time; the lib's order registry already refused that repeat (an
-- identifier once per 2.5 s), so there the stamp only keeps the log clean.
state.CHANNEL_ANSWER_HOLD_S = 0.5   -- [GUESS] a cast point and a margin
state.channel_answers = {}          -- caster index -> { t = time, by = route }

-- The route that answered `caster`'s channel within the hold, or nil.
state.channel_answered_by = function(caster)
    if not (caster and Entity.IsEntity(caster)) then return nil end
    local a = state.channel_answers[Entity.GetIndex(caster)]
    if a and (now() - a.t) < state.CHANNEL_ANSWER_HOLD_S then return a.by end
    return nil
end

state.note_channel_answer = function(caster, by)
    if caster and Entity.IsEntity(caster) then
        state.channel_answers[Entity.GetIndex(caster)] = { t = now(), by = by }
    end
end

-- Triggered by OnModifierCreate on any enemy that begins a relevant channel.
-- Layer 1.5 channel-interrupt. When `target_self == true` we DELIBERATELY
-- skip the grenade-on-source path — Sniper's grenade is reserved for the
-- Layer 2 self-save in that case (Pudge dismembering Sniper: grenade-self
-- pushes Sniper out of the 200u tether; grenade-on-Pudge would consume the
-- same CD with worse geometry, leaving Sniper locked in the channel).
-- R-punish on Sniper-self-target channels stays disabled for the same
-- reason — Sniper has 2s of cast point during which Pudge is hard to hit
-- and Sniper's mana/cast budget is better spent escaping.
local function on_enemy_channel_start(caster, mod_name, target_self)
    if not self_alive_ok() then return end
    local me = state.self_npc
    if not Target.IsEnemyHero(caster, me) then return end

    -- v6.14 A3: user can disable the auto-R / auto-grenade behavior of L1.5
    -- (some users want defense-only when combo key not held).
    if state.menu and state.menu.layer15_auto and not state.menu.layer15_auto:Get() then
        tlog(3, "channel_layer15_disabled_by_user", { mod = mod_name })
        return
    end

    if target_self then
        tlog(3, "channel_layer15_skipped_target_self", { mod = mod_name })
        return
    end

    -- v6.15.300: one answer per enemy channel (state.channel_answered_by).
    local answered = state.channel_answered_by(caster)
    if answered then
        tlog(2, "channel_answer_skip", { caster = uname(caster), mod = mod_name,
            route = "punish", by = answered })
        return
    end

    -- Channel-Punish via R if score warrants (only for non-self-target channels).
    -- v6.13 Cross F#3 / Offense F#2: Layer 1.5 R must register with the
    -- r_abort_tick + commit-window machinery, otherwise (a) mid-cast aborts
    -- never fire on the L1.5 target and (b) a combo tick can dispatch a
    -- competing action because the Layer-1 throttle is not stamped.
    -- v6.15.232: stamp last_layer1_t / last_layer1_was_r — the R-commit
    -- throttle starter_tick / teamfight_tick actually read. v6.14.1's H4
    -- stamped a separate state.last_layer15_t that nothing ever read, so
    -- (b) was never fixed; fog_snipe_tick stamps the real throttle
    -- (v6.15.194) — match it.
    -- v6.14.1 H6: also gate on target NOT magic_immune (BKB blocks R damage)
    -- and use commit_floor() so the slider applies here too.
    -- v6.15.262: track whether R fires so we can skip the grenade interrupt
    -- below. User report on v6.15.261 demo (CM Freezing Field): both R and
    -- grenade-at-caster fired on the same channel. Either save alone
    -- interrupts the channel; firing both wastes mana + cooldown + can
    -- cause the cast-order overlap the user observed. R is preferred when
    -- it commits (kills target = interrupts channel cleanly); grenade
    -- is the fallback when R doesn't commit (target above kill threshold
    -- OR R on cooldown OR target magic-immune).
    local r_committed = false
    -- The R-blocked test every R gate asks (state.r_allowed). An automatic R
    -- is never forced. When it refuses, the grenade below still breaks the
    -- channel. v6.15.291: so does the aim safety test, the channeller left
    -- out of its reach read.
    if ability_ready(A.R) and state.r_allowed(caster, false) then
        local s = ScoreUltTarget(caster)
        if s and s >= commit_floor()
           and state.r_aim_step_ok("channel_punish_15", caster) then
            local ok = issue_cast_target("channel_punish_r", ability(A.R), caster)
            if ok then
                r_committed = true
                state.note_channel_answer(caster, "punish_r")
                state.last_r_target     = caster
                state.last_r_combo_name = "channel_punish_15"
                state.last_r_forced     = false
                state.last_r_dispatch_t = now()
                state.last_layer1_t     = now()
                state.last_layer1_was_r = true
                -- v6.15.141: channel-punish dispatches R directly (not via
                -- fire_steps), so it must arm the same R-in-flight markers
                -- fire_steps does — the cast-protect veto window and the
                -- fast-cancel detector's r_phase_seen flag — otherwise this R
                -- has no native-order protection and a stale r_phase_seen from
                -- a prior cast defeats the cancel detector for it.
                state.r_cast_protect_until_t = now() + r_cast_point() + 0.4
                state.r_phase_seen = false
            end
        end
    end

    -- Grenade interrupt for ally-channels (TP-out, enemy team-wipe channel
    -- like Enigma BH that doesn't directly target Sniper).
    -- v6.14.1 H3: respect is_reserved(A.D) so offense's pending D step
    -- isn't pre-empted; AND delegate to grenade_at_caster.fire which uses
    -- the midpoint-cast geometry to push the enemy AWAY from Sniper
    -- (raw position cast would push them in their facing = often toward Sniper).
    -- v6.15.262: skip when R was just committed -- R will kill target and
    -- interrupt the channel; grenade would be redundant.
    if r_committed then
        tlog(3, "channel_grenade_skip_r_committed", { caster = uname(caster) })
        return
    end
    if ability_ready(A.D)
       and not is_reserved(A.D)
       and dist_to(caster) <= state.grenade_cast_range() then
        if not NPC.HasState(caster, MS.MODIFIER_STATE_MAGIC_IMMUNE) then
            -- The save body owns the geometry. A raw cast on the caster's
            -- own position pushes the caster along its own facing, which can
            -- be toward Sniper, so there is deliberately no raw-cast fallback.
            if SAVE_FIRE.grenade_at_caster.fire("channel_break", caster) then
                state.note_channel_answer(caster, "punish_grenade")
            end
        end
    end
end

----------------------------------------------------------------------------
-- Layer 2 — defensive auto-fire
----------------------------------------------------------------------------

-- v5.8: reverted from 1.5 to 0.5s. The 1.5s window was blocking Pike from
-- firing when it should have served as a cross-threat fallback (e.g., Bara
-- grenade at T=0, Pudge Dismember at T=0.5, Pike for Pudge blocked). The
-- 0.5s window is just long enough for Pike's 0.5s push to complete before
-- the next save fires — preventing same-frame double-stack but allowing
-- legitimate back-to-back saves for distinct threats.
-- v6.15.46 (user directive — 'use 150ms as reaction time, that is my reaction
-- time for most of the games I went professional'): LAYER2_REACTION_WINDOW
-- dropped from 0.5s to 0.15s. This is the inter-save throttle — minimum gap
-- between consecutive layer2 dispatches. The 0.5s value was conservative,
-- not grounded in a reflex constant; 0.15s matches a trained human's
-- visual-reaction-time floor for combat decisions. Effect: when two threats
-- arrive within ~300ms (Disruptor Static Storm pulse + Bara charge, Pudge
-- hook + Bane grip combo, etc.), brain can save for BOTH within the window
-- instead of dropping the second. Per-(caster, mod) dedup via
-- state.responded_threats stays unchanged — that prevents double-firing on
-- the SAME threat, not consecutive different threats.
local LAYER2_REACTION_WINDOW = 0.15

-- The master switch, "Enable Sniper brain". Its tooltip promises that the
-- brain issues nothing when it is off. OnUpdateEx returns early on it, but
-- the event callbacks run on their own, so each one that can lead to an
-- order checks it first: OnModifierCreate, OnLinearProjectileCreate and the
-- animation subscribers (on_gap_close, on_hard_disable, on_channel_start).
-- Before v6.15.286 they did not, and with the brain off an enemy channel
-- still drew an automatic R or grenade, and a gap closer still drew Take Aim.
state.brain_enabled = function()
    return not (state.menu and state.menu.enable and not state.menu.enable:Get())
end

-- v6.13 Defense F#6/F#7: single source of truth for "is the defensive layer
-- allowed to fire right now?" — gates both polled paths (damage_rate_panic_check,
-- armed_threats_tick, ally_save_scan, saves_inventory snapshot) AND event-driven
-- saves (OnModifierCreate threats, anim gap_close/hard_disable/channel_start,
-- OnLinearProjectileCreate hook intercept), all through layer2_can_fire.
-- Without this, the user-facing "Enable auto-defense" toggle silences only
-- the polls, and every event-fed save still fires. The channel punish
-- (on_enemy_channel_start) is offense with its own switch, so the
-- auto-defense toggle does not reach it; the master switch does.
-- v6.14: state.panic_override bypasses auto_defense (but never master enable)
-- so the panic key works even when auto-defense is toggled off.
local function defense_enabled()
    if not state.menu then return true end
    if not state.brain_enabled() then return false end
    if state.panic_override then return true end
    if state.menu.auto_defense and not state.menu.auto_defense:Get() then return false end
    return true
end

local function layer2_can_fire()
    if not defense_enabled() then return false end
    if (now() - state.last_save_t) < LAYER2_REACTION_WINDOW then return false end
    return true
end

-- v6.15.251: caster param stamps state.last_save_target for the per-target
-- combo-suppression gate in starter_tick. Call sites without a known caster
-- (Lotus reflect, ally save) pass nil and leave the target field untouched.
local function mark_layer2_fired(threat_caster)
    state.last_save_t = now()
    if threat_caster and Entity.IsEntity(threat_caster) then
        state.last_save_target = threat_caster
    end
end

-- Save priority order: Eul → Lotus → Glimmer → Pike → Force → Grenade-self → BKB
-- For each, fire if available + not on CD; cascade until one succeeds.
-- v6.15.251: threat_caster threaded through so the per-target combo-
-- suppression gate in starter_tick can know which enemy was just saved-
-- against. Pre-v6.15.251 callers without a caster (Lotus reflect, ally
-- saves, smoke prefire, channel-source dispatch) pass nil and the
-- per-target stamp stays untouched.
local function record_save(intent, item_name, threat_mod, threat_caster)
    state.last_save_intent = item_name .. ":" .. intent
    state.l2_counter = state.l2_counter + 1
    -- v6.15 C1 / v6.15.2 H2: feed postmortem state ONLY for self saves.
    -- Ally saves (intent starts "save_ally_") shouldn't poison postmortem
    -- since they didn't defend Sniper — misattributing them as Sniper's
    -- last-self-defense confuses the user's debugging.
    if not intent:find("^save_ally") and not intent:find("^smoke_prefire") then
        state.last_save_kind       = item_name
        state.last_save_threat_mod = threat_mod
        -- v6.15.139: open the save-cast-protect veto window. It was meant
        -- to stop a native Orb-Walker/Hit&Run order from replacing the save
        -- in the same tick (the PA-gap-close Pike failure), but native
        -- orders never reach OnPrepareUnitOrders (see VETO_KEY_GRACE_S).
        -- What the window holds back is the player's own move or attack,
        -- and only while the combo key is held. Only self-saves open it: an
        -- ally save / smoke prefire does not cast on Sniper.
        state.save_cast_protect_until_t = now() + state.SAVE_CAST_PROTECT_S
    end
    -- Include the threat category in the log when known so the user can see
    -- at a glance which kind of response the brain selected (close_gap vs
    -- channel_on_self vs targeted_disable etc.).
    local category = threat_mod and TD.CategoryOf(threat_mod) or "-"
    tlog(1, "layer2_save", { item = item_name, intent = intent, category = category })
    mark_layer2_fired(threat_caster)
end

----------------------------------------------------------------------------
-- Per-threat save selection
--
-- The save chain consults three sources in order:
--   1. Hero override (`SNIPER_SAVE_OORIDES[threat_mod]`)
--      Sniper-specific re-ranking: for some threats this hero has saves
--      (`grenade_self`) that should be tried first or in a different order.
--   2. Threat-data recommendation (`TD.RecommendedSaves(threat_mod)`)
--      Universal best-to-worst recommendation per threat.
--   3. Generic fallback chain — same generic order as v4.4 baseline.
--
-- Reserve-the-good-stuff: even when an item qualifies (kind matches, geometry
-- OK), the brain applies `TD.SaveReservePenalty` — high-CD saves like BKB get
-- a score deduction when the threat is low-severity. This keeps BKB available
-- for genuine emergencies instead of burning it on a Pudge Hook.
----------------------------------------------------------------------------

-- v6.15.213: two-phase Pike-on-self repositioning for DRAIN threats (Pugna
-- Life Drain, Lion Mana Drain). Hurricane Pike self-cast (no cast point,
-- 600u push over 0.5s in the 7.42a item data) pushes Sniper in his FACING
-- direction, so to move Sniper AWAY from the caster the brain must face away
-- first. self_push_reposition issues a move order that turns Sniper away and
-- arms state.pending_self_push; pending_self_push_tick fires the Pike once
-- the facing is aligned. If Sniper already faces away, the Pike fires now.
-- v6.15.214: used for ALL Pike-on-self saves (drains route here directly;
-- other threats reach it as the Pike-on-enemy fallback). If Sniper is
-- disabled mid-turn (e.g. a stun lands) the move order is ignored and the
-- pending times out -- no worse than a raw self-cast, which also cannot fire
-- while disabled.
-- "Facing away" tolerance is 30 degrees: a Pike push within 30deg of
-- straight-away from the caster still lands Sniper safely away.
-- v6.15.292: any self-push item, not only Pike (BUG-09). Force Staff moves
-- Sniper along his facing too, and its body was a raw self-cast: he faces
-- the enemy he attacks, so it threw him 600 units into the threat. Both go
-- through here now. `short` names the item in the log lines (pike_self_*,
-- force_self_*), the push length is read off the item (push_length, 600
-- for both in 7.42a), and the landing pick prefers the one he can face
-- soonest among the near-safest (pick_escape_dir's `facing`).
state.self_push_reposition = function(intent, threat_caster, it, short)
    local me = state.self_npc
    if not me or not it then return false end
    short = short or "pike"
    -- v6.15.244: route both reads through the typed safe-read (v6.15.238
    -- C1), matching the rest of the escape paths.
    local me_pos = NPCLib.origin(me)
    if not me_pos then return false end

    -- v6.15.249: derive a `toward` direction even when threat_caster is
    -- nil. Panic-mode dispatches (damage_rate_panic_check, user panic
    -- key) call into the save chain with nil threat_caster, and pike's
    -- old behaviour fell to a raw issue_item_self push in Sniper's
    -- current facing -- often TOWARD the enemy he was attacking. The
    -- centroid fallback mirrors grenade_self_cast_point's panic path:
    -- toward = direction from Sniper to centroid of nearby enemies.
    -- Then the helper's danger-aware 7-angle pick + turn-then-fire run
    -- as normal. Reposition returns false when no caster is known AND
    -- no enemies are in 1500u (in which case there's nothing to escape
    -- from, so the caller's final issue_item_self last-resort is fine).
    local cp = threat_caster and NPCLib.origin(threat_caster) or nil
    local toward
    if cp then
        toward = cp - me_pos
        if toward:Length2DSqr() < 1 then return false end  -- caster on top of Sniper
        toward = toward:Normalized()
    else
        local enemies = NPCs.InRadius(me_pos, 1500, Entity.GetTeamNum(me),
            Enum.TeamType.TEAM_ENEMY, true, true)
        if enemies and #enemies > 0 then
            local centroid = VectorCenter(enemies)
            if centroid then
                local diff = centroid - me_pos
                if diff:Length2DSqr() > 1 then toward = diff:Normalized() end
            end
        end
        if not toward then return false end
    end

    -- v6.15.244 (clue C4 finalisation): danger-aware escape direction.
    -- Pike push is 600u along Sniper's facing after the turn. The shared
    -- helper picks the lowest-danger landing among 7 angles off
    -- straight-away (0, +/-35, +/-65, +/-90 degrees, v6.15.245), so the
    -- chosen escape_dir IS the new facing target. v6.15.242 TF report:
    -- pike was pushing Sniper into a backliner because the historical
    -- code always picked 0deg. v6.15.249 also covers the panic case
    -- where threat_caster is nil (centroid fallback above).
    local push = state.item_kv(it, "push_length", 600)
    local fwd = NPC.GetForwardVector and NPC.GetForwardVector(me)
    local facing
    if fwd then
        local len = math.sqrt(fwd.x * fwd.x + fwd.y * fwd.y)
        if len > 1e-6 then facing = { x = fwd.x / len, y = fwd.y / len } end
    end
    local escape_dir = state.pick_escape_dir(me_pos, toward, push, threat_caster, nil, facing)
    if not escape_dir then return false end
    local away_pt = Vector(me_pos.x + escape_dir.x * 400, me_pos.y + escape_dir.y * 400, me_pos.z)
    -- v6.15.215: NPC.FindRotationAngle returns RADIANS, not degrees. The
    -- v6.15.213 code compared the raw radian value to 30, which is ALWAYS
    -- true (radians cap at pi) -- so the reposition always took the
    -- immediate branch and Sniper never turned (the user's "pike not
    -- turning, thrown into the enemy"). math.deg converts before the 30deg
    -- tolerance compare.
    local angle = math.deg(math.abs(NPC.FindRotationAngle(me, away_pt)))
    if angle <= 30 then
        -- Already facing away: the push lands away from the caster.
        local ok = issue_item_self(intent, "def", it)
        if ok then
            record_displacement(0, now() + 0.5)
            state.pending_self_push = nil
            tlog(1, short .. "_self_fired", {
                angle = string.format("%.0f", angle), phase = "immediate",
            })
        end
        return ok
    end
    -- Facing the caster / sideways: turn away first. The move order rotates
    -- Sniper toward away_pt; pending_self_push_tick casts the item once the
    -- facing is within tolerance (0.7s deadline ~ a 180deg turn at 0.7 rate).
    local moved = safe_issue {
        hero = HERO_KEY, layer = "def",
        intent = intent .. "_turnaway",
        order_type = UO.DOTA_UNIT_ORDER_MOVE_TO_POSITION,
        unit = me, position = away_pt,
    }
    state.pending_self_push = {
        caster   = threat_caster,
        away_pt  = away_pt,
        start    = now(),
        deadline = now() + 0.7,
        intent   = intent,
        item     = NPCLib.ability_name(it),
        short    = short,
        turn     = angle,
    }
    tlog(1, short .. "_self_turnaway", {
        angle = string.format("%.0f", angle), caster = uname(threat_caster),
    })
    return moved
end

-- v6.15.213: phase 2, cast the push item on Sniper once he has turned to
-- face away from the caster. On timeout the pending is dropped; the
-- channel's periodic re-fire (persistent_threats_tick) re-attempts.
-- v6.15.292: the item is the one the turn was started for (Pike or Force
-- Staff), and a turn that runs out is logged at verbosity 1 with the angle
-- still left: the save was booked when the turn began, so that line is the
-- only sign the push never came.
state.pending_self_push_tick = function()
    local p = state.pending_self_push
    if not p then return end
    local me = state.self_npc
    if not me or not Target.IsAlive(me) then state.pending_self_push = nil; return end
    -- v6.15.215: FindRotationAngle is radians -- math.deg before the compare.
    local angle = math.deg(math.abs(NPC.FindRotationAngle(me, p.away_pt)))
    if now() > p.deadline then
        tlog(1, p.short .. "_self_turnaway_timeout", {
            angle_start = string.format("%.0f", p.turn or 0),
            angle_left  = string.format("%.0f", angle),
            waited      = string.format("%.2f", now() - (p.start or now())),
        })
        state.pending_self_push = nil
        return
    end
    -- Caster gone: no reposition needed; drop without burning the item's CD.
    if not p.caster or not Entity.IsEntity(p.caster) or not Target.IsAlive(p.caster) then
        state.pending_self_push = nil
        return
    end
    if angle > 30 then return end  -- still turning
    local it = p.item and NPCLib.item(state.self_npc, p.item)
    -- Same press test as the save walk (see self_can_cast_abilities): while
    -- Sniper turned he may have been stunned, hexed or muted, or spent the
    -- mana. The walk booked the save when the turn started, so say why the
    -- push never came.
    local items_ok, items_why = state.self_can_use_items()
    if it and NPCLib.item_ready(state.self_npc, p.item)
       and Ability.IsCastable(it, NPC.GetMana(me)) and items_ok then
        if issue_item_self((p.intent or (p.short .. "_self")) .. "_aligned", "def", it) then
            record_displacement(0, now() + 0.5)
            tlog(1, p.short .. "_self_fired", {
                angle = string.format("%.0f", angle), phase = "turned",
            })
        end
    elseif it then
        tlog(2, p.short .. "_self_skip", {
            reason = items_ok and "not_ready" or "items_unusable", why = items_why,
        })
    end
    state.pending_self_push = nil
end

-- v6.15.222: fresh-Hurricane-Pike first-use fix. Confirmed engine quirk
-- (see API_GOTCHAS.md / the v6.15.221 log): the FIRST cast of a freshly
-- acquired item is silently dropped by the engine -- the order reaches
-- ExecuteOrder intact but Pike never casts (cooldown stays 0). One cast
-- "breaks the item in"; every cast after works, so the first real Pike save
-- of the game was being eaten. Two-part Pike-scoped workaround:
--   PRIME: when Sniper owns an un-primed Pike and is safe (no enemy hero
--     within COMBO_CLASSIFY_RADIUS, not in a combo), fire one throwaway
--     Pike-on-self to spend the doomed first cast early.
--   DOUBLE-ISSUE: if a real Pike save fires before Pike was primed, the
--     fire closure stamps state.pike_reissue and this re-issues Pike once
--     next frame -- the 2nd cast lands.
-- state.pike_primed flips true ONLY on positive proof (cooldown observed
-- > 0); state.pike_prime_done guards the one-shot prime cast.
state.pike_prime_tick = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return end
    local pike = NPCLib.item(me, "item_hurricane_pike")
    if not pike then return end
    -- Positive proof Pike has fired at least once: it is broken in.
    if not state.pike_primed and Ability.GetCooldown
       and (Ability.GetCooldown(pike) or 0) > 0 then
        state.pike_primed = true
    end
    if state.pike_primed then
        state.pike_reissue = nil
        return
    end
    -- DOUBLE-ISSUE: a real save fired an un-primed Pike -> re-issue once.
    local ri = state.pike_reissue
    if ri then
        state.pike_reissue = nil
        if (now() - (ri.t or 0)) <= 0.4
           and ri.caster and Entity.IsEntity(ri.caster)
           and Target.IsAlive(ri.caster)
           and NPCLib.item_ready(me, "item_hurricane_pike") then
            if issue_item_target("pike_reissue", "def", pike, ri.caster) then
                tlog(1, "pike_reissue", { caster = uname(ri.caster) })
            end
        end
        return
    end
    -- PRIME: one throwaway Pike-on-self when un-primed and genuinely safe.
    if state.pike_prime_done then return end
    if not NPCLib.item_ready(me, "item_hurricane_pike") then return end
    if not self_alive_ok() then return end
    if state.count_engaged_enemies() > 0 then return end
    -- v6.15.296 (U-14): nor while a threat is armed. A Charge cast from the
    -- fog now arms with no enemy in sight, and a prime then would put Pike
    -- on cooldown just before the armed save reaches for it.
    if next(state.armed_threats) then return end
    if (now() - (state.last_combo_key_down_t or 0)) < 3.0 then return end
    if issue_item_self("pike_prime", "def", pike) then
        state.pike_prime_done = true
        tlog(1, "pike_prime", {})
    end
end

-- Map of `save_name → {short, fire_fn}`. Centralizes the item-vs-ability
-- distinction (grenade_self is an ability with directional cast; everything
-- else is an item self-cast). Adding a new hero-specific save in another
-- hero file means adding an entry here for that hero.
-- Assigned, not declared: the local lives above on_enemy_channel_start.
SAVE_FIRE = {
    -- Universal item self-casts. Same shape for every hero — just paste
    -- this block into new hero files. Items the hero doesn't own simply
    -- have `NPCLib.item(state.self_npc,name)` return nil, and the chain skips them via the
    -- save_is_ready / item_ready guards. Listed in rough preference order
    -- (cheapest CD first), but the per-threat RECOMMENDED_SAVES list
    -- overrides this ordering.
    item_cyclone        = { short = "eul",      fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_cyclone")) end },
    item_wind_waker     = { short = "windwaker",fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_wind_waker")) end },
    item_lotus_orb      = { short = "lotus",    fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_lotus_orb")) end },
    -- v6.15.299 (U-08): Manta, Satanic, Crimson Guard, Blade Mail, Ghost
    -- Scepter and BKB take no target, like Pipe, so each goes out as a
    -- no-target order. The cast-on-target order sent before did not fire
    -- for Manta: in the owner's test run of v6.15.298 it was pressed twice
    -- that way and cast_verify read fired=n both times. The health rule in
    -- try_save_self ships with this, so Manta and Satanic do not start
    -- firing at full health against low threats.
    item_manta          = { short = "manta",    fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_manta")) end },
    item_satanic        = { short = "satanic",  fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_satanic")) end },
    item_glimmer_cape   = { short = "glimmer",  fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_glimmer_cape")) end },
    item_solar_crest    = { short = "solar",    fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_solar_crest")) end },
    item_eternal_shroud = { short = "shroud",   fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_eternal_shroud")) end },
    -- The game calls Pipe item_pipe, the name every lib chain uses, and its
    -- barrier is a no-target cast. Before v6.15.284 this row was keyed
    -- item_pipe_of_insight, so the walk skipped Pipe as "no entry" and the
    -- item could never fire.
    item_pipe           = { short = "pipe",     fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_pipe")) end },
    item_crimson_guard  = { short = "crimson",  fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_crimson_guard")) end },
    item_blade_mail     = { short = "blademail",fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_blade_mail")) end },
    item_ghost          = { short = "ghost",    fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_ghost")) end },
    item_disperser      = { short = "disperser",fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_disperser")) end },
    item_diffusal_blade = {
        short = "diffusal",
        fire  = function(intent, threat_caster)
            -- Diffusal active is target-cast (purge), not self. Use on the
            -- threat caster when known and in cast range; otherwise no-op.
            local it = NPCLib.item(state.self_npc,"item_diffusal_blade")
            if not it then return false end
            if threat_caster and Entity.IsEntity(threat_caster) and Target.IsAlive(threat_caster)
               and dist_to(threat_caster) <= 600
            then
                return issue_item_target(intent, "def", it, threat_caster)
            end
            return false
        end,
    },
    -- Pike: prefer ENEMY-target when a specific threat caster is known and
    -- in cast range. Enemy-target Pike pushes the enemy 600u (deterministic
    -- direction outward from Sniper), Sniper gets bonus attacks during the
    -- push, no Sniper-facing dependency. Self-cast fallback when no caster
    -- (Sniper's facing then controls the push — used to be the only mode,
    -- but produces "random direction" issues when Sniper faces threat).
    -- Blink Dagger and variants — instant 1200u teleport. AWAY from threat
    -- is the right direction; cast position is computed from threat_caster.
    -- Self-position-target with offset; no facing-angle dependency because
    -- Blink doesn't have a cast point or facing requirement.
    item_blink = {
        short = "blink",
        fire  = function(intent, threat_caster)
            local it = NPCLib.item(state.self_npc,"item_blink"); if not it then return false end
            local pos = blink_escape_position(threat_caster); if not pos then return false end
            return issue_item_position(intent, "def", it, pos)
        end,
    },
    item_swift_blink = {
        short = "swift_blink",
        fire  = function(intent, threat_caster)
            local it = NPCLib.item(state.self_npc,"item_swift_blink"); if not it then return false end
            local pos = blink_escape_position(threat_caster); if not pos then return false end
            return issue_item_position(intent, "def", it, pos)
        end,
    },
    item_arcane_blink = {
        short = "arcane_blink",
        fire  = function(intent, threat_caster)
            local it = NPCLib.item(state.self_npc,"item_arcane_blink"); if not it then return false end
            local pos = blink_escape_position(threat_caster); if not pos then return false end
            return issue_item_position(intent, "def", it, pos)
        end,
    },
    item_overwhelming_blink = {
        short = "overwhelming_blink",
        fire  = function(intent, threat_caster)
            local it = NPCLib.item(state.self_npc,"item_overwhelming_blink"); if not it then return false end
            local pos = blink_escape_position(threat_caster); if not pos then return false end
            return issue_item_position(intent, "def", it, pos)
        end,
    },
    -- Phase Boots active: pass through units + speed boost. Minor save —
    -- doesn't displace much but helps escape body-blocks.
    item_phase_boots = { short = "phase",     fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_phase_boots")) end },
    item_hurricane_pike = {
        short = "pike",
        -- v6.4: fire receives threat_mod (third arg) so it can decide whether
        -- self-cast fallback is useful. For homing close_gap threats (Bara
        -- Charge, Tusk Snowball), Pike-on-self is useless — the charger
        -- re-targets and the push moves Sniper in Sniper's facing (often
        -- toward the charger). When Pike-on-enemy is out of range AND the
        -- threat is close_gap, return false so the chain falls through to
        -- grenade_at_caster instead of "firing" a useless Pike-self.
        fire  = function(intent, threat_caster, threat_mod)
            local it = NPCLib.item(state.self_npc,"item_hurricane_pike")
            -- v6.15.213: DRAIN threats (Pugna Life Drain, Lion Mana Drain) do
            -- not disable Sniper, so route them to the two-phase Pike-on-self
            -- repositioning (turn away from the caster, then self-cast)
            -- instead of Pike-on-enemy. Disabling channels (Pudge Dismember,
            -- Shaman Shackles) STUN Sniper -- he cannot self-cast Pike during
            -- them -- so they keep the Pike-on-enemy path below.
            if it and threat_caster and Entity.IsEntity(threat_caster)
               and Target.IsAlive(threat_caster)
               and threat_mod and TD.CategoryOf(threat_mod) == "drain"
            then
                return state.self_push_reposition(intent, threat_caster, it, "pike")
            end
            -- Pike-on-enemy (radial outward 425u). 7.41C enemy cast range = 425.
            if threat_caster and Entity.IsEntity(threat_caster) and Target.IsAlive(threat_caster)
               and not NPC.HasState(threat_caster, MS.MODIFIER_STATE_MAGIC_IMMUNE)
               and dist_to(threat_caster) <= state.pike_enemy_range()
            then
                local ok = issue_item_target(intent, "def", it, threat_caster)
                if ok then  -- v6.13 Cross F#19: enemy airborne for ~0.5s
                    record_displacement(Entity.GetIndex(threat_caster), now() + 0.5)
                    -- v6.15.222: an un-primed Pike's first cast is eaten by
                    -- the engine; stamp a re-issue so pike_prime_tick fires
                    -- the 2nd (landing) cast next frame (double-issue).
                    if not state.pike_primed then
                        state.pike_reissue =
                            { caster = threat_caster, t = now() }
                    end
                end
                return ok
            end
            -- Skip self-cast fallback for homing close_gap threats; let chain
            -- try grenade_at_caster (600u cast range, reaches farther).
            -- v6.15.248: only return false when grenade is actually available
            -- (shard acquired AND D learned). When grenade is absent, the
            -- chain's grenade entries are silently strangled by save_is_ready's
            -- ability_ready gate (Ability.GetLevel = 0 returns not_ready) and
            -- the chain exhausts with no save. User report v6.15.247: "pike
            -- is not firing without grenade in inventory" -- pike was the only
            -- displacement save in those builds and the close_gap return-false
            -- killed it. Falling through to self_push_reposition below gives
            -- at least one save instead of zero. Pike-self vs an instant blink
            -- (PA) is imperfect (autos start before the 0.5s push lands) but
            -- strictly beats no save -- user-confirmed requirement.
            if threat_mod and TD.CategoryOf(threat_mod) == "close_gap" then
                local d_ab = ability(A.D)
                local grenade_in_chain = d_ab and Ability.GetLevel(d_ab) > 0
                if grenade_in_chain then
                    return false
                end
            end
            -- v6.15.214: Pike-on-self pushes Sniper in his FACING direction,
            -- so a raw self-cast while Sniper faces the enemy throws him
            -- TOWARD the threat. Route ALL Pike-on-self through
            -- self_push_reposition (turn to face away, then self-cast) -- the
            -- same two-phase mechanism drains use.
            -- v6.15.249: previously only routed through the reposition
            -- when threat_caster was known; in panic mode (dmg_rate_panic /
            -- user_panic) threat_caster is nil and the function fell through
            -- to raw issue_item_self -- firing pike in Sniper's current
            -- facing with zero danger awareness. self_push_reposition now
            -- has a centroid fallback for nil threat_caster, so the
            -- turn-then-fire pattern applies in panic too. Raw self-cast
            -- stays as a last resort when there are no enemies in 1500u
            -- to compute a centroid against (nothing to escape from).
            local ok = state.self_push_reposition(intent, threat_caster, it, "pike")
            if ok then return ok end
            local raw_ok = issue_item_self(intent, "def", it)
            if raw_ok then record_displacement(0, now() + 0.5) end  -- self airborne
            return raw_ok
        end,
    },
    -- Force Staff on Sniper moves him 600 units along his facing, like
    -- Pike's self-cast; on an enemy it moves the enemy along the enemy's
    -- facing, often toward Sniper, so the save is always on self. Before
    -- v6.15.292 it was a raw self-cast, on the idea that Sniper faces away
    -- from the threat. He faces the enemy he is attacking, so it threw him
    -- into the threat (BUG-09). It now turns him away first, through the
    -- same path as Pike. The raw self-cast is left only for when that path
    -- finds nothing to push away from.
    item_force_staff    = {
        short = "force",
        fire = function(intent, threat_caster)
            local it = NPCLib.item(state.self_npc, "item_force_staff")
            if not it then return false end
            local ok = state.self_push_reposition(intent, threat_caster, it, "force")
            if ok then return ok end
            local raw_ok = issue_item_self(intent, "def", it)
            if raw_ok then record_displacement(0, now() + 0.5) end  -- self airborne
            return raw_ok
        end,
    },
    item_black_king_bar = { short = "bkb",      fire = function(intent) return issue_item_no_target(intent, "def", NPCLib.item(state.self_npc,"item_black_king_bar")) end },
    item_aeon_disk      = { short = "aeon",     fire = function(intent) return issue_item_self(intent, "def", NPCLib.item(state.self_npc,"item_aeon_disk")) end },
    -- Hero-specific saves register here. Sniper's grenade-self uses the
    -- directional cast-point helper to push Sniper away from the threat.
    grenade_self        = {
        short = "grenade_self",
        fire  = function(intent, threat_caster)
            -- v6.13 Cross F#14: offense scheduled a delayed D step (e.g.
            -- snipe_standard at +1.5s). Burning D here means the scheduled
            -- step silently fails when its time arrives.
            if is_reserved(A.D) then
                tlog(2, "save_skip_reserved", { save = "grenade_self", by = state.reservations[A.D].by })
                return false
            end
            local cast_point = grenade_self_cast_point(threat_caster)
            if not cast_point then return false end
            local ok = issue_item_position(intent, "def", ability(A.D), cast_point)
            if ok then record_displacement(0, now() + 0.4) end  -- 475u knockback over 0.4s
            return ok
        end,
    },
    -- Grenade thrown AT the threat caster. Knockback on the caster does two
    -- things: (1) breaks Bara Charge / Tusk Snowball (forced movement
    -- dispels the charge modifier), (2) breaks channels via ROOT_DISABLES
    -- and shoves the caster out of tether range.
    --
    -- **Cast-point geometry is critical.** The grenade pushes affected
    -- units RADIALLY AWAY FROM the cast point. If we cast at the caster's
    -- exact position, the caster is AT the cast point — radial direction
    -- is undefined and the engine pushes them in their FACING direction
    -- (which for a unit dismembering Sniper is TOWARD Sniper). That's the
    -- v5.2 "Pudge gets pushed onto Sniper" bug.
    --
    -- Fix: cast 75u TOWARD Sniper from the caster. The caster is then 75u
    -- from the cast point (well within the 375u radius, so they're still
    -- affected), and the radial push direction is `caster_pos -
    -- cast_point` = away from Sniper. The caster is pushed 475u AWAY.
    -- Sniper (also within the 375u radius given typical channel distances)
    -- happens to be pushed AWAY from the caster as a bonus — both heroes
    -- separate, tether/channel breaks reliably.
    grenade_at_caster   = {
        short = "grenade_at_caster",
        fire  = function(intent, threat_caster, threat_mod)
            if not threat_caster or not Entity.IsEntity(threat_caster) then return false end
            if not Target.IsAlive(threat_caster) then return false end
            if dist_to(threat_caster) > state.grenade_cast_range() then return false end
            -- BKB blocks both knockback and damage — wasted CD.
            if NPC.HasState(threat_caster, MS.MODIFIER_STATE_MAGIC_IMMUNE) then
                return false
            end
            -- v6.13 Cross F#14: same reservation gate as grenade_self.
            if is_reserved(A.D) then
                tlog(2, "save_skip_reserved", { save = "grenade_at_caster", by = state.reservations[A.D].by })
                return false
            end
            -- v6.13 Cross F#18: target about to pop BKB — windowed check.
            -- The simple HasState above catches "BKB already up"; this
            -- catches "BKB ready and will land before our cast arrives".
            if Target.EscapeItemWindowState(threat_caster, 0.4) == "ready" then
                tlog(2, "save_skip_target_will_dispel", { save = "grenade_at_caster" })
                return false
            end
            -- v6.1: skip if baseline (or any other path) already has a save
            -- item queued on this enemy. Prevents the "Pike + grenade fire at
            -- the same time" user observation for Bara — baseline auto-fires
            -- Pike from Items Manager / Linkbreaker, then our brain fires
            -- grenade for the same Bara → both apply. With this check, brain
            -- defers to baseline's pending save.
            local pending, pending_name = save_item_pending_on_target(threat_caster)
            if pending then
                tlog(2, "grenade_at_caster_skip_baseline_pending", {
                    pending_item = pending_name,
                    caster = uname(threat_caster),
                })
                return false
            end
            local me = state.self_npc
            if not me then return false end
            local me_pos     = NPCLib.origin(me)
            local caster_pos = NPCLib.origin(threat_caster)
            if not me_pos or not caster_pos then return false end

            if me_pos:DistanceSqr2D(caster_pos) < 1 then
                -- Caster effectively on top of Sniper; no safe direction.
                return false
            end

            -- v6.15.214: original decision was to cast ON the enemy (max
            -- stun-on-caster for channel interrupt). v6.15.252: switched to
            -- MIDPOINT cast when both Sniper and the caster fit inside the
            -- grenade's 375u self-push radius (i.e. dist <= 750u). User
            -- report: defensive grenade vs PA blink left PA at "random"
            -- close distances because cast-at-caster only pushes Sniper
            -- away -- the caster at the cast point has undefined push
            -- direction (zero vector -> engine fallback to facing/random).
            -- Midpoint cast pushes BOTH apart by 475u each = ~1000u total
            -- mutual separation. The caster STILL gets the 0.4s stun (it's
            -- in the blast), so the channel/charge interrupt for Pudge /
            -- Shaman / Bara is preserved. For long-range channels (Bane
            -- Grip 875u tether, Pugna 1300u drain) midpoint would put cast
            -- > 375u from both; fall back to cast-at-caster so the caster
            -- still gets stunned even if Sniper isn't displaced (and a
            -- stunned caster breaks tether by retracting / dropping
            -- channel).
            local d_ab      = ability(A.D)
            local cast_pt_s = (d_ab and Ability.GetCastPoint
                               and Ability.GetCastPoint(d_ab, true)) or 0.1
            local travel_s  = dist_to(threat_caster) / 2500
            -- v6.15.215: FindRotationAngle is RADIANS; math.deg before the
            -- /400 (turn seconds = angle_deg / 400, so 180deg ~ 0.45s).
            local lead_s    = math.deg(math.abs(NPC.FindRotationAngle(me, caster_pos))) / 400
                              + cast_pt_s + travel_s
            local caster_pred = state.predict_pos(threat_caster, lead_s) or caster_pos
            local GRENADE_RADIUS = 375
            local MAX_TURN_FOR_GRENADE_AT_CASTER = 120
            local sniper_to_pred_d = me_pos:Distance2D(caster_pred)
            local cx, cy, midpoint_used
            if sniper_to_pred_d > 1 and sniper_to_pred_d / 2 <= GRENADE_RADIUS then
                -- midpoint cast: both pushed apart, caster also stunned.
                -- v6.15.254: removed the v6.15.253 rotation block per user
                -- direction ("over-engineering: if D is cast on the right
                -- position sniper will turn himself alone without
                -- intervention"). The v6.15.251 turn-cost factor in
                -- danger_at_pos was making the helper pick rotated angles
                -- even in 1v1 (the log showed cast_pos offset 20-30u from
                -- true midpoint with rotated=y firing on every event),
                -- producing the user-reported "seems random" placements.
                -- Pure midpoint is the right geometry: max mutual separation
                -- and the engine handles Sniper's turn to face cast_pos. The
                -- 120deg facing gate below still guards against stun-causing
                -- channels (Pudge / Bane / Shaman) where Sniper would get
                -- stunned mid-turn and the cast would abort.
                cx = (me_pos.x + caster_pred.x) * 0.5
                cy = (me_pos.y + caster_pred.y) * 0.5
                midpoint_used = true
            else
                -- cast-at-caster: only caster in blast, channel interrupt
                cx = caster_pred.x
                cy = caster_pred.y
                midpoint_used = false
            end

            local rng = (state.grenade_cast_range and state.grenade_cast_range()) or 600
            local dx, dy = cx - me_pos.x, cy - me_pos.y
            local d2 = dx * dx + dy * dy
            if d2 > rng * rng and d2 > 1 then
                local d = math.sqrt(d2)
                cx = me_pos.x + dx / d * rng
                cy = me_pos.y + dy / d * rng
            end
            local cast_point = Vector(cx, cy, caster_pos.z)

            -- v6.15.9 dropped this gate entirely. v6.15.47 re-introduces it
            -- at 120° (less strict than the old 90°) after the user observed
            -- on v6.15.46: 'For pudge ult when facing the other direction,
            -- granade lands late.' Log: 2x cast_verify fired=n at age_ms=
            -- 1533ms on grenade_at_caster against Pudge Dismember (0.3s
            -- cast point). Sniper was facing away (~180°), needed 0.45s
            -- to turn, got stunned at T=0.3s mid-rotation, grenade aborted.
            -- 120° = ~0.3s of turn time at Sniper's 0.6 turn rate, which
            -- fits inside Pudge's cast point + grenade 0.1s = 0.4s budget.
            -- When exceeded, refuse → chain falls to Pike (item-cast, no
            -- facing dependency, fires immediately and pushes Pudge out of
            -- 200u tether). The save that ACTUALLY lands beats the one that
            -- looks better on paper but never resolves.
            -- v6.15.254: post-pick facing gate. With rotation gone the gate
            -- is the only facing protection; for stun-causing channels
            -- (Pudge / Bane / Shaman) where Sniper would be stunned
            -- mid-turn, the gate refuses and the chain falls to pike.
            -- v6.15.255: gate scoped to channel_on_self threats only. For
            -- close_gap blink/charge/melee (PA / Bara / Tusk / Marci /
            -- Primal Beast) Sniper is NOT stunned mid-turn -- the engine
            -- completes rotation and the cast lands. The v6.15.254 log
            -- showed 4/5 PA blink events tripping the gate (angle 141 to
            -- 170 > 120) -- chain fell through to grenade_self with
            -- pick_escape_dir bias, producing "seems random" placements.
            -- User: "if D is cast on the right position sniper will turn
            -- himself alone without intervention". Per-category gate
            -- preserves the Pudge / Bane / Shaman protection without
            -- punishing non-stun threats. nil threat_mod (panic mode,
            -- channel_break callsite) drops the gate -- trust the engine.
            local angle_to_cast = math.deg(math.abs(NPC.FindRotationAngle(me, cast_point)))
            local category = (threat_mod and TD.CategoryOf(threat_mod)) or "-"
            local gate_active = category == "channel_on_self"
            tlog(3, "grenade_at_caster_cast_plan", {
                caster_dist = string.format("%.0f", dist_to(threat_caster)),
                cast_x = string.format("%.0f", cx),
                cast_y = string.format("%.0f", cy),
                caster_x = string.format("%.0f", caster_pos.x),
                caster_y = string.format("%.0f", caster_pos.y),
                me_x = string.format("%.0f", me_pos.x),
                me_y = string.format("%.0f", me_pos.y),
                angle = string.format("%.0f", angle_to_cast),
                max_turn = MAX_TURN_FOR_GRENADE_AT_CASTER,
                midpoint = midpoint_used and "y" or "n",
                category = category,
                gate_active = gate_active and "y" or "n",
            })
            if gate_active and angle_to_cast > MAX_TURN_FOR_GRENADE_AT_CASTER then
                tlog(2, "grenade_at_caster_skip_facing", {
                    angle = string.format("%.0f", angle_to_cast),
                    max = MAX_TURN_FOR_GRENADE_AT_CASTER,
                    category = category,
                })
                return false  -- chain falls to next save (typically Pike)
            end
            return issue_item_position(intent, "def", ability(A.D), cast_point)
        end,
    },
}

-- Default generic chain (used when no threat-specific recommendation exists).
local DEFAULT_SAVE_CHAIN = {
    "item_cyclone", "item_lotus_orb", "item_manta", "item_satanic",
    "item_glimmer_cape", "item_hurricane_pike", "item_force_staff",
    "grenade_self", "item_black_king_bar", "item_aeon_disk",
}

-- Sniper-specific overrides: when a threat has a Sniper-specific best fit
-- that the universal threat-data recommendation can't know about, override
-- here. Examples below. Each entry replaces TD.RecommendedSaves for that
-- threat — the brain still applies reserve penalty + tether check + readiness.
local SNIPER_SAVE_OVERRIDES = {
    -- v6.4 reorder (user directive 2026-05-11): Pike-first across all
    -- channel/charge threats where both Pike and grenade are viable. Rule:
    -- "Pike if you can, grenade only if Pike unavailable — never combo."
    -- The v6.1 baseline-pending check in grenade_at_caster.fire helps but
    -- is racy when brain fires grenade before baseline queues Pike. Chain
    -- order eliminates the race: chain stops at first successful save, so
    -- if Pike fires the chain never even considers grenade.
    --
    -- Pudge Dismember (0.5s cast point, 200u tether). v6.15.8 (regression
    -- fix): the v6.15.6 demo log had 4 "issued | item=pike" entries with
    -- on_cd=- against Dismember: Pike never actually fired, and the brain
    -- looked frozen. The reading then was a race lost to a 0.5s Pike cast
    -- point. The 7.42a item data gives Pike no cast point (what takes 0.5s
    -- is its push), so that race does not explain those lines (BEH C16).
    -- The order stands: grenade-at-caster (0.1s cast) goes first, its cast
    -- resolves at T~0.15s, well before Pudge's T=0.5 stun, so it
    -- interrupts the dismember. Pike stays as fallback for when grenade is
    -- on its 10s CD.
    modifier_pudge_dismember = {
        "grenade_at_caster",   -- 0.1s cast — wins the race
        "item_hurricane_pike", -- fallback when grenade on CD (Pike CD 19s)
        "item_force_staff",    -- no cast point; turns him away, then a 0.5s self-push
        "item_manta", "item_satanic", "item_disperser",
        "item_cyclone", "item_wind_waker", "item_aeon_disk",
        "grenade_self",
    },
    -- Bane Fiend Grip (0.6s cast point, 875u tether). v6.15.8: same race
    -- reading as Dismember, on the same out-of-date 0.5s Pike cast point;
    -- the grenade's 0.1s cast is robust and stays first. Bane Grip pierces
    -- magic immunity, so BKB doesn't help. Pike push 425u: needs Bane to
    -- be at >450u for tether to break (WillTetherBreak gate enforces).
    -- Grenade 475u push from cast point works at any range Bane can grip.
    modifier_bane_fiends_grip = {
        "grenade_at_caster",   -- 0.1s cast — wins race robustly
        "item_hurricane_pike", -- fallback when grenade on CD
        "item_force_staff",
        "item_cyclone", "item_manta", "item_satanic",
        "grenade_self",
    },
    -- Bara Charge (homing). User observation: brain combos Pike + grenade
    -- on Bara (v6.1 baseline-pending check is racy). Pike now first.
    -- Pike-on-Bara dispels the charge via forced-movement state. If Pike
    -- is out of 425u range, the Pike fire entry returns false for close_gap
    -- threats (no self-fallback — Bara re-targets so Pike-self is useless),
    -- chain falls to grenade_at_caster.
    modifier_spirit_breaker_charge_of_darkness = {
        "item_hurricane_pike",                -- primary: forced movement on Bara dispels charge
        "grenade_at_caster",                  -- fallback when Pike out of range / on CD
        "item_force_staff",                   -- self only (no enemy-target body): a push away that only delays the Charge
        "item_black_king_bar", "item_cyclone", "item_wind_waker",
        "item_lotus_orb", "item_manta", "item_aeon_disk", "item_ghost",
        -- v6.6: removed grenade_self from Bara/Tusk. Self-displacement
        -- against homing threats just delays impact (charger re-targets to
        -- Sniper's new position) and wastes the grenade CD. When grenade is
        -- usable against these threats, grenade_at_caster cancels the
        -- charge — that's the only grenade form that helps here.
    },
    -- Tusk Snowball (homing, ~1200 MS — faster than Bara). v6.15.150 (D6):
    -- a Tusk rolling INSIDE his snowball is immune to displacement — Pike-on-
    -- Tusk and grenade-at-Tusk do NOT pop the snowball or break the homing
    -- (the earlier "Tusk in 425u → Pike dispels via forced movement" note was
    -- wrong). Worse: the chain stops at the first save the engine accepts, so
    -- a fired-but-useless Pike/grenade blocked the real save from ever firing.
    -- Lead instead with non-displacement self-saves that survive the snowball
    -- impact: BKB (the snowball stun + magic damage do not pierce magic
    -- immunity), Eul / Wind Waker self-cast (airborne + invulnerable — the
    -- snowball impact whiffs), Lotus, Aeon Disk as the lethal backstop. No
    -- Pike / grenade entry at all — they cannot help against a snowball.
    -- (Bara Charge is unaffected — Bara is NOT displacement-immune; its
    -- override above keeps the Pike → grenade chain.)
    modifier_tusk_snowball_movement = {
        "item_black_king_bar",
        "item_cyclone",
        "item_wind_waker",
        "item_lotus_orb",
        "item_aeon_disk",
    },
    -- PA Phantom Strike (reactive — blink completed). v6.15.248: grenade
    -- moved first. PA is an INSTANT BLINK (not a channel/charge), so the
    -- v6.4 "Pike-first for channel/charge" directive does not apply.
    -- Grenade-at-caster's 0.4s knockback on PA prevents the auto window
    -- entirely; Pike's 0.5s push lets PA land 1-2 autos before the
    -- displacement resolves (v6.15.247 log: save_outcome hp_pct_min 80.4
    -- on a pike-save vs 100 on a grenade-save). Pike stays as immediate
    -- fallback when grenade is on CD. Glimmer follows pike as the
    -- target-lock break for when neither displacement save fires.
    modifier_phantom_assassin_phantom_strike_target = {
        "grenade_at_caster",
        "item_hurricane_pike", "item_glimmer_cape",
        "item_force_staff", "grenade_self", "item_cyclone",
    },
    -- Slark Pounce (line projectile, also leashes). Perpendicular
    -- displacement breaks the line.
    modifier_slark_pounce = {
        "item_force_staff", "item_hurricane_pike", "grenade_self",
        "item_cyclone", "item_manta", "item_black_king_bar",
    },
    -- Shadow Shaman Shackles (0.7s cast point, 800u tether). v6.15.8:
    -- Pike (no cast point in the 7.42a data) beats the 0.7s cast, BUT the
    -- grenade's 0.4s knockback on Shaman ALSO breaks the cast point itself
    -- (preventing shackles from ever applying). Grenade first.
    modifier_shadow_shaman_shackles = {
        "grenade_at_caster",   -- 0.1s cast + 0.4s stun on caster — best
        "item_hurricane_pike", -- fallback when grenade on CD
        "item_force_staff",
        "item_cyclone", "item_manta",
        "grenade_self",
    },
    -- Witch Doctor Death Ward (instant cast — no interruption window).
    -- Once Death Ward is summoned the channel is hands-free; Pike-on-WD
    -- and grenade-at-WD both work but only AFTER the ward exists. Grenade
    -- first because grenade interrupts the channel via ROOT_DISABLES
    -- (modifies WD's channel state), Pike just pushes WD away.
    modifier_witch_doctor_death_ward = {
        "grenade_at_caster",
        "item_hurricane_pike",
        "item_force_staff",
        "item_black_king_bar", "item_cyclone",
    },
    -- v6.15.10: Disruptor Kinetic Field. Wall blocks Pike/Force/blink/cyclone
    -- displacement entirely — Concussive Grenade's knockback is the only
    -- motion that crosses. grenade_self (Sniper's facing) first so the user
    -- can aim the escape; grenade_at_caster as backup if Disruptor is close.
    -- (Verify modifier name in demo via modseen.)
    -- Grenade-only on purpose (v6.15.247, reverting v6.15.246's pike/force
    -- prepend). User correction: "pike don't jump over the wall." Hurricane
    -- Pike and Force Staff both apply forced movement OVER TIME (600u over
    -- ~0.4s); Kinetic Field's wall intercepts a sliding push trajectory and
    -- Sniper does not exit. Only Concussive Grenade's INSTANT radial impulse
    -- (475u in a single ImpulseDisplacement event) clears the wall reliably.
    -- The earlier "back-turned -> facing gate rejects, chain runs out" failure
    -- is solved by the facing-aware filter added to state.pick_escape_dir in
    -- v6.15.247: the danger-aware helper now also requires the chosen
    -- cast_point be within Sniper's 120deg turn budget, so the +/-90deg
    -- perpendicular candidates (v6.15.245) are picked when 0deg is unreachable.
    modifier_disruptor_kinetic_field_remnant = {
        "grenade_self",
        "grenade_at_caster",
    },
    -- v6.15.256: Underlord Pit of Malice. 400u-radius snare pit, 1.5-1.8s
    -- root per tick, re-snares every 3.6s for 12s. Same trap-escape posture
    -- as Disruptor Kinetic Field: only knockback (grenade self/at-caster,
    -- pike, force) moves Sniper out reliably. The pit's persistent ticks
    -- mean a single successful escape covers the rest of the duration as
    -- long as Sniper stays out -- chain doesn't need to re-fire per snare.
    modifier_abyssal_underlord_pit_of_malice_ensare = {
        "grenade_self",
        "grenade_at_caster",
    },
    -- v6.15.16 (user directive): Pugna Life Drain uses the SAME chain as
    -- Pudge / Bane / Shaman channel_on_self. Pugna channels at range to drain
    -- Sniper's HP; grenade-at-caster's 0.4s stun interrupts the channel and
    -- push breaks the tether (1300u tether — pike push only 425, but grenade
    -- moves Sniper away enough to stretch). Pike fallback for when grenade
    -- on CD. v6.15.15 log: Pugna drained 4 times, Pike fired once and then
    -- no_effective_save for the remaining 3 because Pike's 19s CD outlasts
    -- Pugna's drain CD. Grenade-first gives the 10s CD a tighter rotation.
    modifier_pugna_life_drain = {
        "grenade_at_caster",
        "item_hurricane_pike",
        "item_force_staff",
        "item_manta", "item_satanic", "item_disperser",
        "item_cyclone", "item_wind_waker", "item_aeon_disk",
        "grenade_self",
    },
    -- v6.15.16 (user directive): Legion Commander Duel uses the SAME chain
    -- as Pudge logic. Duel locks Sniper into 1v1 attack-only state for 5s;
    -- grenade's 0.4s stun on Legion breaks her attack momentum + creates
    -- breathing room. Pike-on-Legion pushes her 425u — doesn't end duel
    -- (duel has no range limit) but interrupts her attack timing and lets
    -- Sniper kite. Satanic mid-duel for HP regen. Note: Duel can't be
    -- broken by displacement; goal is survival until it expires or Legion
    -- dies.
    modifier_legion_commander_duel = {
        "grenade_at_caster",
        "item_hurricane_pike",
        "item_satanic",
        "item_manta", "item_disperser",
        "item_force_staff",
        "item_black_king_bar", "item_cyclone", "item_wind_waker",
        "item_aeon_disk",
        "grenade_self",
    },
    -- v6.15.297 (U-02, the owner's decision C): Global Silence gets the
    -- owner's chain, the one Bex walks: Manta, Disperser, BKB. Each of the
    -- three applies a basic dispel, which removes the silence, and items
    -- still work while he is silenced (7.42a data). Eul's and Wind Waker
    -- are left out on purpose, kept for real hits; the lib's
    -- targeted_disable chain, which answered the silence before this row,
    -- led with them. The silence lands on every enemy hero on the map, so
    -- the walk runs only with an enemy hero near Sniper (state.NEAR_ONLY),
    -- and BKB is weighed against a medium threat, not the lib's low
    -- (state.MEDIUM_SEVERITY).
    modifier_silencer_global_silence = {
        "item_manta", "item_disperser", "item_black_king_bar",
    },
    -- Tide Hunter Ravage stays on TD.RecommendedSaves (blink/pike/force/BKB/
    -- pipe). User acknowledged Tide has no easy answer — Ravage is a 0.5s
    -- cast point 1100u AoE stun; the chain just needs to fire SOMETHING.
}

-- v6.15.210 (Option B): ability-keyed twin of SNIPER_SAVE_OVERRIDES for the
-- anim route. The anim route detects threats by KV-authoritative ability
-- name; routing it through ABILITY_TO_THREAT to a modifier key risks drift
-- (ABILITY_TO_THREAT maps pudge_dismember to modifier_pudge_dismember_pull,
-- but the override is keyed modifier_pudge_dismember, so the anim route
-- silently missed Pudge Dismember's tuned grenade-first chain). Each value is
-- the SAME chain table as the SNIPER_SAVE_OVERRIDES entry (shared reference,
-- no data duplication) — only the key differs. legion_commander_duel is
-- intentionally absent: it has no ABILITY_TO_THREAT / anim entry, so the anim
-- route cannot produce that ability name.
state.ANIM_SAVE_OVERRIDES = {
    bane_fiends_grip                  = SNIPER_SAVE_OVERRIDES.modifier_bane_fiends_grip,
    pudge_dismember                   = SNIPER_SAVE_OVERRIDES.modifier_pudge_dismember,
    spirit_breaker_charge_of_darkness = SNIPER_SAVE_OVERRIDES.modifier_spirit_breaker_charge_of_darkness,
    tusk_snowball                     = SNIPER_SAVE_OVERRIDES.modifier_tusk_snowball_movement,
    phantom_assassin_phantom_strike   = SNIPER_SAVE_OVERRIDES.modifier_phantom_assassin_phantom_strike_target,
    slark_pounce                      = SNIPER_SAVE_OVERRIDES.modifier_slark_pounce,
    shadow_shaman_shackles            = SNIPER_SAVE_OVERRIDES.modifier_shadow_shaman_shackles,
    witch_doctor_death_ward           = SNIPER_SAVE_OVERRIDES.modifier_witch_doctor_death_ward,
    pugna_life_drain                  = SNIPER_SAVE_OVERRIDES.modifier_pugna_life_drain,
    disruptor_kinetic_field           = SNIPER_SAVE_OVERRIDES.modifier_disruptor_kinetic_field_remnant,
    abyssal_underlord_pit_of_malice   = SNIPER_SAVE_OVERRIDES.modifier_abyssal_underlord_pit_of_malice_ensare,
}

-- v6.15.13: category-based chain fallback. The tested heroes (Pudge dismember,
-- Bane grip, Shaman shackles, WD death ward, Bara/Tusk charge, PA strike,
-- Slark pounce, Disruptor kinetic field) each get a tuned SNIPER_SAVE_OVERRIDES
-- entry. For UNTESTED threats that share the same behavioral category, fall
-- through to a canonical chain by category — same chains we've validated for
-- the tested heroes, applied uniformly without touching the existing entries.
--
-- resolve_save_order consults: SNIPER_SAVE_OVERRIDES → TD.RecommendedSaves →
-- CATEGORY_CHAINS[TD.CategoryOf(threat)] → DEFAULT_SAVE_CHAIN. The category
-- fallback only fires when neither of the first two has an entry, so tested
-- threats are untouched.
-- v6.15.259: CATEGORY_CHAINS extracted to lib/threat_data.lua.
-- v6.15.260: lib chains are now hero-agnostic (items only); Sniper inserts
-- its Concussive Grenade saves via SNIPER_CATEGORY_PATCHES below using
-- {prepend, insert_after, append} semantics. Patches are applied once at
-- module load to produce the effective CATEGORY_CHAINS table, which the
-- resolver uses in place of the raw lib table. This keeps the lib reusable
-- by other hero brains (Underlord, etc.) while preserving the previous
-- Sniper behaviour.
--
-- Patch semantics per entry:
--   prepend      = {save1, save2, ...}  -- inserted at the start
--   insert_after = "<save_name>"        -- inserted right after this lib entry
--   insert       = {save1, ...}         -- the saves to insert at insert_after
--   append       = {save1, save2, ...}  -- inserted at the end
local SNIPER_CATEGORY_PATCHES = {
    -- Close-gap (PA, Bara, Tusk, Marci, Primal Beast Onslaught etc.).
    -- Grenade-at-caster's stun + knock interrupts the gap-close and pushes
    -- the attacker away. Inserted right after Pike so Pike-on-enemy fires
    -- first when in range (radial 425u push moves the charger away); if
    -- Pike is unavailable, grenade fires before falling to Force/BKB.
    -- Matches the v6.15.259 close_gap order exactly.
    close_gap = {
        insert_after = "item_hurricane_pike",
        insert       = { "grenade_at_caster" },
    },
    -- Channel-on-self (Pudge Dismember, Bane Grip, Shaman Shackles, Lich
    -- Sinister Gaze, PB Pulverize, Grimstroke Soul Chain, Oracle Fortunes
    -- End channel). Grenade-at-caster's 0.4s stun + push breaks the tether
    -- fastest -- goes FIRST (winning the 0.5s race against Pudge's 0.3s
    -- stun, which the v6.15.46 incident validated). grenade-self is the
    -- panic fallback when grenade-at-caster cannot reach.
    channel_on_self = {
        prepend = { "grenade_at_caster" },
        append  = { "grenade_self" },
    },
    -- Line projectiles. grenade_self pushes Sniper perpendicular off the
    -- line; goes right after Pike so Pike fires when in range and grenade
    -- handles the line dodge otherwise.
    line_projectile = {
        insert_after = "item_hurricane_pike",
        insert       = { "grenade_self" },
    },
    -- Traps (Kinetic Field, Pit of Malice). Forced movement blocked --
    -- knockback only escapes. Sniper's grenade pushes him out reliably;
    -- goes first so the grenade fires before lib's blink fallbacks
    -- (Sniper rarely owns blink). Matches the v6.15.259 trap chain
    -- (which had only the two grenades).
    trap = {
        prepend = { "grenade_self", "grenade_at_caster" },
    },
    -- Drain channels (Pugna Life Drain, Lion Mana Drain). grenade_at_caster
    -- 0.4s stun interrupts the channel; goes right after Pike (the canonical
    -- tether-breaker). grenade-self is the displacement fallback.
    drain = {
        insert_after = "item_hurricane_pike",
        insert       = { "grenade_at_caster" },
        append       = { "grenade_self" },
    },
}

local function _apply_category_patch(base, patch)
    if not patch then return base end
    local out = {}
    if patch.prepend then
        for i = 1, #patch.prepend do out[#out + 1] = patch.prepend[i] end
    end
    for i = 1, #base do
        out[#out + 1] = base[i]
        if patch.insert_after and patch.insert
           and base[i] == patch.insert_after
        then
            for j = 1, #patch.insert do out[#out + 1] = patch.insert[j] end
        end
    end
    if patch.append then
        for i = 1, #patch.append do out[#out + 1] = patch.append[i] end
    end
    return out
end

local CATEGORY_CHAINS = {}
do
    for cat, lib_chain in pairs(TD.CATEGORY_CHAINS or {}) do
        CATEGORY_CHAINS[cat] = _apply_category_patch(
            lib_chain, SNIPER_CATEGORY_PATCHES[cat])
    end
end

-- v6.15.261: per-modifier patches into lib.RECOMMENDED_SAVES. Same merge
-- semantics as SNIPER_CATEGORY_PATCHES (prepend / insert_after+insert /
-- append). Used to inject Sniper's grenade saves into the lib's now-
-- items-only RECOMMENDED_SAVES entries. Effective chains match v6.15.260
-- for all entries where Sniper had grenade_self / grenade_at_caster
-- inline.
--
-- Modifiers ALREADY covered by SNIPER_SAVE_OVERRIDES (above) bypass this
-- layer -- their override wins authoritative in resolve_save_order. The
-- patches below cover the un-overridden modifiers where the lib's chain
-- is the actual dispatch chain.
local SNIPER_THREAT_PATCHES = {
    -- Channels -- grenade-self joins as panic fallback.
    modifier_pudge_dismember_pull = {
        prepend = { "grenade_self" },
    },
    -- Delayed AoEs / line projectiles -- grenade-self pushes Sniper off.
    modifier_kez_grappling_claw_slow = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_lina_light_strike_array = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_crystal_maiden_freezing_field = {
        insert_after = "item_blink",
        insert       = { "grenade_self" },
    },
    modifier_pudge_meat_hook = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_tusk_ice_shards_thinker = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_mirana_arrow = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_magnataur_skewer = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_sven_storm_bolt = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    modifier_earth_spirit_rolling_boulder = {
        insert_after = "item_force_staff",
        insert       = { "grenade_self" },
    },
    -- Drain channels -- grenade-self displaces.
    modifier_lion_mana_drain = {
        append = { "grenade_self" },
    },
}

local PATCHED_RECOMMENDED_SAVES = {}
do
    -- Pre-compute every (lib chain x patch) merge at load. The set of
    -- modifiers is the union of TD.RECOMMENDED_SAVES keys (lib has a
    -- chain) and SNIPER_THREAT_PATCHES keys (Sniper has a patch). When
    -- only one side has the entry, the other side contributes an empty
    -- chain / no patch and the merge yields the present side verbatim.
    local seen = {}
    for mod, _ in pairs(TD.RECOMMENDED_SAVES or {}) do seen[mod] = true end
    for mod, _ in pairs(SNIPER_THREAT_PATCHES)       do seen[mod] = true end
    for mod, _ in pairs(seen) do
        local base  = (TD.RECOMMENDED_SAVES and TD.RECOMMENDED_SAVES[mod]) or {}
        local patch = SNIPER_THREAT_PATCHES[mod]
        PATCHED_RECOMMENDED_SAVES[mod] = _apply_category_patch(base, patch)
    end
end

-- Resolve the effective save priority for a threat, in preference order:
-- hero-override → threat-data recommendation → category chain → default.
-- v6.15.13: added category chain fallback. Threats with a known
-- TD.CategoryOf but no specific override/recommendation get the canonical
-- chain for their behavioral class (close_gap, channel_on_self, trap,
-- line_projectile, etc.) — same chains validated on the tested heroes.
-- v6.15.20: resolve_save_order returns (chain, is_authoritative). Hero-
-- specific overrides are authoritative — user knows mechanics the kind-
-- match filter doesn't (e.g. grenade-at-caster's 0.4s stun on Pugna
-- interrupts the drain channel; Pike-on-enemy's forced-movement also
-- breaks channels regardless of tether reach). Try_save_self bypasses
-- kind_mismatch and tether_unreachable filters for authoritative chains.
local function resolve_save_order(threat_mod, category_hint, ability)
    -- v6.15.210 (Option B): ability-keyed override, checked first. The anim
    -- route detects by KV-authoritative ability name; keying the override by
    -- ability sidesteps ABILITY_TO_THREAT, whose modifier-name values can
    -- drift from the SNIPER_SAVE_OVERRIDES keys. Same authority as the
    -- modifier-keyed override (it is the same chain table).
    if ability then
        local ao = state.ANIM_SAVE_OVERRIDES[ability]
        if ao then return ao, true end
    end
    if threat_mod then
        local hero = SNIPER_SAVE_OVERRIDES[threat_mod]
        if hero then return hero, true end
        -- v6.15.261: PATCHED_RECOMMENDED_SAVES is the lib's RECOMMENDED_SAVES
        -- merged with SNIPER_THREAT_PATCHES at module load. Same effective
        -- chain as v6.15.260's TD.RecommendedSaves call, with hero-specific
        -- grenade saves re-injected. For modifiers in lib but without a
        -- Sniper patch, the entry equals the lib chain verbatim.
        local td = PATCHED_RECOMMENDED_SAVES[threat_mod]
        if td and #td > 0 then return td, false end
        local category = TD.CategoryOf and TD.CategoryOf(threat_mod) or nil
        if category and CATEGORY_CHAINS[category] then
            tlog(3, "chain_fallback_category", {
                threat = threat_mod, category = category,
            })
            return CATEGORY_CHAINS[category], false
        end
    end
    -- v6.15.209: the anim route detects by KV-authoritative ability name, but
    -- ABILITY_TO_THREAT may carry no resolved modifier (the modifier-name
    -- guess is unverified). The anim handler still knows the behavioural
    -- category, so prefer that category chain over the fully generic default
    -- when no threat_mod resolved — an unrecognised channel still gets the
    -- channel chain, an unrecognised gap-close the close_gap chain, etc.
    if category_hint and CATEGORY_CHAINS[category_hint] then
        tlog(3, "chain_fallback_category", { threat = "-", category = category_hint })
        return CATEGORY_CHAINS[category_hint], false
    end
    return DEFAULT_SAVE_CHAIN, false
end

-- Item/ability is "ready" — handles the item-vs-ability dichotomy.
-- Both grenade_self and grenade_at_caster use Sniper's Concussive Grenade
-- ability (slot A.D). Without this special case, save_is_ready would fall
-- to NPCLib.item_ready(state.self_npc,"grenade_at_caster") which always returns false (there's
-- no item with that name in Sniper's bag) and the new save type would
-- never fire — that was the v5.0 bug that left Bara firing grenade_self
-- instead of grenade_at_caster.
-- Ready means castable now, mana included: IsReady alone answers true for
-- a Pike that costs 150 mana while Sniper has 100, and the game refuses
-- that press.
local function save_is_ready(save_name)
    if not state.self_npc then return false end
    local mana = NPC.GetMana(state.self_npc)
    if save_name == "grenade_self" or save_name == "grenade_at_caster" then
        return ability_ready(A.D) and Ability.IsCastable(ability(A.D), mana)
    end
    local it = NPCLib.item(state.self_npc, save_name)
    return it ~= nil and Ability.IsReady(it) and Ability.IsCastable(it, mana)
end

-- Per-threat save chain. The chain walks the resolved priority list, picks
-- the first save that (a) counters the threat, (b) is ready, (c) passes the
-- tether-distance check if applicable, (d) clears the reserve penalty
-- threshold for its CD tier vs threat severity.
-- v6.15.41: ability-cast vs item-cast distinction for save chains. The
-- v6.15.40 log surfaced 6 double_fails on grenade-at-caster during a Legion
-- Commander Duel, with silenced=1 at fail time, so ability saves are
-- filtered in a Duel and the walk falls through to the item saves.
local ABILITY_SAVES = {
    grenade_at_caster = true,
    grenade_self      = true,
}

-- Whether Sniper can press a save at all. The game refuses an ability while
-- he is stunned, hexed or silenced, and an item while he is stunned, hexed
-- or muted (the Bex field tests settled the item side). A refused press used
-- to count as the save: the log showed a save that never happened, the
-- throttle was stamped, and the walk stopped instead of trying a save that
-- still worked. Before v6.15.288 the mute test also sat on the ability side,
-- so a muted Sniper skipped his grenade and pressed items the game refused.
-- Each test answers (ok, why) so the skip line in the log says which.
local function self_can_cast_abilities()
    local me = state.self_npc
    if not me or not Entity.IsAlive(me) then return false, "dead" end
    if NPC.IsStunned(me) then return false, "stunned" end
    if NPC.HasState(me, MS.MODIFIER_STATE_HEXED) then return false, "hexed" end
    if NPC.IsSilenced(me) then return false, "silenced" end
    if NPC.HasModifier(me, "modifier_legion_commander_duel") then return false, "duel" end
    return true, nil
end

state.self_can_use_items = function()
    local me = state.self_npc
    if not me or not Entity.IsAlive(me) then return false, "dead" end
    if NPC.IsStunned(me) then return false, "stunned" end
    if NPC.HasState(me, MS.MODIFIER_STATE_HEXED) then return false, "hexed" end
    if NPC.HasState(me, MS.MODIFIER_STATE_MUTED) then return false, "muted" end
    return true, nil
end

-- v6.15.297 (U-02, the owner's decision C): threats answered only with an
-- enemy hero near. Global Silence lands on every enemy hero on the map, so
-- by itself it says nothing about danger where Sniper stands. The owner's
-- rule, given for Bex on 15 Dec: "if we are alone (Without enemies close)
-- it makes no sense to use it". Met alone, it draws no walk: try_save_self
-- logs save_skip_gate why=no_enemy_near, and state.near_note watches the
-- silence while it lasts. An enemy hero who comes near while
-- NEAR_LATE_MIN_S of it or more is left draws the answer then
-- (state.near_watch_tick). Near means a visible, living enemy hero within
-- NEAR_ENEMY_R of Sniper: an illusion does not count, a Meepo clone or a
-- Tempest Double does, as in state.r_danger_rows. Both numbers are Bex's,
-- and both are [GUESS]. In v7 this becomes a dispatcher option of the lib
-- (U-40).
state.NEAR_ONLY       = { modifier_silencer_global_silence = true }
state.NEAR_ENEMY_R    = 1200
state.NEAR_LATE_MIN_S = 1.0
state.enemy_hero_near = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return nil end
    local list = Entity.GetHeroesInRadius(me, state.NEAR_ENEMY_R, Enum.TeamType.TEAM_ENEMY)
    for i = 1, list and #list or 0 do
        local e = list[i]
        if e and Entity.IsEntity(e) and Target.IsAlive(e) and Target.NotIllusion(e)
           and not Entity.IsDormant(e) then
            return e
        end
    end
    return nil
end

-- v6.15.297 (U-02): threats Sniper weighs as "medium" where the lib files
-- them "low". The lib moved Global Silence to low, with the other silences.
-- At low, the reserve rule in try_save_self holds BKB back (-25, under the
-- floor of -20), and BKB is the last save of his chain for it.
-- TD.SaveReservePenalty reads the lib's own severity table, so for these
-- rows it is asked with no threat name, which the lib reads as its
-- default, "medium". Bex does the same (Guard.OWN_SEVERITY).
state.MEDIUM_SEVERITY = { modifier_silencer_global_silence = true }

-- v6.15.299 (U-08): the lib's health rule. Against a low-severity threat
-- the long-cooldown saves wait while Sniper is above 75% of his health, so
-- Frost Arrows or a Sticky Bomb at full health no longer spends Eul's;
-- cheaper saves such as Pike still go. The set is the lib's HIGH_CD_SAVES
-- (Lotus, BKB, Aeon, Pipe, Glimmer, Wind Waker, Eul's) plus Manta and
-- Satanic, which this build sends as real no-target orders. Bex and Lina
-- run the same test inside lib/defense (low_severity_high_hp). As there, a
-- second threat does not lift it; under 75% the reserve rule decides alone.
state.HOLD_ABOVE_HP = 0.75   -- the lib's severity_skip_hp_threshold
state.HELD_AT_HIGH_HP = { item_manta = true, item_satanic = true }
for name in pairs(TD.HIGH_CD_SAVES or {}) do state.HELD_AT_HIGH_HP[name] = true end

-- Sniper's health as a share of his maximum, nil when it cannot be read.
state.self_hp_frac = function()
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return nil end
    local hp, hp_max = Entity.GetHealth(me), Entity.GetMaxHealth(me)
    if not hp or not hp_max or hp_max <= 0 then return nil end
    return hp / hp_max
end

local function try_save_self(intent, threat_mod, threat_caster, category_hint, ability)
    -- v6.15.297 (U-02): no walk for a state.NEAR_ONLY threat without an
    -- enemy hero near. Asked before the throttle, so the log says why
    -- nothing went.
    if threat_mod and state.NEAR_ONLY[threat_mod] and not state.enemy_hero_near() then
        tlog(2, "save_skip_gate", { intent = intent, mod = threat_mod, why = "no_enemy_near" })
        return false
    end
    if not layer2_can_fire() then
        tlog(3, "layer2_window_throttle", { intent = intent })
        return false
    end

    -- v6.15.81: instrument the slow-window. Sniper in Take Aim active is
    -- 65% MS-slowed (7.42a data; LIQUIPEDIA_REF.md's 30-45% is out of
    -- date); saves that rely on kiting
    -- are weaker here. Logging the state so future iterations can identify
    -- save failures correlated with Take Aim active and bias save chains
    -- accordingly. Currently informational only.
    local ta_active, ta_slow = self_take_aim_state()
    if ta_active then
        tlog(2, "save_take_aim_active", {
            intent = intent,
            slow_pct = string.format("%d", ta_slow),
        })
    end

    local order, is_authoritative = resolve_save_order(threat_mod, category_hint, ability)
    -- The name the lib's severity and reserve rule are asked with. A row of
    -- state.MEDIUM_SEVERITY is asked with none, which the lib reads as
    -- "medium" (v6.15.297).
    local severity_mod = threat_mod
    if threat_mod and state.MEDIUM_SEVERITY[threat_mod] then severity_mod = nil end
    local severity = TD.SeverityOf(severity_mod)
    -- v6.15.299 (U-08): the health rule's read, once per walk and only for a
    -- low-severity threat. nil holds nothing.
    local hold_hp = severity == "low" and state.self_hp_frac() or nil
    if hold_hp and hold_hp <= state.HOLD_ABOVE_HP then hold_hp = nil end
    local held   -- the saves it held, named on the closing line
    -- Asked once per walk. A save that cannot be pressed is skipped like one
    -- on cooldown, so nothing is recorded and the walk goes on to the next.
    local abilities_ok, abilities_why = self_can_cast_abilities()
    local items_ok, items_why = state.self_can_use_items()

    for _, save_name in ipairs(order) do
        local fire_entry = SAVE_FIRE[save_name]
        if not fire_entry then
            tlog(3, "save_chain_skip", { save = save_name, reason = "no_entry" })
        elseif ABILITY_SAVES[save_name] and not abilities_ok then
            tlog(3, "save_chain_skip", { save = save_name, reason = "abilities_unusable", why = abilities_why })
        elseif not ABILITY_SAVES[save_name] and not items_ok then
            tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "items_unusable", why = items_why })
        elseif not is_authoritative and not save_counters(save_name, threat_mod) then
            -- v6.15.20: kind filter only applies to non-authoritative chains
            -- (TD.RecommendedSaves, CATEGORY_CHAINS, DEFAULT_SAVE_CHAIN).
            -- SNIPER_SAVE_OVERRIDES is the user's explicit preference and
            -- knows mechanics the kind table doesn't capture (e.g. grenade-
            -- at-caster's stun breaks Pugna drain via channel-interrupt, not
            -- displacement).
            tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "kind_mismatch" })
        elseif not is_authoritative and not displacement_will_break_tether(save_name, threat_mod, threat_caster) then
            -- v6.15.20: same — tether geometry check is binary. For long-
            -- tether channels (Pugna 1300u), forced-movement on the caster
            -- still BREAKS the channel even if the tether technically
            -- holds. User overrides know this; trust them.
            tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "tether_unreachable" })
        elseif not save_is_ready(save_name) then
            tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "not_ready" })
        elseif hold_hp and state.HELD_AT_HIGH_HP[save_name] then
            -- v6.15.299 (U-08): the health rule, asked where the lib asks it
            -- (after the ready test, before the reserve rule), under the
            -- lib's log name.
            held = held and (held .. "," .. fire_entry.short) or fire_entry.short
            tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "low_severity_high_hp",
                hp = string.format("%.2f", hold_hp),
                threshold = string.format("%.2f", state.HOLD_ABOVE_HP) })
        else
            -- Reserve-the-good-stuff: skip high-CD save for low-severity threat.
            -- v6.15 C3 (v6.15.2 H1): multi-stage chain escalation. Count
            -- *other* active threats — exclude the one we're responding to
            -- right now. Otherwise a single Bara charge with its own
            -- armed_threats entry + a freshly-marked responded_threats
            -- entry would self-count as concurrent=2 and unlock high-CD
            -- saves prematurely. We exclude by caster+mod identity.
            local penalty = TD.SaveReservePenalty(save_name, severity_mod)
            local concurrent = 0
            local current_caster_idx = threat_caster and Entity.IsEntity(threat_caster)
                                       and Entity.GetIndex(threat_caster) or nil
            for k, entry in pairs(state.armed_threats) do
                local is_self = current_caster_idx and entry.caster
                                and Entity.IsEntity(entry.caster)
                                and Entity.GetIndex(entry.caster) == current_caster_idx
                                and entry.threat_mod == threat_mod
                if not is_self then concurrent = concurrent + 1 end
            end
            local now_t = now()
            local self_key = current_caster_idx and threat_mod
                             and (tostring(current_caster_idx) .. ":" .. threat_mod) or nil
            -- v6.15.237: only count concurrent responded-threats when there
            -- is a self_key to exclude. With threat_mod nil (a panic /
            -- non-cataloged save) self_key is nil, so `k ~= self_key` would
            -- exclude nothing -- the threat this same engagement just marked
            -- self-counts, inflating `concurrent` and prematurely unlocking
            -- high-CD saves. armed_threats above still contributes.
            if self_key then
                for k, t_resp in pairs(state.responded_threats) do
                    if k ~= self_key and (now_t - t_resp) < 1.5 then
                        concurrent = concurrent + 1
                    end
                end
            end
            if concurrent >= 1 then penalty = penalty + 15 end
            if penalty < -20 then
                tlog(3, "save_chain_skip", {
                    save = fire_entry.short, reason = "reserved",
                    severity = severity, concurrent = concurrent,
                })
            else
                local issue_intent = intent .. "_" .. fire_entry.short
                -- v6.4: pass threat_mod so save closures can vary behavior by
                -- threat category (Pike skips self-fallback for close_gap, etc.)
                local ok = fire_entry.fire(issue_intent, threat_caster, threat_mod)
                if ok then
                    -- v6.15.251: pass threat_caster so the per-target
                    -- gate in starter_tick can suppress same-tick combo R.
                    record_save(intent, fire_entry.short, threat_mod, threat_caster)
                    -- v6.15.42: register / update active_threats entry for
                    -- the save_outcome study tick. If brain hadn't yet seen
                    -- this threat (modifier-create handler hadn't fired), we
                    -- still create the entry here so the outcome tick can
                    -- log it on modifier disappearance.
                    if threat_mod and state.self_npc and Entity.IsEntity(state.self_npc) then
                        state.active_threats = state.active_threats or {}
                        local me = state.self_npc
                        local entry = state.active_threats[threat_mod]
                        -- v6.15.296 (U-14): a threat answered under its
                        -- catalog name while Sniper carries it under a
                        -- victim-side one (a Charge mark, Static Storm) is
                        -- credited to the entry of the name on him. An entry
                        -- under the catalog name, which he never carries,
                        -- closed on the next tick as a second outcome.
                        if not entry then
                            for _, e in pairs(state.active_threats) do
                                if e.canon == threat_mod then entry = e; break end
                            end
                        end
                        if not entry then
                            local hp_start = Entity.GetHealth(me) or 0
                            entry = {
                                t_start   = now(),
                                hp_start  = hp_start,
                                hp_min    = hp_start,
                                hp_max    = Entity.GetMaxHealth(me) or 1,
                            }
                            state.active_threats[threat_mod] = entry
                        end
                        entry.save_short = fire_entry.short
                        entry.t_save     = now()
                    end
                    return true
                end
                tlog(3, "save_chain_skip", { save = fire_entry.short, reason = "fire_returned_false" })
            end
        end
    end

    if threat_mod then
        tlog(1, "no_effective_save_for_threat", { intent = intent, threat = threat_mod, held = held })
    else
        tlog(2, "layer2_no_save_available", { intent = intent })
    end
    return false
end

-- Lotus-first save: when the threat is a known targeted enemy ult that
-- Lotus reflects, use Lotus before any other save (no MS commitment +
-- damage goes back at caster).
local function try_save_lotus_first(intent)
    if not layer2_can_fire() then return false end
    -- Same press test as the walk (see self_can_cast_abilities).
    if state.self_can_use_items() and save_is_ready("item_lotus_orb") then
        if issue_item_self(intent .. "_lotus", "def", NPCLib.item(state.self_npc,"item_lotus_orb")) then
            mark_layer2_fired(); return true
        end
    end
    -- Fall through to the standard chain if Lotus unavailable.
    return try_save_self(intent)
end

-- Grenade-Save-Ally: when an ally is at low HP with a gap-closer in 375u
-- and Sniper is within grenade cast range, knockback the gap-closer 475u
-- away from the ally. Caller iterates allies; this fires for one ally.
local function try_save_ally(ally)
    -- v6.15.201 (audit D12): entry-validity guard. Matches the standard
    -- pattern every other layer-2 fire function uses. Without this,
    -- Entity.GetAbsOrigin(nil) later in the function crashes.
    if not (ally and Entity.IsEntity(ally) and Target.IsAlive(ally)) then
        return false
    end
    if not layer2_can_fire() then return false end
    -- Same press test as the walk (see self_can_cast_abilities).
    if not self_can_cast_abilities() or not save_is_ready("grenade_at_caster") then return false end
    if dist_to(ally) > state.grenade_cast_range() then return false end

    local me = state.self_npc
    local ally_pos = Entity.GetAbsOrigin(ally)
    -- v6.15.201 (audit D12): nil-guard ally_pos after the entry checks.
    if not ally_pos then return false end
    -- Find a gap-closer enemy within the live Grenade radius of the ally.
    -- v6.15.195 (audit A3): read the radius from D's KV instead of the
    -- hardcoded 375 — the v6.15.169 KV migration set up state.item_kv but
    -- missed this site. Behaviour-neutral at current KV; auto-tracks a
    -- Valve retune.
    local d_ab = ability(A.D)
    local d_radius = (d_ab and state.item_kv(d_ab, "radius", 375)) or 375
    -- v6.15.293: the hero the grenade is for is the enemy hero nearest the
    -- ally inside that radius. This read nearby[1] of NPCs.InRadius, a list
    -- that is neither sorted nor heroes only (BEH C16): a creep or a farther
    -- hero stood in for him, so the grenade went out when only creeps were
    -- in reach, and the BKB test below looked at the wrong unit.
    local foes = Entity.GetHeroesInRadius(ally, d_radius, Enum.TeamType.TEAM_ENEMY)
    local closest, closest_d
    for i = 1, (foes and #foes or 0) do
        local e = foes[i]
        local ep = e and Entity.IsEntity(e) and Target.IsAlive(e) and Entity.GetAbsOrigin(e)
        local d = ep and ep:Distance2D(ally_pos)
        if d and (not closest_d or d < closest_d) then closest, closest_d = e, d end
    end
    if not closest then return false end
    -- Reject if the closest enemy is BKB'd (G12)
    if NPC.HasState(closest, MS.MODIFIER_STATE_MAGIC_IMMUNE) then return false end

    if issue_cast_position("save_ally_d", ability(A.D), ally_pos) then
        mark_layer2_fired(); return true
    end
    return false
end

-- v6.14 C3: smoke / fog-ambush detection. Counts enemy heroes within `radius`
-- of Sniper that were visible recently (>= 3s ago, <= 30s ago) but are now
-- dormant / not visible. The "they were close and now they're missing" pattern
-- is the strongest fog-ambush signal Sniper can read without a ward network.
--
--   `>= 2` candidates → "alert" — pre-fire BKB if HP < 60% AND BKB ready
--                       (with reserve_penalty bypass — this is the emergency
--                       it was held for).
--   `>= 1` candidate  → "watch" — log only.
--   else              → "ok".
--
-- Updates `state.smoke_state` for the HUD chip. Throttled to 4Hz.
local function smoke_detect_tick()
    if not state.menu or not state.menu.smoke_detect or not state.menu.smoke_detect:Get() then
        state.smoke_state = "off"; return
    end
    local me = state.self_npc
    if not me then return end
    if (now() - state.last_smoke_warn_t) < 0.25 then return end  -- 4Hz
    state.last_smoke_warn_t = now()

    local me_pos = Entity.GetAbsOrigin(me)
    local me_team = Entity.GetTeamNum(me)
    local all_heroes = Heroes.GetAll() or {}
    local missing = 0
    local missing_names = {}
    local t_now = GlobalVars.GetCurTime()
    for i = 1, #all_heroes do
        local h = all_heroes[i]
        if Entity.GetTeamNum(h) ~= me_team
           and Target.IsAlive(h)
           and Target.NotClone(h)           -- v6.14.1 L: clones over illusion-only
           and Entity.IsDormant(h) then     -- v6.14.1 M10: must be currently in fog
            local last_t = Hero.GetLastVisibleTime(h)
            if last_t then
                local age = t_now - last_t
                -- Was seen 3-30s ago AND currently dormant → potentially smoked.
                if age > 3.0 and age < 30.0 then
                    -- Last visible position close to us?
                    local last_pos = Hero.GetLastMaphackPos(h)
                    if last_pos then
                        local dx = last_pos.x - me_pos.x
                        local dy = last_pos.y - me_pos.y
                        local d2 = dx*dx + dy*dy
                        if d2 < 1500*1500 then
                            missing = missing + 1
                            if #missing_names < 3 then
                                missing_names[#missing_names + 1] = uname(h)
                            end
                        end
                    end
                end
            end
        end
    end

    local prev = state.smoke_state
    if missing >= 2 then
        state.smoke_state = "alert"
        if prev ~= "alert" then
            tlog(1, "smoke_alert", { missing = missing,
                names = table.concat(missing_names, ",") })
        end
        -- Pre-fire BKB if low HP (don't fire on full HP — too speculative).
        -- v6.15 C4: also try Glimmer as a cheaper alternative when BKB is on
        -- CD or not built. Glimmer breaks vision so a smoked gang loses the
        -- pick-off target; lower opportunity cost than BKB.
        local hp = Entity.GetHealth(me) or 0
        local hpmax = Entity.GetMaxHealth(me) or 1
        local hp_frac = hp / hpmax
        -- Same press test as the walk (see self_can_cast_abilities).
        if hp_frac < 0.60 and layer2_can_fire() and state.self_can_use_items() then
            -- v6.15.2 low: skip if a self-immunity / self-invis modifier is
            -- already active (avoids re-fire spam if smoke alert lingers).
            local me_npc = state.self_npc
            local self_bkb = NPC.HasState(me_npc, MS.MODIFIER_STATE_MAGIC_IMMUNE)
            local self_glimmer = NPC.HasModifier(me_npc, "modifier_item_glimmer_cape_fade")
                                or NPC.HasModifier(me_npc, "modifier_item_glimmer_cape")
            if save_is_ready("item_black_king_bar") and not self_bkb then
                local it = NPCLib.item(state.self_npc,"item_black_king_bar")
                if it and issue_item_no_target("smoke_prefire_bkb", "def", it) then
                    record_save("smoke_prefire", "item_black_king_bar", nil)
                end
            elseif hp_frac < 0.80 and save_is_ready("item_glimmer_cape") and not self_glimmer then
                local it = NPCLib.item(state.self_npc,"item_glimmer_cape")
                if it and issue_item_self("smoke_prefire_glimmer", "def", it) then
                    record_save("smoke_prefire", "item_glimmer_cape", nil)
                end
            end
        end
    elseif missing == 1 then
        state.smoke_state = "watch"
        if prev == "ok" then tlog(2, "smoke_watch", { name = missing_names[1] or "?" }) end
    else
        state.smoke_state = "ok"
    end
end

-- v6.15.293: an item's reach from Sniper, its live cast range plus his
-- cast range bonus (Aether Lens, talents). `fallback` stands in for a handle
-- that gives no range. The ally saves had numbers of their own.
state.item_cast_range = function(it, fallback)
    local base = it and Ability.GetCastRange(it) or 0
    if not base or base <= 0 then base = fallback end
    local me = state.self_npc
    return base + (me and NPC.GetCastRangeBonus(me) or 0)
end

-- v6.15.293: is an enemy hero's spell on this ally now? True when he carries
-- a modifier that threat_data's THREAT_PROFILE files under a spell school
-- (magical or pure; physical rows and positional ones with no school do not
-- count), found by its own name or its canonical one, and cast by an enemy
-- hero. Second value: the modifier's name, for the log.
state.ally_spell_pressure = function(ally)
    if not (NPC.GetModifiers and ally and Entity.IsEntity(ally)) then return false, nil end
    local ok, mods = pcall(NPC.GetModifiers, ally)
    if not ok or type(mods) ~= "table" then return false, nil end
    local profiles = TD.THREAT_PROFILE or {}
    local my_team = state.self_npc and Entity.GetTeamNum(state.self_npc)
    for i = 1, #mods do
        local m = mods[i]
        local name = m and Modifier.GetName(m)
        local row = name and (profiles[name] or profiles[TD.CanonicalMod(name) or name])
        if row and (row.school == "magical" or row.school == "pure") then
            local c = Modifier.GetCaster(m)
            if c and Entity.IsEntity(c) and NPC.IsHero(c)
               and Entity.GetTeamNum(c) ~= my_team then
                return true, name
            end
        end
    end
    return false, nil
end

ally_save_scan = function()
    local me = state.self_npc
    if not me then return end
    -- v6.14 C2: HP-fraction threshold is now user-tunable.
    local pct = state.menu and state.menu.ally_save_pct and state.menu.ally_save_pct:Get() or 30
    local threshold = pct / 100
    -- v6.15 C2: extended ally-save — Lotus / Glimmer / grenade. v6.15.2 H3:
    -- sort allies by HP-fraction (lowest first) before iterating so the
    -- MOST-injured ally gets the save first. Previously iteration order was
    -- whatever NPCs/Entity radius API returned, which biased to the first
    -- ally in radius order — wrong ally saved in 5v5.
    local SCAN_R = 900  -- v6.15.2 C2: Lotus range corrected 1200→900
    local allies_raw = Entity.GetHeroesInRadius(me, SCAN_R, Enum.TeamType.TEAM_FRIEND)
    if not allies_raw then return end
    local needy = {}
    for i = 1, #allies_raw do
        local a = allies_raw[i]
        if a ~= me and Target.IsAlive(a) and Target.NotIllusion(a) then
            local hp = Entity.GetHealth(a)
            local hpmax = Entity.GetMaxHealth(a)
            local hp_frac = (hpmax > 0) and (hp / hpmax) or 1
            if hp_frac < threshold then
                needy[#needy + 1] = { ally = a, hp_frac = hp_frac }
            end
        end
    end
    table.sort(needy, function(x, y) return x.hp_frac < y.hp_frac end)
    -- Same press test as the walk (see self_can_cast_abilities); the
    -- grenade path asks its own inside try_save_ally.
    local items_ok = state.self_can_use_items()
    for i = 1, #needy do
        local a = needy[i].ally
        local hp_frac = needy[i].hp_frac
        -- Try grenade first (closest range, breaks gap-closers). v6.15.191:
        -- only grenade-peel when an enemy is actually near the ally. A
        -- friend merely low on HP (creeps, or already disengaging) is not
        -- worth the grenade — it stays reserved for a real threat. Mirrors
        -- the enemy-proximity gate the Glimmer path below already uses.
        if ability_ready(A.D) and dist_to(a) <= state.grenade_cast_range() then
            local foes = Entity.GetHeroesInRadius(a, 600, Enum.TeamType.TEAM_ENEMY)
            if foes and #foes > 0 and try_save_ally(a) then return end
        end
        -- v6.15 C2: Lotus-give to deeply-injured ally taking magic
        -- pressure. v6.15.293: with the pressure test this line always
        -- promised and the code never had (BEH C16): an enemy hero's spell
        -- is on him now (state.ally_spell_pressure). Lotus answers spells:
        -- it lifts a basic debuff and reflects the next targeted spell for
        -- 5 s. An ally who is only being hit gets the Glimmer below. The
        -- reach is the item's live cast range (900 in 7.42a) plus Sniper's
        -- cast range bonus.
        if items_ok and hp_frac < threshold * 0.8 and save_is_ready("item_lotus_orb") then
            local it = NPCLib.item(state.self_npc, "item_lotus_orb")
            if it and dist_to(a) <= state.item_cast_range(it, 900) then
                local pressed, by = state.ally_spell_pressure(a)
                if not pressed then
                    tlog(3, "ally_save_skip", {
                        item = "lotus", ally = uname(a), reason = "no_spell_pressure",
                    })
                elseif layer2_can_fire()
                   and issue_item_target("save_ally_lotus", "def", it, a) then
                    tlog(2, "ally_lotus_pressure", { ally = uname(a), mod = by })
                    record_save("save_ally_lotus", "item_lotus_orb", nil)
                    return
                end
            end
        end
        -- v6.15 C2: Glimmer-give for ally being right-clicked. Invis breaks
        -- target lock on auto-attackers. v6.15.293: the reach is the item's
        -- live cast range plus Sniper's bonus (600 and a 15 s cooldown in
        -- 7.42a). It was 800 here, so between 600 and 800 the order walked
        -- Sniper toward the fight before the cast (LIB-08a).
        if items_ok and save_is_ready("item_glimmer_cape") then
            local it = NPCLib.item(state.self_npc, "item_glimmer_cape")
            if it and dist_to(a) <= state.item_cast_range(it, 600) then
                local nearby = Entity.GetHeroesInRadius(a, 600, Enum.TeamType.TEAM_ENEMY)
                if nearby and #nearby > 0 and layer2_can_fire()
                   and issue_item_target("save_ally_glimmer", "def", it, a) then
                    record_save("save_ally_glimmer", "item_glimmer_cape", nil)
                    return
                end
            end
        end
    end
end

-- Specialized: Bane Nightmare post-landing. Sniper is asleep so most items
-- can't be cast — Eul/Manta/BKB are queued by the engine and resolve only on
-- wake (damage breaks sleep). The pre-emptive save from the anim handler is
-- the primary defense; this is a backstop.
local function save_bane_nightmare()
    try_save_self("bane_nightmare_modlanded", "modifier_bane_nightmare")
end

-- Specialized: channel ON self (Bane Grip / Pudge Dismember / Shaman Shackles).
--
-- First tries the self-save chain (Eul, Pike-self, grenade-self, etc.). If
-- that fails AND grenade-on-caster geometry would actually break the tether,
-- fires grenade at caster as a last resort. The previous code fired grenade-
-- on-caster unconditionally when self-save failed, which against Bane Fiend
-- Grip from 100u away just wasted the grenade CD (push 475u → caster at
-- 575u, still inside 875u tether).
local function save_channel_on_self(caster, threat_mod)
    if not layer2_can_fire() then return end
    if try_save_self("channel_on_me", threat_mod, caster) then return end

    -- Fallback: grenade on caster. Knockback breaks channel via ROOT_DISABLES
    -- and forces the caster out of tether range (if push is enough).
    -- Same press test as the walk (see self_can_cast_abilities). Many channels
    -- on Sniper also disable him (Dismember, Fiend's Grip, Shackles), so the
    -- walk above has often just skipped the grenade for that reason, and a
    -- press here would book a save the game refuses.
    if not self_can_cast_abilities() or not save_is_ready("grenade_at_caster") then return end
    if dist_to(caster) > state.grenade_cast_range() then return end
    if NPC.HasState(caster, MS.MODIFIER_STATE_MAGIC_IMMUNE) then return end

    -- Tether-distance check: if pushing the caster 475u still leaves them
    -- inside the tether, the fallback won't actually save Sniper. Skip.
    local tether = THREAT_TETHER_RANGE[threat_mod or ""]
    if tether then
        local cur_d = dist_to(caster)
        local push  = SAVE_PUSH_DISTANCE.grenade_self or 475
        if (cur_d + push) <= tether then
            tlog(3, "channel_source_skip_tether_unreachable", {
                threat = threat_mod, cur = string.format("%.0f", cur_d),
                tether = tether,
            })
            return
        end
    end

    -- v6.15.253: delegate to grenade_at_caster.fire so this channel-source
    -- save path inherits the v6.15.252 midpoint cast AND the v6.15.253
    -- facing-aware rotation. Pre-v6.15.253 this raw-cast at the caster --
    -- max stun for channel interrupt but no Sniper displacement geometry,
    -- and no facing gate (the gate is inside grenade_at_caster.fire).
    -- Same dispatch the regular save chain would use, just triggered by
    -- on_enemy_channel_start instead of armed_threats_tick.
    local grenade_fn = SAVE_FIRE and SAVE_FIRE.grenade_at_caster
                                  and SAVE_FIRE.grenade_at_caster.fire
    if grenade_fn and grenade_fn("channel_on_me_d", caster, threat_mod) then
        record_save("channel_on_me_source", "grenade_at_caster", threat_mod, caster)
    end
end

-- Damage-rate panic: projected damage over the next 1.5s, with a 1.5× safety
-- factor, exceeds current HP → fire defensive chain. v6.14.1 M2: the prior
-- math (`rate * 1.5 < hp`) had no safety factor — fired only when next 1.5s
-- of damage at current rate matched HP exactly. Adding the 1.5 safety:
-- threshold = rate × 1.5 (1.5s ahead) × 1.5 (safety) = rate × 2.25. Fires
-- earlier so the save resolves before HP hits 0.
damage_rate_panic_check = function()
    local me = state.self_npc
    if not me then return end
    local rate = Damage.GetDamageRate(me, 1.5)
    if not rate or rate <= 0 then return end
    local hp = Entity.GetHealth(me)
    if rate * 2.25 < hp then return end
    -- v6.15.144: throttle the panic retry. This check runs EVERY tick; while
    -- the damage-rate condition holds and no save is available, try_save_self
    -- finds nothing and fires nothing — so layer2_can_fire's post-save
    -- throttle never engages — and the full save chain re-runs every frame,
    -- spamming save_chain_skip ×N + layer2_no_save_available (the v6.15.143
    -- demo log had 770 save_chain_skip almost entirely from this path). Gate
    -- on a retry window: the first attempt is immediate (last_dmg_panic_t
    -- starts at 0), retries wait DMG_PANIC_RETRY_S — enough to catch an item
    -- coming off cooldown without burning a frame on a dead chain every tick.
    if state.last_dmg_panic_t
       and (now() - state.last_dmg_panic_t) < state.DMG_PANIC_RETRY_S then
        return
    end
    state.last_dmg_panic_t = now()
    -- No specific threat-mod here — let the full chain try (any save helps).
    try_save_self("dmg_rate_panic")
end

-- v6.15.10: pre-emptive facing toward the most imminent threat.
-- time_to_impact = dist / move_speed; under threshold + ability ready
-- + Sniper not already facing → issue ATTACK_TARGET. The order auto-orients
-- Sniper so when the threat actually casts, the save's cast point isn't
-- extended by turn time (engine bottleneck against fast cast points like
-- Dismember 0.3s). Overrides whatever the user was doing — per user
-- directive; any user input on the next frame supersedes us.
--
-- Skips: combo key down (layer1's own ATTACK_TARGET handles facing),
-- self_alive_ok fails, R channel in flight (would cancel Assassinate),
-- cooldown not elapsed, already facing within tolerance, no threat
-- within scan radius.
-- v6.15.12: bumped TTI from 0.6 → 1.0. v6.15.11 demo showed 0 preface_attack
-- events because Bara at 600 MS with TTI<0.6 means dist<360u — by then Sniper
-- was usually already facing (kiting cone). At TTI<1.0 the trigger fires
-- around 600u where there's still meaningful turn-budget to recover.
local PRE_FACE_TTI_THRESHOLD = 1.0
local PRE_FACE_COOLDOWN      = 0.4
local PRE_FACE_ANGLE_OK      = 25
local PRE_FACE_SCAN_RADIUS   = 1000

local function enemy_has_ready_target_threat(enemy)
    for slot = 0, 5 do
        local ok_a, a = pcall(NPC.GetAbilityByIndex, enemy, slot)
        if ok_a and a and Ability.GetLevel(a) > 0 and Ability.IsReady(a) then
            local ok_n, ability_name = pcall(Ability.GetName, a)
            if ok_n and ability_name and ABILITY_TO_THREAT[ability_name] then
                return true, ability_name
            end
        end
    end
    return false, nil
end

local function pre_face_tick()
    if not state.menu then return end
    if state.menu.preface_enable and not state.menu.preface_enable:Get() then return end
    if not defense_enabled() then return end
    if state.menu.combo_key and state.menu.combo_key:IsDown() then return end
    if not self_alive_ok() then return end

    local me = state.self_npc
    local r_ability = ability(A.R)
    if r_ability and Ability.IsInAbilityPhase(r_ability) then return end

    local now_t = now()
    if (now_t - state.last_preface_t) < PRE_FACE_COOLDOWN then return end

    local me_pos = NPCLib.origin(me)
    if not me_pos then return end
    local enemies = NPCs.InRadius(me_pos, PRE_FACE_SCAN_RADIUS,
        Entity.GetTeamNum(me), Enum.TeamType.TEAM_ENEMY, true, true)
    if not enemies or #enemies == 0 then return end

    local best_e, best_tti, best_via = nil, math.huge, nil
    for _, e in ipairs(enemies) do
        if Target.IsValid(e) and Target.IsAlive(e)
           and Target.IsEnemyHero(e, me) and Target.NotIllusion(e)
        then
            local has, ability_name = enemy_has_ready_target_threat(e)
            if has then
                local d = dist_to(e)
                local sp = NPC.GetMoveSpeed(e) or 300
                if sp < 200 then sp = 200 end
                local tti = d / sp
                if tti < PRE_FACE_TTI_THRESHOLD and tti < best_tti then
                    best_e, best_tti, best_via = e, tti, ability_name
                end
            end
        end
    end

    if not best_e then return end

    -- v6.15.201 (audit D8): nil-guard. best_e was alive when picked but a
    -- one-tick race could nil the GetAbsOrigin; FindRotationAngle on nil
    -- is undefined. Skip the pre-face this tick.
    local best_pos = Entity.GetAbsOrigin(best_e)
    if not best_pos then return end
    -- v6.15.232: FindRotationAngle is radians (v6.15.215) — math.deg first.
    local angle = math.deg(math.abs(NPC.FindRotationAngle(me, best_pos)))
    if angle < PRE_FACE_ANGLE_OK then return end

    local ok = safe_issue {
        hero       = HERO_KEY,
        layer      = "def",
        intent     = "preface_" .. uname(best_e),
        order_type = UO.DOTA_UNIT_ORDER_ATTACK_TARGET,
        unit       = me,
        target     = best_e,
    }
    if ok then
        state.last_preface_t = now_t
        tlog(1, "preface_attack", {
            target = uname(best_e),
            tti    = string.format("%.2f", best_tti),
            angle  = string.format("%.0f", angle),
            via    = best_via or "?",
        })
    end
end

-- v6.15.29: cast verification tick. For each pending verification (set by
-- safe_issue when an ability cast was issued), wait ~0.6s then read the
-- ability's cooldown. If CD > 0 and increased from cd_before, the engine
-- DID execute the cast. If CD is still 0 (or didn't bump), the order
-- never resolved engine-side — Humanizer dropped it, OnPrepareUnitOrders
-- vetoed it, or the engine rejected for some state reason. This gives
-- empirical proof beyond "issued + queue_observed" of whether the cast
-- actually fired in-game.
local function cast_verify_tick()
    if not state.pending_cast_verify then return end
    local now_t = now()
    -- v6.15.38: entries are keyed by a monotonic counter so rapid re-dispatch
    -- of the same intent doesn't orphan pending retries. v.intent carries
    -- the original intent string for log payload + double_fail correlation.
    for pcv_key, v in pairs(state.pending_cast_verify) do
        local intent = v.intent or "?"
        if now_t >= v.t_check then
            local actual_cd = 0
            local actual_charges = 0
            if v.ability and Ability.GetCooldown then
                actual_cd = Ability.GetCooldown(v.ability) or 0
            end
            if v.ability and Ability.GetCurrentCharges then
                local okc, ch = pcall(Ability.GetCurrentCharges, v.ability)
                if okc and type(ch) == "number" then actual_charges = ch end
            end
            -- v6.15.34: fired=y if EITHER cooldown bumped OR charges decreased.
            -- Charge-based abilities (Shrapnel: 3 charges) only show CD bump
            -- once all charges are depleted; charges_before > charges_after
            -- is the more reliable fire indicator for them.
            local cd_bumped = actual_cd > v.cd_before + 0.05
            local charge_consumed = (v.charges_before or 0) > 0
                                    and actual_charges < v.charges_before
            local fired = cd_bumped or charge_consumed
            -- v6.15.37: queue state at check time. Diff against issue-time
            -- snapshot pinpoints whether our order entered the queue, lingered,
            -- or was consumed without firing.
            local q_total_now, q_self_now = queue_snapshot()
            -- v6.15.227: target alive/dead at verify time. With `fired`, this
            -- separates a real flood-loss (fired=n, tgt=alive) from a correct
            -- target-died abort (fired=n, tgt=dead). "-" when the cast has no
            -- unit target (Shrapnel position / Take Aim no-target).
            local tgt_state = "-"
            if v.target then
                tgt_state = (Entity.IsEntity(v.target)
                             and Target.IsAlive(v.target)) and "alive" or "dead"
            end
            tlog(1, "cast_verify", {
                intent           = intent,
                ability          = v.ability_name,
                fired            = fired and "y" or "n",
                tgt              = tgt_state,
                attempt          = tostring(v.attempt or 1),
                cd_before        = string.format("%.2f", v.cd_before),
                cd_after         = string.format("%.2f", actual_cd),
                charges_before   = tostring(v.charges_before or 0),
                charges_after    = tostring(actual_charges),
                age_ms           = string.format("%.0f", (now_t - v.t_issued) * 1000),
                cast_point       = string.format("%.2f", v.cast_point or 0),
                q_total_at_issue = tostring(v.q_total_at_issue or 0),
                q_self_at_issue  = tostring(v.q_self_at_issue or 0),
                q_total_now      = tostring(q_total_now),
                q_self_now       = tostring(q_self_now),
            })
            -- v6.15.37: second-chance retry on first failure. Engine may be
            -- slow to update CD/charges under certain conditions (extended
            -- cast point, server hitch, longer-than-expected animation).
            -- Wait +1.0s and check once more before giving up. If second
            -- attempt also fails, emit cast_verify_double_fail with Sniper's
            -- state at the moment of conclusive failure — that's the data
            -- we'd need to root-cause a stubborn engine-side drop.
            if not fired and (v.attempt or 1) < 2 then
                v.attempt = 2
                v.t_check = now_t + 1.0
            else
                if not fired then
                    local me = state.self_npc
                    local silenced = (me and NPC.IsSilenced and NPC.IsSilenced(me)) and "1" or "0"
                    local stunned = (me and NPC.IsStunned and NPC.IsStunned(me)) and "1" or "0"
                    local channelling = (me and NPC.IsChannellingAbility and NPC.IsChannellingAbility(me)) and "1" or "0"
                    local mana_now = (me and NPC.GetMana and NPC.GetMana(me)) or 0
                    tlog(1, "cast_verify_double_fail", {
                        intent      = intent,
                        ability     = v.ability_name,
                        tgt         = tgt_state,
                        silenced    = silenced,
                        stunned     = stunned,
                        channelling = channelling,
                        mana        = string.format("%.0f", mana_now),
                        q_total_now = tostring(q_total_now),
                        q_self_now  = tostring(q_self_now),
                    })
                    -- v6.15.86: R failed to fire (engine rejected/cancelled).
                    -- Clear r_in_flight markers IMMEDIATELY so brain can
                    -- retry on next layer1 tick. Without this, the abort
                    -- timer (~2.6s) would block retry for the full window
                    -- even though R never even started.
                    if v.ability_name == "sniper_assassinate" then
                        state.last_r_target          = nil
                        state.last_r_combo_name      = nil
                        state.last_r_dispatch_t      = 0
                        state.r_cast_protect_until_t = 0
                        tlog(2, "r_cast_failed_cleared", {
                            intent = intent,
                            ability = v.ability_name,
                        })
                    end
                end
                state.pending_cast_verify[pcv_key] = nil
            end
        end
    end
end

-- v6.15.58 (G12): Kinetic Field walk-into poll. Iterates state.kinetic_fields
-- (populated by OnModifierCreate) and, when Sniper's distance to a field
-- drops to ≤ 350u, fires try_save_self with the canonical kinetic-field
-- threat key. Dedup.threat_already_responded(state.responded_threats,thinker, mod) dedup prevents re-firing while
-- Sniper stays inside. Cheap iteration — typically 0-2 fields in flight.
local function kinetic_field_poll_tick()
    if not state.kinetic_fields then return end
    if not state.self_npc or not Entity.IsEntity(state.self_npc) then return end
    if not defense_enabled() then return end
    local me_pos = Entity.GetAbsOrigin(state.self_npc)
    -- v6.15.201 (audit D6): nil-guard me_pos.
    if not me_pos then return end
    for idx, entry in pairs(state.kinetic_fields) do
        local thinker = entry.thinker
        if not thinker or not Entity.IsEntity(thinker) then
            state.kinetic_fields[idx] = nil
        else
            local fp = Entity.GetAbsOrigin(thinker)
            -- v6.15.197 (audit B1): native Vector arithmetic.
            -- v6.15.201 (audit D6): nil-guard fp. A field thinker
            -- destroyed between Entity.IsEntity (passes) and GetAbsOrigin
            -- (returns nil) crashes :Distance2D without this. Clear the
            -- stale entry and skip — the next poll iterates over the
            -- pruned table.
            if not fp then
                state.kinetic_fields[idx] = nil
            else
                local d = fp:Distance2D(me_pos)
                if d <= 350 and layer2_can_fire()
                   and not Dedup.threat_already_responded(state.responded_threats,thinker, entry.mod_name)
                then
                    tlog(1, "kinetic_field_walk_in", {
                        mod = entry.mod_name,
                        caster = entry.caster and uname(entry.caster) or "-",
                        d = string.format("%.0f", d),
                    })
                    Dedup.threat_mark_responded(state.responded_threats,thinker, entry.mod_name)
                    try_save_self("kinetic_field_walk_in",
                                  "modifier_disruptor_kinetic_field_remnant",
                                  entry.caster)
                end
            end
        end
    end
end

-- v6.15.184 (cleanup): orbwalk_cancel_tick removed — it was a permanent
-- no-op since v6.15.62 (brain-side orbwalk replaced by UCZone's native
-- Hit & Run; state.pending_orbwalk_cancel was never set, so the function's
-- guard always returned immediately). No external caller — deleted along
-- with its OnUpdateEx call site.

-- v6.15.42: cast_outcome study tick. For each tracked R cast, after 5s
-- check the target's state — alive or dead, HP removed. Generates the
-- aggression efficiency data: R-kill rate, damage-per-R, commit_pred
-- accuracy (target_alive=y with full HP retained = false-positive commit).
local function cast_outcome_tick()
    if not state.pending_cast_outcomes then return end
    local t_now = now()
    for k, v in pairs(state.pending_cast_outcomes) do
        if t_now >= v.t_check then
            local alive = v.target and Target.IsValid(v.target) and Target.IsAlive(v.target)
            local hp_after = alive and Entity.GetHealth(v.target) or 0
            local hp_delta = (v.hp_before or 0) - hp_after
            local hp_delta_pct = (v.hp_max and v.hp_max > 0)
                and (hp_delta / v.hp_max * 100) or 0
            -- v6.15.55 (N2): respawn detection. v6.15.54 demo log surfaced
            -- two cast_outcomes with hp_after > hp_before (respectively 31→
            -- 2363 and 62→2386) AND alive=y AND hp_delta negative ~ -2300.
            -- Target died and respawned during the 5s observation window —
            -- a KILL we credited as a heal. respawn=y when hp_after exceeds
            -- hp_before AND hp_after is near full (hp_max × 0.9 threshold).
            -- Counts toward kills in engagement_summary regardless of the
            -- alive=y reading at check time.
            local respawn = false
            if hp_after > (v.hp_before or 0)
               and hp_after >= (v.hp_max or 1) * 0.9
            then
                respawn = true
            end
            -- v6.15.42: rolling aggression counters for engagement_summary.
            state.agg_r_casts_window = (state.agg_r_casts_window or 0) + 1
            if not alive or respawn then
                state.agg_r_kills_window = (state.agg_r_kills_window or 0) + 1
            end
            -- v6.15.172: damage-model back-check. pred_raw = the brain's
            -- predicted R damage (raw HP) snapshotted at cast time;
            -- pred_kill = whether the brain expected R alone to kill;
            -- pred_err = pred_raw - hp_delta (>0 = brain over-predicted the
            -- damage; a false-positive commit is pred_kill=y with alive=y).
            -- NOTE hp_delta is the 5s all-source HP removed (allies / DoT
            -- included) — in a solo demo it is ~= Sniper's own damage.
            local pred_err = "?"
            if v.pred_raw then
                pred_err = string.format("%.0f", v.pred_raw - hp_delta)
            end
            tlog(1, "cast_outcome", {
                intent       = v.intent or "?",
                target       = v.tgt_name or "?",
                alive        = alive and "y" or "n",
                respawn      = respawn and "y" or "n",
                hp_before    = tostring(v.hp_before or 0),
                hp_after     = tostring(hp_after),
                hp_delta     = string.format("%.0f", hp_delta),
                hp_delta_pct = string.format("%.1f", hp_delta_pct),
                hp_max       = tostring(v.hp_max or 0),
                pred_raw     = v.pred_raw and string.format("%.0f", v.pred_raw) or "?",
                pred_kill    = (v.pred_kill == nil) and "?" or (v.pred_kill and "y" or "n"),
                pred_err     = pred_err,
                -- v6.15.174: E+R tap fields — present only when this R was an
                -- E+R tap. is_tap=y marks the line; tap_e_r / tap_r_only are
                -- the tap damage calc for the two cases; tap_e = did Take Aim
                -- fire with this tap. Pair against hp_delta the same way as
                -- pred_raw.
                is_tap       = v.is_tap and "y" or "n",
                tap_e_r      = v.tap_e_r and string.format("%.0f", v.tap_e_r) or "-",
                tap_r_only   = v.tap_r_only and string.format("%.0f", v.tap_r_only) or "-",
                tap_e        = (v.tap_e_fires == nil) and "-" or (v.tap_e_fires and "y" or "n"),
            })
            -- v6.15.50 (G6 lifecycle): clear engaged_target if this dead
            -- target was the one brain was sticking to. Without this, the
            -- 2s stickiness window would keep an invalid target reference
            -- at position 1 until the timer expires.
            -- v6.15.55: also clear on respawn (target died, respawned, the
            -- entity reference is now a fresh hero with full HP — engaging
            -- the freshly-spawned target makes no sense).
            if (not alive or respawn) and v.target and state.engaged_target
               and Entity.IsEntity(v.target) and Entity.IsEntity(state.engaged_target)
               and Entity.GetIndex(v.target) == Entity.GetIndex(state.engaged_target)
            then
                state.engaged_target   = nil
                state.engaged_target_t = 0
            end
            state.pending_cast_outcomes[k] = nil
        end
    end
end

-- v6.15.42: save_outcome study tick. Tracks threats currently on Sniper
-- (state.active_threats). When the modifier disappears (threat resolved),
-- log outcome: did Sniper survive, what was the HP delta during the
-- threat window, which save fired, what was the latency from threat
-- detect to save dispatch. Generates the defense efficiency data.
local function save_outcome_tick()
    if not state.active_threats then return end
    local me = state.self_npc
    if not me or not Entity.IsEntity(me) then return end
    for mod_name, entry in pairs(state.active_threats) do
        local still_on = NPC.HasModifier and NPC.HasModifier(me, mod_name)
        if not still_on then
            local hp_end = Entity.GetHealth(me) or 0
            local alive = (hp_end > 0) and Target.IsAlive(me)
            local latency_ms = entry.t_save and ((entry.t_save - entry.t_start) * 1000) or -1
            local duration_ms = (now() - entry.t_start) * 1000
            local hp_min = entry.hp_min or entry.hp_start
            local hp_pct_min = (entry.hp_max and entry.hp_max > 0)
                and (hp_min / entry.hp_max * 100) or 0
            -- Rolling counters for engagement_summary
            state.def_threats_window = (state.def_threats_window or 0) + 1
            if alive then
                state.def_survived_window = (state.def_survived_window or 0) + 1
            end
            tlog(1, "save_outcome", {
                threat       = mod_name,
                save         = entry.save_short or "-",
                alive        = alive and "y" or "n",
                latency_ms   = string.format("%.0f", latency_ms),
                duration_ms  = string.format("%.0f", duration_ms),
                hp_start     = tostring(entry.hp_start or 0),
                hp_end       = tostring(hp_end),
                hp_min       = tostring(hp_min),
                hp_pct_min   = string.format("%.1f", hp_pct_min),
            })
            state.active_threats[mod_name] = nil
        elseif entry.hp_min then
            -- Update running HP nadir while threat is still active.
            local hp_now = Entity.GetHealth(me) or 0
            if hp_now < entry.hp_min then entry.hp_min = hp_now end
        end
    end
end

-- v6.15.42: engagement_summary study tick. Every 10s, emit a rolling
-- summary of aggression + defense efficiency. Lightweight rollup for
-- quick session-level analysis without parsing thousands of lines.
local function engagement_summary_tick()
    state.engagement_window_start = state.engagement_window_start or now()
    local t_now = now()
    if t_now - state.engagement_window_start < 10.0 then return end
    local r_casts   = state.agg_r_casts_window or 0
    local r_kills   = state.agg_r_kills_window or 0
    local threats   = state.def_threats_window or 0
    local survived  = state.def_survived_window or 0
    local me        = state.self_npc
    local hp_now    = (me and Entity.IsEntity(me) and Entity.GetHealth(me)) or 0
    local hp_max    = (me and Entity.IsEntity(me) and Entity.GetMaxHealth(me)) or 1
    local r_kill_rate = r_casts > 0 and (r_kills / r_casts * 100) or 0
    local survive_rate = threats > 0 and (survived / threats * 100) or 100
    tlog(1, "engagement_summary", {
        r_casts        = tostring(r_casts),
        r_kills        = tostring(r_kills),
        r_kill_pct     = string.format("%.0f", r_kill_rate),
        threats        = tostring(threats),
        survived       = tostring(survived),
        survive_pct    = string.format("%.0f", survive_rate),
        hp_pct_now     = string.format("%.0f", hp_now / hp_max * 100),
    })
    state.agg_r_casts_window     = 0
    state.agg_r_kills_window     = 0
    state.def_threats_window     = 0
    state.def_survived_window    = 0
    state.engagement_window_start = t_now
end

-- v6.15.23: brain-native interaction diagnostic. Polls Humanizer.GetOrderQueue
-- each tick, detects newly-appearing queue entries, logs each with source
-- attribution. Brain issues every order with callback=true (per lib/order.lua
-- line 217: "local callback = true"); native Sniper baseline + framework
-- subsystems (Dodger, Items Manager, Linkbreaker) issue with callback=false
-- (default per UCZone API). The triggerCallBack field on each queue entry
-- is a reliable brain-vs-other indicator.
--
-- Output: one `queue_observed` line per new queue entry at v1. Correlate
-- with brain's own `issued` log entries:
--   • Brain issued + matching queue_observed source=brain  → brain order
--     made it to the queue cleanly.
--   • queue_observed source=native with no preceding brain `issued`
--     → native (or another subsystem) issued the order.
--   • Brain issued with no matching queue_observed → order rejected
--     pre-queue (validation in lib/order.lua) or deduped.
--
-- v6.15.40: classify each non-brain queue entry into a likely subsystem
-- so logs distinguish which framework module issued the order. Heuristic
-- only — the framework doesn't expose subsystem identity per order. Buckets:
--   items_manager   — ability starts with "item_" (BKB / Manta / Pike / etc.)
--   native_combo    — ability starts with "sniper_" (combo script — should be
--                     near-zero if user has disabled the combo binding)
--   other_ability   — ability cast that's neither (talents, hero-passive
--                     auras, edge cases)
--   orbwalk_attack  — ATTACK_TARGET (orderType=4) without ability (Hit & Run
--                     / Orb Walker / Target Lock)
--   attack_move     — ATTACK_MOVE (orderType=3)
--   movement        — MOVE_POSITION/MOVE_TARGET (orderType=1/2; Dodger or
--                     baseline movement subsystem)
--   other           — anything not covered
local function classify_native_order(entry, ability_name)
    local ot = tonumber(entry.orderType) or 0
    if ability_name and ability_name ~= "-" and ability_name ~= "?" then
        if string.sub(ability_name, 1, 5) == "item_" then
            return "items_manager"
        elseif string.sub(ability_name, 1, 7) == "sniper_" then
            return "native_combo"
        else
            return "other_ability"
        end
    end
    if ot == 4 then return "orbwalk_attack" end
    if ot == 3 then return "attack_move"    end
    if ot == 1 or ot == 2 then return "movement" end
    return "other"
end

local function brain_native_diagnostic_tick()
    if not Humanizer or not Humanizer.GetOrderQueue then return end
    local queue = Humanizer.GetOrderQueue()
    if not queue then return end

    state.last_queue_snapshot = state.last_queue_snapshot or {}
    local new_snapshot = {}

    for i = 1, #queue do
        local entry = queue[i]
        -- Key on addTime + indexes — addTime is unique per order so this
        -- handles two orders with identical (ability,target) at different
        -- moments.
        local key = string.format("%.4f|%s|%d|%d",
            entry.addTime or 0,
            tostring(entry.orderType or "?"),
            entry.abilityIndex or 0,
            entry.targetIndex or 0)
        new_snapshot[key] = entry
        if not state.last_queue_snapshot[key] then
            local source = entry.triggerCallBack and "brain" or "native_or_other"
            local ability_name = "-"
            if entry.abilityIndex and entry.abilityIndex > 0 and Entity.Get then
                local ab = Entity.Get(entry.abilityIndex)
                -- v6.15.224: a native queue entry's abilityIndex can resolve
                -- to an item (ward dispenser, neutral item), not an ability;
                -- Ability.GetName then throws and aborts this tick for the
                -- frame. pcall keeps the diagnostic non-fatal.
                if ab and Ability and Ability.GetName then
                    local ok_name, nm = pcall(Ability.GetName, ab)
                    ability_name = (ok_name and nm) or "?"
                end
            end
            local target_name = "-"
            if entry.targetIndex and entry.targetIndex > 0 and Entity.Get then
                local tgt = Entity.Get(entry.targetIndex)
                if tgt and Entity.IsEntity(tgt) then
                    target_name = uname(tgt)
                end
            end
            -- v6.15.40: classify non-brain entries by likely subsystem.
            local subsystem = "-"
            if source ~= "brain" then
                subsystem = classify_native_order(entry, ability_name)
            end
            tlog(1, "queue_observed", {
                source     = source,
                subsystem  = subsystem,
                ability    = ability_name,
                target     = target_name,
                order_type = tostring(entry.orderType or "?"),
            })
            -- v6.15.39: count for the 5s native-activity heartbeat. Brain
            -- entries inflate alongside native ones during heavy play, so
            -- the inferred threshold below is on the native count alone.
            -- v6.15.40: also accumulate per-subsystem counts so the heartbeat
            -- breakdown shows WHICH subsystem produced the native traffic.
            if source == "brain" then
                state.native_window_brain = (state.native_window_brain or 0) + 1
            else
                state.native_window_other = (state.native_window_other or 0) + 1
                state.native_window_subsystems = state.native_window_subsystems or {}
                state.native_window_subsystems[subsystem] =
                    (state.native_window_subsystems[subsystem] or 0) + 1
            end
            -- v6.15.40: interference detector. When a native order targets
            -- Sniper's own unit within the cast-point window of brain's last
            -- in-flight cast, log brain_native_interfere. This is the direct
            -- signal that a subsystem aborted brain's R/Q — the diagnostic
            -- we need to attribute each cast failure to a specific module.
            -- Brain's last cast bookkeeping is set in safe_issue (v6.15.40).
            -- v6.15.41: dropped Entity.IsEntity(entry.unit) gate — that check
            -- was producing 0 brain_native_interfere events in v6.15.40
            -- despite 47 native sniper_* orders during brain cast windows.
            -- queue_has_baseline (which works) uses the same pattern without
            -- IsEntity, so we mirror it. If 0 events persist, the bug is
            -- elsewhere — added an `interfere_check_miss` v3 log to surface
            -- near-matches for further diagnosis.
            if source ~= "brain"
               and state.last_brain_cast
               and entry.unit
               and state.self_npc
            then
                local me_idx = Entity.GetIndex(state.self_npc)
                local unit_idx = Entity.GetIndex(entry.unit)
                local age = now() - state.last_brain_cast.t
                local in_window = age < (state.last_brain_cast.cast_point or 0) + 0.4
                if unit_idx == me_idx and in_window then
                    tlog(1, "brain_native_interfere", {
                        brain_intent   = state.last_brain_cast.intent or "?",
                        brain_ability  = state.last_brain_cast.ability_name or "?",
                        age_ms         = string.format("%.0f", age * 1000),
                        cast_point     = string.format("%.2f", state.last_brain_cast.cast_point or 0),
                        native_subsys  = subsystem,
                        native_ability = ability_name,
                        native_order   = tostring(entry.orderType or "?"),
                    })
                else
                    tlog(3, "interfere_check_miss", {
                        me_idx       = tostring(me_idx),
                        unit_idx     = tostring(unit_idx),
                        in_window    = in_window and "y" or "n",
                        age_ms       = string.format("%.0f", age * 1000),
                        brain_intent = state.last_brain_cast.intent or "?",
                    })
                end
            end

            -- v6.15.27: burial detector. Track last brain ATTACK_TARGET
            -- (order_type=4); when a native ATTACK_TARGET to a DIFFERENT
            -- target arrives within 1s, log `brain_attack_overridden`.
            -- This pinpoints the exact moment baseline orbwalker steals
            -- Sniper's focus from where brain put it.
            local ot_attack = UO and UO.DOTA_UNIT_ORDER_ATTACK_TARGET
            if tonumber(entry.orderType) == tonumber(ot_attack or 4) then
                local t_now = now()
                if source == "brain" then
                    state.last_brain_attack_target = entry.targetIndex
                    state.last_brain_attack_t = t_now
                    state.last_brain_attack_name = target_name
                else
                    -- Native attack. Was brain's last one recent + different?
                    local age = t_now - (state.last_brain_attack_t or 0)
                    if age < 1.0
                       and state.last_brain_attack_target
                       and entry.targetIndex ~= state.last_brain_attack_target
                    then
                        tlog(1, "brain_attack_overridden", {
                            brain_target  = state.last_brain_attack_name or "?",
                            native_target = target_name,
                            age_ms        = string.format("%.0f", age * 1000),
                        })
                    end
                end
            end
        end
    end

    state.last_queue_snapshot = new_snapshot

    -- v6.15.39: native-activity heartbeat. Emit a 5s-rolling summary of
    -- brain vs native queue entries so log readers can tell which portions
    -- of a session had native enabled and which had it disabled — useful
    -- for splitting analysis when the user toggles native mid-session.
    -- Native ENABLED produces sustained source=native_or_other entries
    -- (baseline orbwalker + items manager + dodger fire many orders per
    -- second); DISABLED collapses native_5s to near-zero. Threshold of 3
    -- entries per 5s is well below baseline orbwalk rate (~5-10/s observed
    -- in v6.15.26 — native produced 10x brain traffic). State transitions
    -- (active↔inactive) emit an extra log line for fast greppability.
    state.native_window_start = state.native_window_start or now()
    local t_now = now()
    if t_now - state.native_window_start >= 5.0 then
        local n_brain = state.native_window_brain or 0
        local n_other = state.native_window_other or 0
        local inferred = (n_other >= 3) and "active" or "inactive"
        -- v6.15.40: format per-subsystem counts as a single field for
        -- compact log readability. e.g. "items_manager=12,orbwalk_attack=18"
        local subs = state.native_window_subsystems or {}
        local pairs_sorted = {}
        for k, v in pairs(subs) do
            table.insert(pairs_sorted, k .. "=" .. tostring(v))
        end
        table.sort(pairs_sorted)
        local breakdown = #pairs_sorted > 0 and table.concat(pairs_sorted, ",") or "-"
        tlog(1, "native_heartbeat", {
            brain_5s   = tostring(n_brain),
            native_5s  = tostring(n_other),
            inferred   = inferred,
            subsystems = breakdown,
        })
        local prev = state.native_state_inferred
        if prev and prev ~= inferred then
            tlog(1, "native_state_transition", {
                from       = prev,
                to         = inferred,
                brain_5s   = tostring(n_brain),
                native_5s  = tostring(n_other),
                subsystems = breakdown,
            })
        end
        -- v6.15.65: Option A misconfig detector. User held combo key during
        -- this window but native heartbeat shows inactive — almost always
        -- means native Sniper combo binding is unbound (Hit & Run / Items
        -- Manager / Dodger never activate alongside brain combos). Throttled
        -- to once per 10s to avoid log spam. fallback_cursor_move_tick still
        -- covers movement; this just surfaces the misconfig in the log so
        -- the user can fix it.
        if state.native_window_combo_seen and inferred == "inactive" then
            local last_warn = state.last_config_warn_t or 0
            if (t_now - last_warn) > 10.0 then
                tlog(1, "config_warn_combo_no_native", {
                    brain_5s   = tostring(n_brain),
                    native_5s  = tostring(n_other),
                    subsystems = breakdown,
                    hint       = "combo_key_held_but_native_silent_check_option_A",
                })
                state.last_config_warn_t = t_now
            end
        end
        state.native_state_inferred    = inferred
        state.native_window_start      = t_now
        state.native_window_brain      = 0
        state.native_window_other      = 0
        state.native_window_subsystems = {}
        state.native_window_combo_seen = false
    end
end

-- v6.15.21: persistent-threat multi-fire. Threats that persist longer than
-- the Dedup.THREAT_WINDOW (2.0s) — Legion Duel 5s, Disruptor Static
-- Storm 6s — only got ONE save dispatched at modifier-create time. Brain
-- then sat idle through the rest of the threat duration. Now each tick we
-- check for these threats still on Sniper and re-fire try_save_self after
-- the dedup window has elapsed. Natural cadence ~2s (matches dedup window),
-- so grenade (10s CD) fires once at T+0, Pike (19s CD) at T+2s, Satanic at
-- T+4s, etc. — proper chain escalation over the full duration.
--
-- Only include threats where Sniper CAN ACT (not stunned/silenced).
-- Pudge Dismember and Bane Grip stun Sniper, so multi-fire is moot there
-- (Sniper can't cast during them anyway). Legion Duel restricts target-
-- selection but NOT casting; Static Storm silences abilities only (items
-- still work). So duel benefits from grenade→Pike→Satanic chain over time.
--
-- v6.15.296 (U-14): each key is the name on Sniper, each value the catalog
-- name his save chain and the dedup go by. Static Storm was keyed by
-- modifier_disruptor_static_storm_thinker, which sits on the storm's
-- thinker, so NPC.HasModifier on Sniper never found it and the storm never
-- got its repeat saves. The Duel puts one name on both heroes.
local PERSISTENT_THREAT_TICK_INTERVAL = 2.1
local PERSISTENT_THREATS = {
    modifier_legion_commander_duel  = "modifier_legion_commander_duel",
    modifier_disruptor_static_storm = "modifier_disruptor_static_storm_thinker",  -- items work; abilities silenced
}

local function persistent_threats_tick()
    local me = state.self_npc
    if not me or not Entity.IsAlive(me) then return end
    if not defense_enabled() then return end
    state.last_persistent_tick_t = state.last_persistent_tick_t or {}
    local now_t = now()
    for mod_name, threat in pairs(PERSISTENT_THREATS) do
        if NPC.HasModifier(me, mod_name) then
            local last_t = state.last_persistent_tick_t[mod_name] or 0
            if (now_t - last_t) >= PERSISTENT_THREAT_TICK_INTERVAL then
                state.last_persistent_tick_t[mod_name] = now_t
                local mod = NPC.GetModifier(me, mod_name)
                local caster = mod and Modifier.GetCaster(mod)
                if caster and Entity.IsEntity(caster) and Target.IsAlive(caster)
                   and layer2_can_fire()
                then
                    -- Clear the responded_threats entry for this (caster,threat)
                    -- so try_save_self proceeds. The dedup is appropriate for
                    -- one-shot triggers (anim + OnModifierCreate firing same
                    -- threat) but NOT for persistent multi-fire.
                    Dedup.threat_clear_responded(state.responded_threats, caster, threat)
                    tlog(1, "persistent_threat_tick", {
                        mod = mod_name, caster = uname(caster),
                    })
                    try_save_self("persistent_" .. mod_name, threat, caster)
                end
            end
        else
            -- Modifier expired or wasn't present this tick — clear timer.
            state.last_persistent_tick_t[mod_name] = nil
        end
    end
end

-- v6.15.297 (U-02): Global Silence met alone (state.NEAR_ONLY), watched
-- while it lasts. Each entry is keyed by the catalog name and keeps the
-- name on Sniper, which is the one the watch reads. It is dropped when the
-- silence leaves him (near_wait_end why=gone) or when less than
-- NEAR_LATE_MIN_S of it is left (why=short): a save that late would spend
-- a cooldown on a silence that is already ending. An end that cannot be
-- read keeps the watch until the silence leaves him. When an enemy hero
-- comes near, the walk runs then (near_answer; the save's intent is
-- near_<name>). A save sent in the last LAYER2_REACTION_WINDOW holds it to
-- a later tick, as it holds every walk.
state.near_wait = {}

state.near_note = function(name, threat_mod, caster)
    if not state.NEAR_ONLY[threat_mod] or not defense_enabled() then return end
    if state.enemy_hero_near() then return end
    local left = state.mod_time_left(state.self_npc, name)
    state.near_wait[threat_mod] = { name = name, caster = caster, t = now() }
    tlog(1, "near_wait", { mod = threat_mod, r = state.NEAR_ENEMY_R,
        left = (left and left ~= math.huge) and string.format("%.2f", left) or nil })
end

state.near_watch_tick = function()
    if not next(state.near_wait) then return end
    local me = state.self_npc
    for threat_mod, w in pairs(state.near_wait) do
        local left = me and Entity.IsAlive(me) and state.mod_time_left(me, w.name) or nil
        if not left or left < state.NEAR_LATE_MIN_S then
            state.near_wait[threat_mod] = nil
            tlog(2, "near_wait_end", { mod = threat_mod, why = left and "short" or "gone" })
        else
            local foe = state.enemy_hero_near()
            if foe and layer2_can_fire() then
                state.near_wait[threat_mod] = nil
                tlog(1, "near_answer", { mod = threat_mod, hero = uname(foe),
                    after = string.format("%.2f", now() - w.t),
                    left = (left ~= math.huge) and string.format("%.2f", left) or nil })
                try_save_self("near_" .. threat_mod, threat_mod, w.caster)
            end
        end
    end
end

-- Armed-ETA processor for homing threats. Iterates state.armed_threats, fires
-- the save chain (with proper threat-mod filter) when the projected impact
-- ETA falls below the entry's trigger threshold. Self-prunes stale entries.
-- v6.5: two-stage trigger for homing close_gap threats (Bara, Tusk). The
-- earlier single-eta_trigger model (fire chain at ETA 0.8s) caused a combo
-- with baseline Pike: at ETA 0.8s the charger is at ~480u (Bara) which is
-- OUTSIDE Pike's 425u cast range, so the chain falls to grenade_at_caster
-- and fires that. Then baseline Linkbreaker / Items Manager fires Pike a
-- tick later when the charger enters 425u — combo from the user's POV.
--
-- New behavior:
--   1. If Pike is ready AND charger is already in Pike's 425u range: fire
--      chain immediately. Pike-first override ensures Pike fires. Done.
--   2. Else if ETA <= eta_trigger:
--      a. If Pike is ready AND charger will enter 425u within ~0.15s of
--         eta_speed: DEFER — wait for Pike range. Pre-empts baseline Pike.
--      b. Otherwise (Pike not ready or charger still far): fire chain.
--         Chain falls through to grenade_at_caster or other items.
--   3. Final safety: if ETA <= 0.35s and still not fired, force-fire chain
--      regardless of Pike state. Don't let deferral push past the impact.
local function armed_threats_tick()
    if not next(state.armed_threats) then return end
    local me = state.self_npc
    if not me then return end
    for key, entry in pairs(state.armed_threats) do
        if not entry.caster or not Entity.IsEntity(entry.caster)
           or not Target.IsAlive(entry.caster) then
            tlog(2, "armed_threat_invalidated", { key = key })
            state.armed_threats[key] = nil
        else
            local d = dist_to(entry.caster)
            -- v6.15.143: drop an instant-blink entry that never arrived, so a
            -- stale key cannot block on_gap_close from re-arming the next
            -- blink (a targeted blink always lands — this is a safety net).
            if entry.instant_blink and not entry.fired and entry.t
               and (now() - entry.t) > state.BLINK_ARRIVE_TIMEOUT_S then
                tlog(2, "armed_threat_blink_expired", {
                    key = key, dist = string.format("%.0f", d),
                })
                state.armed_threats[key] = nil
            elseif not entry.fired and Entity.IsDormant(entry.caster) then
                -- v6.15.296 (U-14): a caster in the fog keeps the position he
                -- was last seen at, so d and the ETA from it are stale, and
                -- Pike cannot target him. A Charge cast from the fog arms
                -- from its mark now, so the entry waits here until he is
                -- seen again; the mark leaving Sniper still clears it.
                if not entry.fog_logged then
                    entry.fog_logged = true
                    tlog(3, "armed_threat_wait_visible", { key = key })
                end
            elseif not entry.fired and state.armed_waits_for_start(key, entry, d) then
                -- v6.15.298: armed before the caster set off (a Snowball,
                -- armed at its cast while Tusk gathers it), so his distance
                -- says nothing yet about when it lands.
            elseif not entry.fired then
                local eta = d / (entry.eta_speed > 0 and entry.eta_speed or 600)
                local pike_ready = NPCLib.item_ready(state.self_npc,"item_hurricane_pike")
                local pike_in_range = d <= state.pike_enemy_range()

                local should_fire = false
                local fire_reason = nil

                if entry.instant_blink then
                    -- v6.15.143: an instant blink (PA Phantom Strike)
                    -- TELEPORTS the caster to melee range — there is no
                    -- travel window to race, so the eta stages are
                    -- meaningless. The eta_critical stage (eta<=0.35,
                    -- eta=d/1500) force-fired the save mid-blink at
                    -- d~435-525 — OUTSIDE Pike's 425u cast range — and Pike's
                    -- fire closure then refused (out of range). The chain
                    -- fell through to grenade (600u, reaches) WITH shard, but
                    -- to nothing useful WITHOUT shard — the user-reported
                    -- "Pike doesn't work on anti-gap until shard / a combo".
                    -- Fire only once the caster has ARRIVED and SETTLED at
                    -- melee. v6.15.149 (D5): d<=425 fired mid-blink-settle (a
                    -- demo logged a fire at d~256 with PA still settling) —
                    -- the Pike push then acted on an unsettled target. PA
                    -- Phantom Strike lands at melee (~150-250u); wait for the
                    -- caster to settle inside BLINK_ARRIVE_DIST_U so the push
                    -- acts on the target's final position. Still well inside
                    -- every displacement save's range (Pike 425 / D / Force).
                    if d <= state.BLINK_ARRIVE_DIST_U then
                        -- v6.15.253: settle window. First tick we detect
                        -- blink_arrived, stamp entry.arrived_at and DEFER.
                        -- Next tick (>=BLINK_SETTLE_S later), the caster's
                        -- network position has settled and pike fire's
                        -- dist_to check sees the final position. Without
                        -- this, the v6.15.252 log showed cast_verify_
                        -- double_fail on pike: armed_threats_tick saw PA
                        -- at d=56 but pike fire at order-issue time still
                        -- saw the old far position, engine rejected the
                        -- cast (cd_after=0). User report: "Pike was fired
                        -- while PA was on middle of the blink, which
                        -- causes the pike not to work."
                        if not entry.arrived_at then
                            entry.arrived_at = now()
                            tlog(3, "armed_threat_blink_settle", {
                                key = key, dist = string.format("%.0f", d),
                            })
                        elseif (now() - entry.arrived_at) >= state.BLINK_SETTLE_S then
                            should_fire = true
                            fire_reason = "blink_arrived"
                        end
                    end
                elseif pike_ready and pike_in_range then
                    -- Stage 1: Pike viable right now.
                    should_fire = true
                    fire_reason = "pike_in_range"
                elseif eta <= 0.35 then
                    -- Stage 3: force-fire safety net.
                    should_fire = true
                    fire_reason = "eta_critical"
                elseif eta <= entry.eta_trigger then
                    -- Stage 2: eta_trigger reached.
                    local will_enter_pike_soon = pike_ready
                        and (d - state.pike_enemy_range()) < (entry.eta_speed * 0.15)
                    if will_enter_pike_soon then
                        -- Defer; wait for Pike's range.
                        tlog(3, "armed_threat_defer_for_pike", {
                            key = key, dist = string.format("%.0f", d),
                            eta = string.format("%.2f", eta),
                        })
                    else
                        should_fire = true
                        fire_reason = "eta_trigger"
                    end
                end

                -- v6.13 Bug #1: cross-check threat-response dedup before
                -- firing. Without this, the anim handler (on_gap_close)
                -- fires a save at T=0, marks responded; then armed_threats_tick
                -- crosses ETA threshold and fires a SECOND save on the same
                -- threat — violating the no-combo rule for Bara/Tusk.
                if should_fire and Dedup.threat_already_responded(state.responded_threats,entry.caster, entry.threat_mod) then
                    entry.fired = true   -- stop re-evaluating this entry
                    should_fire = false
                    -- v6.15.133: clear the entry so a FUTURE cast re-arms.
                    -- See the armed_threats[key]=nil note in the should_fire
                    -- block below — same stale-key bug.
                    state.armed_threats[key] = nil
                    tlog(2, "armed_threat_skip_responded", {
                        key = key, eta = string.format("%.2f", eta),
                    })
                end

                if should_fire then
                    entry.fired = true
                    -- v6.15.133: REMOVE the armed entry once its save fires.
                    -- The instant-blink path keys the entry by ability name
                    -- ("instant_blink:phantom_assassin_phantom_strike"), and
                    -- on_gap_close only arms when `not state.armed_threats[key]`.
                    -- Leaving a fired entry in place means the SECOND (and
                    -- every later) PA Phantom Strike finds the stale key,
                    -- skips re-arming, and on_gap_close returns with no save —
                    -- the user-reported "on the second PA blink Pike did not
                    -- activate". Clearing the entry here lets each new cast
                    -- re-arm and get the full Pike-first chain; the
                    -- responded-threats dedup still guards same-cast
                    -- double-fire from the modifier-create path.
                    state.armed_threats[key] = nil
                    tlog(1, "armed_threat_fire", {
                        key = key, eta = string.format("%.2f", eta),
                        dist = string.format("%.0f", d), via = fire_reason,
                    })
                    try_save_self("armed_" .. key, entry.threat_mod, entry.caster, nil, entry.ability)
                    -- Mark responded so the modifier-create path (which lands
                    -- shortly after charge impact) doesn't re-fire on the same threat.
                    Dedup.threat_mark_responded(state.responded_threats,entry.caster, entry.threat_mod)
                end
            end
        end
    end
end

-- v6.15.296 (U-14, the owner's decision D: "Only when it targets Sniper").
-- Arms the Charge of Darkness save when a Charge mark lands on Sniper
-- (OnModifierCreate; `mark` is the name that landed, for the log and for
-- clearing). It used to arm from the modifier on Spirit Breaker himself,
-- which he carries whoever he charges: a Charge at an ally armed it too, and
-- the save went out if his path passed near Sniper. And a Charge cast from
-- the fog never armed, since modifiers on a hero out of sight are not seen.
-- The caster comes from the mark; if the game names none, the enemy hero
-- who carries the Charge stands in (Bex does the same). One save a Charge:
-- a second mark from the same caster keeps the armed entry, and a mark
-- that lands after the save went out arms nothing.
state.arm_bara_charge = function(caster, mark)
    local me = state.self_npc
    if not me then return false end
    local from = "mark"
    if not (caster and Entity.IsEntity(caster)) then
        caster, from = nil, "carrier"
        local heroes = Heroes.GetAll() or {}
        for i = 1, #heroes do
            local h = heroes[i]
            if Target.IsEnemyHero(h, me)
               and NPC.HasModifier(h, "modifier_spirit_breaker_charge_of_darkness") then
                caster = h
                break
            end
        end
        if not caster then
            tlog(1, "bara_charge_no_caster", { mark = mark })
            return false
        end
    end
    if not Target.IsEnemyHero(caster, me) then return false end
    local existing = state.armed_threats["bara_charge"]
    if existing and existing.caster == caster then return false end
    if Dedup.threat_already_responded(state.responded_threats, caster,
                                      "modifier_spirit_breaker_charge_of_darkness") then
        tlog(2, "bara_charge_mark_after_save", { caster = uname(caster), mark = mark })
        return false
    end
    tlog(1, "bara_charge_armed", {
        caster = uname(caster), mark = mark, from = from,
        dist = string.format("%.0f", dist_to(caster)),
        fog = Entity.IsDormant(caster) and "y" or nil,
    })
    state.armed_threats["bara_charge"] = {
        caster      = caster,
        threat_mod  = "modifier_spirit_breaker_charge_of_darkness",
        mark        = mark,
        eta_speed   = 600,
        -- v5.5: raised from 0.6 to 0.8 for more reaction cushion. The fire
        -- window holds Sniper's turn toward Bara (up to ~0.15s for 180
        -- degrees), the grenade's 0.1s cast point and its 0.4s
        -- knockback flight on Bara: ~0.65s in all, so 0.6s was too tight
        -- when Sniper started facing away from Bara (the user's "not fired
        -- at right time" report).
        eta_trigger = 0.8,
        fired       = false,
    }
    return true
end

-- v6.15.298 (the owner's card answer on Tusk's Snowball: "Yes, like the
-- Charge"). The Snowball costs Sniper a save only when it is at him, and
-- the save goes once, as the ball arrives. Up to v6.15.297 it armed from
-- the roll, the modifier on Tusk himself, which he carries whoever the
-- ball is at; and the mark the Snowball puts on Sniper drew a second save
-- at the cast, from the mark's own catalog row.
-- That mark, modifier_tusk_snowball_target, arms it now. It lands as Tusk
-- casts, and Bex arms from it too. Tusk then gathers for up to 3 s
-- (snowball_windup, 7.42a data; he may launch it sooner) before the ball
-- rolls, so the entry is not timed until it does: while he gathers, his
-- distance says nothing about when the ball lands, and a Tusk 400 away
-- would pass for one about to.
-- v6.15.302: the launch is read from Tusk leaving the spot he gathers on.
-- 298 waited for the roll, the modifier on him, but the owner's test run
-- showed Tusk carrying it from the cast, in the same tick as the mark,
-- through a 2.9 s gather. The launch showed only as the ball's projectile
-- and Tusk moving at 600 a second. So on 298 a Tusk who cast from within
-- 600 would have drawn the save at the cast. The entry now starts once he
-- has moved SNOWBALL_LAUNCH_MOVE from where he was first seen in the wait.
-- If that is not seen by SNOWBALL_ROLL_WAIT_S (Tusk in the fog), the entry
-- is timed anyway.
state.SNOWBALL             = "modifier_tusk_snowball_movement"
state.SNOWBALL_MARK        = "modifier_tusk_snowball_target"
state.SNOWBALL_ROLL_WAIT_S = 3.5    -- the longest gather and a margin [GUESS]
state.SNOWBALL_LAUNCH_MOVE = 50     -- [GUESS] more than a gather moves him

-- The enemy hero carrying a Snowball's roll (from his cast on), or nil.
state.snowball_carrier = function()
    local me = state.self_npc
    local heroes = Heroes.GetAll() or {}
    for i = 1, #heroes do
        local h = heroes[i]
        if Target.IsEnemyHero(h, me) and NPC.HasModifier(h, state.SNOWBALL) then
            return h
        end
    end
    return nil
end

-- Arms the Snowball save for `caster`, the mark's caster. If the game names
-- none, the enemy hero carrying the roll stands in; when the mark comes
-- first in the tick, the roll arms it as it lands (OnModifierCreate).
-- `from` is "mark" or "carrier", for the log. One save a Snowball, as for
-- the Charge: a second mark from the same caster keeps the entry, and one
-- after the save arms nothing.
state.arm_tusk_snowball = function(caster, mark, from)
    local me = state.self_npc
    if not me then return false end
    if not (caster and Entity.IsEntity(caster)) then
        caster, from = state.snowball_carrier(), "carrier"
        if not caster then
            tlog(2, "tusk_snowball_wait_caster", { mark = mark })
            return false
        end
    end
    if not Target.IsEnemyHero(caster, me) then return false end
    local existing = state.armed_threats["tusk_snowball"]
    if existing and existing.caster == caster then return false end
    if Dedup.threat_already_responded(state.responded_threats, caster, state.SNOWBALL) then
        tlog(2, "tusk_snowball_mark_after_save", { caster = uname(caster), mark = mark })
        return false
    end
    local fog = Entity.IsDormant(caster)
    tlog(1, "tusk_snowball_armed", {
        caster = uname(caster), mark = mark, from = from,
        dist = string.format("%.0f", dist_to(caster)),
        fog = fog and "y" or nil,
    })
    state.armed_threats["tusk_snowball"] = {
        caster       = caster,
        threat_mod   = state.SNOWBALL,
        mark         = mark,
        -- the spot he gathers on; from the fog, where he is first seen
        start_pos    = (not fog) and Entity.GetAbsOrigin(caster) or nil,
        start_move   = state.SNOWBALL_LAUNCH_MOVE,
        start_wait_s = state.SNOWBALL_ROLL_WAIT_S,
        armed_at     = now(),
        -- v6's timing, kept in this build: 0.5 s at 1,200 a second (v6.6),
        -- so the save goes with the ball 425 to 600 units out. The 7.42a
        -- data give the ball 575 to 650 a second (Bex measured 625), which
        -- makes that 0.7 to 1 s before the hit; v7 times it by the ball's
        -- own speed.
        eta_speed    = 1200,
        eta_trigger  = 0.5,
        fired        = false,
    }
    return true
end

-- v6.15.298: true while an armed entry waits for its caster to set off. An
-- entry with `start_move` was armed before the run began (the Snowball, at
-- its cast): it is timed once the caster has moved start_move from
-- start_pos (v6.15.302; Tusk leaving the spot he gathered on), or once
-- start_wait_s has passed. armed_threats_tick asks only while the caster is
-- in sight, so a caster first seen in the wait sets start_pos then.
state.armed_waits_for_start = function(key, entry, d)
    if not entry.start_move or entry.started then return false end
    local waited = now() - entry.armed_at
    local pos = Entity.GetAbsOrigin(entry.caster)
    entry.start_pos = entry.start_pos or pos
    local moved = (pos - entry.start_pos):Length2D()
    if moved > entry.start_move then
        entry.started = true
        tlog(2, "armed_threat_started", { key = key, dist = string.format("%.0f", d),
            after = string.format("%.2f", waited), moved = string.format("%.0f", moved) })
        return false
    end
    if waited >= entry.start_wait_s then
        entry.started = true
        tlog(1, "armed_threat_start_unseen", { key = key, dist = string.format("%.0f", d),
            after = string.format("%.2f", waited) })
        return false
    end
    if not entry.start_logged then
        entry.start_logged = true
        tlog(3, "armed_threat_wait_start", { key = key, dist = string.format("%.0f", d) })
    end
    return true
end

-- Speculative fog-snipe (v6.15.152). Restored as standalone always-on code
-- from the retired layer1_tick combo catalog. When the `fog_snipe` menu
-- toggle is on (default off), cast R at the highest-value recently-fogged
-- enemy still inside R cast range (`top_fog_candidate` already range-gates).
-- Gated so it never steals R from a combo: skipped while the combo key was
-- down within FOG_SNIPE_COMBO_SUPPRESS_S, while an R is already in flight,
-- while Sniper is displaced / disabled, and self-throttled (L20).
state.fog_snipe_tick = function()
    if not (state.menu and state.menu.fog_snipe and state.menu.fog_snipe:Get()) then
        return
    end
    if not self_alive_ok() then return end
    if is_displaced(0) then return end
    -- an R is already in flight (combo R, channel-punish, or a prior fog-R)
    if state.last_r_target then return end
    -- don't contend with a combo the user is actively running
    if (now() - (state.last_combo_key_down_t or 0)) < state.FOG_SNIPE_COMBO_SUPPRESS_S then
        return
    end
    if (now() - (state.last_fog_snipe_t or 0)) < state.FOG_SNIPE_RETRY_S then
        return
    end
    if not ability_ready(A.R) then return end
    local fog_top = top_fog_candidate()
    if not fog_top then return end
    state.last_fog_snipe_t = now()
    -- The R-blocked test every R gate asks (state.r_allowed), never forced,
    -- then the aim safety test (v6.15.291).
    local r_ok, r_block = state.r_allowed(fog_top.target, false)
    if r_ok then r_ok, r_block = state.r_aim_safe(fog_top.target) end
    if not r_ok then
        tlog(2, "fog_snipe", { target = uname(fog_top.target), fired = "n", block = r_block })
        return
    end
    local ok = issue_cast_target("snipe_fog_r", ability(A.R), fog_top.target)
    tlog(1, "fog_snipe", {
        target  = uname(fog_top.target),
        score   = string.format("%.0f", fog_top.score),
        fog_age = string.format("%.2f", now() - fog_top.t),
        fired   = ok and "y" or "n",
    })
    if ok then
        state.last_layer1_t      = now()
        -- v6.15.194 (audit #4): fog-R is an R cast, so the next starter_tick
        -- / teamfight_tick must use the 2.5s R lock window
        -- (LAYER1_COMMIT_WINDOW_R), not the 0.4s SEQ window. Without this
        -- flag, last_layer1_was_r read false next tick and a second R could
        -- dispatch on top of fog-R inside its 2s cast point.
        state.last_layer1_was_r  = true
        state.last_layer1_intent = "snipe_fog:" .. uname(fog_top.target)
        state.l1_counter         = state.l1_counter + 1
        state.last_r_target      = fog_top.target
        state.last_r_combo_name  = "snipe_fog"
        state.last_r_forced      = false
        state.last_r_dispatch_t  = now()
        -- v6.15.166: fog-R dispatches R directly (not via fire_steps), so it
        -- must arm the same R-in-flight markers the other R-dispatch sites do
        -- — the cast-protect veto window and the fast-cancel detector's
        -- r_phase_seen flag. Without them a fog-R has no native-order
        -- protection and a stale r_phase_seen defeats r_abort_tick for it.
        state.r_cast_protect_until_t = now() + r_cast_point() + 0.4
        state.r_phase_seen = false
    end
end

----------------------------------------------------------------------------
-- Anim subscribers
----------------------------------------------------------------------------

-- Generic gap_close on me → queue save. Threat caster passed through so
-- grenade-self can compute the right push direction. mark_responded
-- prevents OnModifierCreate from re-firing the same save when the
-- corresponding modifier lands a moment later.
-- There is deliberately no Take Aim here. Take Aim slows Sniper by 65% for
-- 3 s (7.42a data), so casting it as a diver arrives makes the dive land;
-- the teamfight tick refuses it while a diver is armed for the same reason.
-- Before v6.15.287 this handler and the gap_close role in OnModifierCreate
-- both cast it, through a helper called reactive_take_aim.
local function on_gap_close(ev)
    if not state.brain_enabled() then return end
    if not ev.target_self then return end
    if not Dedup.anim_throttled(state.anim_log_dedup,ev.caster, ev.ability_name) then
        tlog(1, "anim_gap_close_on_me", {
            caster = uname(ev.caster), ability = ev.ability_name or "?",
        })
    end
    -- v6.15.296 (U-14, the owner's decision D): a Charge of Darkness gets
    -- its save only from the mark it puts on Sniper (state.arm_bara_charge).
    -- Here the animation said only that Spirit Breaker faced him within
    -- 1,200, which a Charge at an ally in the same line passes too. And the
    -- save went out at the cast, often with him beyond Pike's and the
    -- grenade's reach, so the walk could end on Force Staff pushing Sniper
    -- away from a Charge that follows him. The mark lands as the 0.1 s cast
    -- point ends (7.42a data), so waiting for it costs the save nothing.
    if ev.ability_name == "spirit_breaker_charge_of_darkness" then
        tlog(2, "charge_waits_for_mark", { caster = uname(ev.caster),
            via = (ev.target ~= nil) and "particle" or "anim" })
        return
    end
    -- v6.15.298: the same for Tusk's Snowball (state.arm_tusk_snowball).
    -- Answered here, at the cast, the save went out while Tusk still
    -- gathered the ball, up to 3 s before it rolled, and for a Snowball at
    -- an ally as well.
    if ev.ability_name == "tusk_snowball" then
        tlog(2, "snowball_waits_for_mark", { caster = uname(ev.caster),
            via = (ev.target ~= nil) and "particle" or "anim" })
        return
    end
    local threat = ABILITY_TO_THREAT[ev.ability_name or ""]
    -- v6.15.48 (user directive: PA Pike timing): instant-blink abilities fire
    -- their anim BEFORE the caster has arrived next to Sniper. Pike's 425u
    -- cast range refuses (caster still at origin), chain falls through to
    -- worse saves. Solution: arm the threat instead of firing immediately
    -- so armed_threats_tick's Stage 1 check (pike_ready AND dist <= 425)
    -- catches the caster when they arrive at Sniper's position. Same
    -- mechanism Bara/Tusk use for their armed-ETA chains.
    local INSTANT_BLINK_THREATS = {
        phantom_assassin_phantom_strike = true,
    }
    if INSTANT_BLINK_THREATS[ev.ability_name or ""] and ev.caster
       and Entity.IsEntity(ev.caster) then
        local key = "instant_blink:" .. (ev.ability_name or "?")
        if not state.armed_threats[key] then
            tlog(1, "instant_blink_armed", {
                caster = uname(ev.caster), ability = ev.ability_name or "?",
            })
            -- v6.15.140: a fresh arm = a NEW blink cast. Clear the
            -- responded-threats dedup for this threat so armed_threats_tick
            -- does not skip the new cast's save as "already responded" to the
            -- PREVIOUS blink (user, v6.15.139 demo: 2nd PA jump → pike does
            -- not fire; the log showed armed_threat_skip_responded). The dedup
            -- still prevents armed-tick + modifier-create double-firing WITHIN
            -- this cast — armed_threats_tick re-marks it when it fires.
            if threat then
                Dedup.threat_clear_responded(state.responded_threats,
                                             ev.caster, threat)
            end
            state.armed_threats[key] = {
                caster        = ev.caster,
                threat_mod    = threat,
                ability       = ev.ability_name,
                eta_speed     = 1500,  -- nominal high speed (blink is effectively instant)
                eta_trigger   = 0.4,   -- worst-case window before we fall back
                fired         = false,
                -- v6.15.143: mark this as an instant-blink entry. The eta
                -- model (d/eta_speed) is meaningless for a teleport — there
                -- is no travel window to race. armed_threats_tick fires an
                -- instant-blink save on ARRIVAL (caster inside Pike's 425u
                -- range), not on the eta_critical timer. `t` is the arm time
                -- for the never-arrived expiry.
                instant_blink = true,
                t             = now(),
            }
        end
        return  -- skip immediate try_save_self; armed tick handles arrival
    end
    if threat then Dedup.threat_mark_responded(state.responded_threats,ev.caster, threat) end
    try_save_self("gap_close_" .. (ev.ability_name or "unk"), threat, ev.caster, "close_gap", ev.ability_name)
end

-- Hard disable cast at me (Lion Hex, Bane Nightmare cast, Lina LSA aimed here)
-- Saves are largely modifier-driven; the anim is informational + pre-arm.
-- Caster threaded through for grenade-self direction computation.
local function on_hard_disable(ev)
    if not state.brain_enabled() then return end
    if not ev.target_self then return end
    if not Dedup.anim_throttled(state.anim_log_dedup,ev.caster, ev.ability_name) then
        tlog(1, "anim_hard_disable_on_me", {
            caster = uname(ev.caster), ability = ev.ability_name or "?",
        })
    end
    local threat = ABILITY_TO_THREAT[ev.ability_name or ""]
    -- v6.15.9: dedup against already-responded threats on the anim path.
    -- Engine emits OnUnitAnimation multiple times per cast (cast-point start,
    -- channel begin, etc.); without this check, on_hard_disable runs each
    -- time, the LAYER2_REACTION_WINDOW opens between calls, and the chain
    -- burns a second save on the same threat. Same dedup OnModifierCreate
    -- already does at the threat-on-self branch.
    if threat then
        if Dedup.threat_already_responded(state.responded_threats,ev.caster, threat) then
            tlog(3, "anim_response_dedup", { mod = threat, via = "hard_disable" })
            return
        end
        Dedup.threat_mark_responded(state.responded_threats,ev.caster, threat)
    end
    -- v6.15.209: ult_burst events also route here (Anim.Subscribe ult_burst
    -- → on_hard_disable). Pick the category chain by ev.role so the
    -- unresolved-modifier fallback uses a role-appropriate chain.
    local cat = (ev.role == "ult_burst") and "targeted_burst" or "targeted_disable"
    try_save_self("hard_disable_" .. (ev.ability_name or "unk"), threat, ev.caster, cat, ev.ability_name)
end

-- Channel start by an enemy — Layer 1.5 dispatch + pre-emptive Layer 2.
--
-- For channels with a meaningful cast point (Pudge Dismember 0.3s, Bane
-- Fiend Grip 0.2s), this anim event fires BEFORE the modifier lands. Once
-- the modifier lands Sniper is stunned and can't reliably cast escape items.
-- So when target_self == true, we fire the self-save DURING cast point.
-- The threat-response dedup then prevents OnModifierCreate from re-firing
-- the same save 0.2-0.3s later.
local function on_channel_start(ev)
    if not state.brain_enabled() then return end
    if not Dedup.anim_throttled(state.anim_log_dedup,ev.caster, ev.ability_name) then
        tlog(1, "anim_channel_start", {
            caster = uname(ev.caster), ability = ev.ability_name or "?",
            target_self = ev.target_self and "1" or "0",
        })
    end
    on_enemy_channel_start(ev.caster, ev.ability_name, ev.target_self)

    -- Pre-emptive self-save during cast point. Marks responded so the
    -- modifier-create path doesn't re-fire.
    if ev.target_self then
        local threat = ABILITY_TO_THREAT[ev.ability_name or ""]
        -- v6.15.300: the channel punish answered this channel first (its
        -- modifier came in the same tick), and a save now would replace its
        -- order. The threat is marked answered, as a save here marks it.
        local answered = state.channel_answered_by(ev.caster)
        if answered then
            tlog(2, "channel_answer_skip", { caster = uname(ev.caster),
                ability = ev.ability_name or "?", route = "pre_save", by = answered })
            if threat then
                Dedup.threat_mark_responded(state.responded_threats, ev.caster, threat)
            end
            return
        end
        if threat then
            -- v6.15.9: see on_hard_disable for rationale.
            if Dedup.threat_already_responded(state.responded_threats,ev.caster, threat) then
                tlog(3, "anim_response_dedup", { mod = threat, via = "channel_start" })
                return
            end
            Dedup.threat_mark_responded(state.responded_threats,ev.caster, threat)
            local fired = try_save_self("channel_pre_" .. (ev.ability_name or "unk"), threat,
                ev.caster, "channel_on_self", ev.ability_name)
            if fired then state.note_channel_answer(ev.caster, "pre_save") end
        else
            -- v6.15.209: the anim detected a real (KV-authoritative) channel
            -- ability but ABILITY_TO_THREAT has no resolved modifier name
            -- (unverified guess). Fire the cast-point save off the channel
            -- category chain anyway rather than going silent — once the
            -- channel modifier lands Sniper is disabled and cannot cast
            -- escapes, so the cast-point window is the only one that helps.
            -- No modifier name to mark-responded, so the modifier-create
            -- route may re-fire; layer2_can_fire() throttles the duplicate.
            local fired = try_save_self("channel_pre_" .. (ev.ability_name or "unk"), nil,
                ev.caster, "channel_on_self", ev.ability_name)
            if fired then state.note_channel_answer(ev.caster, "pre_save") end
        end
    end
end

----------------------------------------------------------------------------
-- callbacks
----------------------------------------------------------------------------

local callbacks = {}

-- v6.15.86 (CRITICAL fix for "R refuses to fire"): native subsystems
-- (Orb Walker ATTACK_TARGET, Hit & Run MOVE_TO_POSITION) send orders
-- same-tick as brain's R cast. Those orders use queue=false → they
-- REPLACE Sniper's current action → R cast is cancelled before cast
-- point starts. cast_verify shows fired=n + cd_after=0 every R issue.
-- v6.15.x had only DIAGNOSTIC (interfere_check_miss) — no prevention.
--
-- This handler VETOES non-brain unit-disrupting orders during the R
-- cast protect window. Brain's own orders pass through (triggerCallBack
-- flag identifies them). Window is set when R is dispatched in
-- fire_steps (line ~2937) and counts only while that R is in flight,
-- that is while last_r_target is set (see r_until below).
--
-- What the handler turned out to see is only the player's own orders. The
-- native subsystems above issue theirs with the callback off, so it never
-- had the chance to refuse them; the project's own logs show vetoed player
-- right-clicks and R cancelled with zero veto fires. Pausing the framework's
-- Hit & Run for the cast (lib/native.lua) is what would hold the native
-- orders back. Here the veto now applies only while the combo key is held
-- or a tapped R is in its cast, and Stop and Hold always pass.
function callbacks.OnPrepareUnitOrders(data)
    -- v6.15.93: SCHEMA FIX — OnPrepareUnitOrders uses DIFFERENT field names
    -- than Humanizer.GetOrderQueue. v6.15.86 used `data.order_type` (wrong).
    -- v6.15.89 changed to `data.orderType` based on the Humanizer.GetOrderQueue
    -- schema in humanizer.md:35 — also wrong, that's the QUEUE-RETURN schema.
    -- v6.15.92's order_inspect proved it: 25 callback fires with ot=? (nil)
    -- for every event. Per callbacks.md:418-432, the ACTUAL OnPrepareUnitOrders
    -- data fields are:
    --   data.order        (Enum.UnitOrder)         -- NOT orderType
    --   data.target       (CEntity, nilable)        -- NOT targetIndex
    --   data.ability      (CAbility, nilable)       -- NOT abilityIndex
    --   data.npc          (CNPC)                    -- NOT unit
    --   data.position     (Vector)
    --   data.orderIssuer  (Enum.PlayerOrderIssuer)  -- matches
    --   data.queue        (boolean) — is order queued; NOT triggerCallBack
    --   data.showEffects  (boolean)
    -- There is NO triggerCallBack field on this callback. The v6.15.86 brain
    -- filter `if data.triggerCallBack then return true end` always evaluated
    -- to nil/false → all orders passed the filter unconditionally → never
    -- vetoed anything. That's why v6.15.91 demo had 12 R cancellations + 0
    -- veto fires.
    --
    -- Brain orders are identified via `data.identifier`. Player.PrepareUnitOrders
    -- accepts an identifier param (player.md:22) "which will be passed to
    -- OnPrepareUnitOrders callback". lib/order.lua:236 sets it to the canonical
    -- "<hero>-<layer>-<intent>" string. Prefix match for "Sniper-" identifies
    -- our orders. Note: the schema doc at callbacks.md:418-432 does not list
    -- `identifier` (probably an incomplete schema doc) but the player.md
    -- explicitly states the param is passed through.
    -- v6.15.139: the veto is active during EITHER the R-cast protect window
    -- OR the save-cast protect window (set by record_save when a Layer-2
    -- self-save is dispatched). Whichever is further out bounds the veto.
    -- v6.15.179: capture the player's manual attack target so the chip-Q can
    -- follow mid-fight target switches. This MUST run before the veto
    -- early-returns below — the veto only engages inside a cast-protect
    -- window, so on most ticks the function returns early at
    -- `protect_until == 0` and a capture placed after that point is missed.
    if data and data.npc and state.self_npc
       and data.order == UO.DOTA_UNIT_ORDER_ATTACK_TARGET
       and data.target and Entity.IsEntity(data.target)
       and Entity.IsEntity(data.npc) and Entity.IsEntity(state.self_npc)
       and Entity.GetIndex(data.npc) == Entity.GetIndex(state.self_npc)
       and NPC.IsHero and NPC.IsHero(data.target)
       and Entity.GetTeamNum(data.target) ~= Entity.GetTeamNum(state.self_npc)
    then
        -- A brain attack order carries the `sniper-` identifier; only a
        -- player order (no / other identifier) counts as player intent.
        local id = data.identifier
        local is_brain = id and type(id) == "string"
                         and string.sub(id, 1, 7) == "sniper-"
        if not is_brain then
            state.player_attack_target   = data.target
            state.player_attack_target_t = now()
        end
    end

    -- The R window protects a cast in progress, so it counts only while an
    -- R is in flight. Every exit that ends one before the window runs out
    -- (an abort, a cast that never started or was refused, the target's
    -- death) clears last_r_target. Before v6.15.285 an aborted R kept
    -- refusing the player's orders for the rest of its 2.4 s.
    local r_until = state.last_r_target and (state.r_cast_protect_until_t or 0) or 0
    local protect_until = math.max(r_until,
                                   state.save_cast_protect_until_t or 0,
                                   state.combo_cast_protect_until_t or 0)
    if protect_until == 0 then return true end
    if now() >= protect_until then return true end
    if not data then return true end

    -- Safety: only consider orders targeting our hero. Orders on other units
    -- (allies, summons) don't disrupt our R cast.
    local me = state.self_npc
    if me and data.npc and Entity.IsEntity(data.npc)
       and Entity.IsEntity(me)
       and Entity.GetIndex(data.npc) ~= Entity.GetIndex(me) then
        return true
    end

    -- Brain orders pass through via identifier prefix check.
    -- v6.15.94: identifier prefix uses HERO_KEY which is lowercase "sniper".
    -- v6.15.93's "Sniper-" check (capitalized) NEVER matched — they passed
    -- the veto only by accident (CAST orders aren't in the disrupts list,
    -- so they fell through to action=pass). With this fix, brain orders are
    -- properly identified as brain orders, not accidentally.
    local id_str = data.identifier
    if id_str and type(id_str) == "string"
       and string.sub(id_str, 1, 7) == "sniper-" then
        return true
    end

    -- Veto only the order types that interrupt a unit cast point and that
    -- a player sends out of habit. Stop and Hold are left out on purpose:
    -- they are how the player cancels a cast they no longer want.
    local order_int = data.order
    local disrupts =
        order_int == UO.DOTA_UNIT_ORDER_MOVE_TO_POSITION
     or order_int == UO.DOTA_UNIT_ORDER_MOVE_TO_TARGET
     or order_int == UO.DOTA_UNIT_ORDER_ATTACK_MOVE
     or order_int == UO.DOTA_UNIT_ORDER_ATTACK_TARGET
    -- Every order that reaches this point is the player's (see
    -- VETO_KEY_GRACE_S), so it is refused only while the player has handed
    -- the hero to the brain: the combo key is held, or an R the player
    -- tapped is in its cast. A tap sends R 0.1 s after the key comes up, so
    -- the key alone would leave that R open to the next habitual
    -- right-click. Otherwise the player keeps control, also during an
    -- automatic R such as the channel punish, and after every automatic save.
    local ck = state.menu and state.menu.combo_key
    local key_held = (ck ~= nil and ck:IsDown())
                     or (now() - (state.last_combo_key_down_t or 0)) < state.VETO_KEY_GRACE_S
    local tapped_r = state.last_r_combo_name == "heavy_starter" and now() < r_until
    local veto = disrupts and (key_held or tapped_r)

    -- v6.15.93/.96 diagnostic. v6.15.96 added position field + cursor
    -- comparison so we can tell if MOVE orders are coming from the player's
    -- cursor (regular input) vs a script that's auto-positioning Sniper.
    local pos = data.position
    local pos_x, pos_y, dist_cur = "-", "-", "-"
    if pos and pos.x and pos.y then
        pos_x = string.format("%.0f", pos.x)
        pos_y = string.format("%.0f", pos.y)
        local cur = (Humanizer and Humanizer.GetServerCursorPos)
                    and Humanizer.GetServerCursorPos() or nil
        if cur and cur.x and cur.y then
            local dx = pos.x - cur.x
            local dy = pos.y - cur.y
            dist_cur = string.format("%.0f", math.sqrt(dx*dx + dy*dy))
        end
    end
    tlog(2, "order_inspect", {
        ord      = tostring(order_int or "?"),
        id       = tostring(id_str or "-"),
        issuer   = tostring(data.orderIssuer or "-"),
        has_tgt  = (data.target and Entity.IsEntity(data.target)) and "y" or "n",
        has_ab   = (data.ability) and "y" or "n",
        pos_x    = pos_x,
        pos_y    = pos_y,
        dist_cur = dist_cur,
        key      = key_held and "1" or "0",
        tap_r    = tapped_r and "1" or "0",
        action   = veto and "veto" or "pass",
    })

    if not veto then return true end

    tlog(2, "cast_protect_veto", {
        ord = tostring(order_int),
        id = tostring(id_str or "-"),
        issuer = tostring(data.orderIssuer or "-"),
        via = (now() < r_until) and "r_cast" or "save_cast",
        remaining_s = string.format("%.2f", protect_until - now()),
    })
    return false   -- VETO — order does not reach engine
end

-- v6.15.107 (audit-derived from klc9r4n Sniper auto-grenade): standalone
-- proximity-triggered Concussive Grenade dispatch. Fills a Phase 0 gap —
-- Sniper brain has D as a STEP inside snipe_d_r / snipe_standard /
-- snipe_channel_punish combos but no auto-grenade for the "enemy hero
-- closes within ~500u while I'm not in a combo" case (skirmish chip /
-- self-defense / DPS attrition).
--
-- Coexistence with combos:
--   - Skips when combo key is held (manual combo dispatch always wins)
--   - Skips when state.last_d_t < 1.5s (combo just queued/fired D —
--     don't double-fire on a target combo D is about to hit)
--   - Skips during R cast protect window (D during R cast = orphaned grenade)
--   - Throttles to 0.3s between auto-grenade attempts (klc9r4n's value)
--
-- Adapts klc9r4n's logic to Sniper's brain idioms:
--   - Routes through issue_cast_position so identifier="sniper-auto_grenade"
--     is set by lib/order.lua and OnPrepareUnitOrders veto sees it
--   - Reuses ability(A.D) / NPC.HasShard / effective_cast_range
--   - Smart-cast position = midpoint between Sniper and predicted enemy
--     when both fit in 375u radius; else along the line at dist - 375 + 50
--   - Predicts enemy at cast_anim (0.1s) + projectile_travel (dist/2500)
--     using NPC.GetForwardVector + IsMoving/IsStunned/IsRooted gates
local function auto_grenade_tick()
    if not state.menu or not state.menu.auto_grenade_enable then return end
    if not state.menu.auto_grenade_enable:Get() then return end
    if not self_alive_ok() then return end

    local me = state.self_npc
    if not me then return end
    -- D is shard-granted in 7.41C+; abort if no shard
    if not (NPC.HasShard and NPC.HasShard(me)) then return end
    -- Manual combo always wins — don't preempt user dispatch. v6.15.129:
    -- gate on a WINDOW since the combo key was last down, not a single tick.
    -- combo_key:IsDown() flickers between ticks, so the bare combo_key_was_down
    -- check let auto-D fire on a flicker-false tick mid-hold and steal D from
    -- the dr (D+R+Q+E) combo (user demo: "not committing to a full combo vs
    -- melee"). The window also covers the combo's deferred-step execution.
    if state.combo_key_was_down then return end
    if state.last_combo_key_down_t and (now() - state.last_combo_key_down_t)
       < state.AUTO_GRENADE_COMBO_SUPPRESS_S then
        return
    end
    -- v6.15.140: do not double up on a rusher the defense layer is handling
    -- (user, v6.15.139 demo: "grenade and pike used at the same time on close
    -- gap"). TWO gates:
    --  (1) a threat is currently ARMED — on_gap_close armed it and
    --      armed_threats_tick has not yet fired the save. This is the
    --      PRE-save half the failed v6.15.136 attempt lacked: auto_grenade
    --      fires every tick, so without this it beats the armed save and the
    --      defense save then double-ups with D.
    --  (2) a Layer-2 self-save dispatched within AUTO_GRENADE_SAVE_SUPPRESS_S
    --      — the POST-save half, covering the short gap between the save
    --      dispatching and its displacement actually resolving.
    -- (1) covers what (2) alone could not; (2) covers what (1) alone could
    -- not (the armed entry is cleared the instant the save fires).
    if next(state.armed_threats) then return end
    if state.last_save_t and (now() - state.last_save_t)
       < state.AUTO_GRENADE_SAVE_SUPPRESS_S then
        return
    end
    -- Don't double-fire if a combo recently queued/fired D
    if state.last_d_t and (now() - state.last_d_t) < 1.5 then return end
    -- v6.15.234: also skip if a combo has D reserved for a deferred step.
    -- last_d_t only stamps when D actually fires, so a scheduled-but-not-
    -- yet-fired combo D would let auto-grenade steal the slot. The defense
    -- save chain already honors is_reserved(A.D); match it.
    if is_reserved(A.D) then return end
    -- Don't preempt R cast (D during R cast = orphaned grenade)
    if state.r_cast_protect_until_t and now() < state.r_cast_protect_until_t then return end
    -- Throttle 0.3s between attempts (klc9r4n value, prevents order-buffering)
    state.last_auto_grenade_t = state.last_auto_grenade_t or 0
    if (now() - state.last_auto_grenade_t) < 0.3 then return end

    local d_ab = ability(A.D)
    if not d_ab or Ability.GetLevel(d_ab) <= 0 then return end
    if not Ability.IsCastable(d_ab, NPC.GetMana(me)) then return end
    if Ability.GetCooldown(d_ab) > 0 then return end

    -- Trigger radius with optional low-HP expansion
    local base_r  = state.menu.auto_grenade_radius:Get() or 500
    local extra_r = state.menu.auto_grenade_low_hp_extra:Get() or 0
    local trigger_r = base_r
    if extra_r > 0 then
        local hp_pct = (Entity.GetHealth(me) / math.max(1, Entity.GetMaxHealth(me))) * 100
        if hp_pct < 40 then
            trigger_r = trigger_r + math.floor(extra_r * (1.0 - hp_pct / 40))
        end
    end

    -- Find nearest valid enemy hero in trigger radius. v6.15.248: route
    -- through NPCLib.origin (typed safe-read, v6.15.238 C1). auto_grenade
    -- was off the original C1 audit and v6.15.243 HUD fix; this is the
    -- last raw Entity.GetAbsOrigin(me) site in the offensive ticks. The
    -- gate at line below returns early on nil, so the runtime risk was
    -- low, but consistency makes future regressions easier to spot.
    local me_pos       = NPCLib.origin(me)
    if not me_pos then return end
    local skip_slowed  = state.menu.auto_grenade_skip_slowed:Get()
    local nearest, nearest_d = nil, math.huge
    local enemies = Heroes.InRadius(me_pos, trigger_r,
                        Entity.GetTeamNum(me), Enum.TeamType.TEAM_ENEMY)
    if not enemies then return end
    for _, e in ipairs(enemies) do
        -- v6.15.298: not a Tusk rolling a Snowball, whom the grenade cannot
        -- move (see the Snowball's save chain). A ball at an ally drew the
        -- grenade at Tusk as he rolled past Sniper; a ball at Sniper holds
        -- this tick while it is armed.
        if e and Entity.IsAlive(e) and not Entity.IsDormant(e) and not NPC.IsIllusion(e)
           and not (NPC.IsInvulnerable and NPC.IsInvulnerable(e))
           and (not NPC.IsVisible or NPC.IsVisible(e))
           and not NPC.HasModifier(e, state.SNOWBALL) then
            -- Skip if already affected by grenade
            if not skip_slowed
               or (not NPC.HasModifier(e, "modifier_sniper_concussive_grenade_slow")
                   and not NPC.HasModifier(e, "modifier_knockback")) then
                local d = me_pos:Distance2D(Entity.GetAbsOrigin(e))
                if d < nearest_d then
                    nearest_d = d
                    nearest   = e
                end
            end
        end
    end
    if not nearest then return end

    -- Compute cast position
    local enemy_pos = Entity.GetAbsOrigin(nearest)
    if not enemy_pos then return end
    -- v6.15.246: hoisted for the danger-aware adjustment below. GRENADE_RADIUS
    -- read live off the D handle (KV migration #3, v6.15.169). pred_pos defaults
    -- to the enemy's current position; smart-cast may overwrite with the
    -- prediction at impact time.
    local GRENADE_RADIUS = state.item_kv(d_ab, "radius", 375)
    local pred_pos       = enemy_pos
    local cast_pos
    if state.menu.auto_grenade_smart_cast:Get() then
        -- Predict enemy position at cast_anim + projectile_travel
        -- v6.15.169 (KV-hardcode migration #3): radius + cast anim read
        -- LIVE off the D (Shard) handle — d_ab is guaranteed non-nil and
        -- D-leveled here (gated at the top of this function). KV
        -- sniper_concussive_grenade: `radius` 375, AbilityCastPoint 0.1 —
        -- both match the old literals, so behaviour-neutral.
        -- GRENADE_PROJ_SPEED stays hardcoded — sniper_concussive_grenade
        -- has NO projectile-speed KV key (verified npc_abilities.json), so
        -- it is not migratable.
        local GRENADE_PROJ_SPEED = 2500
        local GRENADE_CAST_ANIM  = (Ability.GetCastPoint
                                    and Ability.GetCastPoint(d_ab, true)) or 0.1
        local travel_t = nearest_d / GRENADE_PROJ_SPEED
        if NPC.IsMoving and NPC.IsMoving(nearest)
           and not (NPC.IsStunned and NPC.IsStunned(nearest))
           and not (NPC.IsRooted and NPC.IsRooted(nearest))
           and NPC.GetForwardVector then
            local fwd   = NPC.GetForwardVector(nearest)
            local speed = NPC.GetMoveSpeed(nearest) or 300
            local t_total = GRENADE_CAST_ANIM + travel_t
            pred_pos = Vector(enemy_pos.x + fwd.x * speed * t_total,
                              enemy_pos.y + fwd.y * speed * t_total,
                              enemy_pos.z)
        end
        local dir  = Vector(pred_pos.x - me_pos.x, pred_pos.y - me_pos.y, 0)
        local dist = dir:Length2D()
        if dist < 1 then
            cast_pos = me_pos
        else
            local nx, ny = dir.x / dist, dir.y / dist
            -- klc9r4n's two-mode positioning:
            --   close (dist <= 750u): grenade at midpoint, both in 375u radius
            --   far (dist > 750u):    grenade ahead of Sniper at dist - 325
            local offset = (dist <= GRENADE_RADIUS * 2) and (dist * 0.5)
                                                         or (dist - GRENADE_RADIUS + 50)
            cast_pos = Vector(me_pos.x + nx * offset, me_pos.y + ny * offset, me_pos.z)
        end
    else
        cast_pos = me_pos:Lerp(enemy_pos, 0.5)
    end

    -- v6.15.246 (D panic save position calc): danger-aware adjustment.
    -- In close mode (Sniper within the 375u self-push radius of cast_pos),
    -- the grenade pushes Sniper too, currently in a direction straight
    -- away from the rusher and into whatever sits behind him. The same
    -- blind spot the shared escape helper fixed for grenade_self / pike_self
    -- (v6.15.244 / .245). Routed through state.pick_escape_dir: try the
    -- 7-angle danger-aware pick, set cast_pos so Sniper's resulting push
    -- direction matches the chosen escape_dir, and verify the enemy is
    -- still within the 375u blast radius of the rotated cast_pos. If the
    -- rotation moves the enemy out of the blast (sin(theta) > 375/dist),
    -- fall back to the straight cast (preserves auto-grenade aggressiveness;
    -- 0deg always wins ties so 1v1 behaviour is unchanged). Skipped in far
    -- mode -- Sniper isn't pushed by his own grenade there.
    if cast_pos then
        local s_to_cast = me_pos:Distance2D(cast_pos)
        if s_to_cast > 1 and s_to_cast <= GRENADE_RADIUS then
            local d = cast_pos - me_pos
            local toward = Vector(d.x, d.y, 0)
            -- Normalise toward (Vector:Normalized() requires length > 0; the
            -- s_to_cast > 1 guard above ensures it).
            local L = math.sqrt(toward.x * toward.x + toward.y * toward.y)
            toward = Vector(toward.x / L, toward.y / L, 0)
            local SNIPER_PUSH = 475
            local escape_dir = state.pick_escape_dir(me_pos, toward, SNIPER_PUSH, nearest)
            if escape_dir then
                local cand = me_pos - escape_dir * s_to_cast
                if (pred_pos - cand):Length2D() <= GRENADE_RADIUS then
                    if math.abs(cand.x - cast_pos.x) > 1
                       or math.abs(cand.y - cast_pos.y) > 1 then
                        tlog(2, "auto_grenade_rotated", {
                            land_x = string.format("%.0f", me_pos.x + escape_dir.x * SNIPER_PUSH),
                            land_y = string.format("%.0f", me_pos.y + escape_dir.y * SNIPER_PUSH),
                            cast_x = string.format("%.0f", cand.x),
                            cast_y = string.format("%.0f", cand.y),
                        })
                    end
                    cast_pos = cand
                end
            end
        end
    end

    -- Clamp to D effective cast range (Aether Lens / cast range bonuses)
    local cast_r = effective_cast_range(me, d_ab) or 600
    local cast_d = me_pos:Distance2D(cast_pos)
    if cast_d > cast_r then
        local d   = Vector(cast_pos.x - me_pos.x, cast_pos.y - me_pos.y, 0)
        local len = d:Length2D()
        if len > 1 then
            cast_pos = Vector(me_pos.x + (d.x / len) * cast_r,
                              me_pos.y + (d.y / len) * cast_r,
                              me_pos.z)
        end
    end

    local ok = issue_cast_position("auto_grenade", d_ab, cast_pos)
    if ok then
        state.last_auto_grenade_t = now()
        state.last_d_t = now()  -- mark D fired so combos respect throttle too
        tlog(2, "auto_grenade", {
            target    = uname(nearest),
            dist      = string.format("%.0f", nearest_d),
            trigger_r = trigger_r,
            x         = string.format("%.0f", cast_pos.x),
            y         = string.format("%.0f", cast_pos.y),
        })
    end
end

-- v6.15.117: auto_take_aim_tick (E) and auto_q_chip_tick (Q) REMOVED.
-- User feedback on the v6.15.111 hybrid model after demo testing:
--   - Auto-Take-Aim: "Didn't notice any new behaviour ... doing this
--     automatically is almost useless." (Log confirmed: fired only 2× in a
--     full demo — its gate stack is too strict to ever meaningfully fire.)
--   - Auto-Q-chip: "is firing all the time if Q is not on CD ... too much
--     and basically useless option."
-- The KotL-inspired per-ability-tick idea works for D (auto_grenade_tick —
-- user confirmed "great function") because grenade-on-rusher is a clean
-- isolated reaction. It does NOT work for E and Q: E (Take Aim) only has
-- value as a combo opener/finalizer tied to R timing, and Q wants combo-key
-- control, not autonomous spam. E and Q belong in the combo-key sequences
-- (see v6.15.118 combo-key redesign), not as standalone auto-ticks.
-- auto_grenade_tick (D) is kept — it remains the one per-ability tick.

-- v6.15.197 (audit B7): retired `state.api_xcheck_tick` (v6.15.185) and
-- `state.lineup_scout` (v6.15.186-.188). Both were always-on observability
-- ticks with no consumer.
--   api_xcheck_tick: paired a native API call against an independent calc
--     to validate equivalence. The distance side was confirmed equivalent
--     in the v6.15.185 field test (apicheck_dist matched exactly); the
--     damage side was perpetually inconclusive (every test window had
--     Sniper at full HP). The job was done for the side that mattered.
--   lineup_scout: scanned enemy kits live and wrote state.enemy_lineup,
--     but nothing in the brain ever read that field — the consumer was
--     planned as "a later delta" that never landed. A pure orphan.
-- `state.live_channel_tick` is KEPT below — its eventual consumer (delta
-- 2b, wiring into the save chain) is the only one of the three with a
-- clear destination, and v6.15.197's B2 also gave it a teamfight-side
-- companion via NPC.GetChannellingAbility in build_layer1_ctx.

-- v6.15.189: live channel-threat detector (delta 2a, the sensing half).
-- The static threat catalog keys on modifier names, which are hand-
-- maintained guesses that rot. This watches enemies LIVE via
-- NPC.GetChannellingAbility: when one is channelling, it logs the ability
-- (a reliable live name, never a guess) and whether the static catalog
-- knows it. Behaviour-neutral for now — once the log confirms it catches
-- channels the catalog misses, delta 2b wires it into the save chain
-- (which needs a "channelling ON me", not just "near me", check first).
-- Defined as state.X per the 200-locals-limit pattern.
state.live_channel_tick = function()
    state.last_livech_t = state.last_livech_t or 0
    if (now() - state.last_livech_t) < 0.2 then return end
    state.last_livech_t = now()

    local me = state.self_npc
    if not me or not Entity.IsAlive(me) then return end
    if not NPC.GetChannellingAbility then return end
    local me_pos = Entity.GetAbsOrigin(me)
    if not me_pos then return end
    local A2T = TD.ABILITY_TO_THREAT or {}

    local heroes = Heroes.GetAll()
    for i = 1, #heroes do
        local h = heroes[i]
        if h ~= me and Entity.IsAlive(h) and not Entity.IsSameTeam(me, h) then
            local ch = NPC.GetChannellingAbility(h)
            if ch then
                local an = Ability.GetName(ch)
                if an and an ~= "" then
                    local hp = Entity.GetAbsOrigin(h)
                    local d  = hp and me_pos:Distance2D(hp) or math.huge
                    if d < 1300 then
                        tlog(1, "channel_live", {
                            caster    = uname(h),
                            ability   = an,
                            ult       = Ability.IsUltimate(ch) and "y" or "n",
                            dist      = string.format("%.0f", d),
                            cataloged = A2T[an] and "y" or "n",
                        })
                    end
                end
            end
        end
    end
end

-- v6.15.200 (audit C14): hoisted out of OnUpdateEx's saves-inventory
-- block where this 23-string table was rebuilt every 5s. Module-level
-- const, allocated once at script load. Trivial GC win.
local SAVES_INVENTORY_ITEM_NAMES = {
    "item_cyclone", "item_wind_waker", "item_lotus_orb",
    "item_glimmer_cape", "item_satanic", "item_manta",
    "item_disperser", "item_diffusal_blade",
    "item_hurricane_pike", "item_force_staff",
    "item_black_king_bar", "item_aeon_disk",
    "item_blink", "item_swift_blink", "item_arcane_blink", "item_overwhelming_blink",
    "item_eternal_shroud", "item_pipe",
    "item_crimson_guard", "item_blade_mail", "item_ghost",
    "item_solar_crest", "item_phase_boots",
}

function callbacks.OnUpdateEx()
    -- Re-acquire self when stale. In a demo, a reset/respawn invalidates the
    -- cached userdata handle (next call to Entity.GetIndex on the old pointer
    -- crashes with arg-is-not-an-Entity). Heroes.GetLocal() is cheap; just
    -- re-pin every tick if our handle isn't a valid Entity any more.
    if not state.self_npc or not Entity.IsEntity(state.self_npc) then
        state.self_npc = Heroes.GetLocal()
        if not state.self_npc or not Entity.IsEntity(state.self_npc) then return end
        tlog(1, "self_acquired", {
            name      = uname(state.self_npc),
            scepter   = NPC.HasScepter(state.self_npc),
            shard     = NPC.HasShard(state.self_npc),
            stage2    = Damage.IsStage2Active(),
        })
    end

    -- Periodically log Sniper's save-item inventory so the user can verify
    -- which items the chain has available. Logged once per 5s at level 1.
    -- Critical for diagnosing "Pike didn't fire" — if Pike isn't in the
    -- snapshot, it's not built and can't fire.
    state.last_saves_snapshot_t = state.last_saves_snapshot_t or 0
    if (now() - state.last_saves_snapshot_t) > 5.0 then
        state.last_saves_snapshot_t = now()
        -- v6.15.200 (audit C14): list hoisted to module-level const above.
        local built_ready, built_cd, in_backpack = {}, {}, {}
        for _, name in ipairs(SAVES_INVENTORY_ITEM_NAMES) do
            local it = NPC.GetItem(state.self_npc, name, true)
            local short = name:gsub("^item_", "")
            if it then
                if Ability.IsReady(it) then
                    built_ready[#built_ready + 1] = short
                else
                    built_cd[#built_cd + 1] = short
                end
            else
                -- Check backpack/stash
                local bp = NPC.GetItem(state.self_npc, name, false)
                if bp then in_backpack[#in_backpack + 1] = short end
            end
        end
        tlog(1, "saves_inventory", {
            ready    = (#built_ready  > 0) and table.concat(built_ready, ",")  or "-",
            on_cd    = (#built_cd     > 0) and table.concat(built_cd, ",")     or "-",
            backpack = (#in_backpack  > 0) and table.concat(in_backpack, ",") or "-",
            grenade_ready = ability_ready(A.D) and "y" or "n",
        })
    end

    -- v6.15.189: live channel-threat detector (logs `channel_live` lines).
    -- v6.15.197 (audit B7): api_xcheck_tick + lineup_scout call sites
    -- removed alongside the function defs. live_channel_tick is kept.
    pcall(state.live_channel_tick)

    -- Master enable
    if not state.brain_enabled() then return end

    -- v6.15.127: per-tick position sampling for smoothed-velocity prediction.
    state.sample_velocities()
    -- v6.15.291: Sniper's own health, for the aim safety test's hit read.
    state.sample_self_hp()

    -- Strategic tick at ~10Hz: recompute target candidates every 6th frame.
    if f_idx() % 6 == 0 then
        recompute_candidates()
    end

    -- Layer 1: combo key dispatch. v6.14 E1 adds tap-mode (dispatch only on
    -- press-edge, not while held). v6.14 E2 cancels pending scheduled steps
    -- (D/Q1/Q2/Q3) when the key is released, so user lifting the key actually
    -- means "I'm out of this commit" rather than the scheduled steps firing
    -- pointlessly. v6.14 A1 force-commit bypasses commit_pred when held.
    local combo_down = state.menu and state.menu.combo_key and state.menu.combo_key:IsDown() or false
    local force_down = state.menu and state.menu.force_key and state.menu.force_key:IsDown() or false
    local was_down   = state.combo_key_was_down
    -- v6.15.65: track combo_down within current heartbeat window for Option A
    -- misconfig detection. If user holds combo key but native shows inactive,
    -- the heartbeat block emits a config_warn.
    if combo_down then state.native_window_combo_seen = true end
    -- v6.15.129: stamp the last-combo-key-down time so auto_grenade can
    -- suppress over a WINDOW (combo_key:IsDown flickers between ticks).
    if combo_down then state.last_combo_key_down_t = now() end

    -- v6.15.22: log every combo-key press/release transition so the user
    -- can verify the brain is actually seeing their keypress. If user
    -- presses the bound key and no `combo_key_transition | down=1` line
    -- appears, the brain's combo_key Bind is set to a different button
    -- than what they're pressing. The brain reads its OWN bound key
    -- (state.menu.combo_key) — it doesn't auto-follow the native Sniper
    -- v2 combo key. Brain and native have independent binds; user has to
    -- align them manually or unbind native.
    -- v6.15.30: force-key transition log (user bound L to force-commit
    -- on HUD; reports the force key seems to have no effect). If pressing
    -- L doesn't produce a `force_key_transition | down=1` line below, the
    -- brain's force_key Bind widget isn't seeing the input — meaning the
    -- HUD setting either didn't reach this widget or the widget's IsDown
    -- isn't wired. Independent of combo_key (which is a separate widget).
    state.last_force_key_down = state.last_force_key_down or false
    if force_down ~= state.last_force_key_down then
        local fk_b1, fk_b2, fk_buttons, fk_name = "?", "?", "?", "?"
        if state.menu and state.menu.force_key then
            local fk = state.menu.force_key
            if fk.Get then
                local okv, val = pcall(fk.Get, fk, 1)
                if okv then fk_b1 = tostring(val) end
                local okv2, val2 = pcall(fk.Get, fk, 2)
                if okv2 then fk_b2 = tostring(val2) end
            end
            if fk.Buttons then
                local okb, v1, v2 = pcall(fk.Buttons, fk)
                if okb then fk_buttons = tostring(v1) .. "/" .. tostring(v2) end
            end
            if fk.Name then
                local okn, n = pcall(fk.Name, fk)
                if okn then fk_name = tostring(n) end
            end
        end
        tlog(1, "force_key_transition", {
            down       = force_down and "1" or "0",
            fk_get1    = fk_b1,
            fk_get2    = fk_b2,
            fk_buttons = fk_buttons,
            fk_name    = fk_name,
        })
        state.last_force_key_down = force_down
    end

    if combo_down ~= was_down then
        -- v6.15.30: user reported setting key to L on HUD but bound_code
        -- still shows default 317 (MOUSE5). Probing the Bind widget's
        -- full state — :Get(1), :Get(2), :Buttons() — to see if the HUD
        -- change reached the brain's widget, and what slot holds the
        -- new code.
        local b1, b2, buttons, name = "?", "?", "?", "?"
        if state.menu and state.menu.combo_key then
            local ck = state.menu.combo_key
            if ck.Get then
                local okv, val = pcall(ck.Get, ck, 1)
                if okv then b1 = tostring(val) end
                local okv2, val2 = pcall(ck.Get, ck, 2)
                if okv2 then b2 = tostring(val2) end
            end
            if ck.Buttons then
                local okb, v1, v2 = pcall(ck.Buttons, ck)
                if okb then buttons = tostring(v1) .. "/" .. tostring(v2) end
            end
            if ck.Name then
                local okn, n = pcall(ck.Name, ck)
                if okn then name = tostring(n) end
            end
        end
        local force_code = "?"
        if state.menu and state.menu.force_key and state.menu.force_key.Get then
            local okf, fv = pcall(state.menu.force_key.Get, state.menu.force_key, 1)
            if okf then force_code = tostring(fv) end
        end
        tlog(1, "combo_key_transition", {
            down        = combo_down and "1" or "0",
            ck_get1     = b1,
            ck_get2     = b2,
            ck_buttons  = buttons,
            ck_name     = name,
            force_get1  = force_code,
        })
    end

    if state.menu then
        -- v6.15.118: runtime tap/hold detection replaces the v6.14 combo_tap
        -- menu toggle. A press released within COMBO_TAP_MAX_S is a TAP →
        -- Heavy Starter (E+R fire-on-command). A longer press is a HOLD → the
        -- adaptive engagement loop, routed by enemy count (3+ → Team Fight,
        -- 1-2 → Starter). v6.15.118 ships the detection + classifier + routing
        -- + Heavy Starter; the Starter / Team Fight bodies followed in
        -- v6.15.119 / v6.15.120.
        if combo_down and not was_down then
            -- press edge: start timing. Tap-vs-hold is unknown yet, so no
            -- dispatch — a TAP fires on the release edge, a HOLD once the
            -- press crosses COMBO_TAP_MAX_S.
            state.combo_press_t          = now()
            state.combo_hold_active      = false
            state.combo_hold_active_mode = nil  -- v6.15.194: cleared so the
            -- hold-start branch re-latches mode for this press (audit #6).
        elseif combo_down and was_down then
            local held_s = now() - (state.combo_press_t or now())
            if held_s >= state.COMBO_TAP_MAX_S then
                if not state.combo_hold_active then
                    -- v6.15.194 (audit #6): LATCH the teamfight/starter
                    -- decision on hold-start. Without the latch, the
                    -- routing flipped per tick on the 1500u radius
                    -- boundary — a single enemy crossing the line could
                    -- route one frame to teamfight_tick and the next to
                    -- starter_tick mid-combo, stranding step dispatches.
                    -- The user re-presses the combo key to swap mode for
                    -- a new engagement; within a single hold the mode is
                    -- stable for its duration.
                    local enemies   = state.count_engaged_enemies()
                    local teamfight = enemies >= 3
                    state.combo_hold_active      = true
                    state.combo_hold_active_mode = teamfight and "tf"
                                                   or "starter"
                    tlog(1, "combo_classify", {
                        enemies = string.format("%d", enemies),
                        mode    = teamfight and "teamfight" or "starter",
                    })
                end
                if state.combo_hold_active_mode == "tf" then
                    state.teamfight_tick(force_down)
                else
                    state.starter_tick(force_down)
                end
            end
        elseif was_down and not combo_down then
            local held_s = now() - (state.combo_press_t or now())
            if held_s < state.COMBO_TAP_MAX_S and not state.combo_hold_active then
                -- TAP → Heavy Starter (E+R fire-on-command)
                state.heavy_starter_tick(force_down)
            else
                -- HOLD release-edge: drop pending steps of the active L1 combo
                -- so the user's "release combo key" intent is respected. Only
                -- after a HOLD — a TAP's Heavy Starter schedules no deferred
                -- steps, so there is nothing to cancel. (v6.14 E2.)
                if state.last_r_combo_name and #state.pending_steps > 0 then
                    local target_combo = state.last_r_combo_name
                    local kept = {}
                    for i = 1, #state.pending_steps do
                        local p = state.pending_steps[i]
                        if p.combo_name == target_combo then
                            clear_reservation(p.ability_key)
                        else
                            kept[#kept + 1] = p
                        end
                    end
                    if #kept ~= #state.pending_steps then
                        tlog(1, "layer1_release_cancel", {
                            combo = target_combo,
                            dropped = #state.pending_steps - #kept,
                        })
                    end
                    state.pending_steps = kept
                end
            end
            state.combo_hold_active      = false
            state.combo_hold_active_mode = nil  -- v6.15.194 audit #6
        end
    end
    state.combo_key_was_down = combo_down

    -- v6.15.152: speculative fog-snipe — standalone always-on R path, gated
    -- by the `fog_snipe` menu toggle (default off). Its own internal gates
    -- keep it from contending with the combo layers.
    state.fog_snipe_tick()

    -- v6.14 A2: panic-save key (edge-triggered). Bypasses LAYER2_REACTION_WINDOW
    -- AND the auto_defense toggle (user pressing panic is explicit override).
    -- Master enable still respected via defense_enabled().
    -- v6.14.1 C3: if try_save_self returns false (nothing in chain fired) we
    -- must restore state.last_save_t — otherwise leaving it at 0 permanently
    -- disables the 0.5s reaction window. Same logic for panic_override (use
    -- pcall to guarantee restore even on Lua error).
    local panic_down = state.menu and state.menu.panic_key and state.menu.panic_key:IsDown() or false
    if panic_down and not state.last_panic_key_down then
        local prev_save_t  = state.last_save_t
        state.last_save_t  = 0
        state.panic_override = true
        state.panic_counter = state.panic_counter + 1
        tlog(1, "panic_save_user_pressed", {})
        local ok, fired = pcall(try_save_self, "user_panic", nil, nil)
        state.panic_override = false
        if not ok or not fired then
            state.last_save_t = prev_save_t  -- nothing fired → don't leave throttle disabled
        end
    end
    state.last_panic_key_down = panic_down

    -- v6.12 Tier 3 #8: monitor R cast for target dispel/invuln/death and
    -- abort via STOP if conditions break. Runs every frame; cheap (early
    -- returns when no R in flight). Placed BEFORE pending_steps_tick so a
    -- successful abort can sweep scheduled steps and prevent useless
    -- delayed D / Q follow-ups from firing.
    r_abort_tick()

    -- v6.11 Tier 2: fire any pending scheduled steps (delayed D in
    -- snipe_standard, deferred Q1/Q2/Q3 in snipe_e_r). Runs every tick
    -- so timing resolves at OnUpdateEx rate (~60Hz).
    pending_steps_tick()

    -- v6.15.213: phase 2 of Pike-on-self repositioning (drain threats).
    -- Ungated like pending_steps_tick so the armed Pike always resolves --
    -- fires once Sniper has turned to face away, or times out.
    state.pending_self_push_tick()

    -- v6.15.222: fresh-Pike first-use fix (prime when safe + double-issue).
    state.pike_prime_tick()

    -- v6.15.23: brain-native interaction diagnostic. Runs every frame so
    -- queue mutations between brain dispatch and engine consumption are
    -- visible. NOT gated by auto_defense — we always want this trace.
    brain_native_diagnostic_tick()
    -- v6.15.29: post-dispatch cast verification.
    cast_verify_tick()
    -- v6.15.42: study ticks for aggression + defense efficiency.
    cast_outcome_tick()
    save_outcome_tick()
    engagement_summary_tick()
    -- v6.15.58 (G12): walk-into Kinetic Field poll.
    kinetic_field_poll_tick()

    -- Layer 2: damage-rate panic poll + ally-save scan + armed-ETA processing
    if state.menu and state.menu.auto_defense and state.menu.auto_defense:Get() then
        damage_rate_panic_check()
        pre_face_tick()  -- v6.15.10: preempt turn-time budget against fast cast points
        persistent_threats_tick()  -- v6.15.21: multi-fire over Legion duel / Static Storm duration
        state.near_watch_tick()    -- v6.15.297: Global Silence met alone, answered late
        armed_threats_tick()
        if f_idx() % 6 == 0 then ally_save_scan() end
    end
    -- v6.14.1 low: smoke detection out of the auto_defense gate so the
    -- informational chip stays live even when auto-defense is toggled off.
    -- The function gates internally on its own smoke_detect toggle, and the
    -- pre-fire BKB path still respects defense_enabled via layer2_can_fire.
    smoke_detect_tick()

    -- Status panel refresh ~4 Hz (every 15th frame at 60fps). Pure menu-side
    -- update via ForceLocalization, no screen draw.
    if f_idx() % 15 == 0 then refresh_status_panel() end

    -- v6.15 B1+B3: end-of-match summary. Detect POST_GAME transition + dump
    -- once. Counters give one-line health report; modseen summary gives a
    -- complete list of unique modifier names observed (closes (verify) gap).
    if not state.match_summary_dumped and GameRules and GameRules.GetGameState then
        local gs = GameRules.GetGameState()
        if gs == Enum.GameState.DOTA_GAMERULES_STATE_POST_GAME then
            state.match_summary_dumped = true
            tlog(1, "match_summary", {
                l1     = state.l1_counter,
                l2     = state.l2_counter,
                aborts = state.abort_counter,
                panics = state.panic_counter,
                forces = state.force_counter,
                modcreate = state.modcreate_counter,
                skipped   = state.skip_counter,
            })
            local unique = 0
            for _ in pairs(state.seen_modifiers) do unique = unique + 1 end
            tlog(1, "modseen_summary", { unique_count = unique })
            -- Dump up to 50 modifier names (more than that → too much log noise).
            local n = 0
            for k, v in pairs(state.seen_modifiers) do
                if n >= 50 then break end
                tlog(1, "modseen_entry", {
                    key = k, count = v.count,
                    first_at = string.format("%.1f", v.first_t),
                    caster = v.caster,
                })
                n = n + 1
            end
        end
    end

    -- v6.15 E1: persist brain state every ~30s (1800 frames @ 60Hz).
    if f_idx() % 1800 == 0 then pcall(_persist_state) end

    -- v6.14.1 low: periodic GC of dedup tables. responded_threats and
    -- anim_log_dedup accumulate over a long match. Sweep every ~5s (300
    -- frames @ 60Hz), dropping entries older than 5 * dedup_window so we
    -- never prune a still-active entry.
    if f_idx() % 300 == 0 then
        local now_t = now()
        for k, t in pairs(state.responded_threats) do
            if (now_t - t) > (Dedup.THREAT_WINDOW * 5) then
                state.responded_threats[k] = nil
            end
        end
        for k, t in pairs(state.anim_log_dedup) do
            if (now_t - t) > 30 then state.anim_log_dedup[k] = nil end
        end
    end

    -- v6.15.107: standalone auto-grenade dispatch. Runs LAST in OnUpdateEx so
    -- combos always get first crack — internal gates skip if combo key is
    -- down or state.last_d_t was updated within 1.5s. See auto_grenade_tick
    -- definition above for full rationale. v6.15.117: auto_take_aim_tick and
    -- auto_q_chip_tick removed (user found them useless in demo) — D is the
    -- only per-ability tick that survives.
    auto_grenade_tick()
end

function callbacks.OnModifierCreate(npc, modifier)
    if not state.brain_enabled() then return end
    -- v6.15.201 (audit D11): nil-guard modifier (mirrors OnModifierDestroy).
    -- Modifier.GetName(nil) is undefined; engine has been
    -- observed firing the callback with a nil handle in rare edge cases.
    if not state.self_npc or not modifier then return end
    local mod_name = Modifier.GetName(modifier)
    if not mod_name then return end

    -- v6.15.11/.12: Disruptor Kinetic Field. Modifier lives on the field
    -- thinker entity, not on Sniper. THREATS_ON_SELF can't catch it. v6.15.12
    -- widens to a prefix match (modifier_disruptor_kinetic_field*) since the
    -- exact suffix in 7.41C isn't empirically verified yet — could be
    -- _remnant, _thinker, or no suffix. We log every match at v2 so the next
    -- demo with Disruptor casting Kinetic Field surfaces the actual name.
    if mod_name:find("^modifier_disruptor_kinetic_field") then
        local caster = Modifier.GetCaster(modifier)
        local field_pos = Entity.GetAbsOrigin(npc)
        local me_pos    = Entity.GetAbsOrigin(state.self_npc)
        -- v6.15.197 (audit B1): native Vector arithmetic.
        -- v6.15.201 (audit D2): nil-guard both positions. GetAbsOrigin
        -- on a freshly-destroyed field thinker or a mid-respawn Sniper
        -- can return nil; the :Distance2D call would crash. Bail
        -- silently — without positions there is nothing the kinetic-
        -- field handler can do.
        if not (field_pos and me_pos) then return end
        local d         = field_pos:Distance2D(me_pos)
        tlog(1, "kinetic_field_detected", {
            mod    = mod_name,
            caster = caster and uname(caster) or "-",
            d      = string.format("%.0f", d),
            inside = d <= 350 and "1" or "0",
        })
        if caster and Target.IsEnemyHero(caster, state.self_npc)
           and d <= 350 and defense_enabled() and layer2_can_fire()
        then
            if not Dedup.threat_already_responded(state.responded_threats,npc, mod_name) then
                Dedup.threat_mark_responded(state.responded_threats,npc, mod_name)
                -- Use canonical key so the SNIPER_SAVE_OVERRIDES entry resolves
                -- regardless of which suffix variant the engine emits.
                try_save_self("kinetic_field_trap",
                              "modifier_disruptor_kinetic_field_remnant", caster)
            end
        end
        -- v6.15.58 (G12): register the field thinker for the walk-into poll.
        -- Even if Sniper is OUTSIDE at field-creation (d > 350), brain needs
        -- to fire the save when Sniper later walks INTO the field. The
        -- kinetic_field_poll_tick scans this table each frame.
        if caster and Target.IsEnemyHero(caster, state.self_npc) then
            state.kinetic_fields[Entity.GetIndex(npc)] = {
                thinker  = npc,
                mod_name = mod_name,
                caster   = caster,
            }
        end
    end

    -- v6.13 Bug #9 / Defense F#26: diagnostic — log every modifier observed on
    -- an enemy hero so the v6.7 (verify)-tagged THREATS_ON_SELF / THREAT_COUNTER /
    -- ABILITY_TO_THREAT entries can be cross-checked against actual in-game
    -- modifier names. Run at verbosity 3 in a bot match against the unverified
    -- heroes (Magnus, Sven, Slardar Voodoo, Zeus, Tide/ES/Treant/Disruptor ults,
    -- Bristleback, Pugna Drain, Earth Spirit Boulder) and grep debug.log for
    -- "modseen" lines. Compare emitted names against the (verify) entries in
    -- lib/threat_data.lua and update mismatches. Below verbosity 3 the line
    -- is not written, but it is not free: Lua builds the table and runs
    -- uname() before tlog checks the level (optimization report L1, U-21).
    if Target.IsEnemyHero(npc, state.self_npc) then
        local caster = Modifier.GetCaster(modifier)
        -- v6.15 B3: dedup'd accumulator for end-of-match summary.
        local key = uname(npc) .. ":" .. mod_name
        local seen = state.seen_modifiers[key]
        if seen then
            seen.count = seen.count + 1
        else
            state.seen_modifiers[key] = { first_t = now(), count = 1,
                caster = caster and uname(caster) or "-" }
        end
        tlog(3, "modseen", {
            unit = uname(npc),
            mod = mod_name,
            caster = caster and uname(caster) or "-",
        })

        -- v6.13 Defense F#12: enemy-buff threats. Bristleback Quill Spray
        -- stacking up, Sven God's Strength, Troll Battle Trance, Ursa Enrage
        -- etc. — buffs on the enemy that threaten Sniper. Fires the standard
        -- save chain with the buff modifier as the threat_mod; chain falls
        -- through to DEFAULT_SAVE_CHAIN for now (RECOMMENDED_SAVES entries
        -- per-buff are a follow-up). Dedup via responded_threats keyed on
        -- (buff-caster, buff-mod) so a multi-stack buff (Quill spray ramping
        -- up) fires at most once per dedup window.
        local buff_entry = ENEMY_BUFF_THREATS[mod_name]
        if buff_entry and defense_enabled() and layer2_can_fire() then
            if not Dedup.threat_already_responded(state.responded_threats,npc, mod_name) then
                if buff_entry.role ~= "informational" then
                    tlog(1, "enemy_buff_threat", {
                        unit = uname(npc), mod = mod_name,
                        category = buff_entry.category,
                    })
                    if try_save_self("enemy_buff_" .. mod_name, mod_name, npc) then
                        Dedup.threat_mark_responded(state.responded_threats,npc, mod_name)
                    end
                else
                    tlog(2, "enemy_buff_informational", { mod = mod_name })
                end
            end
        end
    end

    -- v6.15.296 (U-14): the name a threat leaves on its victim is not always
    -- the name the catalog files it under. The three Charge of Darkness
    -- marks, Static Storm's silence and the landed Burrowstrike and Ice Path
    -- stuns carry names of their own (TD.VICTIM_SIDE_ALIASES). Looked up as
    -- they came, they found no row, so each one drew only a
    -- threat_unrecognized line. On Sniper such a name now reads as its
    -- catalog row (TD.CanonicalMod): self_mod is the name the answer goes
    -- by, mod_name stays the one on him. A name with a row of its own keeps
    -- it. The resolving happens only here: the branches above, for
    -- modifiers on enemies, read the names their casters carry.
    local self_mod = mod_name
    local victim_aliases = TD.VICTIM_SIDE_ALIASES
    if npc == state.self_npc and not THREATS_ON_SELF[mod_name]
       and victim_aliases and victim_aliases[mod_name] then
        self_mod = (TD.CanonicalMod and TD.CanonicalMod(mod_name)) or mod_name
    end

    -- Lotus-worthy incoming ult: Lotus first, then fall through to the
    -- standard chain if Lotus is unavailable. v6.14 C1: when the
    -- "Lotus first against any single-target burst" toggle is on, expand
    -- the trigger to any THREATS_ON_SELF entry — Lotus reflects single-
    -- target damage regardless of debuff type. Roles `gap_close`, `lockdown`,
    -- `drain`, `physical_burst` are typically multi-tick / not great for
    -- Lotus reflection, so we restrict the expansion to `hard_disable`,
    -- `ult_burst`, and the existing curated whitelist.
    local lotus_always = state.menu and state.menu.lotus_always
                        and state.menu.lotus_always:Get() or false
    if npc == state.self_npc then
        local lotus_worthy = LOTUS_WORTHY_INCOMING[mod_name]
        if not lotus_worthy and lotus_always then
            local te = THREATS_ON_SELF[self_mod]
            -- v6.15.298: not the Snowball's mark, which lands at the cast
            -- and arms a save timed to the ball (Lotus is in its chain).
            if te and (te.role == "hard_disable" or te.role == "ult_burst")
               and mod_name ~= state.SNOWBALL_MARK then
                lotus_worthy = true
            end
        end
        if lotus_worthy then
            tlog(1, "incoming_lotus_worthy_ult", { mod = mod_name,
                via = LOTUS_WORTHY_INCOMING[mod_name] and "curated" or "user_toggle" })
            state.modcreate_counter = state.modcreate_counter + 1
            try_save_lotus_first("lotus_worthy_" .. mod_name)
            return
        end
    end

    -- v6.15.162: harvest unrecognized self-threats. A modifier landed on
    -- Sniper, cast by an enemy hero, but it is in NO threat table — an
    -- unrecognized potential threat (this is exactly how Kez's Grappling
    -- Claw was invisible to the defense layer). Log it at normal verbosity,
    -- throttled per (caster, modifier), so its real name can be observed in
    -- a real game and wired into lib/threat_data.lua. The defense catalog
    -- grows from VERIFIED in-game names this way, not from guesses.
    if npc == state.self_npc and not THREATS_ON_SELF[self_mod]
       and not LOTUS_WORTHY_INCOMING[mod_name] then
        local caster = Modifier.GetCaster(modifier)
        if caster and Entity.IsEntity(caster)
           and Target.IsEnemyHero(caster, state.self_npc)
           and not Dedup.anim_throttled(state.anim_log_dedup, caster, mod_name) then
            tlog(1, "threat_unrecognized", {
                mod = mod_name, caster = uname(caster),
            })
        end
    end

    -- Threat lands on Sniper
    if npc == state.self_npc then
        local entry = THREATS_ON_SELF[self_mod]
        if entry then
            tlog(1, "threat_on_self", { mod = mod_name, role = entry.role, save = entry.save,
                canon = (self_mod ~= mod_name) and self_mod or nil })
            state.modcreate_counter = state.modcreate_counter + 1
            -- v6.15.42: register the threat for save_outcome study. The
            -- entry captures HP at threat START so save_outcome_tick can
            -- log the HP delta over the threat's lifetime. save_outcome_tick
            -- watches NPC.HasModifier and logs when the modifier disappears.
            -- Keyed by the name on Sniper; `canon` (v6.15.296) is the catalog
            -- name a save for it goes by, so try_save_self credits it here.
            do
                state.active_threats = state.active_threats or {}
                if not state.active_threats[mod_name] then
                    local hp = Entity.GetHealth(state.self_npc) or 0
                    state.active_threats[mod_name] = {
                        t_start  = now(),
                        hp_start = hp,
                        hp_min   = hp,
                        hp_max   = Entity.GetMaxHealth(state.self_npc) or 1,
                        canon    = (self_mod ~= mod_name) and self_mod or nil,
                    }
                end
            end
            -- Caster handle threaded through for grenade-self push direction
            -- and (for tether threats) tether-distance check.
            local caster = Modifier.GetCaster(modifier)
            -- v6.15.296 (U-14, the owner's decision D): a Charge of Darkness
            -- mark on Sniper arms the timed save (state.arm_bara_charge);
            -- armed_threats_tick presses it as Spirit Breaker comes in
            -- reach. Pressed now, with him still far away, Pike and the
            -- grenade could not reach him.
            if self_mod == "modifier_spirit_breaker_charge_of_darkness" then
                state.arm_bara_charge(caster, mod_name)
                return
            end
            -- v6.15.298 (the owner's card answer, "Yes, like the Charge"):
            -- the Snowball's mark arms its save the same way
            -- (state.arm_tusk_snowball). The mark's own row pressed Eul's or
            -- BKB at the cast, up to 3 s before the ball rolled. The armed
            -- save goes by the roll's name, so the mark's outcome line is
            -- credited with it.
            if mod_name == state.SNOWBALL_MARK then
                state.active_threats[mod_name].canon = state.SNOWBALL
                state.arm_tusk_snowball(caster, mod_name, "mark")
                return
            end
            -- Threat-response dedup: skip if we already responded to this
            -- (caster, self_mod) within the dedup window. Prevents firing
            -- multiple saves when a single threat triggers multiple paths.
            -- The catalog name is the key the animation and projectile
            -- paths stamp, so a landed Burrowstrike stun finds the answer
            -- its cast already got.
            if Dedup.threat_already_responded(state.responded_threats,caster, self_mod) then
                tlog(3, "threat_response_dedup", { mod = self_mod })
                return
            end
            Dedup.threat_mark_responded(state.responded_threats,caster, self_mod)
            -- v6.15.297 (U-02): Global Silence met with no enemy hero near
            -- is watched (state.near_note); the walk below skips it.
            state.near_note(mod_name, self_mod, caster)
            if self_mod == "modifier_bane_nightmare" then
                save_bane_nightmare()
            elseif self_mod == "modifier_pudge_dismember" or
                   self_mod == "modifier_bane_fiends_grip" or
                   self_mod == "modifier_shadow_shaman_shackles" then
                save_channel_on_self(caster, self_mod)
            elseif entry.role == "gap_close" then
                -- No Take Aim into a dive; see on_gap_close.
                try_save_self("threat_" .. self_mod, self_mod, caster)
            elseif entry.save and entry.save ~= "informational" then
                -- v6.15.202 (audit round 3, D1): catch-all for any
                -- catalog-known threat with a real save. Pre-fix this
                -- elseif explicitly listed only `hard_disable` / `drain`
                -- / `physical_burst` / `lockdown`, and SILENTLY DROPPED
                -- the v6.15.163-.164 batch and v6.15.198 harvest roles —
                -- `channel_on_me` (Lich Sinister Gaze, Primal Beast
                -- Pulverize, Grimstroke Soul Chain, Oracle Fortune's End),
                -- `line_projectile` (Mars Spear, Sandking Burrowstrike,
                -- Nyx Impale, Mars Skewer, Sven Bolt, ES Boulder),
                -- `delayed_aoe` (~30 entries — Mystic Flare, Dream Coil,
                -- Split Earth, Ice Path, Arena, Epicenter, Naga Song,
                -- Terrorize, Bramble, Box, Wheel, Raptor Dance, Chrono,
                -- Tide, Echo Slam, RP, Static Storm, etc.),
                -- `magic_burst` (Reaper Scythe, Sanity Eclipse, Chain
                -- Frost, etc.), `trapped` (TA Trap, Ringmaster Box),
                -- `silence_on_me` (Viper Nethertoxin mute) — meaning
                -- most modern threats never fired a save at modifier-
                -- create time, only when one of the 10 anim-mapped
                -- heroes telegraphed via cast point. The fire-gate is
                -- now: the catalog says this is a real threat AND the
                -- save column isn't 'informational' (taunt, light_slow,
                -- kiting_slow, dot, aura_*, tracker, etc. stay no-op as
                -- the catalog intends). try_save_self → RECOMMENDED_SAVES
                -- chooses the item from the chain.
                try_save_self("threat_" .. self_mod, self_mod, caster)
            end
            -- "taunt" (Berserker's Call) and "informational"-tagged
            -- threats are no-save by catalog design — they fall through
            -- here intentionally.
        end
        return
    end

    -- Enemy starts a relevant channel — Layer 1.5
    if ENEMY_CHANNEL_MODIFIERS[mod_name] and Target.IsEnemyHero(npc, state.self_npc) then
        tlog(1, "enemy_channel_start", { mod = mod_name, caster = uname(npc) })
        on_enemy_channel_start(npc, mod_name)
    end

    -- Spirit Breaker's own Charge modifier. He carries it whoever he
    -- charges, so since v6.15.296 it arms nothing: the mark on Sniper does
    -- (state.arm_bara_charge, from the branch above). The line shows in a
    -- log that a Charge was seen; with no bara_charge_armed after it, the
    -- Charge was at someone else.
    if mod_name == "modifier_spirit_breaker_charge_of_darkness"
       and Target.IsEnemyHero(npc, state.self_npc) then
        tlog(2, "bara_charge_seen", { caster = uname(npc) })
    end

    -- Tusk's Snowball. The roll lands on Tusk as he casts it, whoever the
    -- ball is at, so since v6.15.298 it arms nothing by itself: the mark on
    -- Sniper does (state.arm_tusk_snowball). The line shows in a log that
    -- Tusk cast a Snowball and whether Sniper carried its mark then (the
    -- two land in the same tick; the run did not show which comes first);
    -- with mark=n and no tusk_snowball_armed, the ball was at someone else.
    -- A mark that named no caster is armed here, for the hero carrying the
    -- roll.
    if mod_name == state.SNOWBALL and Target.IsEnemyHero(npc, state.self_npc) then
        local marked = NPC.HasModifier(state.self_npc, state.SNOWBALL_MARK)
        tlog(2, "tusk_snowball_seen", { caster = uname(npc), mark = marked and "y" or "n" })
        if marked and not state.armed_threats["tusk_snowball"] then
            state.arm_tusk_snowball(npc, state.SNOWBALL_MARK, "carrier")
        end
    end
end

function callbacks.OnModifierDestroy(npc, modifier)
    if not state.self_npc or not modifier then return end
    local mod_name = Modifier.GetName(modifier)
    if not mod_name then return end
    -- Clear armed entries when the threatening modifier goes away.
    -- v6.15.296 (U-14): a Charge entry goes when the mark that armed it
    -- leaves Sniper (the Charge hit, ended or was stopped), or when the
    -- Charge on the Spirit Breaker it was armed for ends. The second is not
    -- seen while he is in the fog; the first always is.
    -- v6.15.298: a Snowball entry the same way, when its mark leaves Sniper
    -- (the ball hit, or Tusk was stopped before it rolled) or when the roll
    -- ends on the Tusk it was armed for.
    local charge = state.armed_threats["bara_charge"]
    local ball = state.armed_threats["tusk_snowball"]
    if charge and ((npc == state.self_npc and mod_name == charge.mark)
                   or (mod_name == "modifier_spirit_breaker_charge_of_darkness"
                       and npc == charge.caster)) then
        tlog(2, "bara_charge_cleared", { caster = uname(charge.caster),
            why = (npc == state.self_npc) and "mark_gone" or "charge_ended" })
        state.armed_threats["bara_charge"] = nil
    elseif ball and ((npc == state.self_npc and mod_name == ball.mark)
                     or (mod_name == state.SNOWBALL and npc == ball.caster)) then
        tlog(2, "tusk_snowball_cleared", { caster = uname(ball.caster),
            why = (npc == state.self_npc) and "mark_gone" or "roll_ended" })
        state.armed_threats["tusk_snowball"] = nil
    elseif mod_name:find("^modifier_disruptor_kinetic_field") then
        -- v6.15.58 (G12): field expired; drop from poll table.
        local idx = Entity.GetIndex(npc)
        if state.kinetic_fields[idx] then
            tlog(2, "kinetic_field_cleared", { mod = mod_name })
            state.kinetic_fields[idx] = nil
        end
    end
end

function callbacks.OnLinearProjectileCreate(data)
    if not state.brain_enabled() then return end
    -- Pudge hook: line-projectile passing through our predicted position
    if not state.self_npc or not data then return end
    local src = data.source
    if not src or not Target.IsEnemyHero(src, state.self_npc) then return end
    local src_name = NPC.GetUnitName(src)
    if src_name ~= "npc_dota_hero_pudge" then return end
    -- Check if hook line passes within hook radius of us
    local me_pos = NPCLib.origin(state.self_npc)
    local origin = data.origin or NPCLib.origin(src)
    local velocity = data.velocity
    if not velocity or not origin or not me_pos then return end
    -- closest-point-on-line distance
    local vel_len = velocity:Length2D()
    if vel_len < 1 then return end
    local dir = velocity:Normalized()
    local to_me = me_pos - origin
    local along = to_me:Dot(dir)
    if along < 0 then return end  -- behind hook origin
    local perp = (to_me - dir * along):Length2D()
    if perp <= 130 then  -- hook radius ~110-130
        -- v6.13 Bug #2: pass threat_mod + threat_caster so the chain uses
        -- RECOMMENDED_SAVES["modifier_pudge_meat_hook"] (Pike+Force-perp
        -- ordering) instead of DEFAULT_SAVE_CHAIN, AND grenade_self_cast_point
        -- can compute the right push direction from Pudge's position.
        if Dedup.threat_already_responded(state.responded_threats,src, "modifier_pudge_meat_hook") then return end
        tlog(1, "pudge_hook_intercepted", {
            perp = string.format("%.0f", perp),
            origin_dist = string.format("%.0f", along),
        })
        if try_save_self("pudge_hook", "modifier_pudge_meat_hook", src) then
            Dedup.threat_mark_responded(state.responded_threats,src, "modifier_pudge_meat_hook")
        end
    end
end

function callbacks.OnEntityKilled(data)
    if not data or not data.target then return end

    -- v6.15 C1: postmortem when Sniper dies within 2s of a save fire.
    -- Surfaces "fired X, died to Y" so the user knows the save was wrong
    -- (kind mismatch, severity under-rated, geometry off, etc.).
    -- v6.15.2 C3: OnEntityKilled exposes `data.ability` (a CAbility handle),
    -- not `data.ability_name`. Resolve to a name via Ability.GetName.
    if data.target == state.self_npc then
        local since_save = state.last_save_t and (now() - state.last_save_t) or 999
        if since_save < 2.0 then
            local killer_ab_name = "-"
            if data.ability then
                killer_ab_name = (Ability.GetName and Ability.GetName(data.ability))
                                 or tostring(data.ability)
            end
            tlog(1, "death_postmortem", {
                last_save        = state.last_save_intent or "-",
                save_kind        = state.last_save_kind or "-",
                threat_mod       = state.last_save_threat_mod or "-",
                since_save       = string.format("%.2f", since_save),
                killer           = data.source and uname(data.source) or "-",
                killer_ability   = killer_ab_name,
            })
        end
        return  -- our own death; no other tracking work
    end

    local was_tracked = false
    -- Drop any scoring entries / candidates referencing the dead target.
    for i = #state.candidates, 1, -1 do
        if state.candidates[i].target == data.target then
            table.remove(state.candidates, i)
            was_tracked = true
        end
    end
    -- Drop fog-snipe cache entry for the dead target.
    local idx = Entity.GetIndex(data.target)
    if idx and state.fog_cache[idx] then
        state.fog_cache[idx] = nil
        was_tracked = true
    end
    -- v6.14.1 low: GC displacement / reservation / armed-threat entries
    -- keyed on the dead entity, plus stale responded_threats keys for the
    -- dead caster.
    if idx and state.displacements[idx] then
        state.displacements[idx] = nil
    end
    -- responded_threats keys: "<caster_idx>:<mod_name>" — clear all of them
    -- for this dead entity (caster died, so any prior threat from them is moot).
    local prefix = tostring(idx) .. ":"
    for k in pairs(state.responded_threats) do
        if k:sub(1, #prefix) == prefix then
            state.responded_threats[k] = nil
        end
    end
    -- armed_threats entries whose caster matches.
    for k, entry in pairs(state.armed_threats) do
        if entry.caster == data.target then state.armed_threats[k] = nil end
    end
    -- R-target cleanup if our pending R was on this hero.
    if state.last_r_target == data.target then
        state.last_r_target     = nil
        state.last_r_combo_name = nil
        state.last_r_dispatch_t = 0
    end
    if was_tracked then
        tlog(2, "tracked_target_killed", {
            target = uname(data.target),
            killer = data.source and uname(data.source) or "-",
        })
    end
end

----------------------------------------------------------------------------
-- Anim map registration
----------------------------------------------------------------------------

-- The activity codes map slot 1..6 to ACT_DOTA_CAST_ABILITY_1..6 for each
-- hero (Phase 0.5/D). Cross-referenced against Enum.GameActivity.
local GA = Enum.GameActivity
local AB1 = GA and GA.ACT_DOTA_CAST_ABILITY_1 or 1500
local AB2 = GA and GA.ACT_DOTA_CAST_ABILITY_2 or 1501
local AB3 = GA and GA.ACT_DOTA_CAST_ABILITY_3 or 1502
local AB4 = GA and GA.ACT_DOTA_CAST_ABILITY_4 or 1503
local AB5 = GA and GA.ACT_DOTA_CAST_ABILITY_5 or 1504
local AB6 = GA and GA.ACT_DOTA_CAST_ABILITY_6 or 1505

local function register_anim_maps()
    -- v6.15.206 (D18-followup initiative): the full register_anim_maps body
    -- is now GENERATED by tools/gen_anim_maps.py from npc_heroes.json +
    -- npc_abilities.json. Cast-activity slots are derived (D18 algorithm);
    -- roles are seeded from the prior hand-tuned maps + threat_data.lua, with
    -- a CHANNELLED-behaviour draft for the tail. Re-run the generator after a
    -- patch; do NOT hand-edit these blocks. 68 heroes, 105 threat abilities.
    -- abaddon (v6.15.270 zero-coverage final mop-up)
    -- Aphotic Shield cast on ally explodes for AoE damage; anim catches
    -- the cast, Sniper repositions if Abaddon's ally is near.
    Anim.RegisterMap("npc_dota_hero_abaddon", {
        [AB2] = { ability = "abaddon_aphotic_shield", role = "hard_disable" },
    })
    -- alchemist (v6.15.268 zero-coverage fill)
    -- Unstable Concoction Throw is UNIT_TARGET AOE -- Alchemist throws the
    -- charged concoction at the target. Cast point 0.2. instant_target
    -- since Alchemist selects target by reference.
    Anim.RegisterMap("npc_dota_hero_alchemist", {
        [AB3] = { ability = "alchemist_unstable_concoction_throw", role = "hard_disable", instant_target = true },
    })
    -- ancient_apparition (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_ancient_apparition", {
        [AB1] = { ability = "ancient_apparition_cold_feet", role = "hard_disable", instant_target = true },  -- unit-target, IGNORE_BACKSWING
        [AB4] = { ability = "ancient_apparition_ice_blast", role = "ult_burst" },  -- POINT-AOE delayed execute
    })
    -- antimage (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_antimage", {
        [AB4] = { ability = "antimage_mana_void", role = "ult_burst", instant_target = true },  -- unit-target AOE burst
    })
    -- arc_warden (v6.15.269 zero-coverage fill)
    -- Flux is UNIT_TARGET damage-when-isolated debuff. 0.3 cast; Arc
    -- doesn't aim (selects by reference). instant_target bypasses gate.
    Anim.RegisterMap("npc_dota_hero_arc_warden", {
        [AB1] = { ability = "arc_warden_flux", role = "hard_disable", instant_target = true },
    })
    -- bane
    Anim.RegisterMap("npc_dota_hero_bane", {
        [AB3] = { ability = "bane_nightmare", role = "hard_disable" },
        [AB4] = { ability = "bane_fiends_grip", role = "channel_start", instant_target = true },
    })
    -- batrider
    Anim.RegisterMap("npc_dota_hero_batrider", {
        [AB4] = { ability = "batrider_flaming_lasso", role = "hard_disable" },
    })
    -- beastmaster
    Anim.RegisterMap("npc_dota_hero_beastmaster", {
        [AB4] = { ability = "beastmaster_primal_roar", role = "hard_disable" },
    })
    -- bloodseeker
    Anim.RegisterMap("npc_dota_hero_bloodseeker", {
        [AB4] = { ability = "bloodseeker_rupture", role = "ult_burst" },
    })
    -- bounty_hunter (v6.15.269 zero-coverage fill)
    -- Shuriken Toss is UNIT_TARGET 0.3 cast (bounces between visible
    -- targets). instant_target since BH doesn't aim.
    Anim.RegisterMap("npc_dota_hero_bounty_hunter", {
        [AB1] = { ability = "bounty_hunter_shuriken_toss", role = "hard_disable", instant_target = true },
    })
    -- brewmaster (v6.15.269 zero-coverage fill)
    -- Cinder Brew is POINT-AOE 0.2 cast slow+dot. Anim catches placement.
    Anim.RegisterMap("npc_dota_hero_brewmaster", {
        [AB1] = { ability = "brewmaster_cinder_brew", role = "hard_disable" },
    })
    -- broodmother (v6.15.268 zero-coverage fill)
    -- Sticky Snare is POINT VECTOR_TARGETING CHANNELLED -- Brood places a
    -- web-snare that roots Sniper if they walk through. anim catches the
    -- cast.
    Anim.RegisterMap("npc_dota_hero_broodmother", {
        [AB2] = { ability = "broodmother_sticky_snare", role = "hard_disable" },
    })
    -- bristleback (v6.15.266 zero-coverage fill)
    -- Hairball is a hidden POINT-AOE that fires a line of viscous goo (same
    -- mechanic as Viscous Nasal Goo Q, but auto-cast multi-target).
    Anim.RegisterMap("npc_dota_hero_bristleback", {
        [AB2] = { ability = "bristleback_hairball", role = "hard_disable" },
    })
    -- centaur (v6.15.270 zero-coverage final mop-up)
    -- Double Edge is UNIT_TARGET AOE instant burst; no Sniper modifier.
    -- Anim catches the cast. instant_target since Centaur selects target.
    Anim.RegisterMap("npc_dota_hero_centaur", {
        [AB2] = { ability = "centaur_double_edge", role = "hard_disable", instant_target = true },
    })
    -- chaos_knight
    Anim.RegisterMap("npc_dota_hero_chaos_knight", {
        [AB1] = { ability = "chaos_knight_chaos_bolt", role = "hard_disable" },
        [AB2] = { ability = "chaos_knight_reality_rift", role = "gap_close" },
    })
    -- chen (v6.15.270 zero-coverage final mop-up)
    -- Penitence is UNIT_TARGET slow + damage amp. 0.3 cast; Chen aims.
    Anim.RegisterMap("npc_dota_hero_chen", {
        [AB1] = { ability = "chen_penitence", role = "hard_disable" },
    })
    -- clinkz
    Anim.RegisterMap("npc_dota_hero_clinkz", {
        [AB5] = { ability = "clinkz_burning_barrage", role = "channel_start" },  -- (draft)
    })
    -- crystal_maiden
    Anim.RegisterMap("npc_dota_hero_crystal_maiden", {
        [AB4] = { ability = "crystal_maiden_freezing_field", role = "channel_start" },
    })
    -- dark_seer (v6.15.268 zero-coverage fill)
    -- Vacuum is POINT-AOE pull. Anim catches the cast; chain dispatches
    -- BKB (blocks pull) or dispel-priority.
    Anim.RegisterMap("npc_dota_hero_dark_seer", {
        [AB1] = { ability = "dark_seer_vacuum", role = "hard_disable" },
    })
    -- dark_willow
    Anim.RegisterMap("npc_dota_hero_dark_willow", {
        [AB1] = { ability = "dark_willow_bramble_maze", role = "hard_disable" },
        [AB3] = { ability = "dark_willow_cursed_crown", role = "hard_disable" },
        [AB4] = { ability = "dark_willow_terrorize", role = "hard_disable" },
    })
    -- dawnbreaker
    Anim.RegisterMap("npc_dota_hero_dawnbreaker", {
        [AB2] = { ability = "dawnbreaker_celestial_hammer", role = "gap_close" },
        [AB4] = { ability = "dawnbreaker_solar_guardian", role = "channel_start" },  -- (draft)
    })
    -- death_prophet (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_death_prophet", {
        [AB2] = { ability = "death_prophet_silence", role = "hard_disable" },  -- AOE silence
    })
    -- disruptor
    Anim.RegisterMap("npc_dota_hero_disruptor", {
        [AB4] = { ability = "disruptor_static_storm", role = "hard_disable" },
    })
    -- doom_bringer (v6.15.265 zero-coverage fill)
    -- Infernal Blade is autocast UNIT_TARGET on Doom's attack target -- no
    -- aim, instant trigger; instant_target bypasses the facing gate.
    Anim.RegisterMap("npc_dota_hero_doom_bringer", {
        [AB2] = { ability = "doom_bringer_infernal_blade", role = "hard_disable", instant_target = true },
    })
    -- dragon_knight (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_dragon_knight", {
        [AB2] = { ability = "dragon_knight_dragon_tail", role = "hard_disable" },  -- single-target stun
    })
    -- drow_ranger
    Anim.RegisterMap("npc_dota_hero_drow_ranger", {
        [AB3] = { ability = "drow_ranger_multishot", role = "channel_start" },  -- (draft)
    })
    -- earth_spirit
    Anim.RegisterMap("npc_dota_hero_earth_spirit", {
        [AB2] = { ability = "earth_spirit_rolling_boulder", role = "hard_disable" },
    })
    -- earthshaker
    Anim.RegisterMap("npc_dota_hero_earthshaker", {
        [AB4] = { ability = "earthshaker_echo_slam", role = "hard_disable" },
    })
    -- elder_titan
    Anim.RegisterMap("npc_dota_hero_elder_titan", {
        [AB1] = { ability = "elder_titan_echo_stomp", role = "channel_start" },  -- (draft)
    })
    -- ember_spirit (v6.15.268 zero-coverage fill)
    -- Sleight of Fist is POINT-AOE 0-cast-point ROOT_DISABLES (Ember
    -- becomes untargetable while flickering through enemies). Anim
    -- catches the cast; chain dispatches BKB / displacement.
    Anim.RegisterMap("npc_dota_hero_ember_spirit", {
        [AB3] = { ability = "ember_spirit_sleight_of_fist", role = "hard_disable" },
    })
    -- enchantress (v6.15.270 zero-coverage final mop-up)
    -- Impetus is autocast attack-replacement (UNIT_TARGET AUTOCAST
    -- ATTACK) - more damage the further Sniper is from Enchantress.
    -- No specific modifier; anim catches the autocast trigger.
    Anim.RegisterMap("npc_dota_hero_enchantress", {
        [AB4] = { ability = "enchantress_impetus", role = "hard_disable", instant_target = true },
    })
    -- enigma
    Anim.RegisterMap("npc_dota_hero_enigma", {
        [AB1] = { ability = "enigma_malefice", role = "hard_disable" },
        [AB4] = { ability = "enigma_black_hole", role = "hard_disable" },
    })
    -- faceless_void
    Anim.RegisterMap("npc_dota_hero_faceless_void", {
        [AB4] = { ability = "faceless_void_chronosphere", role = "hard_disable" },
    })
    -- furion (Nature's Prophet) (v6.15.265 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_furion", {
        [AB1] = { ability = "furion_sprout", role = "hard_disable", instant_target = true },  -- UNIT_TARGET, 0.35 cast
    })
    -- grimstroke
    Anim.RegisterMap("npc_dota_hero_grimstroke", {
        [AB2] = { ability = "grimstroke_ink_creature", role = "hard_disable" },
        [AB4] = { ability = "grimstroke_soul_chain", role = "channel_start", instant_target = true },
    })
    -- gyrocopter (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_gyrocopter", {
        [AB1] = { ability = "gyrocopter_homing_missile", role = "hard_disable", instant_target = true },  -- 0 cast, IGNORE_BACKSWING
        [AB4] = { ability = "gyrocopter_call_down", role = "hard_disable" },  -- POINT-AOE, 0.3 cast
    })
    -- hoodwink
    Anim.RegisterMap("npc_dota_hero_hoodwink", {
        [AB2] = { ability = "hoodwink_bushwhack", role = "hard_disable" },
    })
    -- huskar
    Anim.RegisterMap("npc_dota_hero_huskar", {
        [AB4] = { ability = "huskar_life_break", role = "gap_close" },
    })
    -- jakiro
    Anim.RegisterMap("npc_dota_hero_jakiro", {
        [AB2] = { ability = "jakiro_ice_path", role = "hard_disable" },
    })
    -- juggernaut (v6.15.266 zero-coverage fill)
    -- Omni Slash is UNIT_TARGET 4s channel, locks target + invuln + massive
    -- damage. No aim (caster selects target by reference) -> instant_target.
    -- There is deliberately no AB1 row. It used to map Swift Slash as a gap
    -- close, but Swift Slash left the game in 7.42 and the first cast
    -- animation now belongs to Blade Fury, a spin on the spot. Through that
    -- row every spin within 1,200 cast Take Aim and pressed a save, and the
    -- walk ran with no threat name, so nothing deduplicated the next spin.
    Anim.RegisterMap("npc_dota_hero_juggernaut", {
        [AB4] = { ability = "juggernaut_omni_slash", role = "channel_start", instant_target = true },
    })
    -- keeper_of_the_light
    Anim.RegisterMap("npc_dota_hero_keeper_of_the_light", {
        [AB1] = { ability = "keeper_of_the_light_illuminate", role = "channel_start" },  -- (draft)
    })
    -- kunkka (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_kunkka", {
        [AB1] = { ability = "kunkka_torrent", role = "hard_disable" },  -- POINT-AOE, 0.4 cast, 1.5s warning
        [AB2] = { ability = "kunkka_x_marks_the_spot", role = "hard_disable", instant_target = true },  -- unit-target, IGNORE_BACKSWING
    })
    -- kez
    -- v6.15.256: Grappling Claw is unit-target (Kez selects target by
    -- reference, doesn't aim); apply instant_target so the anim path
    -- detects regardless of Kez's facing. KV confirms UNIT_TARGET +
    -- IGNORE_BACKSWING + ROOT_DISABLES with cast point 0 -- same class as
    -- PA Phantom Strike. The v6.15.250 PA fix sweep missed Kez. Raptor
    -- Dance stays gate-on (it's a self-cast AoE channel; the facing gate
    -- filters far-away casts that aren't targeting Sniper).
    Anim.RegisterMap("npc_dota_hero_kez", {
        [AB2] = { ability = "kez_grappling_claw", role = "gap_close", instant_target = true },
        [AB4] = { ability = "kez_raptor_dance", role = "hard_disable" },
    })
    -- leshrac
    Anim.RegisterMap("npc_dota_hero_leshrac", {
        [AB1] = { ability = "leshrac_split_earth", role = "hard_disable" },
    })
    -- lich
    Anim.RegisterMap("npc_dota_hero_lich", {
        [AB3] = { ability = "lich_sinister_gaze", role = "channel_start", instant_target = true },
        [AB4] = { ability = "lich_chain_frost", role = "ult_burst" },
    })
    -- life_stealer
    Anim.RegisterMap("npc_dota_hero_life_stealer", {
        [AB2] = { ability = "life_stealer_open_wounds", role = "hard_disable" },
    })
    -- lina
    Anim.RegisterMap("npc_dota_hero_lina", {
        [AB2] = { ability = "lina_light_strike_array", role = "hard_disable" },
        [AB4] = { ability = "lina_laguna_blade", role = "ult_burst" },
    })
    -- lion
    Anim.RegisterMap("npc_dota_hero_lion", {
        [AB1] = { ability = "lion_impale", role = "hard_disable" },
        [AB2] = { ability = "lion_voodoo", role = "hard_disable" },
        [AB3] = { ability = "lion_mana_drain", role = "channel_start" },
        [AB4] = { ability = "lion_finger_of_death", role = "ult_burst" },
    })
    -- lone_druid (v6.15.267 zero-coverage fill)
    -- Savage Roar is NO_TARGET fear AoE around the caster. Anim catches
    -- the cast; chain dispatches BKB / Eul to avoid fear movement.
    -- Bear Entangle (the main passive root) detection is reactive only --
    -- proc on attack, no anim.
    Anim.RegisterMap("npc_dota_hero_lone_druid", {
        [AB3] = { ability = "lone_druid_savage_roar", role = "hard_disable" },
    })
    -- lycan (v6.15.270 zero-coverage final mop-up)
    -- Howl is NO_TARGET team damage buff (enables enemy team to gank
    -- Sniper). Routed via ENEMY_BUFF_THREATS dispatcher; anim catches
    -- the cast for awareness.
    Anim.RegisterMap("npc_dota_hero_lycan", {
        [AB2] = { ability = "lycan_howl", role = "hard_disable" },
    })
    -- luna (v6.15.265 zero-coverage fill)
    -- Lucent Beam is UNIT_TARGET, no aim required (Luna selects target by
    -- reference). 0.4 cast point. instant_target bypasses the facing gate.
    Anim.RegisterMap("npc_dota_hero_luna", {
        [AB1] = { ability = "luna_lucent_beam", role = "hard_disable", instant_target = true },
    })
    -- magnataur
    Anim.RegisterMap("npc_dota_hero_magnataur", {
        [AB3] = { ability = "magnataur_skewer", role = "hard_disable" },
        [AB4] = { ability = "magnataur_reverse_polarity", role = "hard_disable" },
    })
    -- marci
    -- v6.15.256: Grapple is unit-target (Marci pulls herself to the
    -- selected target without aim). Same v6.15.250 pattern as PA / Kez --
    -- the facing gate would refuse the anim path because Marci doesn't
    -- face Sniper when grappling. instant_target=true bypasses the gate.
    Anim.RegisterMap("npc_dota_hero_marci", {
        [AB1] = { ability = "marci_grapple", role = "gap_close", instant_target = true },
    })
    -- medusa (v6.15.268 zero-coverage fill)
    -- Mystic Snake is UNIT_TARGET (bounces between enemies). Gorgon Grasp
    -- is POINT-AOE stun. Both aim-required; default facing gate.
    Anim.RegisterMap("npc_dota_hero_medusa", {
        [AB1] = { ability = "medusa_mystic_snake", role = "hard_disable" },
        [AB3] = { ability = "medusa_gorgon_grasp", role = "hard_disable" },
    })
    -- mars
    Anim.RegisterMap("npc_dota_hero_mars", {
        [AB1] = { ability = "mars_spear", role = "hard_disable" },
        [AB2] = { ability = "mars_gods_rebuke", role = "hard_disable" },
        [AB4] = { ability = "mars_arena_of_blood", role = "hard_disable" },
    })
    -- meepo (v6.15.266 zero-coverage fill)
    -- Earthbind = POINT-AOE delayed root projectile. Poof = UNIT_TARGET
    -- 1.5s channelled gap-close (Meepo teleports to target location).
    -- Poof anim is the warning that Meepos are converging on Sniper.
    Anim.RegisterMap("npc_dota_hero_meepo", {
        [AB1] = { ability = "meepo_earthbind", role = "hard_disable" },
        [AB2] = { ability = "meepo_poof", role = "gap_close" },
    })
    -- mirana
    Anim.RegisterMap("npc_dota_hero_mirana", {
        [AB2] = { ability = "mirana_arrow", role = "hard_disable" },
    })
    -- monkey_king (v6.15.266 zero-coverage fill)
    -- Wukong's Command is POINT-AOE ult that creates a 4s cage of clones
    -- attacking inside. Hard disable (cage prevents leaving via standard
    -- movement); delayed_aoe dispatches blink / Pike / Force out.
    Anim.RegisterMap("npc_dota_hero_monkey_king", {
        [AB4] = { ability = "monkey_king_wukongs_command", role = "hard_disable" },
    })
    -- morphling
    Anim.RegisterMap("npc_dota_hero_morphling", {
        [AB2] = { ability = "morphling_adaptive_strike_agi", role = "hard_disable" },
    })
    -- muerta
    Anim.RegisterMap("npc_dota_hero_muerta", {
        [AB1] = { ability = "muerta_dead_shot", role = "hard_disable" },
    })
    -- naga_siren
    Anim.RegisterMap("npc_dota_hero_naga_siren", {
        [AB2] = { ability = "naga_siren_ensnare", role = "hard_disable" },
        [AB4] = { ability = "naga_siren_song_of_the_siren", role = "hard_disable" },
    })
    -- necrolyte
    Anim.RegisterMap("npc_dota_hero_necrolyte", {
        [AB4] = { ability = "necrolyte_reapers_scythe", role = "ult_burst" },
    })
    -- nevermore (Shadow Fiend) (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_nevermore", {
        [AB4] = { ability = "nevermore_requiem_of_souls", role = "ult_burst" },  -- 1s windup, fear + radial damage
    })
    -- night_stalker (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_night_stalker", {
        [AB1] = { ability = "night_stalker_void", role = "hard_disable" },  -- 0.3 cast, full stun at night
    })
    -- nyx_assassin
    Anim.RegisterMap("npc_dota_hero_nyx_assassin", {
        [AB1] = { ability = "nyx_assassin_impale", role = "hard_disable" },
        [AB4] = { ability = "nyx_assassin_vendetta", role = "gap_close" },
    })
    -- obsidian_destroyer
    -- v6.15.250: Astral Imprisonment is unit-target (selects target by
    -- reference, doesn't aim); apply instant_target to allow anim-path
    -- detection regardless of OD's facing. Sanity Eclipse stays gate-on
    -- as a centred AoE -- the facing gate is a useful filter for far-away
    -- casts that aren't targeting Sniper.
    Anim.RegisterMap("npc_dota_hero_obsidian_destroyer", {
        [AB2] = { ability = "obsidian_destroyer_astral_imprisonment", role = "hard_disable", instant_target = true },
        [AB4] = { ability = "obsidian_destroyer_sanity_eclipse", role = "ult_burst" },
    })
    -- ogre_magi (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_ogre_magi", {
        [AB1] = { ability = "ogre_magi_fireblast", role = "hard_disable" },  -- 0.45 cast, 1.5-2.4s stun
    })
    -- omniknight (v6.15.270 zero-coverage final mop-up)
    -- Hammer of Purity is autocast UNIT_TARGET single-target nuke.
    -- instant_target since Omniknight selects target by reference.
    Anim.RegisterMap("npc_dota_hero_omniknight", {
        [AB4] = { ability = "omniknight_hammer_of_purity", role = "hard_disable", instant_target = true },
    })
    -- oracle
    Anim.RegisterMap("npc_dota_hero_oracle", {
        [AB1] = { ability = "oracle_fortunes_end", role = "channel_start", instant_target = true },
    })
    -- pangolier
    Anim.RegisterMap("npc_dota_hero_pangolier", {
        [AB1] = { ability = "pangolier_swashbuckle", role = "gap_close" },
        [AB4] = { ability = "pangolier_gyroshell", role = "gap_close" },
    })
    -- phantom_assassin
    -- v6.15.250: instant_target=true bypasses the lib/anim.lua facing gate.
    -- Phantom Strike is unit-target (selected by reference, not aim); PA
    -- does not face Sniper when blink-targeting him, so the v6.15.232
    -- math.deg facing gate was rejecting all PA blinks since that build.
    -- Pre-v6.15.232 the gate accidentally always-passed (radians bug) and
    -- PA detection worked; v6.15.232's correct math.deg fix exposed the
    -- latent issue. The modifier-path backup (OnModifierCreate at
    -- modifier_phantom_assassin_phantom_strike_target) doesn't catch PA
    -- either because that target-side modifier no longer exists in modern
    -- Dota, so the anim path is the only working detection.
    Anim.RegisterMap("npc_dota_hero_phantom_assassin", {
        [AB2] = { ability = "phantom_assassin_phantom_strike", role = "gap_close", instant_target = true },
    })
    -- phantom_lancer (v6.15.266 zero-coverage fill)
    -- Spirit Lance is UNIT_TARGET instant slow + damage. PL doesn't aim
    -- (target by reference); instant_target bypasses facing gate.
    Anim.RegisterMap("npc_dota_hero_phantom_lancer", {
        [AB1] = { ability = "phantom_lancer_spirit_lance", role = "hard_disable", instant_target = true },
    })
    -- phoenix (v6.15.269 zero-coverage fill)
    -- Sun Ray is POINT 0.01 cast line beam channelled DoT + slow. Phoenix
    -- aims the line; default facing gate. Anim catches the cast.
    Anim.RegisterMap("npc_dota_hero_phoenix", {
        [AB3] = { ability = "phoenix_sun_ray", role = "hard_disable" },
    })
    -- primal_beast
    -- v6.15.250: Pulverize is unit-target (channel that locks the target by
    -- reference); add instant_target so PB's facing doesn't gate the
    -- channel-start save. Onslaught is a line dash -- PB DOES aim it -- so
    -- the facing gate stays for that one.
    Anim.RegisterMap("npc_dota_hero_primal_beast", {
        [AB1] = { ability = "primal_beast_onslaught", role = "gap_close" },
        [AB4] = { ability = "primal_beast_pulverize", role = "channel_start", instant_target = true },
    })
    -- puck
    Anim.RegisterMap("npc_dota_hero_puck", {
        [AB2] = { ability = "puck_waning_rift", role = "hard_disable" },
        [AB3] = { ability = "puck_phase_shift", role = "channel_start" },  -- (draft)
        [AB4] = { ability = "puck_dream_coil", role = "hard_disable" },
    })
    -- pudge
    -- v6.15.250: Dismember is unit-target (Pudge selects Sniper by
    -- reference, doesn't aim); add instant_target so the channel-start
    -- save fires even when Pudge faces away. Meat Hook is a line skill-
    -- shot (Pudge DOES aim it) -- facing gate stays for that one.
    Anim.RegisterMap("npc_dota_hero_pudge", {
        [AB1] = { ability = "pudge_meat_hook", role = "gap_close" },
        [AB4] = { ability = "pudge_dismember", role = "channel_start", instant_target = true },
    })
    -- pugna
    Anim.RegisterMap("npc_dota_hero_pugna", {
        [AB4] = { ability = "pugna_life_drain", role = "channel_start", instant_target = true },
    })
    -- rattletrap
    Anim.RegisterMap("npc_dota_hero_rattletrap", {
        [AB4] = { ability = "rattletrap_hookshot", role = "gap_close" },
    })
    -- riki (v6.15.267 added blink_strike + smoke_screen)
    -- Blink Strike is UNIT_TARGET 0.3 cast IGNORE_BACKSWING -- Riki blinks
    -- to target and attacks; no aim. Smoke Screen is POINT-AOE silence +
    -- miss chance (anim catches the placement).
    Anim.RegisterMap("npc_dota_hero_riki", {
        [AB1] = { ability = "riki_blink_strike", role = "gap_close", instant_target = true },
        [AB2] = { ability = "riki_smoke_screen", role = "hard_disable" },
        [AB3] = { ability = "riki_tricks_of_the_trade", role = "channel_start" },  -- (draft)
    })
    -- ringmaster
    Anim.RegisterMap("npc_dota_hero_ringmaster", {
        [AB1] = { ability = "ringmaster_tame_the_beasts", role = "channel_start" },  -- (draft)
        [AB3] = { ability = "ringmaster_impalement", role = "hard_disable" },
        [AB4] = { ability = "ringmaster_wheel", role = "hard_disable" },
    })
    -- rubick (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_rubick", {
        [AB1] = { ability = "rubick_telekinesis", role = "hard_disable" },  -- 0.1 cast, lift+land stun (IGNORE_BACKSWING)
    })
    -- sand_king
    Anim.RegisterMap("npc_dota_hero_sand_king", {
        [AB1] = { ability = "sandking_burrowstrike", role = "hard_disable" },
        [AB4] = { ability = "sandking_epicenter", role = "hard_disable" },
    })
    -- shadow_demon
    Anim.RegisterMap("npc_dota_hero_shadow_demon", {
        [AB1] = { ability = "shadow_demon_disruption", role = "hard_disable" },
        [AB4] = { ability = "shadow_demon_demonic_purge", role = "hard_disable" },
    })
    -- shadow_shaman
    Anim.RegisterMap("npc_dota_hero_shadow_shaman", {
        [AB2] = { ability = "shadow_shaman_voodoo", role = "hard_disable" },
        [AB3] = { ability = "shadow_shaman_shackles", role = "channel_start", instant_target = true },
    })
    -- shredder (v6.15.269 zero-coverage fill)
    -- Chakram is POINT-AOE IGNORE_BACKSWING line slow + disarm. Anim
    -- catches the throw; default facing gate (Shredder aims the line).
    Anim.RegisterMap("npc_dota_hero_shredder", {
        [AB4] = { ability = "shredder_chakram", role = "hard_disable" },
    })
    -- silencer (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_silencer", {
        [AB3] = { ability = "silencer_last_word", role = "hard_disable" },  -- 0.3 cast, silence on cast or 4s timer
    })
    -- skywrath_mage
    Anim.RegisterMap("npc_dota_hero_skywrath_mage", {
        [AB3] = { ability = "skywrath_mage_ancient_seal", role = "hard_disable" },
        [AB4] = { ability = "skywrath_mage_mystic_flare", role = "hard_disable" },
    })
    -- slardar (v6.15.266 zero-coverage fill)
    -- Slithereen Crush is NO_TARGET AoE stun around Slardar. Amplify
    -- Damage is UNIT_TARGET armor-debuff setup, instant cast.
    Anim.RegisterMap("npc_dota_hero_slardar", {
        [AB1] = { ability = "slardar_slithereen_crush", role = "hard_disable" },
        [AB3] = { ability = "slardar_amplify_damage", role = "hard_disable", instant_target = true },
    })
    -- slark
    -- v6.15.305: in 7.42a Pounce reaches the client only as a gesture
    -- (OnUnitAddGesture: sequence pounce_anim, activity 1604 in the owner's
    -- run of 298), never as the slot-2 animation this map keyed, so no
    -- Pounce drew a save. The gesture is looked up by its sequence name.
    -- Both rows reach as far as the leap does (pounce_distance 700 plus
    -- pounce_radius 120), and Slark must face Sniper, as for any aimed cast.
    Anim.RegisterMap("npc_dota_hero_slark", {
        [AB2]       = { ability = "slark_pounce", role = "gap_close", range = 820 },
        pounce_anim = { ability = "slark_pounce", role = "gap_close", range = 820 },
    })
    -- snapfire
    -- spectre (v6.15.265 zero-coverage fill)
    -- Spectral Dagger is POINT|UNIT_TARGET (Spectre aims a line that
    -- chases the target). 0.3 cast point. instant_target conservative
    -- since the cast resolves quickly.
    Anim.RegisterMap("npc_dota_hero_spectre", {
        [AB1] = { ability = "spectre_spectral_dagger", role = "hard_disable", instant_target = true },
    })
    -- snapfire (existing)
    Anim.RegisterMap("npc_dota_hero_snapfire", {
        [AB1] = { ability = "snapfire_scatterblast", role = "ult_burst" },
        [AB4] = { ability = "snapfire_mortimer_kisses", role = "hard_disable" },
    })
    -- spirit_breaker
    Anim.RegisterMap("npc_dota_hero_spirit_breaker", {
        [AB1] = { ability = "spirit_breaker_charge_of_darkness", role = "gap_close" },
        [AB4] = { ability = "spirit_breaker_nether_strike", role = "hard_disable" },
    })
    -- storm_spirit
    Anim.RegisterMap("npc_dota_hero_storm_spirit", {
        [AB2] = { ability = "storm_spirit_electric_vortex", role = "hard_disable" },
        [AB4] = { ability = "storm_spirit_ball_lightning", role = "gap_close" },
    })
    -- sven
    Anim.RegisterMap("npc_dota_hero_sven", {
        [AB1] = { ability = "sven_storm_bolt", role = "hard_disable" },
    })
    -- terrorblade (v6.15.263 zero-coverage fill)
    -- Sunder is unit-target instant HP swap. No Sniper-side modifier
    -- (instant burst); anim-path is the only detector. instant_target=true
    -- because TB selects Sniper by reference and doesn't aim.
    Anim.RegisterMap("npc_dota_hero_terrorblade", {
        [AB4] = { ability = "terrorblade_sunder", role = "ult_burst", instant_target = true },
    })
    -- tidehunter
    Anim.RegisterMap("npc_dota_hero_tidehunter", {
        [AB4] = { ability = "tidehunter_ravage", role = "hard_disable" },
    })
    -- tinker
    Anim.RegisterMap("npc_dota_hero_tinker", {
        [AB4] = { ability = "tinker_rearm", role = "channel_start" },  -- (draft)
    })
    -- tiny
    Anim.RegisterMap("npc_dota_hero_tiny", {
        [AB2] = { ability = "tiny_toss", role = "hard_disable" },
    })
    -- treant
    Anim.RegisterMap("npc_dota_hero_treant", {
        [AB4] = { ability = "treant_overgrowth", role = "hard_disable" },
    })
    -- troll_warlord (v6.15.268 zero-coverage fill)
    -- Whirling Axes Ranged is UNIT_TARGET POINT IGNORE_BACKSWING -- Troll
    -- throws axes that silence + damage. instant_target since Troll
    -- selects target by reference.
    Anim.RegisterMap("npc_dota_hero_troll_warlord", {
        [AB3] = { ability = "troll_warlord_whirling_axes_ranged", role = "hard_disable", instant_target = true },
    })
    -- tusk
    Anim.RegisterMap("npc_dota_hero_tusk", {
        [AB1] = { ability = "tusk_ice_shards", role = "hard_disable" },
        [AB2] = { ability = "tusk_snowball", role = "gap_close" },
    })
    -- vengefulspirit
    -- venomancer (v6.15.265 zero-coverage fill)
    -- Venomous Gale is POINT-AOE line with 0 cast point. Anim path fires
    -- the line_projectile dispatch (force/pike/grenade-self for perp).
    Anim.RegisterMap("npc_dota_hero_venomancer", {
        [AB1] = { ability = "venomancer_venomous_gale", role = "hard_disable" },
    })
    -- visage (v6.15.265 zero-coverage fill)
    -- Grave Chill is UNIT_TARGET slow+silence (Visage steals stats);
    -- Soul Assumption is UNIT_TARGET burst (high damage if Visage has
    -- charged souls). Both bypass facing gate via instant_target.
    Anim.RegisterMap("npc_dota_hero_visage", {
        [AB1] = { ability = "visage_grave_chill", role = "hard_disable", instant_target = true },
        [AB2] = { ability = "visage_soul_assumption", role = "ult_burst", instant_target = true },
    })
    -- vengefulspirit (existing)
    Anim.RegisterMap("npc_dota_hero_vengefulspirit", {
        [AB4] = { ability = "vengefulspirit_nether_swap", role = "hard_disable" },
    })
    -- void_spirit
    Anim.RegisterMap("npc_dota_hero_void_spirit", {
        [AB1] = { ability = "void_spirit_aether_remnant", role = "hard_disable" },
        [AB4] = { ability = "void_spirit_astral_step", role = "gap_close" },
    })
    -- warlock
    Anim.RegisterMap("npc_dota_hero_warlock", {
        [AB3] = { ability = "warlock_upheaval", role = "channel_start" },  -- (draft)
    })
    -- windrunner
    Anim.RegisterMap("npc_dota_hero_windrunner", {
        [AB1] = { ability = "windrunner_shackleshot", role = "hard_disable" },
        [AB2] = { ability = "windrunner_powershot", role = "channel_start" },  -- (draft)
    })
    -- winter_wyvern
    Anim.RegisterMap("npc_dota_hero_winter_wyvern", {
        [AB4] = { ability = "winter_wyvern_winters_curse", role = "hard_disable" },
    })
    -- witch_doctor
    Anim.RegisterMap("npc_dota_hero_witch_doctor", {
        [AB4] = { ability = "witch_doctor_death_ward", role = "channel_start" },
    })
    -- zuus
    Anim.RegisterMap("npc_dota_hero_zuus", {
        [AB2] = { ability = "zuus_lightning_bolt", role = "ult_burst" },
        [AB4] = { ability = "zuus_thundergods_wrath", role = "ult_burst" },
    })

    -- Subscribe to role events
    Anim.Subscribe("gap_close",    on_gap_close)
    Anim.Subscribe("hard_disable", on_hard_disable)
    Anim.Subscribe("channel_start", on_channel_start)
    Anim.Subscribe("ult_burst",    on_hard_disable)  -- treat as hard-disable for save chain

    -- Particle signatures (backup detectors). Paths are conservative VPK
    -- guesses; verify in demo. Sniper's interest is fast/instant casts that
    -- skip OnUnitAnimation (Ball Lightning particle precedes the unit anim).
    Anim.RegisterParticle(
        "particles/units/heroes/hero_storm_spirit/storm_spirit_ball_lightning.vpcf",
        { ability = "storm_spirit_ball_lightning", role = "gap_close" })
    Anim.RegisterParticle(
        "particles/units/heroes/hero_spirit_breaker/spirit_breaker_charge_overhead.vpcf",
        { ability = "spirit_breaker_charge_of_darkness", role = "gap_close" })
    Anim.RegisterParticle(
        "particles/units/heroes/hero_lina/lina_spell_laguna_blade.vpcf",
        { ability = "lina_laguna_blade", role = "ult_burst" })
    Anim.RegisterParticle(
        "particles/units/heroes/hero_lion/lion_spell_finger_of_death.vpcf",
        { ability = "lion_finger_of_death", role = "ult_burst" })
    -- v6.15.241 (clue C2): substring-pattern fallbacks for channeled /
    -- instant AoE-disable ults -- caught at particle-create even when the
    -- cast anim is flaky and the modifier lands too late. Roles mirror the
    -- anim maps; the modifier route still dedups any double-fire. The
    -- substrings are stable ability tokens, tolerant of a particle-path
    -- rename. All five abilities resolve through ABILITY_TO_THREAT.
    Anim.RegisterParticlePattern("black_hole",
        { ability = "enigma_black_hole", role = "hard_disable" })
    Anim.RegisterParticlePattern("chronosphere",
        { ability = "faceless_void_chronosphere", role = "hard_disable" })
    Anim.RegisterParticlePattern("reverse_polarity",
        { ability = "magnataur_reverse_polarity", role = "hard_disable" })
    Anim.RegisterParticlePattern("freezing_field",
        { ability = "crystal_maiden_freezing_field", role = "channel_start" })
    Anim.RegisterParticlePattern("fiends_grip",
        { ability = "bane_fiends_grip", role = "channel_start" })
end

----------------------------------------------------------------------------
-- menu
----------------------------------------------------------------------------

-- v6.15.159: front-page menu rebuild. The brain config used to be buried at
-- Sniper -> Extra Settings -> Brain. It is now its own top-level "Brain" tab
-- (a sibling of the native Main / Extra Settings tabs), split into three
-- purpose groups — Core / Defense / Diagnostics — with advanced sub-settings
-- tucked into gear attachments. Every m.X widget keeps its old field name, so
-- the rest of the brain is untouched; only the menu layout changed. Moving
-- the menu path resets saved widget values to defaults — the combo key may
-- need rebinding once after this version.
local function setup_menu()
    local m = {}

    -- Menu.Find-then-Create so a script reload reuses the existing tabs
    -- instead of erroring on a duplicate Create.
    local function group(name)
        return Menu.Find("Heroes", "Hero List", "Sniper", "Brain", name)
            or Menu.Create("Heroes", "Hero List", "Sniper", "Brain", name)
    end
    local gCore = group("Core")
    local gDef  = group("Defense")
    local gDiag = group("Diagnostics")

    ---------------------------------------------------------------- Core --
    m.enable = gCore:Switch("Enable Sniper brain", true)
    m.enable:ToolTip("Master toggle. When off the brain issues nothing — "
        .. "the native / baseline Sniper runs alone.")
    m.combo_key = gCore:Bind("Combo key", Enum.ButtonCode.KEY_MOUSE5)
    m.combo_key:ToolTip("HOLD = adaptive Starter (1-2 enemies) / Team Fight "
        .. "(3+) loop. TAP = Heavy Starter (E+R fire-on-command).")
    m.fog_snipe = gCore:Switch("Speculative fog snipe", false)
    m.fog_snipe:ToolTip("Auto-cast R at a recently-fogged high-value enemy "
        .. "still inside R cast range.")
    m.commit_floor = gCore:Slider("R commit floor", 40, 150, 100)
    m.commit_floor:ToolTip("R-target valuation gate — 40 fishes for kills, "
        .. "100 is strict, 150 is conservative.")
    m.r_finisher_range = gCore:Slider("Starter R finisher min range %", 50, 150, 70)
    m.r_finisher_range:ToolTip("1-2 enemy R finisher: fire R only when the "
        .. "target is past this percent of attack range. 70 = default; 100+ "
        .. "reserves R for targets at / past the edge of autoattack range "
        .. "(escaping targets). Testing knob — Starter r archetype only.")
    m.r_safe_aim = gCore:Switch("Safe aim only", true)
    m.r_safe_aim:ToolTip("An automatic R waits while an enemy hero can stun, "
        .. "silence or push Sniper before the aim ends, can walk into his "
        .. "attack range, or Sniper is losing health fast. The tap and the "
        .. "force key skip this check.")
    m.force_key = gCore:Bind("Force-commit key (bypass commit_pred)",
                             Enum.ButtonCode.KEY_NONE)
    m.force_key:ToolTip("Hold to force a combo even when the kill check would "
        .. "refuse it.")
    m.panic_key = gCore:Bind("Panic-save key (force next save)",
                             Enum.ButtonCode.KEY_NONE)
    m.panic_key:ToolTip("Press to force the defense layer to fire its next "
        .. "save immediately.")

    ------------------------------------------------------------- Defense --
    m.auto_defense = gDef:Switch("Enable auto-defense (Layer 2)", true)
    m.auto_defense:ToolTip("Always-on save layer — Pike / grenade / BKB / "
        .. "Eul / Lotus / etc. fired on incoming lethal threats.")
    m.layer15_auto = gDef:Switch("Auto-punish enemy channels (R / grenade)", true)
    m.layer15_auto:ToolTip("Auto-fire R or Concussive Grenade when an enemy "
        .. "starts a channel or a TP.")
    m.preface_enable = gDef:Switch("Pre-face imminent threats", true)
    m.preface_enable:ToolTip("Pre-rotate Sniper to beat fast cast points — "
        .. "briefly overrides movement.")
    m.lotus_always = gDef:Switch("Lotus first vs single-target burst", false)
    m.smoke_detect = gDef:Switch("Smoke / fog-ambush detection", false)
    m.smoke_detect:ToolTip("Log a warning and pre-fire BKB below 60 percent "
        .. "HP when an ambush looks likely.")
    m.ally_save_pct = gDef:Slider("Ally HP for grenade-save-ally", 10, 60, 30,
                                  "%d%%")
    m.auto_grenade_enable = gDef:Switch("Auto-grenade on enemy proximity", false)
    m.auto_grenade_enable:ToolTip("Standalone Concussive Grenade on a rushing "
        .. "enemy — an opt-in sidecar to the combo key.")
    -- Auto-grenade tuning — tucked in a gear so the Defense page stays clean.
    local gNade = m.auto_grenade_enable:Gear("Auto-grenade settings")
    m.auto_grenade_radius      = gNade:Slider("Trigger radius", 200, 800, 500, "%du")
    m.auto_grenade_smart_cast  = gNade:Switch("Smart-cast position (predicted)", true)
    m.auto_grenade_skip_slowed = gNade:Switch("Skip already-slowed targets", true)
    m.auto_grenade_low_hp_extra = gNade:Slider("Low-HP extra radius (0 = off)",
                                               0, 400, 0, "%du")

    --------------------------------------------------------- Diagnostics --
    -- All instrumentation is kept in full — read-only, so the code can be
    -- studied / researched. `Log verbosity` drives C:\Umbrella\debug.log.
    m.diag = gDiag:Slider("Log verbosity", 0, 3, 1)
    m.diag:ToolTip("0 = silent, 1 = decisions, 2 = + skips, 3 = full trace. "
        .. "Written to C:\\Umbrella\\debug.log.")

    -- Live status panel — labels rewritten via ForceLocalization from
    -- refresh_status_panel() at ~4 Hz. The text below is just placeholder.
    gDiag:Label("— Brain status (live) —")
    m.lbl_l1           = gDiag:Label("L1: idle")
    m.lbl_l2           = gDiag:Label("L2: idle")
    m.lbl_cands        = gDiag:Label("cands: 0 visible / 0 fog")
    m.lbl_top          = gDiag:Label("top: —")
    m.lbl_breakdown    = gDiag:Label("score: —")
    m.lbl_refusal      = gDiag:Label("last refusal: —")
    m.lbl_reservations = gDiag:Label("reserved: —")
    m.lbl_throttle     = gDiag:Label("L1 throttle: —")
    m.lbl_counters     = gDiag:Label("counts: l1=0 l2=0 mod=0 dedup=0")
    m.lbl_mana_hp      = gDiag:Label("hp/mp: ? / ?")
    m.lbl_ready        = gDiag:Label("ready: Q? E? D? R?")
    m.lbl_saves        = gDiag:Label("saves built: ?")
    m.lbl_smoke        = gDiag:Label("ambush risk: —")

    -- Raw-API debug panel — a research aid, off by default.
    m.debug_panel = gDiag:Switch("Show raw-API debug panel", false)
    m.debug_panel:ToolTip("Extra labels exposing raw API reads — for studying "
        .. "the framework. Leave off in normal play.")
    m.lbl_dbg_pos    = gDiag:Label("dbg.me_pos: —")
    m.lbl_dbg_target = gDiag:Label("dbg.target: —")
    m.lbl_dbg_facet  = gDiag:Label("dbg.shard/scepter/talents: —")
    m.lbl_dbg_gtime  = gDiag:Label("dbg.game_time: —")
    m.lbl_dbg_cf     = gDiag:Label("dbg.commit_floor (effective): —")

    state.menu = m
end

-- Build "Q✓ E✗ D✓ R✓" style status from current readiness.
local function ready_chip(name, label)
    return label .. (ability_ready(name) and "✓" or "✗")
end

refresh_status_panel = function()
    local m = state.menu
    if not m or not m.lbl_l1 then return end
    local me = state.self_npc
    if not me then
        m.lbl_l1:ForceLocalization("L1: <waiting for hero>")
        return
    end

    -- L1 / L2 strings
    local now_t = now()
    local l1_age = state.last_layer1_t and (now_t - state.last_layer1_t) or 999
    if l1_age < 99 then
        m.lbl_l1:ForceLocalization(string.format("L1: %s (%.1fs ago)",
            state.last_layer1_intent, l1_age))
    else
        m.lbl_l1:ForceLocalization("L1: idle")
    end

    local l2_age = state.last_save_t and (now_t - state.last_save_t) or 999
    if l2_age < 99 then
        m.lbl_l2:ForceLocalization(string.format("L2: %s (%.1fs ago)",
            state.last_save_intent, l2_age))
    else
        m.lbl_l2:ForceLocalization("L2: idle")
    end

    -- candidates + fog cache. Use %.0f everywhere because Lua 5.4's %d
    -- requires a strict integer; mana / score / counters that look like
    -- ints can be floats from the game API (e.g., NPC.GetMana returns
    -- `number` which is a Lua float). %.0f accepts any number, rounds
    -- to integer-looking output.
    local n_vis = #state.candidates
    local n_fog = 0
    for _ in pairs(state.fog_cache) do n_fog = n_fog + 1 end
    m.lbl_cands:ForceLocalization(string.format("cands: %.0f visible / %.0f fog", n_vis, n_fog))

    -- top candidate
    local top = state.candidates[1]
    if top then
        m.lbl_top:ForceLocalization(string.format("top: %s score=%.0f dist=%.0f",
            uname(top.target), top.score, dist_to(top.target)))
    else
        local fog_top = top_fog_candidate()
        if fog_top then
            m.lbl_top:ForceLocalization(string.format("top: (fog) %s score=%.0f",
                uname(fog_top.target), fog_top.score))
        else
            m.lbl_top:ForceLocalization("top: —")
        end
    end
    -- v6.14 B2: score breakdown for top candidate.
    if m.lbl_breakdown then
        m.lbl_breakdown:ForceLocalization("score: " .. (state.last_score_breakdown or "—"))
    end
    -- v6.14 B1: last refusal + reason.
    if m.lbl_refusal then
        if state.last_refusal then
            local age = now_t - state.last_refusal.t
            if age < 10 then
                m.lbl_refusal:ForceLocalization(string.format(
                    "last refusal: %s on %s — %s (%.1fs ago)",
                    state.last_refusal.combo, state.last_refusal.target,
                    state.last_refusal.reason, age))
            else
                m.lbl_refusal:ForceLocalization("last refusal: —")
            end
        else
            m.lbl_refusal:ForceLocalization("last refusal: —")
        end
    end
    -- v6.14 B3: active reservations / displacements line.
    if m.lbl_reservations then
        local parts = {}
        for ab_key, r in pairs(state.reservations) do
            local remaining = r.expires_at - now_t
            if remaining > 0 then
                local short = (ab_key == A.Q and "Q") or (ab_key == A.W and "W")
                          or (ab_key == A.E and "E") or (ab_key == A.D and "D")
                          or (ab_key == A.R and "R") or tostring(ab_key)
                parts[#parts + 1] = string.format("%s(%.1fs:%s)", short, remaining, r.by)
            end
        end
        for idx, ends_at in pairs(state.displacements) do
            local remaining = ends_at - now_t
            if remaining > 0 then
                parts[#parts + 1] = (idx == 0 and "self-disp" or ("e" .. idx .. "-disp"))
                    .. string.format("(%.1fs)", remaining)
            end
        end
        m.lbl_reservations:ForceLocalization("reserved: " ..
            ((#parts > 0) and table.concat(parts, " ") or "—"))
    end
    -- v6.14 B4: commit-window countdown line.
    if m.lbl_throttle then
        local l1_age2 = state.last_layer1_t and (now_t - state.last_layer1_t) or 999
        if l1_age2 < LAYER1_COMMIT_WINDOW then
            m.lbl_throttle:ForceLocalization(string.format("L1 throttle: %.1fs remaining",
                LAYER1_COMMIT_WINDOW - l1_age2))
        else
            m.lbl_throttle:ForceLocalization("L1 throttle: ready")
        end
    end
    -- v6.14 C3: ambush-risk chip.
    if m.lbl_smoke then
        m.lbl_smoke:ForceLocalization("ambush risk: " .. (state.smoke_state or "ok"))
    end

    -- v6.15 B4: raw-API debug panel (gated on toggle).
    if m.debug_panel and m.debug_panel:Get() then
        -- v6.15.201 (audit D3): nil-guard me_pos / tp. Debug panel renders
        -- every HUD tick even during respawn; me_pos and a stale-candidate
        -- target's pos can both be nil. Crash → entire HUD callback dies.
        -- v6.15.243: both reads route through NPCLib.origin (typed safe-read,
        -- v6.15.238 C1). The candidate target can be a stale handle that is
        -- still truthy but no longer an Entity, which crashed raw
        -- Entity.GetAbsOrigin every respawn-window HUD tick (the only
        -- v6.15.242 crash class to survive C1, missed because the HUD path
        -- was off the original combat-path audit).
        local me_pos = NPCLib.origin(me)
        if me_pos then
            m.lbl_dbg_pos:ForceLocalization(string.format("dbg.me_pos: (%.0f, %.0f)",
                me_pos.x, me_pos.y))
        else
            m.lbl_dbg_pos:ForceLocalization("dbg.me_pos: —")
        end
        local t = state.candidates[1] and state.candidates[1].target
        local tp = NPCLib.origin(t)
        if t and tp then
            m.lbl_dbg_target:ForceLocalization(string.format(
                "dbg.target: %s pos=(%.0f,%.0f) mana=%.0f hp=%.0f/%.0f",
                uname(t), tp.x, tp.y, NPC.GetMana(t) or 0,
                Entity.GetHealth(t) or 0, Entity.GetMaxHealth(t) or 0))
        else
            m.lbl_dbg_target:ForceLocalization("dbg.target: —")
        end
        m.lbl_dbg_facet:ForceLocalization(string.format(
            "dbg.shard=%s scepter=%s tal_headshot=+%.0f tal_shrap=x%.2f",
            NPCLib.has_shard(state.self_npc) and "y" or "n", NPCLib.has_scepter(state.self_npc) and "y" or "n",
            talent_headshot_bonus(), talent_shrap_multiplier()))
        local gt = (GameRules and GameRules.GetGameTime and GameRules.GetGameTime()) or 0
        m.lbl_dbg_gtime:ForceLocalization(string.format(
            "dbg.game_time: %.0fs (offset=%d)", gt, game_time_offset()))
        m.lbl_dbg_cf:ForceLocalization(string.format(
            "dbg.commit_floor (effective): %d", commit_floor()))
    end

    -- counters: prove code paths fired
    m.lbl_counters:ForceLocalization(string.format(
        "counts: l1=%.0f l2=%.0f mod=%.0f dedup=%.0f",
        state.l1_counter, state.l2_counter,
        state.modcreate_counter, state.skip_counter))

    -- hp / mp
    local hp     = Entity.GetHealth(me)
    local hp_max = Entity.GetMaxHealth(me)
    local mp     = NPC.GetMana(me)
    local combo_cost = full_combo_cost()
    m.lbl_mana_hp:ForceLocalization(string.format(
        "hp/mp: %.0f/%.0f  mp/combo: %.0f/%.0f  %s",
        hp, hp_max, mp, combo_cost,
        mp >= combo_cost and "(full combo OK)" or "(under-mana)"))

    -- ability readiness
    local shrap_n = shrap_charges()
    m.lbl_ready:ForceLocalization(string.format(
        "ready: Q[%.0f]%s %s %s %s",
        shrap_n,
        shrap_n > 0 and "✓" or "✗",
        ready_chip(A.E, "E"),
        ready_chip(A.D, "D"),
        ready_chip(A.R, "R")))

    -- defensive items built
    local built = {}
    for _, name in ipairs({"item_cyclone","item_lotus_orb","item_glimmer_cape",
                           "item_hurricane_pike","item_force_staff",
                           "item_black_king_bar"}) do
        if NPC.HasItem(me, name, true) then
            local short = name:gsub("^item_", "")
            built[#built + 1] = short:sub(1, 4) .. (NPCLib.item_ready(state.self_npc,name) and "✓" or "·")
        end
    end
    m.lbl_saves:ForceLocalization("saves built: " .. (next(built) and table.concat(built, " ") or "—"))
end

----------------------------------------------------------------------------
-- init + wiring
----------------------------------------------------------------------------

Order.Init()
Damage.Init()
Anim.Init()

setup_menu()
register_anim_maps()

-- v6.15 E1+E2: persist brain state across hot-reloads. Writes a dedicated
-- file `db.Sniper.brain_state.json` next to the framework's `db.json`
-- (we DO NOT mutate the shared db.json — risk of corruption + race with
-- framework). E2 (native Sniper v2 combo-key alignment via gui.json read)
-- is deferred — direct gui.json mutation is risky and we already provide
-- a brain-side combo_key Bind that the user can match manually.
local _STATE_PATH
do
    -- v6.15.2 low: normalize the separator. Engine.GetCheatDirectory returns
    -- backslash on Windows; use the OS-native one consistently.
    local dir = (Engine and Engine.GetCheatDirectory and Engine.GetCheatDirectory()) or ""
    local sep = (dir:find("\\")) and "\\" or "/"
    _STATE_PATH = dir .. sep .. "db.Sniper.brain_state.json"
end

local function _load_persisted_state()
    local ok, JSON = pcall(require, "assets.JSON")
    if not ok or not JSON then return end
    local f = io.open(_STATE_PATH, "r")
    if not f then return end
    local raw = f:read("*a"); f:close()
    if not raw or #raw == 0 then return end
    local db_ok, s = pcall(JSON.decode, JSON, raw)
    if not db_ok or type(s) ~= "table" then return end
    state.l1_counter        = s.l1_counter or 0
    state.l2_counter        = s.l2_counter or 0
    state.abort_counter     = s.abort_counter or 0
    state.panic_counter     = s.panic_counter or 0
    state.force_counter     = s.force_counter or 0
    state.modcreate_counter = s.modcreate_counter or 0
    tlog(1, "brain_state_restored", { source = _STATE_PATH })
end
pcall(_load_persisted_state)

-- v6.15.1 E2: read native Sniper combo key from gui.json so brain log can
-- surface it to the user. Pure READ — we don't mutate gui.json (framework
-- owns that file). Path observed in 7.41C gui.json:
--   "Heroes/Hero List/Sniper/Main Settings/Hero Settings/Combo Key": [code, mod]
-- The value is a 2-tuple [button_code, modifier_code]. If brain's combo_key
-- doesn't match, log a mismatch warning so user can align manually.
local function _check_native_combo_key()
    local ok, JSON = pcall(require, "assets.JSON")
    if not ok or not JSON then return end
    local dir = (Engine and Engine.GetCheatDirectory and Engine.GetCheatDirectory()) or ""
    local f = io.open(dir .. "/gui.json", "r")
    if not f then return end
    local raw = f:read("*a"); f:close()
    local g_ok, g = pcall(JSON.decode, JSON, raw)
    if not g_ok or type(g) ~= "table" then return end
    local native = g["Heroes/Hero List/Sniper/Main Settings/Hero Settings/Combo Key"]
    if type(native) == "table" and native[1] then
        -- v6.15.2 low: also surface the brain's current bind so the user
        -- can see the mismatch (if any) in one log line.
        local brain_code
        if state.menu and state.menu.combo_key and state.menu.combo_key.Get then
            local ok, val = pcall(state.menu.combo_key.Get, state.menu.combo_key)
            if ok then brain_code = tostring(val) end
        end
        tlog(1, "native_combo_key_observed", {
            native_code = tostring(native[1]),
            native_modifier = tostring(native[2] or 0),
            brain_code = brain_code or "?",
            advice = "align brain combo_key bind to match for sidecar-clean behavior",
        })
    elseif type(native) ~= "table" then
        tlog(1, "native_combo_key_path_missing", {
            path = "Heroes/Hero List/Sniper/Main Settings/Hero Settings/Combo Key",
        })
    end
end
pcall(_check_native_combo_key)

local _last_persist_t = 0
_persist_state = function()
    if (now() - _last_persist_t) < 30 then return end
    _last_persist_t = now()
    local ok, JSON = pcall(require, "assets.JSON")
    if not ok or not JSON then return end
    local payload = {
        l1_counter        = state.l1_counter,
        l2_counter        = state.l2_counter,
        abort_counter     = state.abort_counter,
        panic_counter     = state.panic_counter,
        force_counter     = state.force_counter,
        modcreate_counter = state.modcreate_counter,
        saved_at          = now(),
    }
    local enc_ok, encoded = pcall(JSON.encode, JSON, payload)
    if not enc_ok then return end
    -- v6.15.2 low: atomic write — write tmp + rename. Avoids partial-JSON
    -- if the process is killed mid-write.
    local tmp = _STATE_PATH .. ".tmp"
    local w = io.open(tmp, "w")
    if not w then return end
    w:write(encoded); w:close()
    -- os.rename overwrites existing file on POSIX; on Windows it errors if
    -- the target exists, so remove first.
    pcall(os.remove, _STATE_PATH)
    os.rename(tmp, _STATE_PATH)
end

-- v6.15 A4: register Sniper's brain API for cross-hero coordination.
Signal.Register("Sniper", {
    -- expose intent for now; future heroes can wire into these.
    last_r_target    = function() return state.last_r_target end,
    last_save_intent = function() return state.last_save_intent end,
    is_committing    = function() return state.last_r_target ~= nil end,
})

Order.Wire(callbacks)
Damage.Wire(callbacks)
-- v6.15.305: gestures too (ledger L-044). Some casts reach the client only
-- as a gesture, Slark's Pounce among them in 7.42a. The lib drops a gesture
-- whose caster and ability went out in the last 0.3 s, so a cast that comes
-- both ways still fires once.
Anim.Wire(callbacks, { gestures = true })

-- v6.15.274: hero-gate the entire callbacks table after the lib .Wire calls
-- have built the chain. UCZone loads every script in scripts/ for every
-- match regardless of which hero the player picks (no framework auto-gate).
-- Without this, Sniper attached to a Drow match and fired pike twice on PA
-- (debug.log lines 311-323 and 886-945). Outermost wrap covers Sniper's 6
-- callbacks plus 5 lib-chained handlers (Order, Damage, Anim) and any future
-- .Wire additions. Per-frame dedup in lib handlers keeps multi-hero installs
-- cheap: only the active hero chain fires lib work each frame; gated chains
-- are no-ops.
state.is_our_hero = function()
    local h = Heroes.GetLocal()
    if not h or not Entity.IsEntity(h) or not Entity.IsNPC(h) then return false end
    return NPC.GetUnitName(h) == "npc_dota_hero_" .. HERO_KEY
end
for cb_name, cb_fn in pairs(callbacks) do
    callbacks[cb_name] = function(...)
        if not state.is_our_hero() then return end
        return cb_fn(...)
    end
end

LOG:info("Sniper brain v6.15.305 loaded — SLARK'S POUNCE IS READ FROM ITS GESTURE. v6.15.305: In 7.42a Slark's Pounce reaches the client only as a gesture, never as the cast animation the brain mapped, so in the owner's test run no Pounce drew a save. The brain now listens for gestures, as Bex does, and reads the Pounce by its sequence name, pounce_anim, when Slark faces Sniper within 820, the leap's reach. The save is the gap-close chain's, with no Take Aim. The leash that lands on Sniper still has no row. Log: anim_gap_close_on_me for slark_pounce, then the save.")

return callbacks
