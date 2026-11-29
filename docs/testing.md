<!-- What belongs here: every way smoke is tested — unit tests, runs in a real game, and the end-to-end suite. The record of runs in real games names the games, so it goes in private/testing.md. Build and architecture content goes in developing.md. -->

# Testing smoke

smoke has three levels of tests:

- **Unit tests** check every decision and parser, and run in CI on all four targets.
- **Tests in a real game** prove that smoke loads, forwards the `steam_api` functions, and unlocks DLC in a real process. They need a signed-in Steam client, so they do not run in CI.
- **The end-to-end suite** is a Steamworks client that checks smoke's answers for known configs. It needs a signed-in Steam client too, so it does not run in CI.

## 🧪 Unit tests

```sh
zig build test                             # host target
zig build test -Dtarget=x86-linux-gnu      # 32-bit Linux, on a host with 32-bit glibc
```

CI runs the suite natively on `x86_64-linux-gnu`, `x86-linux-gnu`, `x86_64-windows`, and `x86-windows`. It also runs the `x86_64-windows` suite under Wine on Linux.

`zig build test` runs three test roots: the core module from [src/core/lib.zig](../src/core/lib.zig), the proxy from [src/root.zig](../src/root.zig), and [tests/library.zig](../tests/library.zig), which imports the core by name, as an embedding project does. A `test` block runs only if its file is in its module's import graph. So when you add a source file, import it from real code or with `_ = @import(...)` in the `test` block of that root. If you do not, its tests never run, and nothing reports it.

Also run `zig build`, not only `zig build test`. The self-hosted backend analyzes only the declarations that a `test` block reaches. So a broken declaration on a path that no test reaches can pass `zig build test` and fail a real build. This once hid two API changes in Zig 0.16. `build.zig` now makes the `test` step also compile the library, which closes most of this gap. Still, cross-compile all four targets before you call a change done.

## 🎮 Tests in a real game

`./gametest` does all the work for a run in a real game, so a run needs no person:

```sh
./gametest <game> proxy [--no-launch]   # put smoke in place of the game's Steamworks library, then launch
./gametest <game> hook [--loader <dll>] # copy smoke beside the game and print the launch option (--loader: Koaloader, for a Windows game)
./gametest <game> self-load [<dll>]     # Windows game: copy smoke beside the .exe as a system DLL it loads (version, dinput8, dxgi)
./gametest <game> original              # undo proxy, hook or self-load: restore the genuine library, remove smoke and Koaloader
./gametest <game> log [--check]         # read smoke.log.jsonl; --check compares it with the expected observations
./gametest <game> option [<value>]      # set the game's Steam launch option; no value clears it
./gametest <game> compat [<tool>]       # force a Steam Play tool, such as proton-stable; no value clears it
./gametest <game> run [--timeout <s>] [--keep]   # start the game, wait for smoke's DLC decisions, report, stop the game
./gametest <game> stop                  # stop the game's processes
```

`<game>` is a Steam AppID (`480`) or part of the installed name (`spacewar`). `gametest` reads Steam's library index, so it finds the game in any library folder. It installs into every Steamworks library that the game ships, and it selects the 32-bit or 64-bit artifact from the header of each library. Build the matching artifacts first: `zig build -Dtarget=x86_64-linux-gnu` and `-Dtarget=x86-linux-gnu`, or the Windows targets for a Proton title.

Build in `Debug` (the default) for these runs. The Debug build has no update check, so the log stays quiet and the run stays offline.

**Safety.** Before an install, `proxy` stops if an image in the game imports a `steam_api` name that smoke does not export. Such an image can be the executable or a plugin, such as Unity's `libCSteamworks.so`. The loader binds those names before smoke runs, so such a game would fail to load with no log to read. `gametest` never renames a file onto an existing `_o` backup, and it deletes only a file that it identifies as smoke by content. All modes are idempotent. `proxy` or `original` recovers a run that stopped between the rename and the copy.

**Hook mode.** `hook` copies both Linux builds into the install folder and prints this launch option: `LD_PRELOAD="./libsmoke64.so:./libsmoke32.so:$LD_PRELOAD" %command%`. Steam's runtime helper processes inherit the variable too, so the log contains several `initializing` lines. Only the game process continues and loads Steam.

**Reading the log.** `log --check` reports these items:

