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

A few files here are this repository's own: `check_probe.lua`,
`r_gate_report.lua`, the scenarios in `verify_scenarios.lua`, and the two
Sniper checks at the end of `run_tests.lua`. Keep them when the shared lib
is copied over again.

None of these tools belong in the game's scripts folder: the framework
loads every `.lua` file it finds there.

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

## Demo and lobby checks: `verify_scenarios.lua`

```
lua5.4 tools/verify_scenarios.lua
lua5.4 tools/verify_scenarios.lua combo_dispatch_basic "<cheat_dir>/debug.log"
lua5.4 tools/verify_scenarios.lua q08_hook "<cheat_dir>/debug.log"
```

Checks a log for the lines a demo or lobby scenario should leave behind.
UCZone has no programmable demo runner, so the loop is: play the scenario,
then run this over the log. With no argument it lists the scenarios, each
with the first line of what to play.

Two families live in the file. The brain's regression scenarios
(`bara_charge_1v1`, `combo_dispatch_basic`, `combo_teamfight`, ...) hold
the log line that proves a fix, so a later build that stops writing it
fails loudly. The probe scenarios (`probe_boot`, `q01_rate` to
`q24_ally_disable`, `shot_distances`, `shot_steps`, `shot_barriers`,
`kill_refund`, `zone_ticks`, `zone_stack`, `zone_keep`, and the facts the
v7 playbook and the hot fixes asked for: `headshot_timing`,
`mask_of_madness`, `grenade_speed`, `charge_speed`, `tusk_snowball`,
`pounce_leash`) pair with `probes/SniperProbe.lua`: each checks that the
run produced the lines its question needs and prints them under the result.
A `count` line never fails. It is there for questions where
either outcome is the answer, such as whether the brain sees a Hook at all.
A `timeline` never fails either: it prints the lines of several events in
log order, so what the brain did can be read against what the probe saw
(`tusk_snowball` ends with one). A `between` line, also never failing,
takes three events and says for each line of the last whether a line of
the middle one came after the nearest line of the first before it:
`pounce_leash` asks it whether the brain saw Slark's leap between his
Pounce gesture and the leash.

This file holds Sniper's scenarios and differs from the Bex copy.

## Why Assassinate did not fire: `r_gate_report.lua`

```
lua5.4 tools/r_gate_report.lua "<cheat_dir>/debug.log"
lua5.4 tools/r_gate_report.lua --self-test
```

While the combo key is held, the starter and the teamfight tick log the
gates of the Assassinate decision on every evaluation. For the evaluations
where R was not picked, the report names the first closed gate in the
order `starter_tick` reads them (`r_block` from v6.15.289, what on the
target stops an R, then `r_danger` from v6.15.291, the aim safety test),
counts the ones where a single gate stood in the way, and for a lone
`r_kill=n` shows how far the kill was against the 100 HP overkill buffer
(`--buffer=N` tries another). It also counts holds that never saw R, heavy
starter refusals, `r_abort` reasons, fog snipes that held R, and each
`r_aim_hold` by combo and read. A dr line counts as R only with R ready and
nothing blocking it, and an `r_aim_hold` with `combo=dr` takes that back.
Idle starter lines are written at verbosity 3 only, and
`r_aim_hold` at 2, so run the brain at 3 for a full count.

## The lobby probe, offline: `check_probe.lua`

```
lua5.4 tools/check_probe.lua
lua5.4 tools/check_probe.lua --log=probe.log
```

Runs `probes/SniperProbe.lua` against a small mock of the engine API and
checks the lines it writes: every hook returns what the framework needs,
each probe group logs what its questions need, and an engine call that
throws or returns the wrong type costs a line of data, never the script.
`--log` writes the lines in the game's log format, so `verify_scenarios.lua`
can be tried on them before a lobby session.
