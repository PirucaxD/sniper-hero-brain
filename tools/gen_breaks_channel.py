#!/usr/bin/env python3
"""tools/gen_breaks_channel.py - draft of lib/threat_data's BREAKS_CHANNEL table.

Implementation plan phase 5, step 5 (FEATURE_RESEARCH.md T3; ledger L-019).
Run:  python3 -I tools/gen_breaks_channel.py <root>          (the Lua rows)
      python3 -I tools/gen_breaks_channel.py <root> --report (sources and exclusions)

The candidates are the union of three sources:
  1. the abilities lib/channel_gate counts as breakers (ABILITY_TO_THREAT ->
     THREATS_ON_SELF with role hard_disable or channel_on_me, or breaks_channel);
  2. Bex's own derived list (INTERRUPT_ABILITIES): the block of
     "Bex/Bex.lua" between `local INTERRUPT_CATEGORIES = {` and
     `local INTERRUPT_ITEMS = {`, run as it is against this tree's lib (skipped
     when the file is not there);
  3. KNOWN_MISSES below.
EXCLUDE removes what does not end a channel, each with its reason (a root, a
slow, damage or a link never ends one; the KV word that made a false hit).
The kind comes from KIND when it is named there, else from the first word of
KIND_WORDS that a live KV value key contains (a key that is 0 at every level
does not count). The output is a draft: the rows are reviewed by hand before
they go into lib/threat_data.lua, and every change of EXCLUDE or KIND is a
ledger line. Read only: it writes nothing.
"""
import os
import sys

import lupa.lua54 as L

KNOWN_MISSES = [  # FEATURE_RESEARCH.md T3: what lib/channel_gate did not see
    "sandking_burrowstrike", "magnataur_skewer", "faceless_void_chronosphere", "pudge_meat_hook",
    "enigma_black_hole", "lion_impale", "luna_lucent_beam",
]

EXCLUDE = {
    # the plan's over-counts, checked in the 7.42a KV: no disable key is live
    "crystal_maiden_freezing_field": "a slow and damage",
    "ancient_apparition_ice_blast": "no healing and damage",
    "earthshaker_echo_slam": "damage only",
    "arc_warden_flux": "a slow",
    "huskar_life_break": "a slow and damage",
    "lycan_howl": "fear_duration is 0 at every level in 7.42a",
    # lib/channel_gate's tags that only root, slow or link (Bex's NOT_BREAKERS)
    "broodmother_sticky_snare": "a root", "furion_sprout": "a ring of trees",
    "lone_druid_spirit_bear_entangle": "a root", "meepo_earthbind": "a root",
    "oracle_fortunes_end": "a root", "bex_cosmic_horrors": "a root",
    "shadow_demon_demonic_purge": "a slow", "visage_grave_chill": "a slow",
    "grimstroke_soul_chain": "a link", "juggernaut_omni_slash": "attacks, no disable",
    # false hits of the KV words in Bex's derivation
    "arc_warden_magnetic_field": "rune_pull_* keys pull runes; knockback_enemies is 0",
    "monkey_king_tree_dance": "the stun key is his own when knocked off a tree",
    "alchemist_unstable_concoction": "the self-cast half; the throw is listed",
    "eimermole_miners_slam": "a 0.2 s slow",
    "ringmaster_impalement": "a slow",
    "keeper_of_the_light_radiant_bind": "stun_duration is 0",
    "kez_raptor_dance": "no disable key", "kez_ravens_veil": "slow is 0", "kez_ravens_veil_ad": "slow is 0",
    "spirit_breaker_planar_pocket": "no disable key", "giant_wolf_intimidate": "no disable key",
    "visage_summon_familiars_recall": "no disable key",
    "silencer_glaives_of_wisdom": "stacks_for_silence is 0",
    "venomancer_venomous_gale": "a slow",
    "night_stalker_void": "a slow (no ministun key in 7.42a)",
    "dazzle_nothl_projection": "his own projection; its hex is Poison Touch's",
    "dazzle_rain_of_vermin": "a 12% hex chance",
    # not in any 7.42a kit (an old spell still in the game files)
    "techies_stasis_trap": "not in a 7.42a kit", "keeper_of_the_light_mana_leak": "not in a 7.42a kit",
    "venomancer_latent_poison": "not in a 7.42a kit", "tidehunter_arm_of_the_deep": "not in a 7.42a kit",
    "drow_ranger_silence": "not in a 7.42a kit (Gust is drow_ranger_wave_of_silence)",
    "nevermore_requiem_of_souls": "legacy key of ABILITY_TO_THREAT (L-006); no such ability",
    # event modes
    "cny2015_black_hole": "event mode", "frostivus2018_summon_snowman": "event mode",
    "frostivus2018_throw_snowball": "event mode", "greevil_black_hole": "event mode",
    "greevil_magic_missile": "event mode", "greevil_miniboss_blue_cold_feet": "event mode",
    "greevil_miniboss_orange_light_strike_array": "event mode", "frogmen_arm_of_the_deep": "event mode",
    "frogmen_congregation_of_the_deep": "event mode", "frogmen_tendrils_of_the_deep": "event mode",
}