- the banner and the bitness
- the mode
- the `CreateInterface` detour
- the swapped vtable entries
- the source of the AppID
- whether any DLC changed from not owned to owned

For an interactive view, [tools/lnav/smoke_log.json](../tools/lnav/smoke_log.json) teaches [lnav](https://lnav.org) the log format:

```sh
lnav -i tools/lnav/smoke_log.json   # once
lnav /path/to/smoke.log.jsonl
```

In lnav, `;SELECT src, msg, count(*) AS n FROM smoke_log GROUP BY src, msg ORDER BY n DESC` shows each distinct record once. A callback in a loop then shows as one row with a very high count.


**Picking a game.** The game must ask Steam about its DLC. A good candidate has DLC with no depots in its app manifest. Such a game ships the DLC content in the base install, so the license check is the only gate. A game that makes its DLC list from folders on disk never asks Steam, and no unlocker changes it. If you own every DLC, set `override_dlc_status` to `.locked` for one of them. That DLC must then disappear.

**The test record.** The record names the games, and which games the developer owns is private. So the record is in `private/testing.md`, which lives only in the private monorepo (see "Private data" in [developing.md](developing.md)). For each target, it gives the game, the setup, the launch option, and the date of the last run that passed. Update the date when a run passes.

## 🐧 Linux runs

| Target | Setup | Steam launch option |
| --- | --- | --- |
| 64-bit proxy | `./gametest <game> proxy` | none |
| 64-bit hook | `./gametest <game> hook` | `LD_PRELOAD="./libsmoke64.so:./libsmoke32.so:$LD_PRELOAD" %command%` |
| 32-bit proxy | `./gametest <game> proxy` | `./<32-bit executable>; exit; %command%` |
| 32-bit hook | `./gametest <game> hook` | `LD_PRELOAD="./libsmoke32.so:$LD_PRELOAD" ./<32-bit executable>; exit; %command%` |

On a 64-bit system Steam always starts the 64-bit build of a game that ships both, so a 32-bit run names the 32-bit executable in the launch option.

For each run:

1. Build both Linux targets, because `gametest` installs into every Steamworks library of the game.
2. Run the setup command, and set the launch option in Steam.
3. Start the game from Steam, wait until it has asked about its DLC, and quit.
4. Run `./gametest <game> log --check`. Every row must pass, and the DLC that the account does not own must change to owned.
5. Clear the launch option, and run `./gametest <game> original`.

**Running without a person.** Each run is a few `gametest` commands, and none of them needs input in the game:

```sh
zig build -Dtarget=x86_64-linux-gnu && zig build -Dtarget=x86-linux-gnu
./gametest <game> proxy --no-launch       # or: ./gametest <game> hook
./gametest <game> option '<launch option from the table, or nothing>'
./gametest <game> run                     # every row must pass, and the DLC must change to owned
./gametest <game> original
./gametest <game> option                  # clear the launch option
```

What the commands do for you:

- `option` and `compat` change the setting on the running Steam client, through the Chromium DevTools port of Steam's UI. They call the functions that the game's Properties dialog calls (`SteamClient.Apps.SetAppLaunchOptions` and `SpecifyCompatTool` in the `SharedJSContext` page), and read the value back to confirm it. Steam then writes `localconfig.vdf` or `config.vdf` itself, so no restart is needed. Editing those files while Steam runs does not work: Steam reads them only at start-up, and writes its own copy back over any edit.
- Steam opens the DevTools port (`127.0.0.1:8080`) only when the empty file `.cef-enable-remote-debugging` is in its folder at start-up. When the port is closed, `option` and `compat` create that file and fall back to one restart: they stop Steam, edit the file, and start Steam again. They find the signed-in account folder under `userdata/` from `config/loginusers.vdf`, keep the first original as `<file>.bak`, and wait until Steam has signed in (`logs/connection_log.txt` gets the line `RecvMsgClientLogOnResponse() : processing complete`). From then on the port is open on every start. While it is open, any local process can run JavaScript in the Steam client; delete the file and restart Steam to close it.
- The game needs an entry in `localconfig.vdf` for the restart path, which Steam writes once the game has run.
- `run` deletes old logs, starts the game with `steam://rungameid/<id>` as a click on Play does, and waits until smoke logs a DLC decision. Then it prints the smoke, Steamworks, and overlay libraries in the game's memory, prints `log --check`, and stops the game. `--keep` leaves the game running for a look in the game; `stop` ends it later.
- `run` finds a native game process by its executable in the install folder. Under Proton every process runs Wine's loader, so it matches the process name instead, which the kernel cuts to 15 bytes (`LongGameName.ex` for `LongGameName.exe`). Do not stop a game with `pkill -f <name>`: the pattern also matches the shell that runs the command.

A 32-bit run starts the game outside the Steam Linux Runtime container, because `exit` ends the launch shell before `%command%` runs.

**Overlay.** The hook launch option keeps what Steam preloads, such as the overlay, through `$LD_PRELOAD`. To see which libraries a run loaded, read `/proc/<pid>/maps` of the game process while the game is open.

## 🪟 Windows runs

All four legs have passed on native Windows. The Proton runs use the same Windows builds and setup.

| Target | Setup |
| --- | --- |
| 64-bit proxy | rename `steam_api64.dll` |
| 64-bit hook | Koaloader `version-64/version.dll` and `smoke64.dll` beside the `.exe` |
| 32-bit proxy | rename `steam_api.dll` |
| 32-bit hook | Koaloader `version-32/version.dll` and `smoke32.dll` beside the `.exe` |

Pick games that ask Steam about their DLC at startup, so that a run needs no input in the game. Windows loads a DLL from the game folder before the system one, so the hook legs need no launch option.

**Running with gametest.** `gametest` runs on a Windows host too — it finds Steam under `Program Files`, reads the library index, and enumerates a game's processes and loaded modules with Toolhelp (`SNAPMODULE32`, so it sees a 32-bit game's modules from a 64-bit host). It drives the proxy leg end to end: `zig build gametest`, then `./gametest <game> proxy --no-launch`, `./gametest <game> run`, and `./gametest <game> original` (the `./gametest` wrapper is bash, so run it under Git Bash, or run `zig-out\tools\gametest.exe` directly). The `hook` and `self-load` modes still print a Proton `WINEDLLOVERRIDES` launch option, so on native Windows the hook legs are still set up by hand, per the table.

