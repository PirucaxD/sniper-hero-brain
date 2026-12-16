---@meta
---lib/anim_maps.lua - enemy cast animations for lib/anim, hero-agnostic.
---
---For 118 heroes: which cast activity is which ability, and its role
---(gap_close, hard_disable, channel_start, ult_burst), plus particle backups
---for casts that are hard to read from the animation alone. lib/anim turns
---them into role events a brain subscribes to.
---
---The data was generated for Lina.lua by tools/gen_anim_maps.py and
---hand-corrected there; Bex.lua carried a copy that was identical, comments
---included (110 of 110, checked 11 Dec 2026). Moved here for Bex.lua v0.2.3 on
---the author's go-ahead. Lina.lua and Sniper.lua still register their own
---copies; switching them is a separate change that needs a demo check. The
---comments inside still speak of Lina: the data is the same for any hero.
---
---Usage:
---  local Anim     = require("lib.anim")
---  local AnimMaps = require("lib.anim_maps")
---  AnimMaps.RegisterAll(Anim)               -- maps and particle backups
---  Anim.Subscribe("gap_close", on_threat)   -- then each role you answer
---AnimMaps.RegisterMaps / AnimMaps.RegisterParticles register one half only.
---AnimMaps.AB[n] is cast activity n (ACT_DOTA_CAST_ABILITY_n). AnimMaps.ACT holds
---the other activities a row uses (ACT.OVERRIDE_ABILITY_1, ACT.CHANNEL_ABILITY_3).
---AnimMaps.RegisterAll(Anim, { kv_activities = true }) moves 10 older rows to the
---activity the game files name (ledger L-031, KV_ACTIVITY_FIXES below the ACT table).
---
---Bex v0.3.3 (ledger L-018, FEATURE_RESEARCH.md T5): rows for 8 of the 18 heroes
---that had none: Underlord, Axe, Bex & Bogg, Legion Commander, Queen of Pain,
---Razor, Wraith King and Techies. Their keys are each spell's
---AbilityCastAnimation in the 7.42a game files (Bex and bogg/game_data), not
---tools/gen_anim_maps.py's ordinal slot, which puts Bex's Shriek on Engorge's
---activity and gives no row to Engorge or to Axe's Call. Ranges are cast range
---plus area, rounded [GUESS where marked]. No row, and why:
---  Invoker and Io: every spell plays ACT_INVALID (no cast animation); their
---    threats are seen by their modifiers.
---  Sniper: Assassinate's mark lands on its target at cast start, so the
---    modifier path is exact; an animation row would fire for every hero in range.
---  Largo: Frogstomp stuns 0.1 s per stomp; Catchy Lick is filed informational.
---  Viper: Nose Dive (ACT_DOTA_VIPER_DIVE) is a damage dive and Viper Strike a
---    slow and a break: neither is worth a save before it lands.
---  Undying: his spells play ACT_DOTA_UNDYING_*, and none is a disable.
---  Dazzle, Templar Assassin, Ursa, Weaver: no spell that disables or bursts
---    a hero from a cast animation (self buffs, slows, ally spells, traps).

local AnimMaps = {}

local GA = Enum.GameActivity
local AB = {
    GA and GA.ACT_DOTA_CAST_ABILITY_1 or 1500,
    GA and GA.ACT_DOTA_CAST_ABILITY_2 or 1501,
    GA and GA.ACT_DOTA_CAST_ABILITY_3 or 1502,
    GA and GA.ACT_DOTA_CAST_ABILITY_4 or 1503,
    GA and GA.ACT_DOTA_CAST_ABILITY_5 or 1504,
    GA and GA.ACT_DOTA_CAST_ABILITY_6 or 1505,
}
AnimMaps.AB = AB
-- Bex v0.3.3 (L-018): activities that are not ACT_DOTA_CAST_ABILITY_n. The numbers
-- after `or` are UCZone's enum values (API docs of 6 Nov 2026), used only where
-- Enum.GameActivity is missing.
local ACT = {
    OVERRIDE_ABILITY_1 = GA and GA.ACT_DOTA_OVERRIDE_ABILITY_1 or 1516,
    CHANNEL_ABILITY_3  = GA and GA.ACT_DOTA_CHANNEL_ABILITY_3 or 1522,
    -- L-031: the activities KV_ACTIVITY_FIXES moves rows to.
    OVERRIDE_ABILITY_2   = GA and GA.ACT_DOTA_OVERRIDE_ABILITY_2 or 1517,
    CHANNEL_ABILITY_4    = GA and GA.ACT_DOTA_CHANNEL_ABILITY_4 or 1523,
    WHIRLING_AXES_RANGED = GA and GA.ACT_DOTA_WHIRLING_AXES_RANGED or 1669,
    COLD_FEET            = GA and GA.ACT_DOTA_COLD_FEET or 1671,
    STATIC_STORM         = GA and GA.ACT_DOTA_STATIC_STORM or 1680,
    GS_SOUL_CHAIN        = GA and GA.ACT_DOTA_GS_SOUL_CHAIN or 1729,
    GS_INK_CREATURE      = GA and GA.ACT_DOTA_GS_INK_CREATURE or 1730,
}
AnimMaps.ACT = ACT

