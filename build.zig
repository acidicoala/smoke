const std = @import("std");
const builtin = @import("builtin");
// zlinter's `build.zig` is importable by dependency name; `addLint` drives its builder.
const zlinter = @import("zlinter");

// The steam_api export table: the union of the names that every Steamworks SDK exports, for
// both word sizes and both platforms (`zig build export-list` merges new SDKs into it). It
// drives the proxy's forwarded-export `.def` on Windows and the forwarder stubs on Linux.
const steam_api_exports = @embedFile("res/steam_api_exports.txt");

// The release version is owned by build.zig.zon's `.version` — the single source of truth for
// the Windows VERSIONINFO and the logged build identity. `@import` of the manifest reads it at
// configure time, so no version value is duplicated in a source file.
const zon = @import("build.zig.zon");

// `smoke` is a Steamworks DLC-unlocker proxy library built on `pouch`. It builds a
// single shared library (the proxy DLL / .so) and runs a unit-test suite. There is no
// executable. The build mirrors pouch's conventions: a 4-target CI matrix
// (Windows/Linux x 32/64), Linux defaulting to glibc.
pub fn build(b: *std.Build) void {
    // Default Linux to glibc: the proxy is loaded into game processes that link the
    // system glibc, and a musl-linked shared object records `NEEDED: libc.so`, which a
    // glibc process cannot resolve. `-Dtarget=...` still overrides for the CI matrix.
    const default_target: std.Target.Query =
        if (builtin.target.os.tag == .linux) .{ .abi = .gnu } else .{};
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});

    // pouch's modules inherit this build's optimize mode; the mode passed here is for the
    // Zydis API that pouch translates from C, whose module has a fixed mode.
    const dev_pouch = b.option(bool, "dev-pouch", "Build against the sibling ../pouch checkout") orelse false;
    const pouch_dep = if (dev_pouch)
        b.lazyDependency("pouch_dev", .{ .target = target, .optimize = optimize }) orelse return
    else
        b.dependency("pouch", .{ .target = target, .optimize = optimize });

    // The core: the unlock decisions and their data sources, with no hooks and no loader
    // entry point. Published as the module `smoke`, so another project can build on it.
    const core = b.addModule("smoke", .{
        .root_source_file = b.path("src/core/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    core.addImport("pouch", pouch_dep.module("pouch"));
    // The shipped sample config, embedded only so a test can assert it stays schema-valid.
    core.addAnonymousImport("sample_config", .{ .root_source_file = b.path("smoke.config.zon") });

    // The release version (plain semver from the zon) and the build-identity string smoke reports
    // in its log banner: the version plus the short git commit, with `.dirty` on an uncommitted
    // tree. A build with no git (the reproducible container copies the source without `.git`)
    // reports the plain version, so a clean release reads as the bare semver. core owns globals,
    // which re-exports both to the rest of the code; the schema `version` in the config is
    // unrelated and stays untouched.
    const version = zon.version;
    const build_identity = buildIdentity(b, version);
    const version_options = b.addOptions();
    version_options.addOption([]const u8, "version", version);
    version_options.addOption([]const u8, "build_identity", build_identity);
    core.addOptions("build_options", version_options);

    // The proxy's root module: the loader entry points, export forwarding, and the hooks
    // that ask the core for each answer.
    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("pouch", pouch_dep.module("pouch"));
    mod.addImport("smoke", core);
    // Resources embeddable from `src/` via `@embedFile`: the forwarded steam_api export
    // list and the interface-version → {function → vtable ordinal} lookup table.
    mod.addAnonymousImport("steam_api_exports", .{ .root_source_file = b.path("res/steam_api_exports.txt") });
    mod.addAnonymousImport("interface_lookup", .{ .root_source_file = b.path("res/interface_lookup.json") });

    // Bake a VERSIONINFO resource into the Windows DLL (company/product/version metadata the
    // OS file-properties dialog reads). Ignored for non-COFF targets, but gate it anyway so
    // the `.rc` is only generated where it is used. Zig 0.17 deprecates
    // `addWin32ResourceFile`: resource compilation moves to an external package in 0.18,
    // which 0.17 does not offer yet.
    if (target.result.os.tag == .windows) {
        mod.addWin32ResourceFile(.{ .file = generateRc(b, target.result.ptrBitWidth() == 64, version, optimize) });
    }

    // Output identity: smoke64 / smoke32. The artifact is renamed to the proxied
    // steam_api*.dll at install time, so this name is only the build identity.
    const lib_name = if (target.result.ptrBitWidth() == 64) "smoke64" else "smoke32";

    // Strip debug info from the shipped library. Off by default so a dev build keeps its
    // symbols; the reproducible release build passes -Dstrip=true. Paths that live outside the
    // debug sections (the toolchain/translated-dependency headers) are unaffected and carry no
    // host identity when the build runs in the neutral-path container.
    const strip = b.option(bool, "strip", "Strip debug info from the shipped library (release builds)") orelse false;
    mod.strip = strip;

    const lib = b.addLibrary(.{
        .name = lib_name,
        .linkage = .dynamic,
        .root_module = mod,
        // The Linux proxy forwarders (src/proxy_exports.zig) use naked inline-asm stubs the
        // self-hosted x86_64 backend can't yet encode; LLVM handles them and is the right
        // codegen for a shipped DLL/.so regardless.
        .use_llvm = true,
        // Forward the original steam_api export table so the host loads the proxy
        // transparently (Windows). The same table also forwards a set of system DLLs, so the
        // library self-loads when renamed to one of them (see generateDef). On Linux this is
        // null; export forwarding there is handled at runtime (see src/proxy_exports.zig).
        .win32_module_definition = if (target.result.os.tag == .windows)
            generateDef(b, pouch_dep, target.result.ptrBitWidth() == 64)
        else
            null,
    });
    b.installArtifact(lib);

    // `zig build release` builds smoke's shipped binaries in the pinned, neutral-path container
    // (../pouch/Containerfile + ../tools/release.sh) and verifies each is stripped. It shells out to
    // docker/podman, so it needs one on the host, and stays separate from the default host build.
    // The release is per-project: smoke owns its cadence, so this builds smoke alone.
    const release = b.addSystemCommand(&.{ "../tools/release.sh", "smoke" });
    release.has_side_effects = true;
    b.step("release", "Build smoke's shipped binaries in the reproducible container and verify them").dependOn(&release.step);

    // `zig build test` builds a test runner from the same module and runs its `test`
    // blocks (and those of every file it reaches). Foreign-target runs are skipped.
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(mod_tests);
    run_tests.skip_foreign_checks = true;
    const test_step = b.step("test", "Build the proxy library and run the unit tests");
    // Depend on the real library too, not just the test runner: `addTest` compiles its own
    // module with the self-hosted backend, which lazily analyzes only decls reachable from a
    // `test` block — so a broken decl in a hook/network path can pass `test` while failing
    // the LLVM library build. This makes `zig build test` the honest gate its name implies.
    test_step.dependOn(&lib.step);
    test_step.dependOn(&run_tests.step);
    const core_tests = b.addRunArtifact(b.addTest(.{ .root_module = core }));
    core_tests.skip_foreign_checks = true;
    test_step.dependOn(&core_tests.step);
    // A module outside the core that imports it by name, as an embedding project does: this
    // keeps the public surface compiling and usable on its own.
    const library_mod = b.createModule(.{
        .root_source_file = b.path("tests/library.zig"),
        .target = target,
        .optimize = optimize,
    });
    library_mod.addImport("smoke", core);
    const library_tests = b.addRunArtifact(b.addTest(.{ .root_module = library_mod }));
    library_tests.skip_foreign_checks = true;
    test_step.dependOn(&library_tests.step);

    // A dev-only harness for runtime checks against a real game (see docs/testing.md): it stands
    // smoke in for an installed game's Steamworks library and launches it. Always built for
    // the host — it drives this machine, rather than the target the proxy is compiled for.
    const gametest_mod = b.createModule(.{
        .root_source_file = b.path("tools/gametest.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    // `self-load` installs smoke under one of the names that the Windows build poses as.
    const gametest_options = b.addOptions();
    gametest_options.addOption([]const []const u8, "self_load_dlls", &self_load_dlls);
    gametest_mod.addOptions("build_options", gametest_options);
    const gametest_exe = b.addExecutable(.{ .name = "gametest", .root_module = gametest_mod });
    // Installed beside the proxy rather than run through a build step, so the `./gametest`
    // wrapper execs it directly and its exit code and output reach the terminal unwrapped.
    const install_gametest = b.addInstallArtifact(gametest_exe, .{
        .dest_dir = .{ .override = .{ .custom = "tools" } },
    });
    // The harness drives a Steam client through its paths and processes, so the program builds
    // on a Linux or Windows host. Its tests are portable and run on every host.
    const host_supported = builtin.target.os.tag == .linux or builtin.target.os.tag == .windows;
    const gametest_step = b.step("gametest", "Build the game-test harness into zig-out/tools");
    gametest_step.dependOn(if (host_supported) &install_gametest.step else &b.addFail("gametest runs on a Linux or Windows host only").step);

    // The harness parses Steam's VDF files and identifies ELF/PE images to pick an
    // artifact, and those decisions guard a rename that can destroy a game's library —
    // so its tests run under `zig build test` alongside the proxy's.
    const gametest_tests = b.addTest(.{ .root_module = gametest_mod });
    test_step.dependOn(&b.addRunArtifact(gametest_tests).step);
    // The test build analyzes only what a test reaches, so build the harness itself too.
    if (host_supported) test_step.dependOn(&gametest_exe.step);

    // `zig build export-list -- <steamworks_sdk.zip>...` merges the exports of SDK archives
    // into the committed export list. It runs by hand, so a normal build reads one file.
    const export_list_mod = b.createModule(.{
        .root_source_file = b.path("tools/export_list.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const export_list = b.addRunArtifact(b.addExecutable(.{ .name = "export-list", .root_module = export_list_mod }));
    export_list.addFileArg(b.path("res/steam_api_exports.txt"));
    _ = export_list.addOutputDirectoryArg("work");
    export_list.addPassthruArgs();
    export_list.has_side_effects = true;
    b.step("export-list", "Merge the exports of Steamworks SDK archives into res/steam_api_exports.txt").dependOn(&export_list.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = export_list_mod })).step);

    // `zig build interface-lookup -- <steamworks_sdk.zip>...` merges the interfaces of SDK
    // headers into the committed lookup of vtable ordinals. It runs by hand, as above.
    const interface_lookup_mod = b.createModule(.{
        .root_source_file = b.path("tools/interface_lookup.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const interface_lookup = b.addRunArtifact(b.addExecutable(.{ .name = "interface-lookup", .root_module = interface_lookup_mod }));
    interface_lookup.addFileArg(b.path("res/interface_lookup.json"));
    _ = interface_lookup.addOutputDirectoryArg("work");
    interface_lookup.addPassthruArgs();
    interface_lookup.has_side_effects = true;
    b.step("interface-lookup", "Merge the interfaces of Steamworks SDK archives into res/interface_lookup.json").dependOn(&interface_lookup.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = interface_lookup_mod })).step);

    // The e2e fixture table runs on a live Steam client only, but its own rules hold anywhere.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("e2e/fixtures.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) })).step);

    // The e2e client (`e2e/main.zig` and the bundled Steamworks SDK libraries) is dev/integration
    // tooling that needs a live Steam client and the private game data, so it never ships to the
    // public mirror. Wire its step only when the runner is present; the fixture table
    // (`e2e/fixtures.zig`, which the top-level import and the rule test above both need) always ships.
    if (hasE2eRunner(b)) addE2e(b, lib, target, optimize);
    addLint(b);

    // `zig build setup-hooks` points git at the tracked .githooks directory, so the
    // pre-commit checks and the private-file hooks run locally.
    const set_hooks_path = b.addSystemCommand(&.{ "git", "config", "core.hooksPath", ".githooks" });
    b.step("setup-hooks", "Enable the git hooks (sets core.hooksPath)").dependOn(&set_hooks_path.step);
}

/// `zig build lint`: zlinter (syntax tree + ZLS semantic rules) over the proxy, the tools,
/// and the e2e client. It runs on the host, so like `zig fmt` it is one step for every
/// target. Every built-in rule starts enabled, and the switch curates the set the way pouch
/// does. A `zlinter.zon` in a folder relaxes a rule there. Any finding fails the step, a
/// warning included (`--max-warnings 0`).
fn addLint(b: *std.Build) void {
    var lb = zlinter.builder(b, .{});
    inline for (comptime std.enums.values(zlinter.BuiltinLintRule)) |rule| {
        switch (rule) {
            // ── Excluded ─────────────────────────────────────────────────────
            // Steam, Win32, and C names stay verbatim for recognizability:
            // SCREAMING_CASE constants, extern structs and their fields, TitleCase
            // per-OS impl structs. `declaration_naming` also reads every
            // function-pointer value (`const original: GetDlcCountFn = ...`) as a type
            // that must be TitleCase.
            .declaration_naming,
            .field_naming,
            // Enum order follows Steam's values, and imports put `std` first.
            .field_ordering,
            .import_ordering,
            // Steam calls the hooks with no context pointer, so the state that they
            // reach (hooked interfaces, original functions, the DLC cache) is global.
            .no_global_vars,
            // A comment on a function whose name says it all restates the code.
            .require_doc_comment,
            // `zig fmt --check` already gates formatting.
            .require_fmt,
            // "Under testing and development / may not work as expected" upstream.
            .require_errdefer_dealloc,
            => {},

            // ── Kept, but tuned ──────────────────────────────────────────────
            // Callback parameters are snake_case (`get_data`), like every argument.
            .function_naming => lb.addRule(.{ .builtin = rule }, .{
                .function_arg_that_is_fn = .{ .@"error" = .snake_case },
            }),
            // A core function takes the parameters of the Steam method that it
            // answers, plus the AppID and Steam's original: up to 7 in all.
            .max_positional_args => lb.addRule(.{ .builtin = rule }, .{ .max = 7 }),
            // The default exclusions, plus calls whose name says what the bool is:
            // `swap` on an atomic, and `logger.setConsoleEnabled`.
            .no_literal_args => lb.addRule(.{ .builtin = rule }, .{
                .exclude_fn_names = &.{
                    "print",                    "alloc",             "allocWithOptions",
                    "allocWithOptionsRetAddr",  "allocSentinel",     "alignedAlloc",
                    "allocAdvancedWithRetAddr", "resize",            "realloc",
                    "reallocAdvanced",          "parseInt",          "IntFittingRange",
                    "swap",                     "setConsoleEnabled",
                },
            }),
            // Open work lives in the issue tracker, and committed files never
            // reference it, so no TODO passes, with or without a link.
            .no_todo => lb.addRule(.{ .builtin = rule }, .{
                .severity = .@"error",
                .exclude_if_contains_issue_number = false,
                .exclude_if_contains_url = false,
            }),

            // ── Everything else: enabled at its defaults ─────────────────────
            else => lb.addRule(.{ .builtin = rule }, .{}),
        }
    }
    lb.addPaths(.{ .include_dirs = &.{ b.path("src"), b.path("tools"), b.path("e2e") } });
    const run: *std.Build.Step.Run = @fieldParentPtr("step", lb.build());
    run.addArgs(&.{ "--max-warnings", "0" });
    b.step("lint", "Lint src/, tools/, and e2e/ with zlinter").dependOn(&run.step);
}

/// Whether the e2e client is present in this checkout. It ships in the private monorepo but is
/// stripped from the public source mirror, where only `e2e/fixtures.zig` remains, so the `e2e` step
/// is wired only when its entry point is there.
fn hasE2eRunner(b: *std.Build) bool {
    return if (b.root.access(b.graph.io, "e2e/main.zig", .{})) |_| true else |_| false;
}

/// `zig build e2e`: run every fixture in `e2e/main.zig` against this build of the proxy, one
/// process per fixture, because smoke reads its config once per process. It needs a running,
/// signed-in Steam client, so it stays out of `zig build test` and CI. A Windows target runs
/// through Proton (`-Dproton`), whose `lsteamclient` connects it to the Linux Steam client.
fn addE2e(
    b: *std.Build,
    lib: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.OptimizeMode,
) void {
    const exe = b.addExecutable(.{
        .name = "e2e",
        .root_module = b.createModule(.{
            .root_source_file = b.path("e2e/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // The client calls older SDKs through the vtable, at the ordinals that smoke uses too.
    exe.root_module.addAnonymousImport("interface_lookup", .{ .root_source_file = b.path("res/interface_lookup.json") });
    // The real games of some fixtures are private, so `private/e2e.zon` lives only in the
    // private monorepo and never ships to the public mirror. Without it, those fixtures do not run.
    const has_games = if (b.root.access(b.graph.io, e2e_games, .{})) |_| true else |_| false;
    const games = if (has_games) b.path(e2e_games) else b.addWriteFiles().add("games.zon", ".{}\n");
    exe.root_module.addAnonymousImport("games", .{ .root_source_file = games });
    const is_windows = target.result.os.tag == .windows;
    const is_64 = target.result.ptrBitWidth() == 64;
    // Wine opens a console window for a console program that runs without a terminal. The
    // Windows client writes its report to a file, so it needs no console.
    if (is_windows) exe.subsystem = .windows;
    const genuine_path = genuineLibrary(b, "165", is_windows, is_64);
    const genuine = b.path(genuine_path);
    const proton = b.option([]const u8, "proton", "Path of the proton script that runs the Windows e2e fixtures");

    const step = b.step("e2e", "Run the end-to-end fixtures against a live Steam client");
    if (is_windows and proton == null) {
        step.dependOn(&b.addFail("a Windows e2e target runs through Proton: pass -Dproton=<path to the proton script>").step);
        return;
    }
    // Proton keeps one prefix for all fixtures, and it needs the folder to exist. Wine needs an
    // absolute prefix path.
    const prefix = b.pathResolve(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, ".zig-cache", "e2e-proton" });
    const make_prefix = b.addSystemCommand(&.{ "mkdir", "-p", prefix });
    // One Steam session at a time: the fixtures run in sequence.
    var prev: ?*std.Build.Step = if (proton != null) &make_prefix.step else null;
    for (e2e_fixtures) |fixture| {
        if (fixture.game != null and !has_games) continue;
        const run = if (proton) |script| protonRun(b, exe, script, prefix, &.{}) else b.addRunArtifact(exe);
        run.addArg(fixture.name);
        run.addFileArg(lib.getEmittedBin());
        run.addFileArg(genuine);
        const stage = run.addOutputDirectoryArg(fixture.name);
        // The result depends on the live Steam session, not only on the inputs.
        run.has_side_effects = true;
        if (prev) |p| run.step.dependOn(p);
        prev = &run.step;

        if (!fixture.offline_rerun) continue;
        // The same stage again, with the cache that the first run wrote.
        const offline = if (proton) |script| protonRun(b, exe, script, prefix, &offline_wrapper) else blk: {
            const cmd = b.addSystemCommand(&offline_wrapper);
            cmd.addArtifactArg(exe);
            break :blk cmd;
        };
        offline.setName(b.fmt("run e2e ({s}, offline)", .{fixture.name}));
        offline.addArg(fixture.name);
        offline.addFileArg(lib.getEmittedBin());
        offline.addFileArg(genuine);
        offline.addDirectoryArg(stage);
        offline.addArg("offline");
        offline.has_side_effects = true;
        offline.step.dependOn(prev.?);
        prev = &offline.step;
    }

    // The hook variants, each in its own folder.
    const linked = if (is_windows) null else linkedClient(b, target, optimize, genuine, games);
    for (e2e_fixtures) |fixture| {
        if (!fixture.hook) continue;
        for (E2eVariant.hookVariants(is_windows)) |variant| {
            const client = if (variant == .linked) linked.? else exe;
            const run = if (proton) |script| protonRun(b, client, script, prefix, &.{}) else b.addRunArtifact(client);
            run.setName(b.fmt("run e2e ({s}, {t})", .{ fixture.name, variant }));
            // The linked client cannot start without its library; it then restarts with the
            // staged copy.
            if (variant == .linked) run.setEnvironmentVariable("LD_LIBRARY_PATH", b.pathResolve(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, std.Io.Dir.path.dirname(genuine_path).? }));
            run.addArg(fixture.name);
            run.addFileArg(lib.getEmittedBin());
            run.addFileArg(genuine);
            _ = run.addOutputDirectoryArg(b.fmt("{s}-{t}", .{ fixture.name, variant }));
            run.addArg(@tagName(variant));
            run.has_side_effects = true;
            if (prev) |p| run.step.dependOn(p);
            prev = &run.step;
        }
    }

    // The fixtures that also run with the genuine library of each older SDK.
    for (e2e.sdks) |sdk| {
        if (!is_windows and !sdk.linux) continue;
        const sdk_genuine = b.path(genuineLibrary(b, sdk.version, is_windows, is_64));
        for (e2e.sdk_fixtures) |name| {
            for (e2e.sdk_variants) |variant| {
                const run = if (proton) |script| protonRun(b, exe, script, prefix, &.{}) else b.addRunArtifact(exe);
                run.setName(b.fmt("run e2e ({s}, {t}, SDK {s})", .{ name, variant, sdk.version }));
                run.addArg(name);
                run.addFileArg(lib.getEmittedBin());
                run.addFileArg(sdk_genuine);
                _ = run.addOutputDirectoryArg(b.fmt("{s}-{t}-sdk{s}", .{ name, variant, sdk.version }));
                run.addArg(@tagName(variant));
                run.addArg(sdk.version);
                run.has_side_effects = true;
                if (prev) |p| run.step.dependOn(p);
                prev = &run.step;
            }
        }
    }
    if (prev) |last| step.dependOn(last);
}

/// The genuine Steamworks library of SDK `version` for the target, from `e2e/steamworks_sdk_<version>`.
fn genuineLibrary(b: *std.Build, version: []const u8, is_windows: bool, is_64: bool) []const u8 {
    const file = if (is_windows)
        (if (is_64) "win64/steam_api64.dll" else "win32/steam_api.dll")
    else
        (if (is_64) "linux64/libsteam_api.so" else "linux32/libsteam_api.so");
    return b.fmt("e2e/steamworks_sdk_{s}/{s}", .{ version, file });
}

/// The e2e client again, linked against the genuine `libsteam_api.so` as most Linux games
/// are, so that the library is loaded before smoke starts.
fn linkedClient(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.OptimizeMode, genuine: std.Build.LazyPath, games: std.Build.LazyPath) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "e2e-linked",
        .root_module = b.createModule(.{
            .root_source_file = b.path("e2e/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addAnonymousImport("interface_lookup", .{ .root_source_file = b.path("res/interface_lookup.json") });
    exe.root_module.addAnonymousImport("games", .{ .root_source_file = games });
    exe.root_module.addLibraryPath(genuine.dirname());
    // The client calls nothing from it directly, so it must be kept as needed.
    exe.root_module.linkSystemLibrary("steam_api", .{ .needed = true });
    return exe;
}

const e2e = @import("e2e/fixtures.zig");
const e2e_fixtures = e2e.fixtures;
/// The private data of the e2e fixtures, relative to the build root.
const e2e_games = "private/e2e.zon";
const E2eVariant = e2e.Variant;

/// Run a command with the hosts of smoke's DLC lists sent to 127.0.0.1, where nothing answers.
/// A network namespace would also cut the client from the Steam client, so this is a user and
/// mount namespace with its own `/etc/hosts`, and an `/etc/nsswitch.conf` that reads that file
/// before any resolver service. `mount` needs root in the namespace, but Wine refuses to run
/// as root, so the command runs in a nested namespace that maps the real user back.
const offline_wrapper = [_][]const u8{ "sh", "-c", offline_enter, offline_script };
const offline_enter =
    \\exec unshare -rm sh -c "$0" "$(id -u)" "$(id -g)" "$@"
;
const offline_script =
    \\uid=$0 gid=$1; shift
    \\dir=$(mktemp -d) || exit 1
    \\{ cat /etc/hosts; echo "127.0.0.1 raw.githubusercontent.com"; echo "127.0.0.1 store.steampowered.com"; } > "$dir/hosts"
    \\sed 's/^hosts:.*/hosts: files dns/' /etc/nsswitch.conf > "$dir/nsswitch.conf"
    \\mount --bind "$dir/hosts" /etc/hosts && mount --bind "$dir/nsswitch.conf" /etc/nsswitch.conf || exit 1
    \\unshare --map-user="$uid" --map-group="$gid" "$@"; code=$?
    \\rm -r "$dir"
    \\exit $code
;

/// Run `exe` with `proton run` in `prefix`. Proton finds the Steam client through
/// `STEAM_COMPAT_CLIENT_INSTALL_PATH`; when that is not set, this takes the part of the
/// script's path before `/steamapps/`.
fn protonRun(b: *std.Build, exe: *std.Build.Step.Compile, script: []const u8, prefix: []const u8, wrapper: []const []const u8) *std.Build.Step.Run {
    // `proton run` drops the program's output, so print the report it writes into its stage
    // folder, and keep Proton's exit code. The arguments are the client, the fixture, smoke,
    // the genuine library, and the stage, then the variant and the SDK, if any.
    const run_and_report =
        \\"$0" run "$@"; code=$?
        \\cat "$5/e2e.out" 2>/dev/null
        \\exit $code
    ;
    const run = b.addSystemCommand(std.mem.concat(b.allocator, []const u8, &.{ wrapper, &.{ "sh", "-c", run_and_report, script } }) catch @panic("OOM"));
    run.addArtifactArg2(exe, .{ .make_absolute = true });
    run.setEnvironmentVariable("STEAM_COMPAT_DATA_PATH", prefix);
    // Proton's accessibility helper, xalia, opens a window for each run.
    run.setEnvironmentVariable("PROTON_USE_XALIA", "0");
    if (std.mem.indexOf(u8, script, "/steamapps/")) |end| {
        if (run.getEnvMap().get("STEAM_COMPAT_CLIENT_INSTALL_PATH") == null) {
            run.setEnvironmentVariable("STEAM_COMPAT_CLIENT_INSTALL_PATH", script[0..end]);
        }
    }
    return run;
}

/// The system libraries this DLL also poses as. Renamed to one of these (for example
/// `winhttp.dll`), smoke is loaded directly by a game that imports that library, with no
/// separate loader, and its `DllMain` arms the hook. These are pouch's `default_proxy_dlls`,
/// the C++ SmokeAPI identities: each has an export list in pouch and shares no name with another
/// or with steam_api (`winmm` has one ordinal-only export, a legacy slot left unforwarded).
const self_load_dlls = [_][]const u8{ "version", "winhttp", "winmm" };

/// Where the self-load forwarders point. WoW64 redirects it to SysWOW64 for a 32-bit process,
/// so one value serves both. Mirrors pouch's `win.default_forward_dir`.
const self_load_forward_dir = "C:/Windows/System32";

/// Emit a Windows module-definition file. It forwards every steam_api export to the renamed
/// original (`steam_api64_o` / `steam_api_o`), e.g. `SteamAPI_Init=steam_api64_o.SteamAPI_Init`,
/// so the library stands in as `steam_api*`. It also forwards each export of `self_load_dlls`
/// to the genuine copy under the system directory, e.g.
/// `DirectInput8Create=C:/Windows/System32/dinput8.DirectInput8Create`, so the same library
/// self-loads when renamed to that system DLL. The forwarder format matches pouch's
/// `win.writeDef`; the export names come from pouch's committed lists.
fn generateDef(b: *std.Build, pouch_dep: *std.Build.Dependency, is_64: bool) std.Build.LazyPath {
    const forward_to = if (is_64) "steam_api64_o" else "steam_api_o";

    // Track every exported name, so a self-load name that clashes with steam_api fails the
    // build instead of producing a duplicate the linker would reject.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var def: std.ArrayList(u8) = .empty;
    def.appendSlice(b.allocator, "EXPORTS\n") catch @panic("OOM");
    var it = std.mem.tokenizeScalar(u8, steam_api_exports, '\n');
    while (it.next()) |line| {
        const name = std.mem.trim(u8, line, " \t\r");
        if (name.len == 0) continue;
        seen.put(b.allocator, name, {}) catch @panic("OOM");
        def.appendSlice(b.allocator, b.fmt("{s}={s}.{s}\n", .{ name, forward_to, name })) catch @panic("OOM");
    }

    const root = pouch_dep.builder.root;
    for (self_load_dlls) |dll| {
        const sub = b.pathJoin(&.{ root.sub_path, b.fmt("src/win/system_dll_exports/{s}.txt", .{dll}) });
        const list = root.root_dir.handle.readFileAlloc(b.graph.io, sub, b.allocator, .limited(1 << 20)) catch |e|
            std.debug.panic("read pouch export list {s}: {t}", .{ sub, e });
        var lit = std.mem.tokenizeScalar(u8, list, '\n');
        while (lit.next()) |line| {
            const name = std.mem.trim(u8, line, " \t\r");
            if (name.len == 0) continue;
            if ((seen.fetchPut(b.allocator, name, {}) catch @panic("OOM")) != null)
                std.debug.panic("self-load export '{s}' ({s}.dll) clashes with another export", .{ name, dll });
            def.appendSlice(b.allocator, b.fmt("{s}={s}/{s}.{s}\n", .{ name, self_load_forward_dir, dll, name })) catch @panic("OOM");
        }
    }
    return b.addWriteFiles().add("smoke_exports.def", def.items);
}

/// Generate a raw VERSIONINFO `.rc` (numeric constants, no `verrsrc.h` include) for the
/// proxy DLL. `OriginalFilename` is the proxied name the install renames us to, so the
/// metadata reads correctly once deployed as `steam_api*.dll`. The numeric fields are
/// `VS_FFI_FILEFLAGSMASK` (0x3f), `VOS_NT_WINDOWS32` (0x40004) and `VFT_DLL` (0x2).
fn generateRc(b: *std.Build, is_64: bool, version: []const u8, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const original_filename = if (is_64) "steam_api64.dll" else "steam_api.dll";
    const build_type = switch (optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
    const commas = versionCommas(b, version);
    const rc = b.fmt(
        \\#pragma code_page(65001)
        \\1 VERSIONINFO
        \\FILEVERSION {0s}
        \\PRODUCTVERSION {0s}
        \\FILEFLAGSMASK 0x3fL
        \\FILEFLAGS 0x0L
        \\FILEOS 0x40004L
        \\FILETYPE 0x2L
        \\FILESUBTYPE 0x0L
        \\BEGIN
        \\    BLOCK "StringFileInfo"
        \\    BEGIN
        \\        BLOCK "040904b0"
        \\        BEGIN
        \\            VALUE "CompanyName", "acidicoala"
        \\            VALUE "FileDescription", "Steamworks DLC unlocker ({3s})"
        \\            VALUE "FileVersion", "{1s}"
        \\            VALUE "InternalName", "smoke"
        \\            VALUE "LegalCopyright", "Fuck the copyright 🖕"
        \\            VALUE "OriginalFilename", "{2s}"
        \\            VALUE "ProductName", "smoke"
        \\            VALUE "ProductVersion", "{1s}"
        \\        END
        \\    END
        \\    BLOCK "VarFileInfo"
        \\    BEGIN
        \\        VALUE "Translation", 0x409, 1200
        \\    END
        \\END
        \\
    , .{ commas, version, original_filename, build_type });
    return b.addWriteFiles().add("smoke_version.rc", rc);
}

/// The build-identity string smoke reports in its log banner: the zon version, plus the short
/// git commit and a `.dirty` marker when a commit is known. A build with no reachable git (the
/// reproducible container copies the source without `.git`) reports the plain version, so a
/// clean release reads as the bare semver and two builds of the same commit stay byte-identical.
fn buildIdentity(b: *std.Build, version: []const u8) []const u8 {
    var code: u8 = undefined;
    const hash_raw = b.runAllowFail(
        &.{ "git", "rev-parse", "--short", "HEAD" },
        &code,
        .ignore,
    ) catch return version;
    const hash = std.mem.trim(u8, hash_raw, " \t\r\n");
    if (hash.len == 0) return version;
    const status = b.runAllowFail(&.{ "git", "status", "--porcelain" }, &code, .ignore) catch "";
    const dirty = if (std.mem.trim(u8, status, " \t\r\n").len != 0) ".dirty" else "";
    return b.fmt("{s}+g{s}{s}", .{ version, hash, dirty });
}

/// `"5.0.0"` → `"5,0,0,0"`: the comma-separated, 4-field form a VERSIONINFO `FILEVERSION`
/// expects, zero-padding any missing fields.
fn versionCommas(b: *std.Build, version: []const u8) []const u8 {
    var parts: [4][]const u8 = .{ "0", "0", "0", "0" };
    var it = std.mem.tokenizeScalar(u8, version, '.');
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        if (i < parts.len) parts[i] = p;
    }
    return b.fmt("{s},{s},{s},{s}", .{ parts[0], parts[1], parts[2], parts[3] });
}