For each run:

1. Build the matching artifact: `zig build -Dtarget=x86_64-windows` or `zig build -Dtarget=x86-windows`.
2. Install smoke:
    - **Proxy:** rename `steam_api64.dll` (or `steam_api.dll`) to `steam_api64_o.dll` (or `steam_api_o.dll`). Then copy `smoke64.dll` (or `smoke32.dll`) in its place under the original name.
    - **Hook:** put the Koaloader DLL and `smoke64.dll` (or `smoke32.dll`) next to the game's `.exe` file, with this `Koaloader.config.json`. Use the game's executable name, and the smoke DLL of its bitness:

      ```json
      {
        "logging": true,
        "enabled": true,
        "auto_load": false,
        "targets": ["Game.exe"],
        "modules": [{ "path": "smoke64.dll", "required": true }]
      }
      ```
3. Put a `smoke.config.zon` with `.logging = true,` next to the smoke DLL.
4. Start the game from Steam, wait for its first screen, and quit.
5. Check the run with `./gametest <game> log --check`, or read `smoke.log.jsonl` next to the smoke DLL by hand for these lines:
    - `smoke v… initializing [64-bit]` (or `[32-bit]`)
    - `detected proxy mode` (or `detected hook mode`)
    - `steamclient: CreateInterface detoured`
    - `hooked …` lines for the vtable entries
    - at least one `steam: false, reported: true` decision for a DLC that you do not own
6. Undo the install: restore the `_o` file, or remove the Koaloader DLL, its config, and smoke.

Notes for the first Windows run:

