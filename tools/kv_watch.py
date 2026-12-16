#!/usr/bin/env python
"""tools/kv_watch.py - is the game-data snapshot stale?

    python tools/kv_watch.py [--data <dir>] [--heroes bex,lina,...] [--items a,b,...] [--offline <dir>]

Compares chosen values of the snapshot in --data (default "game_data/",
a copy of UCZone's assets/data) with Valve's live files on the
SteamDatabase GitHub mirror:

  heroes  .../scripts/npc/heroes/npc_dota_hero_<name>.txt: every ability
          under the hero's AbilityDefinitions, its Ability* fields and its
          AbilityValues, against npc_abilities.json
  items   .../scripts/npc/items.txt: the listed items (default: the save
          items of SAVE_GEOMETRY and the 7.42 items the brains use)
  patch   the newest key of odota/dotaconstants build/patchnotes.json
          against "data_patch" in tools/patch_overrides.json

It answers one question: does the snapshot still match the game? The
your own UCZone install stays the source of the JSON files (UCZone keeps them in
%cheat_dir%/assets/data); when this tool reports differences, copy fresh
files from there and run tools/patch_refresh.py. A difference that
patch_overrides.json already corrects is shown as "(override)".

--offline <dir> reads the three files from <dir> instead (names as on the
mirror: npc_dota_hero_<name>.txt, items.txt, patchnotes.json). Downloads go
to a new temporary folder and are only parsed, never run.

Plan phase 1, step 6 (research/IMPLEMENTATION_PLAN.md).
"""
import argparse
import json
import os
import re
import sys
import tempfile
import urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(TOOLS)
MIRROR = "https://raw.githubusercontent.com/SteamDatabase/GameTracking-Dota2/master/game/dota/pak01_dir/scripts/npc/"
PATCHNOTES = "https://raw.githubusercontent.com/odota/dotaconstants/master/build/patchnotes.json"
DEFAULT_ITEMS = ("item_force_staff,item_hurricane_pike,item_caduceus,item_cyclone,item_wind_waker,"
                 "item_lotus_orb,item_black_king_bar,item_aeon_disk,item_glimmer_cape,item_blink,"
                 "item_arcane_blink,item_ghost,item_manta,item_pipe,item_satanic,item_meteor_hammer,"
                 "item_starforge,item_heavens_halberd,item_skypiercer,item_magic_wand,item_shivas_guard,"
                 "item_veil_of_discord,item_bloodstone,item_arcane_boots")
FIELDS = ("AbilityCooldown", "AbilityCastPoint", "AbilityCastRange", "AbilityManaCost",
          "AbilityChannelTime", "AbilityDuration", "AbilityCastAnimation", "AbilityDamage")


def parse_kv(text):
    """Valve KeyValues (KV1) to nested dicts. Quoted or bare tokens, braces,
    // comments, #base lines skipped. A repeated key keeps the last value."""
    toks = re.findall(r'"((?:[^"\\]|\\.)*)"|(\{)|(\})|(//[^\n]*)|(#[^\n]*)|([^\s{}"]+)', text)
    stack = [{}]
    key = None
    for q, ob, cb, com, base, bare in toks:
        if com or base:
            continue
        if ob:
            d = {}
            if key is not None:
                stack[-1][key] = d
            stack.append(d)
            key = None
        elif cb:
            if len(stack) > 1:
                stack.pop()
            key = None
        else:
            tok = q if (q or bare == "") else bare
            if q == "" and not bare:
                tok = ""
            if key is None:
                key = tok
            else:
                stack[-1][key] = tok
                key = None
    return stack[0]


def scalar(v):
    if isinstance(v, dict):
        v = v.get("value")
    return v


def norm(v):
    """'4.0' == '4', '21 18 15 12' as a list; strings kept."""
    v = scalar(v)
    if v is None:
        return None
    parts = str(v).split()
    try:
        nums = [float(p) for p in parts]
        nums = [int(n) if n.is_integer() else round(n, 4) for n in nums]
        if len(set(nums)) == 1:
            return nums[0]
        return nums
    except ValueError:
        return str(v).strip()


def fetch(url, folder, name):
    path = os.path.join(folder, name)
    with urllib.request.urlopen(url, timeout=60) as r:
        data = r.read()
    with open(path, "wb") as fh:
        fh.write(data)
    return path