KIND_WORDS = [("hex", "hex"), ("polymorph", "hex"), ("sleep", "sleep"), ("fear", "fear"), ("taunt", "taunt"),
              ("stun", "stun"), ("freeze", "stun"), ("silence", "silence"),
              ("knockback", "forced_move"), ("pull", "forced_move"), ("lift", "forced_move")]
KINDS = {"stun", "hex", "sleep", "fear", "taunt", "silence", "forced_move", "hidden"}

KIND = {  # no live KV word, or the word is not what ends the channel
    "axe_berserkers_call": "taunt", "legion_commander_duel": "taunt",
    "keeper_of_the_light_will_o_wisp": "taunt", "lich_sinister_gaze": "taunt",
    "bane_fiends_grip": "stun", "bane_nightmare": "sleep", "batrider_flaming_lasso": "forced_move",
    "beastmaster_primal_roar": "stun", "brewmaster_earth_hurl_boulder": "stun", "mud_golem_hurl_boulder": "stun",
    "dark_seer_vacuum": "forced_move", "dark_willow_terrorize": "fear", "death_prophet_silence": "silence",
    "disruptor_glimpse": "forced_move", "disruptor_static_storm": "silence", "doom_bringer_doom": "silence",
    "earth_spirit_boulder_smash": "forced_move", "enigma_black_hole": "stun", "faceless_void_chronosphere": "stun",
    "grimstroke_ink_creature": "silence", "hoodwink_bushwhack": "stun", "kunkka_x_marks_the_spot": "forced_move",
    "leshrac_split_earth": "stun", "lion_impale": "stun", "lion_voodoo": "hex", "medusa_gorgon_grasp": "stun",
    "naga_siren_song_of_the_siren": "sleep", "night_stalker_crippling_fear": "silence",
    "nyx_assassin_impale": "stun", "obsidian_destroyer_astral_imprisonment": "hidden",
    "pudge_dismember": "stun", "riki_smoke_screen": "silence", "sandking_burrowstrike": "stun",
    "shadow_demon_disruption": "hidden", "shadow_shaman_shackles": "stun", "shadow_shaman_voodoo": "hex",
    "silencer_global_silence": "silence", "silencer_last_word": "silence", "skywrath_mage_ancient_seal": "silence",
    "spirit_breaker_nether_strike": "stun", "tidehunter_ravage": "stun", "tiny_toss": "forced_move",
    "tusk_walrus_punch": "stun", "vengefulspirit_nether_swap": "forced_move", "winter_wyvern_winters_curse": "stun",
    "witch_doctor_paralyzing_cask": "stun", "kunkka_ghostship": "stun", "bex_engorge": "hidden",
    "elder_titan_echo_stomp": "sleep", "brewmaster_fire_pull": "forced_move", "rubick_telekinesis": "stun",
    "magnataur_skewer": "forced_move", "pudge_meat_hook": "forced_move", "luna_lucent_beam": "stun",
    "chaos_knight_reality_rift": "forced_move", "invoker_tornado": "forced_move", "invoker_tornado_ad": "forced_move",
}