- `gametest`'s import check reads PE images too, so `proxy` refuses a game that imports a `steam_api` name that smoke does not export.
- Some Unity games ship a 32-bit `steam_api.dll` inside the `x86_64` plugin folder. Use the DLL's header to find its bitness, not the folder name.
- The Steam overlay is `GameOverlayRenderer64.dll` (or `GameOverlayRenderer.dll`) in the Steam folder, such as `C:\Program Files (x86)\Steam`. Under Proton, the 64-bit hook run loaded `GameOverlayRenderer64.dll`, so smoke in hook mode keeps the overlay there. A 32-bit game under Proton never loads `GameOverlayRenderer.dll`, with smoke or without it, and gets only the Linux `gameoverlayrenderer.so`: Steam's Linux install has only `GameOverlayRenderer64.dll`, so Proton copies only that one into a prefix. On native Windows, both overlays load into the game: the 64-bit hook run loads `GameOverlayRenderer64.dll`, and a 32-bit game loads `GameOverlayRenderer.dll`. Caveat when you check this: a 64-bit `tasklist` cannot list a 32-bit process's modules, so it reports a false negative for a 32-bit game. Inspect a 32-bit game with a 32-bit-aware method instead — on Windows, a Toolhelp `SNAPMODULE32` snapshot.
- A `version.dll` in the game folder that is not Koaloader, such as an old SmokeAPI install, loads before Koaloader on native Windows. Remove it before a run, or use another Koaloader DLL that the game imports.

## 🍷 Proton runs

The Windows build also runs in a Linux game through Proton. `gametest proxy` installs the Windows artifacts for a Proton title. `LD_PRELOAD` cannot load a Windows DLL, so hook mode under Proton needs a loader DLL and a `WINEDLLOVERRIDES` launch option instead.

| Target | Setup | Steam launch option |
| --- | --- | --- |
| 64-bit proxy | `./gametest <game> proxy` | none |
| 64-bit hook | `./gametest <game> hook --loader <Koaloader>/version-64/version.dll` | `WINEDLLOVERRIDES="version=n,b" %command%` |
| 32-bit proxy | `./gametest <game> proxy` | none |
| 32-bit hook | `./gametest <game> hook --loader <Koaloader>/version-32/version.dll` | `WINEDLLOVERRIDES="version=n,b" %command%` |
| self-load | `./gametest <game> self-load [<dll>]` | `WINEDLLOVERRIDES="<dll>=n,b" %command%` |

A game that also has a Linux build needs a forced Steam Play tool. To switch it to Proton, run `./gametest <game> compat proton-stable`. This sets "Force the use of a specific Steam Play compatibility tool" in the game's properties. Steam then replaces the Linux build with the Windows build when the game next starts, so give the first `run` a longer `--timeout`, such as 900. `./gametest <game> compat` switches back to the Linux build in the same way. Before the first Windows run of a Unity game, remove the Linux plugin folders `<Name>_Data/Plugins/x86` and `x86_64`. Steam keeps them when they still hold a `smoke.config.zon`, and Unity then looks for its plugins there and quits after a few seconds.

Fake key presses did not reach a game under Proton: XTest from Linux and `SendInput` from inside Wine both failed. So to look at the DLC in a game that waits for a key, use `run --keep` and ask a person to press the key.