-- L-031 (13 Dec 2026, Bex project; found for L-018): 10 older rows sit on a cast
-- slot while the 7.42a game files (AbilityCastAnimation) name another activity,
-- so OnUnitAnimation never matches them, and on three heroes another spell plays
-- the slot the row sits on and fires it: Kez's Raven's Veil fires the Raptor Dance
-- row, Tinker's Keen Teleport and Deploy Turrets the Rearm row, Troll's melee
-- axes the ranged axes' row. A brain chooses the game files' activities with
-- RegisterAll(Anim, { kv_activities = true }); without it every row stays where
-- it was. A fix puts the row on its activity and keeps the old key, unless
-- drop_old: then the old key is set to false, lib/anim's "not interesting" mark,
-- which also undoes an earlier registration of that key. The four rows whose
-- spell plays ACT_INVALID in the game files (Unstable Concoction's throw, Echo
-- Stomp, Call Down, Wukong's Command) are not moved: they have cast points, so the
-- game files may not tell the whole story [VERIFY in game].
-- [GUESS] Grimstroke's Dark Portrait (Scepter) plays ACT_DOTA_GS_INK_CREATURE
-- too, so the moved Phantom's Embrace row also fires on it.
AnimMaps.KV_ACTIVITY_FIXES = {
    npc_dota_hero_ancient_apparition = { { ability = "ancient_apparition_cold_feet", to = ACT.COLD_FEET } },
    npc_dota_hero_chaos_knight       = { { ability = "chaos_knight_reality_rift", to = ACT.OVERRIDE_ABILITY_2 } },
    npc_dota_hero_disruptor          = { { ability = "disruptor_static_storm", to = ACT.STATIC_STORM } },
    npc_dota_hero_drow_ranger        = { { ability = "drow_ranger_multishot", to = ACT.CHANNEL_ABILITY_3 } },
    npc_dota_hero_grimstroke         = { { ability = "grimstroke_ink_creature", to = ACT.GS_INK_CREATURE },
                                         { ability = "grimstroke_soul_chain", to = ACT.GS_SOUL_CHAIN } },
    npc_dota_hero_kez                = { { ability = "kez_raptor_dance", to = ACT.CHANNEL_ABILITY_4, drop_old = true } },  -- Raven's Veil plays cast slot 4
    npc_dota_hero_nevermore          = { { ability = "nevermore_requiem", to = AB[6] } },
    npc_dota_hero_tinker             = { { ability = "tinker_rearm", to = ACT.CHANNEL_ABILITY_4, drop_old = true } },  -- Deploy Turrets and Keen Teleport play cast slot 4
    npc_dota_hero_troll_warlord      = { { ability = "troll_warlord_whirling_axes_ranged", to = ACT.WHIRLING_AXES_RANGED, drop_old = true } },  -- the melee axes play cast slot 3
}

---L-031: a copy of one hero's map with the fixes applied (pure). Rows are found by
---their ability name, so this also works on a brain's own copy of the maps. A fix
---never overwrites another row already on its new activity.
---@param map table    { [activity] = entry }
---@param fixes table|nil  a KV_ACTIVITY_FIXES value
---@return table
function AnimMaps.ApplyKvFixes(map, fixes)
    local out = {}
    for k, v in pairs(map) do out[k] = v end
    for _, fx in ipairs(fixes or {}) do
        for k, v in pairs(map) do
            if type(v) == "table" and v.ability == fx.ability and k ~= fx.to and fx.to ~= nil then
                if out[fx.to] == nil then out[fx.to] = v end
                if fx.drop_old then out[k] = false end
            end
        end
    end
    return out
end

local function kv_proxy(Anim)
    return setmetatable({
        RegisterMap = function(unit_name, map)
            local fixes = AnimMaps.KV_ACTIVITY_FIXES[unit_name]
            if fixes and type(map) == "table" then map = AnimMaps.ApplyKvFixes(map, fixes) end
            return Anim.RegisterMap(unit_name, map)
        end,
    }, { __index = Anim })
end

---Registers the 118 hero maps with lib/anim (110 until Bex v0.3.3, L-018).
---@param Anim table  require("lib.anim")
---@param opts table|nil  L-031: { kv_activities = true } applies KV_ACTIVITY_FIXES
function AnimMaps.RegisterMaps(Anim, opts)
    if opts and opts.kv_activities then Anim = kv_proxy(Anim) end
    -- v0.5.36: Aphotic Shield cast on ally explodes for AoE damage; anim catches
    -- the cast, Lina repositions if Abaddon's ally is near.
    Anim.RegisterMap("npc_dota_hero_abaddon", {
        [AB[2]] = { ability = "abaddon_aphotic_shield", role = "hard_disable" },
    })
    -- abyssal_underlord (Bex v0.3.3, L-018): Pit of Malice, a 400 root zone placed up to
    -- 675 away after a 0.25 s cast point.
    Anim.RegisterMap("npc_dota_hero_abyssal_underlord", {
        [AB[2]] = { ability = "abyssal_underlord_pit_of_malice", role = "hard_disable", range = 1100 },
    })
    -- alchemist (v6.15.268 zero-coverage fill)
    -- Unstable Concoction Throw is UNIT_TARGET AOE -- Alchemist throws the
    -- charged concoction at the target. Cast point 0.2. instant_target
    -- since Alchemist selects target by reference.
    Anim.RegisterMap("npc_dota_hero_alchemist", {
        [AB[3]] = { ability = "alchemist_unstable_concoction_throw", role = "hard_disable", instant_target = true },
    })
    -- ancient_apparition (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_ancient_apparition", {
        [AB[1]] = { ability = "ancient_apparition_cold_feet", role = "hard_disable", instant_target = true },  -- unit-target, IGNORE_BACKSWING
        [AB[4]] = { ability = "ancient_apparition_ice_blast", role = "ult_burst" },  -- POINT-AOE delayed execute
    })
    -- antimage (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_antimage", {
        [AB[4]] = { ability = "antimage_mana_void", role = "ult_burst", instant_target = true },  -- unit-target AOE burst
    })
    -- arc_warden (v6.15.269 zero-coverage fill)
    -- Flux is UNIT_TARGET damage-when-isolated debuff. 0.3 cast; Arc
    -- doesn't aim (selects by reference). instant_target bypasses gate.
    Anim.RegisterMap("npc_dota_hero_arc_warden", {
        [AB[1]] = { ability = "arc_warden_flux", role = "hard_disable", instant_target = true },
    })
    -- axe (Bex v0.3.3, L-018): Berserker's Call taunts everyone within 315 of him after a
    -- 0.3 s cast point and pierces BKB, so only a dodge in the cast point helps (Eul's,
    -- Wind Waker, a push or a Blink out). Its KV activity is an override, not a cast slot
    -- [VERIFY in game]. Culling Blade: 175 range, 0.3 s.
    Anim.RegisterMap("npc_dota_hero_axe", {
        [ACT.OVERRIDE_ABILITY_1] = { ability = "axe_berserkers_call", role = "hard_disable", instant_target = true, range = 350 },  -- 315 + a step [GUESS]
        [AB[4]] = { ability = "axe_culling_blade", role = "ult_burst", range = 300 },  -- 175 + a step [GUESS]
    })
    -- bane
    Anim.RegisterMap("npc_dota_hero_bane", {
        [AB[3]] = { ability = "bane_nightmare", role = "hard_disable" },
        [AB[4]] = { ability = "bane_fiends_grip", role = "channel_start", instant_target = true },
    })
    -- batrider
    Anim.RegisterMap("npc_dota_hero_batrider", {
        [AB[4]] = { ability = "batrider_flaming_lasso", role = "hard_disable" },
    })
    -- beastmaster
    Anim.RegisterMap("npc_dota_hero_beastmaster", {
        [AB[4]] = { ability = "beastmaster_primal_roar", role = "hard_disable" },
    })
    -- bex (Bex v0.3.3, L-017/L-018): Cosmic Horrors lands 0.75 s after its 0.3 s cast point
    -- (900 + 275 area: the default range 1200 covers it). The Shriek's cast point plays
    -- its channel activity (KV) [VERIFY in game]; 1,100 range, the cone ends 300 wide.
    -- Engorge, Mass form only: no aim, 350 around her after 0.3 s while she rolls at up
    -- to 550. Grasp (cast on an ally, no cast point), the Mass itself and the Tendril have
    -- no row: none of them hits a hero when it is cast.
    Anim.RegisterMap("npc_dota_hero_bex", {
        [AB[1]] = { ability = "bex_cosmic_horrors", role = "hard_disable" },
        [ACT.CHANNEL_ABILITY_3] = { ability = "bex_shriek", role = "channel_start", range = 1250 },  -- 1100 + half the cone's end [GUESS]
        [AB[3]] = { ability = "bex_engorge", role = "hard_disable", instant_target = true, range = 500 },  -- 350 + her roll in 0.3 s [GUESS]
    })
    -- bloodseeker
    Anim.RegisterMap("npc_dota_hero_bloodseeker", {
        [AB[6]] = { ability = "bloodseeker_rupture", role = "ult_burst", instant_target = true },  -- v0.5.118: KV AbilityCastAnimation=ACT_DOTA_CAST_ABILITY_6 (NOT slot-4 -- the generator's slot-derivation was wrong, so the anim never matched and v0.5.117 silently degraded to reactive). AB[6] + instant_target -> on_hard_disable fires Lotus at cast-START (Lotus reflects Rupture upon cast only, the 0.4s window)
    })
    -- bounty_hunter (v6.15.269 zero-coverage fill)
    -- Shuriken Toss is UNIT_TARGET 0.3 cast (bounces between visible
    -- targets). instant_target since BH doesn't aim.
    Anim.RegisterMap("npc_dota_hero_bounty_hunter", {
        [AB[1]] = { ability = "bounty_hunter_shuriken_toss", role = "hard_disable", instant_target = true },
    })
    -- brewmaster (v6.15.269 zero-coverage fill)
    -- Cinder Brew is POINT-AOE 0.2 cast slow+dot. Anim catches placement.
    Anim.RegisterMap("npc_dota_hero_brewmaster", {
        [AB[2]] = { ability = "brewmaster_cinder_brew", role = "hard_disable" },
    })
    -- broodmother (v6.15.268 zero-coverage fill)
    -- v0.5.36: Sticky Snare is POINT VECTOR_TARGETING CHANNELLED -- Brood places a
    -- web-snare that roots Lina if she walks through. anim catches the
    -- cast.
    Anim.RegisterMap("npc_dota_hero_broodmother", {
        [AB[4]] = { ability = "broodmother_sticky_snare", role = "hard_disable" },
    })
    -- bristleback (v6.15.266 zero-coverage fill)
    -- Hairball is a hidden POINT-AOE that fires a line of viscous goo (same
    -- mechanic as Viscous Nasal Goo Q, but auto-cast multi-target).
    Anim.RegisterMap("npc_dota_hero_bristleback", {
        [AB[4]] = { ability = "bristleback_hairball", role = "hard_disable" },
    })
    -- centaur (v6.15.270 zero-coverage final mop-up)
    -- v0.5.36: Double Edge is UNIT_TARGET AOE instant burst; no target-side modifier.
    -- Anim catches the cast. instant_target since Centaur selects target.
    Anim.RegisterMap("npc_dota_hero_centaur", {
        [AB[2]] = { ability = "centaur_double_edge", role = "hard_disable", instant_target = true },
    })
    -- chaos_knight
    Anim.RegisterMap("npc_dota_hero_chaos_knight", {
        [AB[1]] = { ability = "chaos_knight_chaos_bolt", role = "hard_disable" },
        [AB[2]] = { ability = "chaos_knight_reality_rift", role = "gap_close" },
    })
    -- chen (v6.15.270 zero-coverage final mop-up)
    -- Penitence is UNIT_TARGET slow + damage amp. 0.3 cast; Chen aims.
    Anim.RegisterMap("npc_dota_hero_chen", {
        [AB[1]] = { ability = "chen_penitence", role = "hard_disable" },
    })
    -- clinkz
    Anim.RegisterMap("npc_dota_hero_clinkz", {
        [AB[1]] = { ability = "clinkz_burning_barrage", role = "channel_start" },  -- (draft)
    })
    -- crystal_maiden
    Anim.RegisterMap("npc_dota_hero_crystal_maiden", {
        [AB[4]] = { ability = "crystal_maiden_freezing_field", role = "channel_start", instant_target = true },  -- v0.5.132.1: instant_target bypasses on_channel_start's target_self facing gate (a self-PBAoE channel never "aims" at Lina; the v0.5.132 demo showed CM FF logged modseen only and never dispatched). Belt-and-suspenders alongside the modifier-create path (handle_caster_channel_interrupt).
    })
    -- dark_seer (v6.15.268 zero-coverage fill)
    -- Vacuum is POINT-AOE pull. Anim catches the cast; chain dispatches
    -- BKB (blocks pull) or dispel-priority.
    Anim.RegisterMap("npc_dota_hero_dark_seer", {
        [AB[1]] = { ability = "dark_seer_vacuum", role = "hard_disable" },
    })
    -- dark_willow
    Anim.RegisterMap("npc_dota_hero_dark_willow", {
        [AB[1]] = { ability = "dark_willow_bramble_maze", role = "hard_disable" },
        [AB[3]] = { ability = "dark_willow_cursed_crown", role = "hard_disable" },
        [AB[5]] = { ability = "dark_willow_terrorize", role = "hard_disable" },
    })
    -- dawnbreaker
    Anim.RegisterMap("npc_dota_hero_dawnbreaker", {
        [AB[2]] = { ability = "dawnbreaker_celestial_hammer", role = "gap_close" },
        [AB[4]] = { ability = "dawnbreaker_solar_guardian", role = "channel_start" },  -- (draft)
    })
    -- death_prophet (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_death_prophet", {
        [AB[2]] = { ability = "death_prophet_silence", role = "hard_disable" },  -- AOE silence
    })
    -- disruptor
    Anim.RegisterMap("npc_dota_hero_disruptor", {
        [AB[4]] = { ability = "disruptor_static_storm", role = "hard_disable" },
    })
    -- doom_bringer (v6.15.265 zero-coverage fill)
    -- Infernal Blade is autocast UNIT_TARGET on Doom's attack target -- no
    -- aim, instant trigger; instant_target bypasses the facing gate.
    Anim.RegisterMap("npc_dota_hero_doom_bringer", {
        [AB[3]] = { ability = "doom_bringer_infernal_blade", role = "hard_disable", instant_target = true },
    })
    -- dragon_knight (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_dragon_knight", {
        [AB[2]] = { ability = "dragon_knight_dragon_tail", role = "hard_disable" },  -- single-target stun
    })
    -- drow_ranger
    Anim.RegisterMap("npc_dota_hero_drow_ranger", {
        [AB[3]] = { ability = "drow_ranger_multishot", role = "channel_start" },  -- (draft)
    })
    -- earth_spirit
    Anim.RegisterMap("npc_dota_hero_earth_spirit", {
        [AB[2]] = { ability = "earth_spirit_rolling_boulder", role = "hard_disable" },
    })
    -- earthshaker
    Anim.RegisterMap("npc_dota_hero_earthshaker", {
        [AB[4]] = { ability = "earthshaker_echo_slam", role = "hard_disable" },
    })
    -- elder_titan
    Anim.RegisterMap("npc_dota_hero_elder_titan", {
        [AB[1]] = { ability = "elder_titan_echo_stomp", role = "channel_start" },  -- (draft)
    })
    -- ember_spirit (v6.15.268 zero-coverage fill)
    -- Sleight of Fist is POINT-AOE 0-cast-point ROOT_DISABLES (Ember
    -- becomes untargetable while flickering through enemies). Anim
    -- catches the cast; chain dispatches BKB / displacement.
    Anim.RegisterMap("npc_dota_hero_ember_spirit", {
        [AB[2]] = { ability = "ember_spirit_sleight_of_fist", role = "hard_disable" },
    })
    -- enchantress (v6.15.270 zero-coverage final mop-up)
    -- Impetus is autocast attack-replacement (UNIT_TARGET AUTOCAST
    -- ATTACK) - more damage the further Sniper is from Enchantress.
    -- No specific modifier; anim catches the autocast trigger.
    Anim.RegisterMap("npc_dota_hero_enchantress", {
        [AB[4]] = { ability = "enchantress_impetus", role = "hard_disable", instant_target = true },
    })
    -- enigma
    Anim.RegisterMap("npc_dota_hero_enigma", {
        [AB[1]] = { ability = "enigma_malefice", role = "hard_disable" },
        [AB[4]] = { ability = "enigma_black_hole", role = "hard_disable" },
    })
    -- faceless_void
    Anim.RegisterMap("npc_dota_hero_faceless_void", {
        [AB[4]] = { ability = "faceless_void_chronosphere", role = "hard_disable" },
    })
    -- furion (Nature's Prophet) (v6.15.265 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_furion", {
        [AB[1]] = { ability = "furion_sprout", role = "hard_disable", instant_target = true },  -- UNIT_TARGET, 0.35 cast
    })
    -- grimstroke
    Anim.RegisterMap("npc_dota_hero_grimstroke", {
        [AB[2]] = { ability = "grimstroke_ink_creature", role = "hard_disable" },
        [AB[4]] = { ability = "grimstroke_soul_chain", role = "channel_start", instant_target = true },
    })
    -- gyrocopter (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_gyrocopter", {
        [AB[2]] = { ability = "gyrocopter_homing_missile", role = "hard_disable", instant_target = true },  -- 0 cast, IGNORE_BACKSWING
        [AB[4]] = { ability = "gyrocopter_call_down", role = "hard_disable" },  -- POINT-AOE, 0.3 cast
    })
    -- hoodwink
    Anim.RegisterMap("npc_dota_hero_hoodwink", {
        [AB[2]] = { ability = "hoodwink_bushwhack", role = "hard_disable" },
    })
    -- huskar
    Anim.RegisterMap("npc_dota_hero_huskar", {
        [AB[4]] = { ability = "huskar_life_break", role = "gap_close" },
    })
    -- jakiro
    Anim.RegisterMap("npc_dota_hero_jakiro", {
        [AB[2]] = { ability = "jakiro_ice_path", role = "hard_disable" },
    })
    -- juggernaut (v6.15.266 zero-coverage fill)
    -- Omni Slash is UNIT_TARGET 4s channel, locks target + invuln + massive
    -- damage. No-aim (caster selects target by reference) -> instant_target.
    -- Ledger L-005: the Swift Slash row is gone. It was a duplicate [AB[4]]
    -- key that Lua already dropped (this row always won), and patch 7.42
    -- removed Swift Slash from Juggernaut's ability list.
    Anim.RegisterMap("npc_dota_hero_juggernaut", {
        [AB[4]] = { ability = "juggernaut_omni_slash", role = "channel_start", instant_target = true },
    })
    -- keeper_of_the_light
    Anim.RegisterMap("npc_dota_hero_keeper_of_the_light", {
        [AB[1]] = { ability = "keeper_of_the_light_illuminate", role = "channel_start" },  -- (draft)
    })
    -- kunkka (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_kunkka", {
        [AB[1]] = { ability = "kunkka_torrent", role = "hard_disable" },  -- POINT-AOE, 0.4 cast, 1.5s warning
        [AB[3]] = { ability = "kunkka_x_marks_the_spot", role = "hard_disable", instant_target = true },  -- unit-target, IGNORE_BACKSWING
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
        [AB[2]] = { ability = "kez_grappling_claw", role = "gap_close", instant_target = true },
        [AB[4]] = { ability = "kez_raptor_dance", role = "hard_disable" },
    })
    -- legion_commander (Bex v0.3.3, L-018): Duel, 200 range after a 0.3 s cast point; it
    -- pierces BKB, so Eul's, Wind Waker or a push in the cast point. The facing gate stays
    -- on: she faces her target when the animation starts [GUESS].
    Anim.RegisterMap("npc_dota_hero_legion_commander", {
        [AB[4]] = { ability = "legion_commander_duel", role = "hard_disable", range = 300 },  -- 200 + a step [GUESS]
    })
    -- leshrac
    Anim.RegisterMap("npc_dota_hero_leshrac", {
        [AB[1]] = { ability = "leshrac_split_earth", role = "hard_disable" },
    })
    -- lich
    Anim.RegisterMap("npc_dota_hero_lich", {
        [AB[3]] = { ability = "lich_sinister_gaze", role = "channel_start", instant_target = true },
        [AB[6]] = { ability = "lich_chain_frost", role = "ult_burst" },
    })
    -- life_stealer
    Anim.RegisterMap("npc_dota_hero_life_stealer", {
        [AB[3]] = { ability = "life_stealer_open_wounds", role = "hard_disable" },
    })
    -- lina
    Anim.RegisterMap("npc_dota_hero_lina", {
        [AB[2]] = { ability = "lina_light_strike_array", role = "hard_disable" },
        [AB[4]] = { ability = "lina_laguna_blade", role = "ult_burst" },
    })
    -- lion
    Anim.RegisterMap("npc_dota_hero_lion", {
        [AB[1]] = { ability = "lion_impale", role = "hard_disable" },
        [AB[2]] = { ability = "lion_voodoo", role = "hard_disable" },
        [AB[3]] = { ability = "lion_mana_drain", role = "channel_start" },
        [AB[4]] = { ability = "lion_finger_of_death", role = "ult_burst" },
    })
    -- lone_druid (v6.15.267 zero-coverage fill)
    -- Savage Roar is NO_TARGET fear AoE around the caster. Anim catches
    -- the cast; chain dispatches BKB / Eul to avoid fear movement.
    -- Bear Entangle (the main passive root) detection is reactive only --
    -- proc on attack, no anim.
    Anim.RegisterMap("npc_dota_hero_lone_druid", {
        [AB[3]] = { ability = "lone_druid_savage_roar", role = "hard_disable" },
    })
    -- lycan (v6.15.270 zero-coverage final mop-up)
    -- Howl is NO_TARGET team damage buff (enables enemy team to gank
    -- Sniper). Routed via ENEMY_BUFF_THREATS dispatcher; anim catches
    -- the cast for awareness.
    Anim.RegisterMap("npc_dota_hero_lycan", {
        [AB[2]] = { ability = "lycan_howl", role = "hard_disable" },
    })
    -- luna (v6.15.265 zero-coverage fill)
    -- Lucent Beam is UNIT_TARGET, no aim required (Luna selects target by
    -- reference). 0.4 cast point. instant_target bypasses the facing gate.
    Anim.RegisterMap("npc_dota_hero_luna", {
        [AB[1]] = { ability = "luna_lucent_beam", role = "hard_disable", instant_target = true },
    })
    -- magnataur
    Anim.RegisterMap("npc_dota_hero_magnataur", {
        [AB[3]] = { ability = "magnataur_skewer", role = "hard_disable" },
        [AB[4]] = { ability = "magnataur_reverse_polarity", role = "hard_disable" },
    })
    -- marci
    -- v6.15.256: Grapple is unit-target (Marci pulls herself to the
    -- selected target without aim). Same v6.15.250 pattern as PA / Kez --
    -- the facing gate would refuse the anim path because Marci doesn't
    -- face Sniper when grappling. instant_target=true bypasses the gate.
    Anim.RegisterMap("npc_dota_hero_marci", {
        [AB[5]] = { ability = "marci_grapple", role = "gap_close", instant_target = true },
    })
    -- medusa (v6.15.268 zero-coverage fill)
    -- Mystic Snake is UNIT_TARGET (bounces between enemies). Gorgon Grasp
    -- is POINT-AOE stun. Both aim-required; default facing gate.
    Anim.RegisterMap("npc_dota_hero_medusa", {
        [AB[2]] = { ability = "medusa_mystic_snake", role = "hard_disable" },
        [AB[3]] = { ability = "medusa_gorgon_grasp", role = "hard_disable" },
    })
    -- mars
    Anim.RegisterMap("npc_dota_hero_mars", {
        [AB[5]] = { ability = "mars_spear", role = "hard_disable" },
        [AB[4]] = { ability = "mars_gods_rebuke", role = "hard_disable" },
        [AB[1]] = { ability = "mars_arena_of_blood", role = "hard_disable" },
    })
    -- meepo (v6.15.266 zero-coverage fill)
    -- Earthbind = POINT-AOE delayed root projectile. Poof = UNIT_TARGET
    -- 1.5s channelled gap-close (Meepo teleports to target location).
    -- Poof anim is the warning that Meepos are converging on Sniper.
    Anim.RegisterMap("npc_dota_hero_meepo", {
        [AB[1]] = { ability = "meepo_earthbind", role = "hard_disable" },
        [AB[2]] = { ability = "meepo_poof", role = "gap_close" },
    })
    -- mirana
    Anim.RegisterMap("npc_dota_hero_mirana", {
        [AB[2]] = { ability = "mirana_arrow", role = "hard_disable" },
    })
    -- monkey_king (v6.15.266 zero-coverage fill)
    -- Wukong's Command is POINT-AOE ult that creates a 4s cage of clones
    -- attacking inside. Hard disable (cage prevents leaving via standard
    -- movement); delayed_aoe dispatches blink / Pike / Force out.
    Anim.RegisterMap("npc_dota_hero_monkey_king", {
        [AB[4]] = { ability = "monkey_king_wukongs_command", role = "hard_disable" },
    })
    -- morphling
    Anim.RegisterMap("npc_dota_hero_morphling", {
        [AB[2]] = { ability = "morphling_adaptive_strike_agi", role = "hard_disable" },
    })
    -- muerta
    Anim.RegisterMap("npc_dota_hero_muerta", {
        [AB[1]] = { ability = "muerta_dead_shot", role = "hard_disable" },
    })
    -- naga_siren
    Anim.RegisterMap("npc_dota_hero_naga_siren", {
        [AB[2]] = { ability = "naga_siren_ensnare", role = "hard_disable" },
        [AB[4]] = { ability = "naga_siren_song_of_the_siren", role = "hard_disable" },
    })
    -- necrolyte
    Anim.RegisterMap("npc_dota_hero_necrolyte", {
        [AB[4]] = { ability = "necrolyte_reapers_scythe", role = "ult_burst" },
    })
    -- nevermore (Shadow Fiend) (v6.15.263 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_nevermore", {
        [AB[4]] = { ability = "nevermore_requiem", role = "ult_burst" },  -- 1s windup, fear + radial damage. Ledger L-005: the game's name (was nevermore_requiem_of_souls)
    })
    -- night_stalker (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_night_stalker", {
        [AB[1]] = { ability = "night_stalker_void", role = "hard_disable" },  -- 0.3 cast, full stun at night
    })
    -- nyx_assassin
    Anim.RegisterMap("npc_dota_hero_nyx_assassin", {
        [AB[1]] = { ability = "nyx_assassin_impale", role = "hard_disable" },
        [AB[6]] = { ability = "nyx_assassin_vendetta", role = "gap_close" },
    })
    -- obsidian_destroyer
    -- v6.15.250: Astral Imprisonment is unit-target (selects target by
    -- reference, doesn't aim); apply instant_target to allow anim-path
    -- detection regardless of OD's facing. Sanity Eclipse stays gate-on
    -- as a centred AoE -- the facing gate is a useful filter for far-away
    -- casts that aren't targeting Sniper.
    Anim.RegisterMap("npc_dota_hero_obsidian_destroyer", {
        [AB[2]] = { ability = "obsidian_destroyer_astral_imprisonment", role = "hard_disable", instant_target = true },
        [AB[4]] = { ability = "obsidian_destroyer_sanity_eclipse", role = "ult_burst" },
    })
    -- ogre_magi (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_ogre_magi", {
        [AB[1]] = { ability = "ogre_magi_fireblast", role = "hard_disable" },  -- 0.45 cast, 1.5-2.4s stun
    })
    -- omniknight (v6.15.270 zero-coverage final mop-up)
    -- Hammer of Purity is autocast UNIT_TARGET single-target nuke.
    -- instant_target since Omniknight selects target by reference.
    Anim.RegisterMap("npc_dota_hero_omniknight", {
        [AB[1]] = { ability = "omniknight_hammer_of_purity", role = "hard_disable", instant_target = true },
    })
    -- oracle
    Anim.RegisterMap("npc_dota_hero_oracle", {
        [AB[1]] = { ability = "oracle_fortunes_end", role = "channel_start", instant_target = true },
    })
    -- pangolier
    Anim.RegisterMap("npc_dota_hero_pangolier", {
        [AB[1]] = { ability = "pangolier_swashbuckle", role = "gap_close" },
        [AB[4]] = { ability = "pangolier_gyroshell", role = "gap_close" },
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
        [AB[2]] = { ability = "phantom_assassin_phantom_strike", role = "gap_close", instant_target = true },
    })
    -- phantom_lancer (v6.15.266 zero-coverage fill)
    -- Spirit Lance is UNIT_TARGET instant slow + damage. PL doesn't aim
    -- (target by reference); instant_target bypasses facing gate.
    Anim.RegisterMap("npc_dota_hero_phantom_lancer", {
        [AB[1]] = { ability = "phantom_lancer_spirit_lance", role = "hard_disable", instant_target = true },
    })
    -- phoenix (v6.15.269 zero-coverage fill)
    -- Sun Ray is POINT 0.01 cast line beam channelled DoT + slow. Phoenix
    -- aims the line; default facing gate. Anim catches the cast.
    Anim.RegisterMap("npc_dota_hero_phoenix", {
        [AB[3]] = { ability = "phoenix_sun_ray", role = "hard_disable" },
    })
    -- primal_beast
    -- v6.15.250: Pulverize is unit-target (channel that locks the target by
    -- reference); add instant_target so PB's facing doesn't gate the
    -- channel-start save. Onslaught is a line dash -- PB DOES aim it -- so
    -- the facing gate stays for that one.
    Anim.RegisterMap("npc_dota_hero_primal_beast", {
        [AB[2]] = { ability = "primal_beast_onslaught", role = "gap_close" },
        [AB[5]] = { ability = "primal_beast_pulverize", role = "channel_start", instant_target = true },
    })
    -- puck
    Anim.RegisterMap("npc_dota_hero_puck", {
        [AB[2]] = { ability = "puck_waning_rift", role = "hard_disable" },
        [AB[3]] = { ability = "puck_phase_shift", role = "channel_start" },  -- (draft)
        [AB[5]] = { ability = "puck_dream_coil", role = "hard_disable" },
    })
    -- pudge
    -- v6.15.250: Dismember is unit-target (Pudge selects Sniper by
    -- reference, doesn't aim); add instant_target so the channel-start
    -- save fires even when Pudge faces away. Meat Hook is a line skill-
    -- shot (Pudge DOES aim it) -- facing gate stays for that one.
    Anim.RegisterMap("npc_dota_hero_pudge", {
        [AB[1]] = { ability = "pudge_meat_hook", role = "gap_close", range = 1500 },  -- v0.5.147.2: hook_distance 1300 (+talent ~1500); without range the facing gate used DEFAULT_RANGE 1200 and silently rejected max-range hooks
        [AB[4]] = { ability = "pudge_dismember", role = "channel_start", instant_target = true },
    })
    -- pugna
    Anim.RegisterMap("npc_dota_hero_pugna", {
        [AB[4]] = { ability = "pugna_life_drain", role = "channel_start", instant_target = true },
    })
    -- queenofpain (Bex v0.3.3, L-018): Sonic Wave, 325-585 pure damage and a 350 knockback
    -- along a 900 line that widens to 450, after a 0.45 s cast point; pierces BKB.
    Anim.RegisterMap("npc_dota_hero_queenofpain", {
        [AB[4]] = { ability = "queenofpain_sonic_wave", role = "ult_burst", range = 1000 },  -- 900 + 100 [GUESS]
    })
    -- rattletrap
    Anim.RegisterMap("npc_dota_hero_rattletrap", {
        [AB[4]] = { ability = "rattletrap_hookshot", role = "gap_close", range = 3000 },  -- v0.5.147.2: Hookshot cast range 2000-3000; DEFAULT_RANGE 1200 rejected it (the v0.5.147 demo blind spot)
    })
    -- razor (Bex v0.3.3, L-018): Static Link, 550 range after a 0.3 s cast point; a drain
    -- that breaks 250 beyond its cast range, so channel_start like the other drains.
    Anim.RegisterMap("npc_dota_hero_razor", {
        [AB[2]] = { ability = "razor_static_link", role = "channel_start", range = 650 },  -- 550 + 100 [GUESS]
    })
    -- riki (v6.15.267 added blink_strike + smoke_screen)
    -- Blink Strike is UNIT_TARGET 0.3 cast IGNORE_BACKSWING -- Riki blinks
    -- to target and attacks; no aim. Smoke Screen is POINT-AOE silence +
    -- miss chance (anim catches the placement).
    Anim.RegisterMap("npc_dota_hero_riki", {
        [AB[2]] = { ability = "riki_blink_strike", role = "gap_close", instant_target = true },
        [AB[1]] = { ability = "riki_smoke_screen", role = "hard_disable" },
        [AB[4]] = { ability = "riki_tricks_of_the_trade", role = "channel_start" },  -- (draft)
    })
    -- ringmaster
    Anim.RegisterMap("npc_dota_hero_ringmaster", {
        [AB[1]] = { ability = "ringmaster_tame_the_beasts", role = "channel_start" },  -- (draft)
        [AB[6]] = { ability = "ringmaster_impalement", role = "hard_disable" },
        [AB[5]] = { ability = "ringmaster_wheel", role = "hard_disable" },
    })
    -- rubick (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_rubick", {
        [AB[1]] = { ability = "rubick_telekinesis", role = "hard_disable" },  -- 0.1 cast, lift+land stun (IGNORE_BACKSWING)
    })
    -- sand_king
    Anim.RegisterMap("npc_dota_hero_sand_king", {
        [AB[1]] = { ability = "sandking_burrowstrike", role = "hard_disable" },
        [AB[4]] = { ability = "sandking_epicenter", role = "hard_disable", instant_target = true },  -- v0.5.132.3: Epicenter is a no-target self-cast (the AoE expands from SK), so on_hard_disable's target_self facing gate was false and the cast-point arming never ran -- the v0.5.132 demo showed modseen modifier_sand_king_epicenter but NO dispatch. instant_target bypasses the gate so on_hard_disable arms the cast-point entry (cp 2.0) and the armed tick fires W (eta<=1.20 -> lands ~1.9s, inside the 2s wind-up). Burrowstrike (above) stays gated -- it IS aimed.
    })
    -- shadow_demon
    Anim.RegisterMap("npc_dota_hero_shadow_demon", {
        [AB[1]] = { ability = "shadow_demon_disruption", role = "hard_disable" },
        [AB[5]] = { ability = "shadow_demon_demonic_purge", role = "hard_disable" },
    })
    -- shadow_shaman
    Anim.RegisterMap("npc_dota_hero_shadow_shaman", {
        [AB[2]] = { ability = "shadow_shaman_voodoo", role = "hard_disable" },
        [AB[3]] = { ability = "shadow_shaman_shackles", role = "channel_start", instant_target = true },
    })
    -- shredder (v6.15.269 zero-coverage fill)
    -- Chakram is POINT-AOE IGNORE_BACKSWING line slow + disarm. Anim
    -- catches the throw; default facing gate (Shredder aims the line).
    Anim.RegisterMap("npc_dota_hero_shredder", {
        [AB[4]] = { ability = "shredder_chakram", role = "hard_disable" },
    })
    -- silencer (v6.15.258 zero-coverage fill)
    Anim.RegisterMap("npc_dota_hero_silencer", {
        [AB[3]] = { ability = "silencer_last_word", role = "hard_disable" },  -- 0.3 cast, silence on cast or 4s timer
    })
    -- skeleton_king (Bex v0.3.3, L-018): Wraith King's Hellfire Blast, a 525-range stun
    -- projectile at 1,200 after a 0.35 s cast point.
    Anim.RegisterMap("npc_dota_hero_skeleton_king", {
        [AB[1]] = { ability = "skeleton_king_hellfire_blast", role = "hard_disable", range = 650 },  -- 525 + its flight [GUESS]
    })
    -- skywrath_mage
    Anim.RegisterMap("npc_dota_hero_skywrath_mage", {
        [AB[3]] = { ability = "skywrath_mage_ancient_seal", role = "hard_disable" },
        [AB[4]] = { ability = "skywrath_mage_mystic_flare", role = "hard_disable" },
    })
    -- slardar (v6.15.266 zero-coverage fill)
    -- Slithereen Crush is NO_TARGET AoE stun around Slardar. Amplify
    -- Damage is UNIT_TARGET armor-debuff setup, instant cast.
    Anim.RegisterMap("npc_dota_hero_slardar", {
        [AB[2]] = { ability = "slardar_slithereen_crush", role = "hard_disable" },
        [AB[4]] = { ability = "slardar_amplify_damage", role = "hard_disable", instant_target = true },
    })
    -- slark
    Anim.RegisterMap("npc_dota_hero_slark", {
        [AB[2]] = { ability = "slark_pounce", role = "gap_close", instant_target = true },  -- v0.5.136 Slice 2B: no_target pounce -> force target_self so on_gap_close detects + arms it
    })
    -- snapfire
    -- spectre (v6.15.265 zero-coverage fill)
    -- Spectral Dagger is POINT|UNIT_TARGET (Spectre aims a line that
    -- chases the target). 0.3 cast point. instant_target conservative
    -- since the cast resolves quickly.
    Anim.RegisterMap("npc_dota_hero_spectre", {
        [AB[1]] = { ability = "spectre_spectral_dagger", role = "hard_disable", instant_target = true },
    })
    -- snapfire (existing)
    Anim.RegisterMap("npc_dota_hero_snapfire", {
        [AB[1]] = { ability = "snapfire_scatterblast", role = "ult_burst" },
        [AB[4]] = { ability = "snapfire_mortimer_kisses", role = "hard_disable" },
    })
    -- spirit_breaker
    Anim.RegisterMap("npc_dota_hero_spirit_breaker", {
        [AB[1]] = { ability = "spirit_breaker_charge_of_darkness", role = "gap_close" },
        [AB[4]] = { ability = "spirit_breaker_nether_strike", role = "hard_disable" },
    })
    -- storm_spirit
    Anim.RegisterMap("npc_dota_hero_storm_spirit", {
        [AB[2]] = { ability = "storm_spirit_electric_vortex", role = "hard_disable" },
        [AB[4]] = { ability = "storm_spirit_ball_lightning", role = "gap_close" },
    })
    -- sven
    Anim.RegisterMap("npc_dota_hero_sven", {
        [AB[1]] = { ability = "sven_storm_bolt", role = "hard_disable" },
    })
    -- techies (Bex v0.3.3, L-018): Blast Off!, a 1 s cast point, then a 0.75 s leap up to
    -- 1,000 that lands with a 400 stun (THREAT_ARRIVAL_TIMING times its landing).
    Anim.RegisterMap("npc_dota_hero_techies", {
        [AB[3]] = { ability = "techies_suicide", role = "gap_close", range = 1400 },
    })
    -- terrorblade (v6.15.263 zero-coverage fill)
    -- Sunder is unit-target instant HP swap. No Sniper-side modifier
    -- (instant burst); anim-path is the only detector. instant_target=true
    -- because TB selects Sniper by reference and doesn't aim.
    Anim.RegisterMap("npc_dota_hero_terrorblade", {
        [AB[4]] = { ability = "terrorblade_sunder", role = "ult_burst", instant_target = true },
    })
    -- tidehunter
    Anim.RegisterMap("npc_dota_hero_tidehunter", {
        [AB[4]] = { ability = "tidehunter_ravage", role = "hard_disable" },
    })
    -- tinker
    Anim.RegisterMap("npc_dota_hero_tinker", {
        [AB[4]] = { ability = "tinker_rearm", role = "channel_start" },  -- (draft)
    })
    -- tiny
    Anim.RegisterMap("npc_dota_hero_tiny", {
        [AB[2]] = { ability = "tiny_toss", role = "hard_disable" },
    })
    -- treant
    Anim.RegisterMap("npc_dota_hero_treant", {
        [AB[5]] = { ability = "treant_overgrowth", role = "hard_disable" },
    })
    -- troll_warlord (v6.15.268 zero-coverage fill)
    -- Whirling Axes Ranged is UNIT_TARGET POINT IGNORE_BACKSWING -- Troll
    -- throws axes that silence + damage. instant_target since Troll
    -- selects target by reference.
    Anim.RegisterMap("npc_dota_hero_troll_warlord", {
        [AB[3]] = { ability = "troll_warlord_whirling_axes_ranged", role = "hard_disable", instant_target = true },
    })
    -- tusk
    Anim.RegisterMap("npc_dota_hero_tusk", {
        [AB[1]] = { ability = "tusk_ice_shards", role = "hard_disable" },
        [AB[2]] = { ability = "tusk_snowball", role = "gap_close" },
    })
    -- vengefulspirit
    -- venomancer (v6.15.265 zero-coverage fill)
    -- Venomous Gale is POINT-AOE line with 0 cast point. Anim path fires
    -- the line_projectile dispatch (force/pike/grenade-self for perp).
    Anim.RegisterMap("npc_dota_hero_venomancer", {
        [AB[1]] = { ability = "venomancer_venomous_gale", role = "hard_disable" },
    })
    -- visage (v6.15.265 zero-coverage fill)
    -- Grave Chill is UNIT_TARGET slow+silence (Visage steals stats);
    -- Soul Assumption is UNIT_TARGET burst (high damage if Visage has
    -- charged souls). Both bypass facing gate via instant_target.
    Anim.RegisterMap("npc_dota_hero_visage", {
        [AB[3]] = { ability = "visage_grave_chill", role = "hard_disable", instant_target = true },
        [AB[2]] = { ability = "visage_soul_assumption", role = "ult_burst", instant_target = true },
    })
    -- vengefulspirit (existing)
    Anim.RegisterMap("npc_dota_hero_vengefulspirit", {
        [AB[4]] = { ability = "vengefulspirit_nether_swap", role = "hard_disable" },
    })
    -- void_spirit
    Anim.RegisterMap("npc_dota_hero_void_spirit", {
        [AB[1]] = { ability = "void_spirit_aether_remnant", role = "hard_disable" },
        [AB[2]] = { ability = "void_spirit_astral_step", role = "gap_close" },
    })
    -- warlock
    Anim.RegisterMap("npc_dota_hero_warlock", {
        [AB[3]] = { ability = "warlock_upheaval", role = "channel_start" },  -- (draft)
    })
    -- windrunner
    Anim.RegisterMap("npc_dota_hero_windrunner", {
        [AB[1]] = { ability = "windrunner_shackleshot", role = "hard_disable" },
        [AB[2]] = { ability = "windrunner_powershot", role = "channel_start" },  -- (draft)
    })
    -- winter_wyvern
    Anim.RegisterMap("npc_dota_hero_winter_wyvern", {
        [AB[4]] = { ability = "winter_wyvern_winters_curse", role = "hard_disable" },
    })
    -- witch_doctor
    Anim.RegisterMap("npc_dota_hero_witch_doctor", {
        [AB[4]] = { ability = "witch_doctor_death_ward", role = "channel_start", instant_target = true },  -- v0.5.132.1: facing-independent (the v0.5.132 demo showed WD fired only when facing Lina). v0.5.132.2: the invisible-channel case is now ALSO covered by the modifier-create path -- modifier_witch_doctor_death_ward lands on the visible ward unit, and handle_caster_channel_interrupt resolves the WD hero via Modifier.GetCaster (demo-gated: assumes the ward's create event reaches the brain).
    })
    -- zuus
    Anim.RegisterMap("npc_dota_hero_zuus", {
        [AB[2]] = { ability = "zuus_lightning_bolt", role = "ult_burst" },
        [AB[5]] = { ability = "zuus_thundergods_wrath", role = "ult_burst" },
    })
end

---Registers the particle backups (4 paths, 5 name patterns) with lib/anim.
---@param Anim table  require("lib.anim")
function AnimMaps.RegisterParticles(Anim)
    -- Particle signatures (backup detectors). Paths are conservative VPK
    -- guesses; verify in demo. v0.5.36: Lina's interest is fast/instant casts that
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

---Both of the above.
---@param Anim table  require("lib.anim")
---@param opts table|nil  L-031: passed to RegisterMaps
function AnimMaps.RegisterAll(Anim, opts)
    AnimMaps.RegisterMaps(Anim, opts)
    AnimMaps.RegisterParticles(Anim)
end

return AnimMaps
