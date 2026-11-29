<!-- What belongs here: how to build smoke and how it works inside — its architecture and the runtime constraints that real games revealed. Test commands and test records go in testing.md; short rules that a coding agent must follow on every change go in ../.claude/CLAUDE.md. -->

# Developing smoke

## ✔️ Requirements

- **Zig**, the version pinned through `minimum_zig_version` in [build.zig.zon](../build.zig.zon).
- [pouch](https://github.com/acidicoala/pouch), the foundation library. `build.zig.zon` declares how `zig build` resolves it, and a plain build needs no account, token, or special access. A sibling `../pouch` checkout is needed only for `-Ddev-pouch` (see below).

## 👨‍💻 Commands

```sh
zig build                                  # build the proxy library (smoke64 / smoke32)
zig build test                             # build and run the unit-test suite
zig build -Dtarget=x86_64-windows          # cross-compile a specific target
zig build -Ddev-pouch                      # build against the sibling ../pouch checkout
zig fmt --check --exclude zig-pkg .       # verify formatting
zig build lint                             # run zlinter over src/, tools/, and e2e/
zig build interface-lookup -- <sdk.zip>... # merge SDK headers into res/interface_lookup.json
zig build setup-hooks                      # enable the git hooks in this clone
```

`zig build lint` runs zlinter, which checks the syntax tree and uses ZLS for semantic rules. Any finding fails the build, at `warning` severity as well as at `error` severity. A TODO comment fails it too: open work goes in the issue tracker. The rule set is in [build.zig](../build.zig), and a `zlinter.zon` file in `tools/` and in `e2e/` relaxes three rules for the dev code there. The pre-commit hook runs `zig fmt --check` and `zig build lint`. It does not run the test suite.

The artifacts are `zig-out/bin/smoke64.dll` / `smoke32.dll` on Windows and `zig-out/lib/libsmoke64.so` / `libsmoke32.so` on Linux. Their names differ from the Steamworks names on purpose, so that a proxy install must rename them.

smoke declares pouch in `build.zig.zon`, so a plain checkout of this repository builds on its own. When you change both libraries together, pass `-Ddev-pouch`, and the build reads the sibling `../pouch` working tree instead of what `build.zig.zon` declares.

The production targets are **Windows x64** and **Linux x64**. CI builds and tests `{x86_64,x86}-{windows,linux-gnu}`.

Linux builds default to **glibc**, the ABI that games link against. A musl build still compiles, but the library then records `NEEDED: libc.so`, and no glibc game process can load it.

See [testing.md](testing.md) for the unit suite and for tests in a real game.

## 🔒 Private data

Committed files hold no personal data of the developer in the parts that ship publicly. For example, a test uses a made-up Steam ID, not a real one, and the public source and docs name no game that the developer owns. Some data that the tests need is personal all the same: the e2e fixtures act as real games, and the test record names the games of each run. Such data lives in `private/` as plain files:

- `private/e2e.zon`: the real games of the e2e fixtures (`Games` in [e2e/fixtures.zig](../e2e/fixtures.zig)). Without it, the fixtures that act as a real game do not run.
- `private/testing.md`: the record of runs in real games.

`private/` lives only in the private monorepo. When the monorepo's publish workflow mirrors smoke to the public `acidicoala/smoke` repository, it excludes `private/` and rewrites a fresh, single-commit history, so this data reaches no public repository — neither its files nor its history. Keep real-world test data in `private/`; do not copy it into a file that ships to the mirror.

## 🧩 How it works

**Core and proxy.** The build makes two things from one tree:

- **The core**, `src/core/`, published as the Zig module `smoke`. It holds the unlock decisions and their data sources: the config, the DLC lists and their cache, and the ownership, license, inventory, and HTTP answers. Each decision takes Steam's original answer, or a callback to the original function, and returns smoke's answer. It installs no hooks and has no loader entry point.
- **The proxy**, `src/` outside `core/`: the loader entry points, export forwarding, the hooks, and the AppID lookup through steamclient. Each hook calls Steam's original and asks the core for the answer.

The proxy imports the core as the module `smoke`, so the core cannot import the proxy by mistake: such an import does not compile.

**Library mode.** A project that installs its own hooks can use the core directly. Add smoke as a dependency, import its module, set the config, and call the decision for each hooked function:

```zig
const smoke_dep = b.dependency("smoke", .{ .target = target });
mod.addImport("smoke", smoke_dep.module("smoke"));
```

```zig
const smoke = @import("smoke");

smoke.config.load(smoke.runtime.allocator(), "smoke.config.zon");
const owned = smoke.steam_apps.isDlcUnlocked("BIsDlcInstalled", app_id, dlc_id, steam_answer);
```

[tests/library.zig](../tests/library.zig) uses the module this way and serves as a fuller example.

**Proxy and forwarding.** In proxy mode, smoke has the original library's file name, so the game's loader maps smoke instead of Steam's library. smoke forwards every flat `steam_api` export to the renamed original (`*_o`). On Windows, a linker `.def` file that the build generates does the forwarding. On Linux, `naked` forwarder stubs jump through slots that smoke fills from the original at load time. A slot that the original does not fill points at a stub that logs the function name and aborts.

**The export list.** [res/steam_api_exports.txt](../res/steam_api_exports.txt) holds every name that `steam_api.dll`, `steam_api64.dll`, or the 32-bit or 64-bit `libsteam_api.so` of any Steamworks SDK exports. Each game ships its own SDK version, so a name missing from the list stops some game from loading smoke in proxy mode. A name that a game's library lacks does no harm, because nothing calls its forwarder. When Valve releases a new SDK, merge its archive into the list:

```sh
zig build export-list -- path/to/steamworks_sdk_166.zip
```

The tool keeps every exported name that does not start with `_`. Names with `_` come from the C++ runtime that older Linux builds link statically, and from the linker. The list is committed, so a normal build reads one file, with no network and no archives.

**The interface lookup.** [res/interface_lookup.json](../res/interface_lookup.json) gives, for each interface version, the vtable ordinal of each virtual function. smoke reads it to find the slot to swap. When Valve releases a new SDK, merge its headers into the lookup:

```sh
zig build interface-lookup -- path/to/steamworks_sdk_166.zip
```

The tool reads each `class ISteam…` in `public/steam/*.h`, pairs it with the `…_INTERFACE_VERSION` define of the same name, and counts its virtual functions in order. It follows the PC build inside a class: a `_PS3` block takes no slot. Some names cannot have one ordinal for both ABIs, so the tool leaves them out:

- An overloaded function. MSVC puts the overloads of a group in reverse order, and GCC keeps the declaration order. The other functions keep their ordinals, because each group in the SDK is contiguous. This is an accepted gap: smoke hooks no overloaded function. For example, `ISteamUserStats` declares `GetStat(name, int32*)` and then `GetStat(name, float*)`, so the `int32` overload is at the lower slot under GCC and at the higher slot under MSVC. To hook one, key the lookup by the name and the parameter types, and store the ordinal under each ABI. The tool can compute both: GCC takes the declaration order, and MSVC takes the reverse order inside the group.
- Every function of a class with a virtual destructor, such as `ISteamHTMLSurface`. The destructor takes one slot under MSVC and two under GCC. This is an accepted gap: smoke hooks nothing in `ISteamHTMLSurface`, and no other interface has a virtual destructor. For example, `ISteamHTMLSurface` declares its destructor first, so `Init` is at slot 1 under MSVC and at slot 2 under GCC. To hook such a class, let the tool record the MSVC ordinal and mark the class, and let smoke add one on Linux to each function after the destructor. The shift is always exactly one, so one ordinal and the mark are sufficient.

Valve sometimes adds functions to a class without a new version string, and sometimes renames a function in place, such as `InitiateGameConnection` to `InitiateGameConnection_DEPRECATED`. Neither moves an ordinal, so for one version the tool keeps the functions of every SDK it reads and of the committed lookup. A name with two ordinals fails the run, and the lookup stays as it was. To build the lookup again from nothing, put `{}` in the file and pass every SDK archive. A macro inside a class that the tool does not know also fails it, so that a new platform block gets a decision and not a guess. The committed lookup comes from SDKs 1.00 to 1.65. Its order agrees with Valve's `steam_api.json` of each SDK that has one. That file lists no private functions and no overloads, so it cannot give the ordinals itself.

**Hook mode.** In hook mode (`LD_PRELOAD` or late injection), the genuine library is already mapped, or smoke finds it on disk and loads it. Then only the interception layer is active.

**Self-load as a system DLL (Windows).** A user can rename smoke to a Windows system library that the game loads from its own folder, such as `dxgi.dll`, and the game then loads smoke with no injector. The file name is not `steam_api*`, so smoke runs in hook mode, and `DllMain` arms the interception. For the game to keep working, smoke must re-export that library's functions and forward each one to the genuine copy. So the same `.def` that the build generates for the `steam_api` forwarders also forwards every export of a fixed set of system libraries to `C:/Windows/System32/<dll>.<name>`. The target is the absolute system path, not the bare stem, so a module named `dxgi.dll` forwards to the system `dxgi.dll` and not to itself. For a 32-bit process WoW64 redirects that path to `SysWOW64`, so one path serves both bitnesses. The forwarders are inert in the other modes: in proxy mode or under an injector, nothing imports these names from smoke, so the extra exports sit unused.

The set is `version`, `dinput8`, and `dxgi` (`self_load_dlls` in [build.zig](../build.zig)). pouch owns the mechanism and the data: `win.system_proxy` builds the forwarder table and `win.default_proxy_dlls` holds the set, with the complete export list of each library read from a real Windows `System32`. The three sets share no name, and no name of them is a `steam_api` export, so all the forwarders fit one export table; the build aborts if a name clashes. A library qualifies for the set only if it meets three rules, so a complete stand-in is possible: it is not a KnownDLL (those always load from the system directory, so a copy in the game folder is ignored), it exports nothing by ordinal only (a forwarder matches by name), and it exports no data (a forwarder cannot stand in for a variable). pouch's `tools/gen_proxy_exports.zig` reads a `System32` and enforces the rules when the set changes. Linux needs none of this: `LD_PRELOAD` loads smoke directly, so there is no rename to a system library.

**Interface interception.** smoke watches for `steamclient` to load, then detours its exported `CreateInterface`. Each interface that the game requests comes back from the original, and then smoke swaps its target vtable slots (pouch's `Detour` and `VTableEntrySwap`). The ISteamClient accessors hook the interfaces that they return, recursively. The unlock decisions happen in the hooked virtual functions, such as `BIsDlcInstalled`, `GetDLCCount`, `UserHasLicenseForApp`, and the inventory functions. All other calls go straight through.

**Late injection.** When smoke loads after Steam is initialized, the game already holds its interface pointers and does not call `CreateInterface` again. So smoke creates an ISteamClient again through the captured original `CreateInterface` and hooks that instance's accessor vtable. Then it calls `GetISteamGenericInterface(user=1, pipe=1, version)` for every known interface version. These default handles make Steam return the game's existing instances, so the hooked accessor hooks them in place. The versions come from `res/interface_lookup.json` and from the version strings in the `steam_api` image, so a version that the lookup lacks is hooked too. The registry of original functions is keyed by function name and by vtable, because versions of one interface can have different originals. For example, under Proton each `ISteamUser` version has its own wrapper, so a call-through to the wrong version's original returns a wrong answer.

**AppID resolution.** The unlock decisions depend on the game's AppID. smoke reads it from the `SteamAppId` environment variable. If that variable is not set, smoke asks steamclient (`CreateSteamPipe` → `GetISteamUtils` → `GetAppID`).

**Configuration and DLC lists.** The config is ZON, read through pouch. smoke fetches DLC lists over HTTP with `std.http` and parses them with `std.json`. The sources are the Steam store endpoint and the public list of extra DLC. smoke keeps a small JSON cache of these lists on disk. When a list does not arrive, the cache serves its DLC, and smoke fetches that list again no sooner than 60 seconds later: a game can ask for its DLC count many times a second, and each failed request can block the game's thread. When the server answers with something that is not a usable list, smoke does not fetch it again in that process. For example, Spacewar has no store page, so the store sends its DLC request to the HTML front page.

## ⚠️ Runtime constraints

The proxy runs inside a game process that it does not control. These rules come from failures in real games, and unit tests cannot catch them. A change can break one without touching the code that carries its explanatory comment.

- **Keep thread-local storage tiny.** In hook mode the proxy is preloaded, so glibc puts its TLS in the static block on every thread's stack. A game thread with a small stack then fails in `pthread_create`. For example, std's 256 KiB `threadlocal` signal stack crashed Unity until `std_options.signal_stack_size` was set to `null`. Check the `TLS` segment size with `readelf -lW` after you add a `threadlocal`.
- **Use no memory operands in a `naked` function.** A `naked` function has no stack frame, but the compiler can still route an `"m"` operand through one. The forwarder stubs did exactly this: they jumped to the stack instead of to Steam. Name the data in the assembly text instead.
- **Export only functions of the Steam API.** A preloaded proxy comes first in the process-wide symbol lookup, so every name it exports overrides the same name in every other library. A `jmp` stub cannot stand in for a variable, so a variable export must get no stub. Compile C dependencies with hidden visibility. Check the result with `readelf --dyn-syms`.
- **Expect a library-load callback to call `dlopen`.** pouch observes loads through a patched `dlopen`, and pouch's own `lib.getExport` calls `dlopen`. Every dispatch path must guard against re-entry, or a callback recurses until the stack overflows.
- **Read program headers, not section headers, on Linux.** The loader maps the program headers of a library but not its section table, which sits at the end of the file. Older libraries also merge `.rodata` into the code segment.
- **Keep spaces out of `LD_PRELOAD`.** The loader splits it on spaces as well as colons and cannot escape either. Use paths relative to the install folder, which is the working directory of a Steam launch.
- **Test a detour change on 32-bit glibc.** 32-bit glibc's `dlopen` and `dlmopen`, and Steam's 32-bit `CreateInterface`, start with a `call` to a "get PC" thunk. A detour that copies such a `call` unchanged gives the function a wrong data address, and the process crashes. musl and 64-bit code have no such thunk, so only a run on 32-bit glibc shows this kind of bug.
- **Export `DllMain` yourself on Windows.** pouch links libc, so the MinGW CRT owns the DLL entry point and calls the symbol `DllMain`. Zig's start code does not export a `winapi` `DllMain` in that case. Without the export, the CRT calls a stub: the DLL forwards its exports, but smoke never initializes and writes no log. Check that the DLL contains the string `smoke.config.zon`.
- **Run std file operations on a large stack on Windows.** A file operation of Zig 0.17's std on Windows needs about 256 KiB of stack, and more than 1 MiB in a Debug build. A game's threads often have only 1 MiB, so `DllMain` and the cache overflowed the stack at the first file access. pouch's `win.onLargeStack` runs a function on a fiber with a 16 MiB stack. Use it for every file operation that can run on a game thread.
- **Keep a module's base and its `dlopen` handle apart on Linux.** pouch's `getModuleHandle` returns a base address, and `baseHandle` turns a `dlopen` handle into one. Passing a base to `baseHandle` reads the ELF header's first bytes as the base. A game that links `libsteam_api.so` directly then crashed in hook mode, when smoke scanned the image after steamclient loaded.
- **Expect Proton to rewrite steamclient.** Proton's `lsteamclient` patches the native `steamclient(64).dll` while it loads, which overwrites a `CreateInterface` detour installed earlier. So smoke detours `lsteamclient`'s own `CreateInterface` when it sees that module first. `lsteamclient` also returns the same `ISteamClient` wrapper from each `CreateInterface` call and rewrites its vtable each time, so smoke checks the slots of an interface again every time it sees it.