**Hook mode under Proton.** [Koaloader](https://github.com/acidicoala/Koaloader) is a set of proxy DLLs that load other DLLs. `hook --loader <dll>` takes one of them, and it must match the game's bitness and be a DLL that the game loads at startup. For example, a game whose executable imports `VERSION.dll` uses `version-32/version.dll` or `version-64/version.dll`. A Unity executable may import only `UnityPlayer.dll`, so `hook` also accepts a loader DLL that a DLL beside the executable imports. `hook` also accepts a delay import, which the game loads on the first call into it. A packer such as SteamStub DRM reduces the import table to `KERNEL32.dll` but leaves the delay imports readable. When `hook` refuses a loader DLL, it lists the Koaloader DLLs beside it that match an import or a delay import of the executable. `hook` skips Unity's crash handlers, which import system DLLs too. `hook` then puts these files next to the executable:

- Koaloader's DLL
- `smoke32.dll` or `smoke64.dll`, from the executable's bitness
- `smoke.config.zon` with logging on
- `Koaloader.config.json`, which loads smoke for that executable only, with `auto_load` off

It prints the launch option, which makes Wine load the DLL in the game folder before its own: `n,b` means native first, then builtin. `original` removes the files again: a DLL only when it contains the string `Koaloader`.

Wine can take a system DLL from `system32` even with the override: in one game, Koaloader's `version.dll` did not load. Then use a DLL that the game loads through the normal search order, such as a delay import. Koaloader's `dinput8-64/dinput8.dll` with `WINEDLLOVERRIDES="dinput8=n,b" %command%` worked for a game that delay-imports `DINPUT8.dll`.

**Self-load under Proton.** `self-load` installs hook mode with no Koaloader. It copies `smoke32.dll` or `smoke64.dll` beside the executable under the name of a system DLL that the executable loads, and writes `smoke.config.zon`. `<dll>` is `version`, `dinput8` or `dxgi`, the names that the Windows build poses as. Without it, `self-load` takes the first of them that the executable imports or delay-imports, and it picks the build from the executable's bitness. It refuses a file of that name that is not smoke, such as Koaloader from `hook`, so run `original` first. It prints the launch option, as `hook` does. The same rule applies as for Koaloader: Wine can take a system DLL from `system32` even with the override, so prefer a delay import. `original` removes such a file only when it is smoke.

**A game with many DLC.** Such a game may never ask about a DLC ID directly. It calls `GetDLCCount`, and then `BGetDLCDataByIndex`, `BIsSubscribedApp` and `BIsDlcInstalled` for each index, and it can read the full list several times before its title screen. So a DLC that is not in the list does not exist for the game. Steam lists at most 64 DLC that the account does not own, so smoke must give the rest. A save that once had DLC can show a dialog whenever the owned set changes, so keep smoke active between runs of such a game.

## 🔬 End-to-end suite

```sh
zig build e2e                              # 64-bit Linux
zig build e2e -Dtarget=x86-linux-gnu       # 32-bit Linux, on a host with 32-bit glibc
zig build e2e -Dtarget=x86_64-windows -Dproton=<path to the proton script>   # 64-bit Windows, through Proton
zig build e2e -Dtarget=x86-windows -Dproton=<path to the proton script>      # 32-bit Windows, through Proton
```

The suite needs a running, signed-in Steam client. Most fixtures start a Steam session for AppID 480 (Spacewar), which is free, so any account can run them. A fixture that needs other real data acts as a real game with that game's AppID, and the account needs a license for that game (family sharing counts): Steam refuses a session for an app without one (`ConnectToGlobalUser failed`). The game does not need to be installed. Friends see you as playing each game for a moment during its fixture, unless you mark the game as private in your Steam library. The games other than Spacewar are private data: the build reads them from `private/e2e.zon`, and without that file their fixtures do not run.

A run in a real game tests only what the game happens to ask, and the answers depend on what the account owns. The suite asks fixed questions instead. [e2e/main.zig](../e2e/main.zig) is a small Steamworks client. Each fixture in [e2e/fixtures.zig](../e2e/fixtures.zig) holds a `smoke.config.zon` and the answers that the config must produce. smoke reads its config once per process, so `zig build e2e` runs the client once for each fixture, in sequence. Each run gets its own folder in the build cache, laid out like a game folder in proxy mode:

- smoke as `libsteam_api.so` (`steam_api.dll` or `steam_api64.dll` on Windows)
- the genuine library with `_o` added to its name, from [e2e/steamworks_sdk_165](../e2e/steamworks_sdk_165), the redistributables of Steamworks SDK 1.65
- the fixture's `smoke.config.zon`, with logging on
- `steam_appid.txt` with AppID 480

The client calls `SteamAPI_InitFlat`, gets `ISteamApps` and `ISteamUser` through `SteamInternal_FindOrCreateUserInterface`, and asks about Spacewar's two DLC, 447130 and 110902. All calls go through smoke's forwarders, as a game's calls do. When a check fails, the output names the fixture's `smoke.log.jsonl`.

| Fixture | Config | Expected result |
| --- | --- | --- |
| `locked` | `default_app_status = .locked` | both DLC not owned |
| `unlocked` | `default_app_status = .unlocked` | both DLC owned |
| `dlc-override` | `.unlocked`, and 447130 `.locked` | a DLC override beats the default |
| `app-override` | `.locked`, app 480 `.unlocked`, and 110902 `.locked` | an app override beats the default, and a DLC override beats the app override |
| `app-id-from-steamclient` | `.locked`, and app 480 `.unlocked` | both DLC owned, so smoke found AppID 480 through steamclient |
| `original` | `default_app_status = .original` | both DLC not owned: smoke returns Steam's answer, and Spacewar's DLC are test items that no account can buy |
| `steamclient017` | `.locked`, and 447130 `.unlocked` | the same decisions through the path of older games: `SteamInternal_CreateInterface("SteamClient017")`, `GetISteamApps` for `STEAMAPPS_INTERFACE_VERSION008`, and direct vtable calls |
| `inventory-extra` | `auto_inject_inventory = false`, and two `extra_inventory_items` | `GetAllItems` gives a result that ends with the two items, each a single unit whose item ID is its definition, and `CheckResultSteamID` accepts a Steam ID that is not the player's |
| `inventory-auto` | `auto_inject_inventory = true`, as the `inventory` game of `private/e2e.zon` | the client loads the game's real item definitions, as the game does, and `GetAllItems` gives a result that holds one item for each of them. smoke must count them in the count pass already, so that the game's buffer holds them |
| `game-server` | `.unlocked`, and 110902 `.locked` | the client also starts a game server in its own process, as a listen server does: `SteamInternal_GameServer_Init_V2`, `SetProduct`, `SetModDir`, `SetGameDescription`, `SetDedicatedServer`, and `LogOnAnonymous`. The server starts an auth session with a ticket of the client. Then `ISteamGameServer::UserHasLicenseForApp` gives "has license" for 447130 and "does not have license" for 110902 |
| `auth-session` | `.unlocked`, and 110902 `.locked` | with an auth session, `UserHasLicenseForApp` gives "has license" for 447130 and "does not have license" for 110902 |
| `many-dlc` | `.unlocked`, as the `many_dlc` game of `private/e2e.zon` | the client walks the DLC list 3 times, as such a game can do: `SteamInternal_FindOrCreateUserInterface` for `STEAMAPPS_INTERFACE_VERSION008`, `GetDLCCount`, then `BGetDLCDataByIndex`, `BIsSubscribedApp` and `BIsDlcInstalled` for each index, through the vtable. Each walk gives the same list of at least `min_count` DLC, each one available, subscribed and installed, and listed once. The list holds each DLC of `contains`, such as one that Steam leaves out of its own list. |
| `dlc-cache` | `.unlocked`, as the `many_dlc` game | two runs in one folder. The first run walks the list once, so smoke fetches the DLC lists and writes its cache. The second run cannot reach the hosts of the DLC lists, and the walk must still give at least `min_count` DLC with each DLC of `contains`. smoke's log of the second run must show that both lists failed and that the cache served the DLC |
| `dlc-list` | `.unlocked`, 110902 `.locked`, and an `extra_dlcs` entry for 480 | `GetDLCCount` and `BGetDLCDataByIndex` give Steam's two DLC followed by the extra one, and each "available" flag follows the config |

Each fixture checks `BIsDlcInstalled`, `BIsSubscribedApp`, and `UserHasLicenseForApp` for both DLC. Steam answers `UserHasLicenseForApp` only for a Steam ID with an auth session. Without one, the client gets `NoAuth`, and smoke passes it through unchanged. The `auth-session` fixture gets an auth ticket for the client's own Steam ID and starts a session with it, and then Steam answers at once. Steam keeps a session for a while after the process exits, and a later fixture would then get real answers instead of `NoAuth`. So `auth-session` ends its session and cancels its ticket before it shuts down, and it runs last. The `game-server` fixture starts its auth session on the server, not on the client, so the client's own `UserHasLicenseForApp` still gets `NoAuth`. It also ends the session and cancels the ticket, and it runs just before `auth-session`. The fixtures run one at a time, so the server takes the fixed ports 27115 and 27116. Steam logs an anonymous server on in about 1 to 20 seconds.

Steam can report 0 DLC right after the session starts, before it loads the app's DLC data. So the `dlc-list` fixture calls `SteamAPI_RunCallbacks` for up to 5 seconds until all the expected entries arrive, as a game's frame loop would.

The genuine library sets `SteamAppId` from `steam_appid.txt` during init, so smoke normally reads the AppID from that variable. The `app-id-from-steamclient` fixture removes the variable after init, before smoke's first decision, so smoke must ask steamclient.

**The offline run.** A fixture with `offline_rerun` runs a second time in the same folder, with the argument `offline`. The build runs it with `raw.githubusercontent.com` and `store.steampowered.com` sent to 127.0.0.1, where nothing answers. A network namespace would also cut the client from the Steam client, so the build uses `unshare` for a user and mount namespace instead, and bind-mounts its own `/etc/hosts` there. It also bind-mounts an `/etc/nsswitch.conf` that reads that file first: the system file can ask systemd-resolved before it reads `/etc/hosts`. `mount` needs root in the namespace, but Wine refuses to run as root, so the client runs in a nested namespace that maps the real user back. The block covers Wine's WinHTTP too, because Wine resolves host names through the same files.

**Hook mode.** A fixture with `hook` also runs in hook mode, once for each variant, each in its own folder. The folder holds smoke under its own name and the genuine library under the Steamworks name, without `_o`. These fixtures are `unlocked`, `inventory-extra`, `dlc-list` and `game-server`. In the `late` variant, `game-server` starts its server after smoke loads, so it tests late injection for the client's interfaces only. smoke's late injection asks steamclient again for the client's interfaces, on user 1 and pipe 1. A game server has its own user and pipe, so a server that runs before smoke loads keeps its interface unhooked. The variants are:

- `preload`: smoke loads before the genuine library. On Linux the client sets `LD_PRELOAD` and starts itself again. On Windows the client loads smoke first, as a loader DLL does.
- `linked`: as `preload`, but the client links `libsteam_api.so` directly, as some games do. Linux only, because a Windows client that links the DLL cannot load smoke before it.
- `late`: the client loads smoke after `SteamAPI_InitFlat`, when it already holds its interfaces. smoke must find and hook these existing instances.

**Older SDKs.** A game ships the `steam_api` library of its own SDK, and each SDK asks steamclient for its own interface versions, on its own entry path. So `locked`, `unlocked` and `dlc-list` also run with the genuine library of four older SDKs, in proxy mode and in the `preload` and `late` variants. The libraries are in `e2e/steamworks_sdk_<version>`. Each SDK stands for one pair of entry path and vtable layout of the hooked functions:

| SDK | Entry path | Interface versions |
| --- | --- | --- |
| 1.12 | `SteamAPI_Init`, then the exported `SteamApps()` and `SteamUser()` | `SteamClient010`, `STEAMAPPS_INTERFACE_VERSION004`, `SteamUser014` |
| 1.31 | the same as 1.12 | `SteamClient016`, `STEAMAPPS_INTERFACE_VERSION006`, `SteamUser017` |
| 1.42 | `SteamAPI_Init`, then `SteamInternal_CreateInterface` and the ISteamClient accessors | `SteamClient017`, `STEAMAPPS_INTERFACE_VERSION008`, `SteamUser019` |
| 1.58a | `SteamAPI_InitSafe`, then `SteamInternal_FindOrCreateUserInterface` | `SteamClient020`, `STEAMAPPS_INTERFACE_VERSION008`, `SteamUser023` |

The client calls these interfaces through the vtable, at the ordinals of smoke's [interface lookup](developing.md). It reads the slot at each call, as a game's code does, so a call after a late smoke loads reaches smoke's hook. Without an auth session, `UserHasLicenseForApp` gets an ID that is not the player's: a vtable call that returns a `CSteamID` uses a hidden pointer under MSVC and on 32-bit Linux, so the client does not ask for its own ID. Steam answers `NoAuth` for both. SDK 1.12 runs on Windows only. It has no 64-bit Linux library, and its 32-bit one cannot find the Steam client, with smoke or without it. The SDKs before 1.12 have only a 32-bit Windows library and no `GetDLCCount`.

**Windows through Proton.** A Windows target runs each fixture with `proton run`. Proton's `lsteamclient` connects the Windows client to the Linux Steam client, so the suite tests the Windows build of smoke against a real Steam session. The Proton script's path also gives the Steam folder (the part before `/steamapps/`), unless `STEAM_COMPAT_CLIENT_INSTALL_PATH` is set. The runs share one Wine prefix in `.zig-cache/e2e-proton`. Proton creates it on the first run, which takes longer. The Windows client differs from the Linux client in these ways:

- It is a GUI program, so Wine opens no console window for it. `proton run` drops its output, so it writes its report to `e2e.out` in the fixture's folder, and the build prints that file.
- It sets `SteamAppId` itself, because the Windows library looks for `steam_appid.txt` next to the executable, which is in the build cache.

**Not covered:**

- Windows outside Proton. The Windows build runs here only under Proton.
