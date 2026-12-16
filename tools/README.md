# tools/

Developer utilities. None of these run inside the game. They either rebuild
a `lib/` data module from Valve's game files, read a `debug.log` after a
match, or test the code offline.

All commands run from the repository root. The Lua tools want Lua 5.4
(`lua5.4` on Linux, `lua.exe` from a Lua 5.4 install on Windows), the
Python ones Python 3.

`lib/` and most of this folder are a copy of the shared lib as it stands in
the Bex & Bogg brain repository (`PirucaxD/bex-hero-brain`). Shared lib
changes are made there first and then copied here whole, never edited in
place, so the two copies stay comparable file by file.

## The test runner: `run_tests.lua`

```
lua5.4 tools/run_tests.lua
```

Loads the libraries in `lib/` against stubbed engine calls (no game needed)
and checks their behavior: the threat catalog, the save dispatcher, the
timing helpers, aiming, projectiles and more. A handful of checks compare
the catalog with the game's KV files and are skipped when `game_data/` is
not there (copy `%cheat_dir%\assets\data\*.json` into `game_data/` to run
them; the folder is git-ignored). Checks that read another hero's source
(Tinker, Lina, Bex) are skipped in this repository.

Two checks at the end read `Sniper/Sniper.lua` itself without running it:

- **Globals lint.** The file is compiled with `loadfile` and the bytecode is
  walked for every global it reads or writes. A new global fails the run,
  and so does a read of a name nobody defines, which is what a local used
  above its own `local` line looks like. The short `KNOWN` list holds the
  globals the file has today, each with its reason; when a fix clears one,
  the run asks for its entry to be deleted. Lua 5.4 only.
- **Reload list.** The `package.loaded` block at the top of `Sniper.lua`
  must clear every lib the file requires, except `lib.signal`.

## After a Dota patch: `patch_refresh.py`

```
python tools/patch_refresh.py --data "<cheat_dir>/assets/data"
python tools/patch_refresh.py --data "<cheat_dir>/assets/data" --promote --old-patch 7.42a
```

Copies the KV JSON to a scratch folder, applies the corrections in
`patch_overrides.json` (values the local snapshot gets wrong, each with the
reason), runs the four generators, and prints per file what was added,
removed and changed against `lib/`. `--promote` keeps the old files in
`tools/lib_archive/<old patch>/` and copies the new ones over `lib/`.

## Is my snapshot stale? `kv_watch.py`

```
python tools/kv_watch.py --data "<cheat_dir>/assets/data" --heroes sniper
```

Compares selected values in your KV files with Valve's live files on the
SteamDatabase GitHub mirror, and the newest patch in OpenDota's patch notes
with `data_patch` in `patch_overrides.json`. Read-only.

## The generators

Each accepts `--kv-dir <folder>` and `--out <file>`. The defaults are
`C:\Umbrella\assets\data` and the matching file in `lib/`.

| Generator | Writes |
|---|---|
| `gen_ability_data.py` | `lib/ability_data.lua` from `npc_abilities.json` |
| `gen_item_data.py` | `lib/item_data.lua` from `items.json` and `neutral_items.json` (plus a hand-curated `SAVE_GEOMETRY` table for save items) |
| `gen_unit_data.py` | `lib/unit_data.lua` from `npc_units.json` |
| `gen_hero_data.py` | `lib/hero_data.lua` from `npc_heroes.json` |
| `gen_anim_maps.py` | `_anim_maps_generated.lua`, the cast-animation maps (see below) |
| `gen_breaks_channel.py` | A draft of `lib/threat_data`'s `BREAKS_CHANNEL` table, checked against the brain's own list |
| `gen_coverage_report.py` | `COVERAGE_REPORT.md` and `COVERAGE_DATA.csv`: which heroes the threat catalog covers |

A generated file is never edited by hand. If a value is wrong, fix the
generator (or add a row to `patch_overrides.json`) and run it again.

`gen_anim_maps.py` writes the body of Sniper's own `register_anim_maps()`
to the scratch file `_anim_maps_generated.lua`; the body in
`Sniper/Sniper.lua` is then pasted from it by hand, keeping the
`Anim.Subscribe` and `Anim.RegisterParticle` tail. With `--kv-activities`
each row is keyed on the activity the game files give the spell, which is
the fix for rows that never match after a patch moves a cast animation.

## Publishing the threat catalog: `sync_threat_data_to_toolkit.py`

```
python tools/sync_threat_data_to_toolkit.py
```

Copies `lib/threat_data.lua` into a local clone of the public
`uczone-toolkit` repository, with that repository's style (no version tags,
no hero names in prose). Its two paths are set at the top of the file.

## Reading a match log: `parse_debuglog.lua`

```
lua5.4 tools/parse_debuglog.lua "<cheat_dir>/debug.log" --summary
lua5.4 tools/parse_debuglog.lua "<cheat_dir>/debug.log" --grep=starter
lua5.4 tools/parse_debuglog.lua "<cheat_dir>/debug.log" --modseen
```

Filters and summarizes the brains' structured log lines. `--modseen` lists
every modifier name seen, which is how unknown threat names get found.
`--aggression-report` and `--defense-report` read Sniper's `cast_outcome`
and `save_outcome` lines.

## `verify_scenarios.lua`

```
lua5.4 tools/verify_scenarios.lua bara_charge_1v1 "<cheat_dir>/debug.log"
```

Checks a log for the behaviors a demo game should show. UCZone has no
programmable demo runner, so the loop is: play the scenario, then run this
over the log. Run it with no argument for the list of scenarios.
