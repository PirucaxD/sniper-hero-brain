#!/usr/bin/env python
"""tools/patch_refresh.py - one command for the data libs after a Dota patch.

    python tools/patch_refresh.py [--data <dir>] [--out <dir>] [--compare <dir>]
                                  [--full] [--promote --old-patch <label>]

Steps:
  1. Reads the game's KV JSON from --data (default: "game_data/" (not shipped: copy UCZone's assets/data there),
     a copy of UCZone's of %cheat_dir%/assets/data) and applies
     tools/patch_overrides.json to a scratch copy of it. The input folder is
     never written. An override whose value the input already has is
     reported as no longer needed.
  2. Runs the four generators (gen_ability_data, gen_hero_data,
     gen_item_data, gen_unit_data) into --out (default: a new scratch
     folder, printed).
  3. Prints, per file, the entries added, removed and changed against the
     current lib/ (with the changed fields), and writes the full lists to
     <out>/refresh_report.txt.
  4. Compares each row of the curated SAVE_GEOMETRY table (a literal in
     gen_item_data.py) with the item's values in the data: cooldown, cast
     ranges, push lengths and the other mapped fields. Prints the rows that
     differ; fix them in gen_item_data.py and name each in the ledger.
  5. --compare <dir>: says per file whether the output equals <dir>'s copy
     byte for byte (first proven on 12 Dec 2026).
  6. --promote --old-patch <label>: saves the present lib/ files to
     tools/lib_archive/<label>/ and copies the new ones over lib/. Every
     promotion needs an entry in research/LIB_CHANGE_LEDGER.md, and
     lib_compat.py prints the key lists for it.

Plan phase 1 (research/IMPLEMENTATION_PLAN.md), v0.3.0 of the Bex brain.
"""
import argparse
import hashlib
import importlib
import json
import os
import re
import shutil
import sys
import tempfile

TOOLS = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)

GENERATORS = (("gen_ability_data", "ability_data.lua", "ABILITIES"),
              ("gen_hero_data", "hero_data.lua", "HEROES"),
              ("gen_item_data", "item_data.lua", "ITEMS"),
              ("gen_unit_data", "unit_data.lua", "UNITS"))
INPUTS = ("npc_abilities.json", "npc_heroes.json", "npc_units.json", "items.json", "neutral_items.json")


# ------------------------------------------------------------ overrides ----
def get_path(d, path):
    for k in path:
        if not isinstance(d, dict) or k not in d:
            return None
        d = d[k]
    return d


def set_path(d, path, value):
    for k in path[:-1]:
        d = d.setdefault(k, {})
    d[path[-1]] = value


def apply_overrides(src_dir, dst_dir, overrides_path):
    rows = []
    if os.path.exists(overrides_path):
        with open(overrides_path, encoding="utf-8") as fh:
            rows = json.load(fh).get("overrides", [])
    by_file = {}
    for r in rows:
        by_file.setdefault(r["file"], []).append(r)
    notes = []
    for name in INPUTS:
        sp, dp = os.path.join(src_dir, name), os.path.join(dst_dir, name)
        if not os.path.exists(sp):
            raise SystemExit("missing input: %s" % sp)
        if name not in by_file:
            shutil.copyfile(sp, dp)
            continue
        with open(sp, encoding="utf-8") as fh:
            data = json.load(fh)
        for r in by_file[name]:
            path = [r["top"], r["entry"]] + r["field"].split(".")
            old = get_path(data, path)
            if old is None:
                notes.append("override %s %s.%s: the entry or field is not in the input any more"
                             % (name, r["entry"], r["field"]))
                continue
            if str(old) == str(r["value"]):
                notes.append("override %s %s.%s = %s: the input already has this value, the override "
                             "is no longer needed" % (name, r["entry"], r["field"], r["value"]))
            else:
                notes.append("override %s %s.%s: %s -> %s (%s)" % (
                    name, r["entry"], r["field"], old, r["value"], r.get("why", "")))
            set_path(data, path, r["value"])
        with open(dp, "w", encoding="utf-8") as fh:
            json.dump(data, fh)
    return notes


# ---------------------------------------------------------- generators ----
def run_generators(kv_dir, out_dir):
    for mod_name, fname, _ in GENERATORS:
        mod = importlib.import_module(mod_name)
        mod.KV_DIR = kv_dir
        mod.OUT = os.path.join(out_dir, fname)
        mod.main()


# ---------------------------------------------------------- comparison ----
def lua_runtime():
    import lupa.lua54 as L
    rt = L.LuaRuntime()
    return L, rt