def field_of(entry, f):
    """An Ability* field at the top of the entry, or inside AbilityValues
    (Valve's newer files keep AbilityCooldown there; UCZone's JSON lifts it)."""
    v = entry.get(f)
    if v is None:
        v = (entry.get("AbilityValues") or {}).get(f)
    return v


def compare_entry(label, snap, live, overrides, out):
    for f in FIELDS:
        a, b = norm(field_of(snap, f)), norm(field_of(live, f))
        if a != b and not (a is None and b is None):
            ov = overrides.get((label, f))
            out.append("%s.%s: snapshot %s, live %s%s" % (label, f, json.dumps(a), json.dumps(b),
                       " (override %s)" % ov if ov is not None else ""))
    sv, lv = snap.get("AbilityValues") or {}, live.get("AbilityValues") or {}
    for k in sorted((set(sv) | set(lv)) - set(FIELDS)):
        a, b = norm(sv.get(k)), norm(lv.get(k))
        if a != b:
            out.append("%s.values.%s: snapshot %s, live %s" % (label, k, json.dumps(a), json.dumps(b)))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--data", default=os.path.join(ROOT, "game_data"))
    ap.add_argument("--heroes", default="bex")
    ap.add_argument("--items", default=DEFAULT_ITEMS)
    ap.add_argument("--offline", default=None)
    a = ap.parse_args(argv)
    with open(os.path.join(TOOLS, "patch_overrides.json"), encoding="utf-8") as fh:
        ov = json.load(fh)
    overrides = {(r["entry"], r["field"]): r["value"] for r in ov.get("overrides", [])}
    with open(os.path.join(a.data, "npc_abilities.json"), encoding="utf-8") as fh:
        abilities = json.load(fh)["DOTAAbilities"]
    with open(os.path.join(a.data, "items.json"), encoding="utf-8") as fh:
        items = json.load(fh)["DOTAAbilities"]
    folder = a.offline or tempfile.mkdtemp(prefix="kv_watch_")
    diffs = []
    for hero in [h.strip() for h in a.heroes.split(",") if h.strip()]:
        name = "npc_dota_hero_%s.txt" % hero
        path = os.path.join(folder, name) if a.offline else fetch(MIRROR + "heroes/" + name, folder, name)
        kv = parse_kv(open(path, encoding="utf-8", errors="replace").read())
        h = (kv.get("DOTAHeroes") or {}).get("npc_dota_hero_" + hero) or {}
        defs = h.get("AbilityDefinitions") or {}
        print("hero %s: %d abilities in the live file" % (hero, len(defs)))
        for ab, live in sorted(defs.items()):
            if not isinstance(live, dict):
                continue
            snap = abilities.get(ab)
            if snap is None:
                diffs.append("%s: in the live file, not in the snapshot" % ab)
                continue
            compare_entry(ab, snap, live, overrides, diffs)
    want = [i.strip() for i in a.items.split(",") if i.strip()]
    if want:
        path = os.path.join(folder, "items.txt") if a.offline else fetch(MIRROR + "items.txt", folder, "items.txt")
        live_items = parse_kv(open(path, encoding="utf-8", errors="replace").read()).get("DOTAAbilities") or {}
        print("items: %d checked" % len(want))
        for it in want:
            s, l = items.get(it), live_items.get(it)
            if s is None or l is None:
                diffs.append("%s: %s" % (it, "not in the snapshot" if s is None else "not in the live file"))
                continue
            compare_entry(it, s, l, overrides, diffs)
    path = os.path.join(folder, "patchnotes.json") if a.offline else fetch(PATCHNOTES, folder, "patchnotes.json")
    with open(path, encoding="utf-8") as fh:
        newest = list(json.load(fh).keys())[-1]
    have = ov.get("data_patch", "?")
    same = newest.replace("_", ".").lower() == str(have).lower()
    print("Valve's newest patch notes: %s; the snapshot is for %s%s" % (
        newest, have, "" if same else "  <- A NEWER PATCH: the snapshot is stale"))
    print()
    real = [d for d in diffs if "(override" not in d]
    for d in diffs:
        print("   " + d)
    if not diffs:
        print("the snapshot matches the live files")
    print("\n%d differences (%d corrected by patch_overrides.json); downloads in %s" % (
        len(diffs), len(diffs) - len(real), folder))
    return 0 if (not real and same) else 1


if __name__ == "__main__":
    sys.exit(main())