VERIFY = {  # kept, with the doubt the review left
    "chaos_knight_reality_rift": "a teleport along a line; whether it ends a channel is not seen in game",
    "disruptor_glimpse": "a teleport back after its travel time",
    "vengefulspirit_nether_swap": "an instant swap of places",
    "kunkka_x_marks_the_spot": "the return teleport",
    "medusa_gorgon_grasp": "no disable key in the KV; filed hard_disable",
    "largo_catchy_lick": "a short pull (235-325)",
    "ringmaster_summon_unicycle": "a 50 knockback",
    "muerta_parting_shot": "not in her base kit (shard)",
    "bounty_hunter_wind_walk": "the stun comes with his attack out of invisibility",
}


def load(root):
    rt = L.LuaRuntime()
    rt.execute('package.path = "%s/?.lua;" .. package.path' % root.replace("\\", "/"))
    rt.execute('Enum = Enum or {}; TD = require("lib.threat_data"); AD = require("lib.ability_data")')
    return rt


def candidates(rt, root):
    td = rt.eval("TD")
    gate = set()
    for ab, mod in td.ABILITY_TO_THREAT.items():
        e = td.THREATS_ON_SELF[mod] if mod else None
        if e is not None and (e["role"] in ("hard_disable", "channel_on_me") or e["breaks_channel"]):
            gate.add(ab)
    bex = set()
    path = os.path.join(root, "Bex", "Bex.lua")
    if os.path.exists(path):
        src = open(path, encoding="utf-8").read()
        i, j = src.find("local INTERRUPT_CATEGORIES = {"), src.find("local INTERRUPT_ITEMS = {")
        if 0 <= i < j:
            fn = rt.eval('function(code) local f = assert(load("local TD, AD, AD_ok = ...\\n" .. code .. '
                         '"\\nreturn INTERRUPT_ABILITIES", "=bex_block")); return f(TD, AD, true) end')
            bex = set(fn(src[i:j]).keys())
    return gate, bex


def live(v):
    if isinstance(v, (int, float)):
        return v != 0
    if v is None:
        return False
    try:
        return any((not isinstance(x, (int, float))) or x != 0 for x in v.values())
    except AttributeError:
        return True


def kind_of(rt, name):
    if name in KIND:
        return KIND[name]
    e = rt.eval("AD.ABILITIES")[name]
    vals = e["values"] if e is not None else None
    keys = [k for k, v in (vals.items() if vals is not None else []) if isinstance(k, str) and live(v)
            and "castable" not in k and "tooltip" not in k]
    for word, kind in KIND_WORDS:
        if any(word in k for k in keys):
            return kind
    return None


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    root = os.path.abspath(argv[1])
    rt = load(root)
    gate, bex = candidates(rt, root)
    pool = sorted(gate | bex | set(KNOWN_MISSES))
    rows, out, nokind = [], [], []
    for n in pool:
        if n in EXCLUDE:
            out.append(n)
            continue
        k = kind_of(rt, n)
        if k is None:
            nokind.append(n)
            continue
        assert k in KINDS, (n, k)
        rows.append((n, k))
    if "--report" in argv:
        print("channel_gate %d, Bex %d, known misses %d, union %d" % (len(gate), len(bex), len(KNOWN_MISSES), len(pool)))
        print("rows %d, excluded %d, no kind %d" % (len(rows), len(out), len(nokind)))
        for n in out:
            print("  out  %-44s %s%s%s" % (n, EXCLUDE[n], "  [gate]" if n in gate else "", "  [Bex]" if n in bex else ""))
        for n in nokind:
            print("  ???  %s (no kind: add it to KIND or EXCLUDE)" % n)
        return 1 if nokind else 0
    width = max(len(n) for n, _ in rows)
    for n, k in rows:
        note = ("  -- [VERIFY] " + VERIFY[n]) if n in VERIFY else ""
        print('    %s = "%s",%s' % (n.ljust(width), k, note))
    return 1 if nokind else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