def to_py(L, v, depth=0):
    if depth > 10:
        return "<deep>"
    if L.lua_type(v) == "table":
        items = list(v.items())
        keys = [k for k, _ in items]
        if keys and all(isinstance(k, int) for k in keys) and sorted(keys) == list(range(1, len(keys) + 1)):
            return [to_py(L, v[i], depth + 1) for i in range(1, len(keys) + 1)]
        return {str(k): to_py(L, x, depth + 1) for k, x in items}
    if L.lua_type(v) == "function":
        return "<function>"
    if isinstance(v, float) and v.is_integer():
        return int(v)
    return v


def load_table(path, table):
    if not os.path.exists(path):
        return None
    L, rt = lua_runtime()
    f = rt.eval('function(s, n) local f, e = load(s, "=" .. n); if not f then error(e) end; return f() end')
    mod = f(open(path, encoding="utf-8").read(), os.path.basename(path))
    t = mod[table]
    return {str(k): to_py(L, v) for k, v in t.items()}


def diff_tables(old, new):
    if old is None:
        return sorted(new), [], []
    added = sorted(k for k in new if k not in old)
    removed = sorted(k for k in old if k not in new)
    changed = []
    for k in sorted(new):
        if k in old and new[k] != old[k]:
            a, b = old[k], new[k]
            if isinstance(a, dict) and isinstance(b, dict):
                fields = sorted(f for f in set(a) | set(b) if a.get(f) != b.get(f))
            else:
                fields = ["(value)"]
            changed.append((k, fields))
    return added, removed, changed


# -------------------------------------------------------- save geometry ----
# SAVE_GEOMETRY field -> the KV field(s) it stands for. "@cooldown" and
# "@cast_range" are the item's AbilityCooldown / AbilityCastRange.
GEOMETRY_FIELDS = {
    "cooldown": ["@cooldown"],
    "cast_range": ["@cast_range"],
    "enemy_cast_range": ["enemy_cast_range", "cast_range_enemy"],
    "self_push": ["push_length"],
    "enemy_push": ["enemy_length", "push_length"],
    "push_time": ["push_time"],
    "cyclone": ["cyclone_duration"],
    "tornado_speed": ["tornado_speed"],
    "active_duration": ["active_duration"],
    "duration": ["duration"],
    "trigger_hp_pct": ["health_threshold_pct"],
    "invuln": ["buff_duration", "invuln_duration"],
    "status_resist": ["status_resistance"],
    "initial_cooldown": ["initial_cooldown"],
    "fade_delay": ["initial_fade_delay"],
    "barrier": ["barrier_block"],
    "barrier_duration": ["barrier_duration"],
    "range": ["blink_range"],
    "clamp": ["blink_range_clamp"],
    "damage_cooldown": ["blink_damage_cooldown"],
    "reflect_pct": ["active_reflection_pct"],
    "illusions": ["images_count"],
    "damage_absorb": ["damage_absorb"],
    "absorb_duration": ["upgrade_absorb_duration"],
    "block_active": ["block_damage_active"],
    "block_chance_active": ["block_chance_active"],
    "unholy_duration": ["unholy_duration"],
    "lifesteal_pct": ["unholy_lifesteal_total_tooltip"],
    "absorb": ["absorb_amount"],
}


def kv_number(v):
    """'19' -> 19, '9 8 7' -> [9, 8, 7], {'value': '600'} -> 600."""
    if isinstance(v, dict):
        v = v.get("value")
    if v is None:
        return None
    parts = str(v).split()
    try:
        nums = [float(p) for p in parts]
    except ValueError:
        return None
    nums = [int(n) if n.is_integer() else n for n in nums]
    if not nums:
        return None
    if len(set(nums)) == 1:
        return nums[0]
    return nums


def save_geometry_rows():
    gen = importlib.import_module("gen_item_data")
    L, rt = lua_runtime()
    rt.execute("ItemData = {}")
    rt.execute(gen.SAVE_GEOMETRY)
    return {str(k): to_py(L, v) for k, v in rt.eval("ItemData.SAVE_GEOMETRY").items()}


