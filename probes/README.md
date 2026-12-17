# probes/

Measuring scripts for a lobby session. They are not part of the brain.

`SniperProbe.lua` runs beside `Sniper.lua` and only writes to the debug
log. It sends no orders, its order and key hooks always return true, and an
error inside it is logged and swallowed. Copy it into the framework's
scripts folder next to `Sniper.lua` for the session, and take it out
afterwards. Its switches sit at Heroes > Hero List > Sniper > Brain >
Lobby probes, all on by default.

The header of the file maps each probe group to the questions it answers.
After the session, `tools/verify_scenarios.lua <scenario>` checks the log
for each question's lines and prints them. `tools/check_probe.lua` tests
the script offline against a mock of the engine API.
