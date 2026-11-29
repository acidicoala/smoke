<!-- What belongs here: what users need to install, configure, and troubleshoot smoke. Build, architecture, and test content goes in docs/developing.md and docs/testing.md; rules for coding agents go in .claude/CLAUDE.md. -->

# ♨️ smoke

_Legit DLC ownership emulation for Steamworks._

smoke is a Zig reimplementation of [SmokeAPI](https://github.com/acidicoala/SmokeAPI), built on [pouch](https://github.com/acidicoala/pouch) and unit-tested throughout.

> **Status:** proxy mode and hook mode work in a real game on native Linux, in 32-bit and 64-bit builds. The Windows build passes its unit tests and has run in a real game through Proton; a run on native Windows is still pending. No release exists yet, so build smoke from source: see [docs/developing.md](docs/developing.md). The test record is in [docs/testing.md](docs/testing.md).

## ✨ Features

* `🔓` Emulate DLC ownership in legitimately owned games
* `🛅` Emulate Inventory item ownership
* `📄` Optional configuration
* `🐧` Support for 32-bit and 64-bit Windows and Linux systems
* `🎭` Self-load on Windows by posing as a system library, with no injector

## 📖 Introduction

### ❓ What is smoke?

smoke emulates Steamworks DLC ownership in games that you _legitimately_ own on Steam. It makes a game that uses the Steamworks SDK believe that you own its DLC. smoke does not change the rest of Steamworks, so multiplayer, achievements, and other features continue to work.

### ❔ Which games are supported?

smoke supports only games that use the Steamworks SDK to check DLC ownership. If the game folder contains no `steam_api.dll`, `steam_api64.dll`, or `libsteam_api.so`, the game is not supported. A game that uses Steamworks can still add its own checks, so first read the game's topic on the forum to learn if unlocking works.

Also keep these points in mind:

* smoke does not work with games that use third-party DRM, such as games from Ubisoft or Rockstar.
* smoke is unlikely to work with games that use Denuvo SecureDLC.
* smoke is unlikely to unlock anything in free-to-play games, because their servers keep the player data and do the checks.
* smoke does not work with games that use a different DLC check or additional ownership protection.
* smoke is unlikely to work with games that use an anti-cheat, because an anti-cheat usually detects changed files. Sometimes you can disable the anti-cheat, but then you usually lose online play.
* Some games make their DLC list from the folders on disk and never ask Steam. No unlocker changes the result in such a game.
* Some games include the DLC files in the base game. Other games download DLC files only after you buy the DLC. For those games, you must also get the DLC files and put them in the game folder.
* Some games have no DRM at all. Then smoke is not necessary: put the DLC files in the game folder.

## :shipit: Usage

> [!WARNING]
> Use smoke at your own risk. Its use breaks one or more terms of service, and Steam can permanently close your account.

Install smoke in the game folder as the instructions below tell you. After that, the game loads smoke each time it starts. smoke has **2** installation modes: _hook mode_ and _proxy mode_. smoke selects its mode from its own file name: a file named `steam_api`, `steam_api64`, or `libsteam_api` runs in proxy mode, and any other name runs in hook mode. On Windows you install hook mode in one of two ways: rename smoke to a system library that the game already loads (self-load), or load smoke with an injector.

### ↔️ Mode comparison

#### 🪝 Hook mode

- **Advantages**:
    - The game files stay unchanged, so the installation continues to work after a game update.
    - On Linux, one launch option works for 32-bit and 64-bit games.
- **Disadvantages**:
    - On Linux, you must set a Steam launch option.
    - On Windows, either rename smoke to a system library the game loads, or load it with an injector such as [Koaloader].

#### 🔀 Proxy mode

- **Advantages**:
    - The game always loads smoke.
- **Disadvantages**:
    - A game update can put the original library back, and then you must install smoke again.

On Linux, try hook mode first. If it does not work, try proxy mode. If neither works, read the [Troubleshooting](#-troubleshooting) section.

## 🛠 Installation instructions (🪟 Windows)

> [!NOTE]
> The Windows build has run through Proton but not yet on native Windows. These steps can change after the first native-Windows test.

To find the bitness of a game, open _Task Manager_ and go to the _Details_ tab. Right-click a column header, click _Select columns_, select _Platform_, and click _OK_. The _Details_ tab then shows the bitness of a running game.

In hook mode smoke keeps its own name and the game loads it. There are two ways to make the game load smoke: rename smoke to a system library that the game already loads, or use an injector. Try the self-load method first, because it needs no extra file.

### 🪝 Hook mode: self-load as a system library

smoke can stand in for one of these Windows system libraries: `version.dll`, `winhttp.dll`, or `winmm.dll`. It re-exports that library's functions and forwards them to the genuine copy in `C:\Windows\System32`, so the game keeps working while smoke loads.

1. Copy `smoke64.dll` or `smoke32.dll`, with the game's bitness, next to the game's `.exe` file.
2. Rename the copy to `version.dll`. Many games load `version.dll` from their folder. If the DLC do not unlock, try `winhttp.dll`, and then `winmm.dll`, instead.

Only one of the three names is needed. If none works, the game loads none of them from its folder; use the injector method below.

### 🪝 Hook mode with Koaloader

For a game that loads none of those system libraries from its folder, use an injector such as [Koaloader] to load smoke:

- Install Koaloader: put the Koaloader DLL that the game loads, with the game's bitness, next to the game's `.exe` file. For example, use `d3d11.dll` from `d3d11-64` for a 64-bit game that loads `d3d11.dll`.
- Put `smoke64.dll` or `smoke32.dll`, with the game's bitness, next to the game's `.exe` file.
- Koaloader loads only the unlocker names that it knows, and `smoke64.dll` is not one of them. So create `Koaloader.config.json` next to the game's `.exe` file, with this content. Replace `Game.exe` with the name of the game's `.exe` file, and use `smoke32.dll` for a 32-bit game:

```json
{
  "logging": false,
  "enabled": true,
  "auto_load": false,
  "targets": ["Game.exe"],
  "modules": [{ "path": "smoke64.dll", "required": true }]
}
```

### 🔀 Proxy mode

- Find `steam_api.dll` or `steam_api64.dll` in the game folder. Rename it to `steam_api_o.dll` or `steam_api64_o.dll`.
- Copy `smoke32.dll` or `smoke64.dll`, with the game's bitness, into the same folder.
- Rename the copy to `steam_api.dll` or `steam_api64.dll`, the name that the original had.

## 🛠️ Installation instructions (🐧 Linux)

### ✔️ Requirements

smoke needs only glibc, which every desktop Linux distribution includes. A 32-bit game needs the 32-bit glibc, for example `lib32-glibc` on Arch Linux. Steam also needs that package, so it is usually installed.

### 🪝 Hook mode

Linux has no DLL search order to exploit, but the `LD_PRELOAD` environment variable makes any program load a library. Steam uses it to load its overlay, and smoke uses it the same way.

1. Copy `libsmoke64.so` and `libsmoke32.so` into the root of the game's installation folder.
2. In the Steam _Library_, open the game's _Properties_. On the _General_ tab, set these _LAUNCH OPTIONS_:

```
LD_PRELOAD="./libsmoke64.so:./libsmoke32.so:$LD_PRELOAD" %command%
```

This one launch option works for 32-bit and 64-bit games. The loader skips the library with the wrong bitness. `$LD_PRELOAD` keeps the libraries that Steam preloads itself, so the Steam overlay continues to work.

Keep the paths relative. The loader splits `LD_PRELOAD` at each space and each colon, and it cannot escape either. So an absolute path into a folder such as `My Game` breaks. Steam starts the launch option in the game's installation folder, so `./` points there.

Some games ship a 32-bit and a 64-bit executable, and on a 64-bit system Steam starts the 64-bit one. To start the 32-bit one, name it before `; exit; %command%`:

```
LD_PRELOAD="./libsmoke32.so:$LD_PRELOAD" ./Game.x86; exit; %command%
```

> [!NOTE]
> The `; exit; %command%` at the end makes Steam start the game executable directly, outside the Steam Linux Runtime container.

### 🔀 Proxy mode

1. Find `libsteam_api.so` in the game folder and rename it to `libsteam_api_o.so`.
2. Copy `libsmoke64.so` or `libsmoke32.so`, with the bitness of that library, into the same folder.
3. Rename the copy to `libsteam_api.so`.

Some games ship one `libsteam_api.so` for each bitness, for example in `Plugins/x86` and `Plugins/x86_64`. Install smoke in each folder that the game uses.

## ⚙ Configuration

smoke needs no configuration. By default, it unlocks all the DLC that it can. To change this, for example to lock some DLC, put a `smoke.config.zon` file next to the smoke library. smoke reads the file each time the game starts.

The file uses [ZON](https://ziglang.org/documentation/master/#Zig-Object-Notation), Zig's data format, and allows `//` comments. Every option is optional. The annotated [smoke.config.zon](smoke.config.zon) in this repository shows every option with its default value.

| Option | Description | Type | Default |
|--------|-------------|------|---------|
| `logging` | Writes `smoke.log.jsonl` next to the smoke library. | Boolean | `false` |
| `default_app_status` | The status of any app or DLC without an override: `.unlocked`, `.locked`, or `.original` (Steam's real answer). | Enum | `.unlocked` |
| `override_app_status` | Per-app statuses, as `.{ .id = <AppID>, .status = <status> }` entries. These replace `default_app_status`. | List | `.{}` |
| `override_dlc_status` | Per-DLC statuses, in the same form. These replace the app status. | List | `.{}` |
| `auto_inject_inventory` | Adds all of the game's inventory items to ISteamInventory results. | Boolean | `true` |
| `extra_inventory_items` | Item definition IDs to add to the automatic set. | List | `.{}` |
| `extra_dlcs` | DLC to add for an app, beyond what Steam and the public list report. See [Games with many DLC](#-how-smoke-works-in-games-with-many-dlc). | List | `.{}` |

For example, this config unlocks everything except one DLC, and writes a log:

```zig
.{
    .version = 4,
    .logging = true,
    .override_dlc_status = .{
        .{ .id = 247295, .status = .locked },
    },
}
```

## 🎓 Extra info

### 🔑 How smoke works in games with many DLC

Some games first ask Steamworks for the list of all DLC, then check the ownership of each item. Steamworks lists only the DLC that the user owns, and at most 64 that the user does not own. So smoke adds the DLC from the Steam store. The store lists only DLC that have a store page, so DLC such as pre-order bonuses are missing. For those, smoke also reads a [list of extra DLC](https://github.com/acidicoala/public-entitlements/blob/main/steam/v2/dlc.json) that people keep up to date on GitHub. Thus smoke can unlock all DLC with no config file. If a game still misses some DLC, add them with the `extra_dlcs` option.

## 🔧 Troubleshooting

### 🔐 DLCs are not unlocked

There are many reasons why DLC can stay locked. In some games, unlocking is not possible because the game keeps its state online. In other games, it is possible only after you deal with the game's own checks. To learn more, read the game's topic in [the forum].

If unlocking is possible in the game, make sure that smoke is installed correctly:

1. Put a `smoke.config.zon` with `.logging = true,` next to the smoke library.
2. Start the game. smoke writes `smoke.log.jsonl` next to the smoke library.
3. If there is no log file, smoke did not load, so the installation is not correct. If there is a log file, include it when you ask for help.

In proxy mode, make sure that the smoke library has exactly the original's name and is in the original's folder. The original must have `_o` added to its name. The second character is the letter `o` (for "original"), not the digit zero `0`.

In hook mode on Linux, make sure that the launch option uses `./` paths and that both libraries are in the root of the installation folder. If the launch option also sets other variables, keep `$LD_PRELOAD` at the end of the `LD_PRELOAD` value.

In hook mode on Windows, make sure that the game loads the DLL that you picked, whether you renamed smoke to a system library or picked a Koaloader DLL. Not all games load `version.dll`, `winhttp.dll`, or `winmm.dll` from their folder. Use [Process Monitor] to see which DLLs the game tries to load from its folder, then rename smoke to one of those (if smoke supports it) or pick a matching Koaloader DLL.

### 💥 The game is crashing

Turn on logging as described above and start the game again. The last lines of `smoke.log.jsonl` show how far smoke got. Include the log when you report the crash.

## 🏗️ Building from source

See [docs/developing.md](docs/developing.md) for the requirements, the build commands, and how smoke works inside. See [docs/testing.md](docs/testing.md) for the unit tests and for tests in a real game.

## 🤝 Contributing

This is a read-only mirror. GitHub Issues and pull requests are not accepted; report bugs or request features on the [cs.rin.ru forum](https://cs.rin.ru/forum/viewforum.php?f=10), and fork the code to change it. See [CONTRIBUTING.md](CONTRIBUTING.md).

## 📚 Acknowledgments

smoke uses these open source projects:

- [acidicoala/pouch](https://github.com/acidicoala/pouch)
- [zyantific/zydis](https://github.com/zyantific/zydis) (through pouch)

## 📜 License

Public domain, under the [SQLite Blessing](https://spdx.org/licenses/blessing.html). See [LICENSE.md](LICENSE.md).

[Koaloader]: https://github.com/acidicoala/Koaloader
[the forum]: https://cs.rin.ru/forum/viewforum.php?f=10
[Process Monitor]: https://docs.microsoft.com/en-us/sysinternals/downloads/procmon