def check_geometry(kv_dir):
    with open(os.path.join(kv_dir, "items.json"), encoding="utf-8") as fh:
        items = json.load(fh)["DOTAAbilities"]
    out, unchecked = [], set()
    for name, row in sorted(save_geometry_rows().items()):
        e = items.get(name)
        if e is None:
            out.append("%s: not an item in the data" % name)
            continue
        vals = e.get("AbilityValues") or {}
        for field, have in sorted(row.items()):
            srcs = GEOMETRY_FIELDS.get(field)
            if not srcs:
                if field not in ("kind", "shared_cd", "can_move"):
                    unchecked.add(field)
                continue
            data = None
            for s in srcs:
                if s == "@cooldown":
                    data = kv_number(e.get("AbilityCooldown"))
                elif s == "@cast_range":
                    data = kv_number(e.get("AbilityCastRange"))
                elif s in vals:
                    data = kv_number(vals[s])
                if data is not None:
                    break
            if data is None:
                continue
            if json.dumps(data) != json.dumps(have):
                out.append("%s.%s: SAVE_GEOMETRY %s, the data %s (%s)" % (
                    name, field, json.dumps(have), json.dumps(data), "/".join(srcs)))
    return out, sorted(unchecked)


# ------------------------------------------------------------------ main ----
def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--data", default=os.path.join(ROOT, "game_data"))
    ap.add_argument("--out", default=None, help="output folder (default: a new scratch folder)")
    ap.add_argument("--compare", default=None, help="a folder to compare the output with, byte for byte")
    ap.add_argument("--full", action="store_true", help="print every changed entry, not the first 40")
    ap.add_argument("--promote", action="store_true", help="copy the output over lib/ (archives the old files)")
    ap.add_argument("--old-patch", default=None, help="with --promote: the label of the patch being replaced")
    a = ap.parse_args(argv)
    if a.promote and not a.old_patch:
        ap.error("--promote needs --old-patch <label> (the archive folder name)")
    out = os.path.abspath(a.out or tempfile.mkdtemp(prefix="patch_refresh_"))
    os.makedirs(out, exist_ok=True)
    report = []

    def say(line=""):
        print(line)
        report.append(line)

    with tempfile.TemporaryDirectory(prefix="patch_refresh_in_") as kv:
        for n in apply_overrides(a.data, kv, os.path.join(TOOLS, "patch_overrides.json")):
            say(n)
        run_generators(kv, out)
        say()
        geo, unchecked = check_geometry(kv)
    lib = os.path.join(ROOT, "lib")
    full_lists = []
    for _, fname, table in GENERATORS:
        new = load_table(os.path.join(out, fname), table)
        old = load_table(os.path.join(lib, fname), table)
        added, removed, changed = diff_tables(old, new)
        say("%s: %d entries; against lib/: %s%d added, %d removed, %d changed" % (
            fname, len(new), "new module, " if old is None else "", len(added), len(removed), len(changed)))
        if old is not None:
            for k in added:
                say("   + " + k)
            for k in removed:
                say("   - " + k)
            lim = None if a.full else 40
            for k, fields in changed[:lim]:
                say("   ~ %s: %s" % (k, ", ".join(fields)))
            if lim and len(changed) > lim:
                say("   ... %d more changed entries in refresh_report.txt" % (len(changed) - lim))
        full_lists.append((fname, added, removed, changed))
    say()
    if geo:
        say("SAVE_GEOMETRY rows that differ from the data (%d):" % len(geo))
        for l in geo:
            say("   " + l)
    else:
        say("SAVE_GEOMETRY: every mapped field matches the data")
    if unchecked:
        say("SAVE_GEOMETRY fields with no KV mapping (not checked): " + ", ".join(unchecked))
    if a.compare:
        say()
        for _, fname, _ in GENERATORS:
            other = os.path.join(a.compare, fname)
            same = os.path.exists(other) and md5(other) == md5(os.path.join(out, fname))
            say("compare %-17s %s" % (fname, "byte for byte the same" if same else "DIFFERENT"))
    with open(os.path.join(out, "refresh_report.txt"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(report) + "\n\n")
        for fname, added, removed, changed in full_lists:
            fh.write("== %s\n" % fname)
            for k in added:
                fh.write("+ %s\n" % k)
            for k in removed:
                fh.write("- %s\n" % k)
            for k, fields in changed:
                fh.write("~ %s: %s\n" % (k, ", ".join(fields)))
    print("\noutput: %s (report: refresh_report.txt)" % out)
    if a.promote:
        arch = os.path.join(TOOLS, "lib_archive", a.old_patch)
        os.makedirs(arch, exist_ok=True)
        for _, fname, _ in GENERATORS:
            cur = os.path.join(lib, fname)
            if os.path.exists(cur):
                shutil.copyfile(cur, os.path.join(arch, fname))
            shutil.copyfile(os.path.join(out, fname), cur)
            print("promoted %s (old copy in tools/lib_archive/%s/)" % (fname, a.old_patch))
        print("Now: run lib_compat.py and the root runner, and write the ledger entry.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
