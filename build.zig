//! Build every tutorial snippet to `wasm32-wasi` and verify it behaves.
//!
//! The same artifact serves two purposes:
//!   1. CI proof that the snippet compiles & runs against current Zig master.
//!   2. The `.wasm` shipped to the browser so readers can run it client-side.
//!
//! A snippet containing `pub fn main` is built as an executable; otherwise it
//! is built as a test binary. Both are executed through a WASI shim under Node,
//! which is the same interface the browser playground implements.

const std = @import("std");
const Translator = @import("translate_c").Translator;

const snippets_root = "snippets";
const docs_root = "web/src/content/docs";
const wasm_out_dir = "../web/public/wasm";

pub fn build(b: *std.Build) void {
    // Default to .small (the mode formerly spelled ReleaseSmall) rather than
    // `standardOptimizeOption`, which yields .debug unless `-Drelease` is
    // passed — a ~30x size difference in the wasm every reader downloads
    // (1.4 MB vs ~46 KB). Master lowercased these enum tags; the `-Doptimize=`
    // CLI still accepts the old ReleaseSmall/Debug spellings.
    const optimize = b.option(
        std.lang.Optimize,
        "optimize",
        "Optimization mode for snippets (default: small)",
    ) orelse .small;
    // simd128 is opt-in for wasm32, and without it `std.simd.suggestVectorLength`
    // returns null, which would compile the SIMD path *out* of any snippet that
    // guards on it: the reader's browser would silently run scalar code under a
    // page claiming otherwise. So the snippets that teach vectors ask for it by
    // name with `//! simd`, and only those get it.
    //
    // It used to be on for every snippet, which was a mistake. LLVM
    // auto-vectorizes std's memcpy and formatting paths, so hello-world shipped
    // 159 v128 opcodes it never asked for, and any engine without SIMD rejected
    // *every* snippet on the site at validation time rather than the four that
    // are actually about SIMD. That is a real population: SpiderMonkey turns
    // wasm SIMD off on x86 CPUs without SSE4.1, whatever the Firefox version.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const simd_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
    });

    const verify_step = b.step("verify", "Compile and run every snippet (CI gate)");
    const manifest_step = b.step("manifest", "Emit snippets.json for the web build");
    const deprecations_step = b.step(
        "deprecations",
        "Fail on any std symbol the installed compiler marks deprecated",
    );

    var snippets: std.ArrayList(Snippet) = .empty;
    collect(b, snippets_root, &snippets) catch |err| {
        std.debug.panic("failed to scan {s}: {t}", .{ snippets_root, err });
    };

    // A rename that leaves the old name behind as a working alias is invisible
    // to every other gate here: the snippet compiles, the test passes, the
    // nightly stays green, and the guide teaches a name upstream has moved on
    // from. This step reads the deprecation list out of the std source that
    // shipped with the compiler in use, so there is nothing to maintain.
    {
        const check = b.addSystemCommand(&.{ "node", "tools/check-deprecations.mjs" });
        check.addArg(b.graph.zig_exe);
        // The std source is an input the build cache cannot see. Naming the
        // compiler version on the command line is what re-runs this after a
        // toolchain bump, which is exactly when a rename shows up.
        check.addArg(b.fmt("{f}", .{@import("builtin").zig_version}));
        // Every scanned file as a tracked file argument, for the same reason
        // the `.expected` files are: editing one has to invalidate the run.
        for (snippets.items) |snippet| check.addFileArg(b.path(snippet.path));
        var docs: std.ArrayList([]const u8) = .empty;
        collectFiles(b, docs_root, ".mdx", &docs) catch |err| {
            std.debug.panic("failed to scan {s}: {t}", .{ docs_root, err });
        };
        // The paint engine is not a snippet, but its source is quoted into
        // the Paint chapters, so an old name in it is an old name on a page.
        collectFiles(b, "examples/paint/src", ".zig", &docs) catch |err| {
            std.debug.panic("failed to scan examples/paint/src: {t}", .{err});
        };
        for (docs.items) |doc| check.addFileArg(b.path(doc));
        check.addFileArg(b.path("build.zig"));
        check.expectExitCode(0);

        deprecations_step.dependOn(&check.step);
        verify_step.dependOn(&check.step);
    }

    for (snippets.items) |snippet| {
        // `//! compile-fails`: the lesson is the compiler's refusal, so there
        // is no binary to ship or run. The runner compiles the snippet for the
        // same wasm target as the rest and requires the compiler to fail with
        // the text in `.expected-error`.
        if (snippet.compile_fails) {
            const check = b.addSystemCommand(&.{ "node", "tools/expect-compile-error.mjs" });
            check.addArg(b.graph.zig_exe);
            check.addArg(b.fmt("{f}", .{@import("builtin").zig_version}));
            check.addFileArg(b.path(snippet.path));
            check.addFileArg(b.path(snippet.expected_error.?));
            check.expectExitCode(0);
            verify_step.dependOn(&check.step);
            continue;
        }

        const module = b.createModule(.{
            .root_source_file = b.path(snippet.path),
            .target = if (snippet.native)
                b.graph.host
            else if (snippet.simd)
                simd_target
            else
                target,
            // `//! fails` is the one snippet-level override of the site-wide
            // mode. `.small` has no safety checks in it, so a snippet whose
            // job is to trip one would quietly succeed at reading memory it
            // does not own.
            .optimize = if (snippet.fails) .safe else optimize,
            // A `//! link:`/`//! cinclude:`/`//! csource:` snippet needs libc
            // plus the named system libraries. wasm32-wasi cannot resolve
            // those, so these are always host builds (see `native` below).
            .link_libc = if (snippet.needsC()) true else null,
        });
        // The snippet's own chapter directory, which is where a `//! cinclude:`
        // header and a `//! csource:` file live when the snippet vendors its
        // own C rather than naming a system library.
        const chapter_dir = b.path(b.pathJoin(&.{ snippets_root, snippet.chapter }));
        if (snippet.link_libs.len > 0 or snippet.c_includes.len > 0) {
            // @cImport was removed from the language, and on 0.18 master
            // `b.addTranslateC` left std too: translate-c is now the
            // `translate_c` package, pinned in build.zig.zon. We synthesize a
            // header that includes the requested C headers, translate it, and
            // hand the snippet the result as `@import("c")`.
            const libs = b.allocator.alloc(Translator.LinkSystemLib, snippet.link_libs.len) catch @panic("OOM");
            for (libs, snippet.link_libs) |*out, lib| out.* = .{ .name = lib };
            const translate: Translator = .init(b, b.dependency("translate_c", .{}), .{
                .c_source_file = cImportHeader(b, snippet.link_libs, snippet.c_includes),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
                // Also links each library into the translated module, so the
                // snippet that imports it links them too.
                .link_system_libs = libs,
            });
            // So a vendored header resolves as `#include <calc.h>`. A system
            // header is unaffected: no chapter directory holds one.
            translate.addIncludePath(chapter_dir);
            module.addImport("c", translate.mod);
        }
        for (snippet.c_sources) |c_file| {
            // Zig ships a C compiler, so a snippet can vendor the C it calls
            // instead of depending on a library being installed on the runner.
            // This is also the call the Importing C chapter teaches, so a
            // signature change here fails the build the chapter is quoted from.
            module.addCSourceFile(.{
                .file = b.path(b.pathJoin(&.{ snippets_root, snippet.chapter, c_file })),
                .flags = &.{"-std=c99"},
            });
        }

        const compile = if (snippet.kind == .exe)
            b.addExecutable(.{ .name = snippet.name, .root_module = module })
        else
            b.addTest(.{ .name = snippet.name, .root_module = module });

        if (snippet.native) {
            // `//! norun` on a host build: compile and link it, but do not run
            // it. The X11 snippet opens a window and waits for a keypress,
            // which no CI step can sit through — but linking it against the
            // real libX11 still gates translate-c against header drift, which
            // is the whole reason it is here.
            if (snippet.norun) {
                verify_step.dependOn(&compile.step);
                continue;
            }

            // Host binary: run it through the same runner shape as the wasm
            // path, so a sibling `.expected` file is diffed here too rather
            // than silently ignored. Nothing to ship to the browser, so the
            // site renders this snippet without a Run button.
            const run = b.addSystemCommand(&.{ "node", "tools/run-native.mjs" });
            // Before the binary, because the runner reads its positional
            // arguments by place. Tracked like `.expected`, so editing the
            // input re-runs the snippet.
            if (snippet.stdin) |stdin_path| {
                run.addArg("--stdin");
                run.addFileArg(b.path(stdin_path));
            }
            run.addArtifactArg2(compile, .{});
            run.expectExitCode(0);

            // Tracked as a file argument for the same reason as below:
            // editing the expectation must invalidate the cached run.
            if (snippet.expected) |expected_path| {
                run.addFileArg(b.path(expected_path));
            }

            verify_step.dependOn(&run.step);
            continue;
        }

        // Ship the wasm to the site's public dir, keyed by chapter/name.
        const install = b.addInstallFileWithDir(
            compile.getEmittedBin(),
            .{ .custom = wasm_out_dir },
            b.fmt("{s}.wasm", .{snippet.name}),
        );
        b.getInstallStep().dependOn(&install.step);

        if (snippet.runnable) {
            // Execute it through the WASI shim, exactly as the browser will.
            // `--no-warnings` keeps Node's WASI ExperimentalWarning off stderr,
            // which the Run step would otherwise treat as a failure.
            const run = b.addSystemCommand(&.{ "node", "--no-warnings", "tools/run-wasi.mjs" });
            if (snippet.fails) run.addArg("--expect-failure");
            run.addFileArg(compile.getEmittedBin());
            // Still 0: the runner translates "failed with the expected
            // message" into success, so this step means the same thing for
            // every snippet and the gate has one contract rather than two.
            run.expectExitCode(0);

            // Passed as a *file argument* rather than compared via
            // `expectStdOutEqual`, so the build system tracks it as an input
            // and editing it actually invalidates the cache.
            if (snippet.fails) {
                run.addFileArg(b.path(snippet.expected_error.?));
            } else if (snippet.expected) |expected_path| {
                run.addFileArg(b.path(expected_path));
            }

            verify_step.dependOn(&run.step);
        } else {
            // `//! norun`: compile-only, but still a real gate against API drift.
            verify_step.dependOn(&compile.step);
        }
    }

    // The interactive example under `examples/` is not a snippet: it takes
    // commands rather than producing one diffable output, so it is not scanned
    // above. Its unit tests still gate against API drift, run through the same
    // native runner as the threaded and socket snippets.
    {
        const example = b.addTest(.{
            .name = "example-todo",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/todo/todo.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        const run = b.addSystemCommand(&.{ "node", "tools/run-native.mjs" });
        run.addArtifactArg2(example, .{});
        run.expectExitCode(0);
        verify_step.dependOn(&run.step);
    }

    // The paint program's engine. Its tests run in `.safe` mode whatever the
    // snippets use, because a rounding bug in the compositing arithmetic is
    // exactly the overflow a safety check catches and a release build hides.
    // The browser build is installed for the site and must draw the demo
    // picture with the same pixels the native tests pinned: that one check
    // proves the wasm the reader runs agrees with the code the tests ran.
    {
        const engine_tests = b.addTest(.{
            .name = "paint-engine",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/paint/src/engine.zig"),
                .target = b.graph.host,
                .optimize = .safe,
            }),
        });
        const run_tests = b.addSystemCommand(&.{ "node", "tools/run-native.mjs" });
        run_tests.addArtifactArg2(engine_tests, .{});
        run_tests.expectExitCode(0);
        verify_step.dependOn(&run_tests.step);

        const paint_wasm = @import("examples/paint/build.zig").addWeb(b, b.path("examples/paint/src"), .small);
        const install_paint = b.addInstallFileWithDir(
            paint_wasm.getEmittedBin(),
            .{ .custom = "../web/public/apps/paint" },
            "paint.wasm",
        );
        b.getInstallStep().dependOn(&install_paint.step);

        const self_test = b.addSystemCommand(&.{ "node", "tools/check-paint-wasm.mjs" });
        self_test.addFileArg(paint_wasm.getEmittedBin());
        self_test.expectExitCode(0);
        verify_step.dependOn(&self_test.step);
    }

    // Record the exact compiler that verified these snippets, so the site can
    // state it rather than claiming a version nobody checked.
    const build_info = b.addWriteFiles().add("build-info.json", b.fmt(
        \\{{"zigVersion":"{f}","snippetCount":{d}}}
        \\
    , .{ @import("builtin").zig_version, snippets.items.len }));
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        build_info,
        .{ .custom = wasm_out_dir },
        "build-info.json",
    ).step);

    const manifest = writeManifest(b, snippets.items);
    const install_manifest = b.addInstallFileWithDir(
        manifest,
        .{ .custom = wasm_out_dir },
        "snippets.json",
    );
    manifest_step.dependOn(&install_manifest.step);
    b.getInstallStep().dependOn(&install_manifest.step);
}

const Snippet = struct {
    /// Unique slug, e.g. `02-language.optionals`.
    name: []const u8,
    /// Path to the `.zig` source, relative to the build root.
    path: []const u8,
    /// Chapter directory the snippet lives in.
    chapter: []const u8,
    kind: Kind,
    /// Optional sibling `.expected` file holding exact stdout.
    expected: ?[]const u8,
    /// Optional sibling `.stdin` file, fed to a native snippet's standard
    /// input. Only native snippets can have one: the browser's WASI shim has
    /// no stdin, so a wasm snippet that read one would pass here and fail on
    /// the page.
    stdin: ?[]const u8,
    /// Sibling `.expected-error` file, present only for `//! fails` snippets:
    /// text that must appear in stderr when the snippet does what it is there
    /// to demonstrate.
    expected_error: ?[]const u8,
    /// True for snippets marked `//! fails`: built with safety checks on
    /// (`.safe` rather than the site-wide `.small`) and required to fail with
    /// the message in its `.expected-error` file.
    ///
    /// This exists because the guide ships ReleaseSmall, where the safety
    /// checks are compiled out, so a chapter teaching what Zig does on an
    /// out-of-bounds read had nothing to point at: the artifact on the page
    /// would have read past the end and carried on. Marking the snippet gets
    /// the check back, keeps CI running it (asserting the failure, not
    /// tolerating it), and lets the reader press Run and watch it happen.
    ///
    /// Use this sparingly. `.safe` costs about 1.1 MB against 45 KB, paid by
    /// anyone who presses Run on that snippet.
    fails: bool,
    /// True for snippets marked `//! compile-fails`: never built to a binary,
    /// and required to fail compilation with the message in its
    /// `.expected-error` file. The page shows that message under the code.
    ///
    /// This exists for the comptime chapters, where the lesson is often a
    /// compile error: a `@compileError` with a custom message, or two units
    /// the type system will not add. Without it the message could only be a
    /// fenced block in prose, which nothing checks.
    compile_fails: bool,
    /// False for snippets marked `//! norun`: still compiled (so the API gate
    /// still applies) but never executed, because they need capabilities the
    /// browser sandbox lacks — a real filesystem, sockets.
    runnable: bool,
    /// The `//! norun` marker itself, kept separate from `runnable` because
    /// `runnable` is already false for every native snippet. A native snippet
    /// is normally still executed on the host; this one says don't.
    norun: bool,
    /// True for snippets marked `//! native`: built and run for the host
    /// instead of wasm32-wasi, because they do not compile for wasm at all
    /// (threads are the main case — wasm32-wasi is single-threaded). Also true
    /// whenever `link_libs` is non-empty, since linking a system C library is a
    /// host-only affair. Still fully gated by CI, just not shipped to the
    /// browser.
    native: bool,
    /// True for snippets marked `//! simd`: built with the wasm `simd128`
    /// feature, so `std.simd.suggestVectorLength` answers and the artifact
    /// really does contain vector instructions. Only the chapters that teach
    /// vectors ask for this; everything else stays baseline wasm so it runs on
    /// engines without SIMD.
    simd: bool,
    /// System libraries named by `//! link:` header lines, e.g. `sqlite3`.
    /// Each pulls in libc and is linked into the host binary. Empty for the
    /// pure-Zig snippets that are the common case.
    link_libs: []const []const u8,
    /// C headers named by `//! cinclude:` lines, e.g. `zlib.h`. These are what
    /// translate-c includes. When absent, the header defaults to `<lib>.h` for
    /// each linked library, which holds when a library's header matches its
    /// name (sqlite3) but not when it does not (lib `z` ships `zlib.h`).
    c_includes: []const []const u8,
    /// C files named by `//! csource:` lines, e.g. `calc.c`, sitting beside the
    /// snippet in its chapter directory and compiled into it. A snippet that
    /// vendors its own C needs nothing installed on the runner, which is what
    /// lets the Importing C chapter gate the shape it teaches rather than
    /// showing it as prose.
    c_sources: []const []const u8,

    const Kind = enum { exe, @"test" };

    /// True when this snippet involves C at all, in any of the three ways.
    /// All of them imply libc and a host build.
    fn needsC(self: Snippet) bool {
        return self.link_libs.len > 0 or self.c_includes.len > 0 or self.c_sources.len > 0;
    }
};

/// True when `marker` starts a line of `source`.
///
/// Substring search over the whole file was enough right up until a snippet's
/// header explained which marker it uses and why, at which point mentioning
/// `//! norun` in that sentence turned the snippet off: it stopped being run by
/// CI and lost its Run button, and every gate stayed green because a snippet
/// that is not run cannot fail. Anchoring to a line start costs nothing and
/// makes the markers safe to write about in the files they control.
fn hasMarker(source: []const u8, marker: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, marker)) return true;
    }
    return false;
}

/// Walk `root` and classify every `.zig` file found.
fn collect(b: *std.Build, root: []const u8, out: *std.ArrayList(Snippet)) !void {
    const io = b.graph.io;
    const build_root = b.root().root_dir.handle;

    // Discovering snippets by directory listing is exactly the kind of side
    // effect the configuration cache cannot track: without this, adding or
    // deleting a snippet is silently ignored (and a deleted one keeps failing
    // the build from a stale graph) until build.zig itself changes.
    b.graph.poisonCache();

    var dir = try build_root.openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(b.allocator);
    defer walker.deinit(io);

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        // `_name.zig` is a helper module imported by a snippet, not a
        // snippet in its own right.
        if (std.mem.startsWith(u8, entry.basename, "_")) continue;

        const rel = b.pathJoin(&.{ root, entry.path });
        const source = try build_root.readFileAlloc(io, rel, b.allocator, .limited(1 << 20));

        const stem = entry.basename[0 .. entry.basename.len - ".zig".len];
        const chapter = std.Io.Dir.path.dirname(entry.path) orelse ".";

        // A sibling `.expected` file, if the author supplied one.
        const expected_rel = b.fmt("{s}/{s}.expected", .{ root, replaceExt(b, entry.path) });
        const expected: ?[]const u8 = if (fileExists(b, expected_rel)) expected_rel else null;

        // A `//! fails` snippet without its expectation would be a snippet
        // nobody checks: the runner would have nothing to match and would have
        // to accept any failure, including the compile-shaped ones a rewrite
        // introduces by accident.
        const fails = hasMarker(source, "//! fails");
        const compile_fails = hasMarker(source, "//! compile-fails");
        const expected_error_rel =
            b.fmt("{s}/{s}.expected-error", .{ root, replaceExt(b, entry.path) });
        const expected_error: ?[]const u8 =
            if (fileExists(b, expected_error_rel)) expected_error_rel else null;
        if ((fails or compile_fails) and expected_error == null) {
            std.debug.panic(
                "{s} is marked `//! {s}` but has no sibling {s} naming the message it must fail with",
                .{ rel, if (fails) "fails" else "compile-fails", expected_error_rel },
            );
        }

        const stdin_rel = b.fmt("{s}/{s}.stdin", .{ root, replaceExt(b, entry.path) });
        const stdin: ?[]const u8 = if (fileExists(b, stdin_rel)) stdin_rel else null;

        const link_libs = parseDirectiveList(b, source, "//! link:");
        const c_includes = parseDirectiveList(b, source, "//! cinclude:");
        const c_sources = parseDirectiveList(b, source, "//! csource:");
        const norun = hasMarker(source, "//! norun");
        const simd = hasMarker(source, "//! simd");
        // A C-linked snippet is inherently a host build; treat it as native
        // even without an explicit `//! native` line.
        const native = hasMarker(source, "//! native") or
            link_libs.len > 0 or c_includes.len > 0 or c_sources.len > 0;
        // A compile-fails snippet is compiled as a wasm executable and nothing
        // else, so the markers that change how a binary is built or run have
        // nothing to act on. Refusing the pair is clearer than ignoring one.
        if (compile_fails and (fails or norun or native or simd)) {
            std.debug.panic(
                "{s}: `//! compile-fails` cannot be combined with fails, norun, native, simd or C markers",
                .{rel},
            );
        }
        if (compile_fails and std.mem.find(u8, source, "pub fn main") == null) {
            std.debug.panic("{s}: a `//! compile-fails` snippet needs `pub fn main`", .{rel});
        }
        if (stdin != null and !native) {
            std.debug.panic(
                "{s} has a sibling {s}, but only a `//! native` snippet is given stdin: " ++
                    "the browser runs the wasm with none, so the page would not match CI",
                .{ rel, stdin_rel },
            );
        }

        try out.append(b.allocator, .{
            .name = b.fmt("{s}.{s}", .{ chapter, stem }),
            .path = rel,
            .chapter = b.dupe(chapter),
            .kind = if (std.mem.find(u8, source, "pub fn main") != null) .exe else .@"test",
            .expected = expected,
            .stdin = stdin,
            .expected_error = expected_error,
            .fails = fails,
            .compile_fails = compile_fails,
            // `//! norun`, native and compile-fails snippets have no wasm to ship.
            .runnable = !norun and !native and !compile_fails,
            .norun = norun,
            .native = native,
            .simd = simd,
            .link_libs = link_libs,
            .c_includes = c_includes,
            .c_sources = c_sources,
        });
    }

    // Deterministic ordering so builds are reproducible.
    std.mem.sort(Snippet, out.items, {}, struct {
        fn lessThan(_: void, a: Snippet, c: Snippet) bool {
            return std.mem.order(u8, a.name, c.name) == .lt;
        }
    }.lessThan);
}

/// Walk `root` for chapter pages, so the deprecation check can hold prose to
/// the same standard as code. A chapter that names an old symbol without
/// naming the current one is stale in exactly the way a snippet would be.
fn collectFiles(b: *std.Build, root: []const u8, extension: []const u8, out: *std.ArrayList([]const u8)) !void {
    const io = b.graph.io;
    const build_root = b.root().root_dir.handle;

    // Same reason as `collect`: a directory listing is a side effect the
    // configuration cache cannot track, so a new chapter would go unscanned.
    b.graph.poisonCache();

    var dir = try build_root.openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(b.allocator);
    defer walker.deinit(io);

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, extension)) continue;
        try out.append(b.allocator, b.pathJoin(&.{ root, entry.path }));
    }

    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.order(u8, a, c) == .lt;
        }
    }.lessThan);
}

/// Serialize the snippet index the Astro build reads to render playgrounds.
fn writeManifest(b: *std.Build, snippets: []const Snippet) std.Build.LazyPath {
    var allocating: std.Io.Writer.Allocating = .init(b.allocator);
    const w = &allocating.writer;

    w.writeAll("[\n") catch @panic("OOM");
    for (snippets, 0..) |s, i| {
        w.print(
            \\  {{"name":"{s}","chapter":"{s}","kind":"{t}","source":"{s}","wasm":"{s}.wasm","runnable":{},"expectFail":{},"compileFails":{}}}
        , .{ s.name, s.chapter, s.kind, s.path, s.name, s.runnable, s.fails, s.compile_fails }) catch @panic("OOM");
        w.writeAll(if (i + 1 == snippets.len) "\n" else ",\n") catch @panic("OOM");
    }
    w.writeAll("]\n") catch @panic("OOM");

    return b.addWriteFiles().add("snippets.json", allocating.written());
}

/// Build a C header for translate-c to consume: one `#include` per requested
/// header. When a snippet names no `//! cinclude:` headers, fall back to
/// `<lib>.h` for each linked library, which holds when a library's header
/// matches its name (sqlite3 -> sqlite3.h) but not otherwise (lib `z` ->
/// zlib.h), which is exactly why `//! cinclude:` exists.
fn cImportHeader(
    b: *std.Build,
    libs: []const []const u8,
    includes: []const []const u8,
) std.Build.LazyPath {
    var allocating: std.Io.Writer.Allocating = .init(b.allocator);
    if (includes.len > 0) {
        for (includes) |hdr| {
            allocating.writer.print("#include <{s}>\n", .{hdr}) catch @panic("OOM");
        }
    } else {
        for (libs) |lib| {
            allocating.writer.print("#include <{s}.h>\n", .{lib}) catch @panic("OOM");
        }
    }
    return b.addWriteFiles().add("c_imports.h", allocating.written());
}

/// Collect the values of a repeated `//! <prefix>` header directive. Each value
/// is a comma- or space-separated list, so both `//! link: sqlite3` and
/// `//! link: foo, bar` work, and the directive may repeat across lines.
fn parseDirectiveList(b: *std.Build, source: []const u8, prefix: []const u8) []const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
        var toks = std.mem.tokenizeAny(u8, trimmed[prefix.len..], " \t,");
        while (toks.next()) |tok| items.append(b.allocator, b.dupe(tok)) catch @panic("OOM");
    }
    return items.toOwnedSlice(b.allocator) catch @panic("OOM");
}

fn replaceExt(b: *std.Build, path: []const u8) []const u8 {
    return b.dupe(path[0 .. path.len - ".zig".len]);
}

fn fileExists(b: *std.Build, rel: []const u8) bool {
    b.root().root_dir.handle.access(b.graph.io, rel, .{}) catch return false;
    return true;
}

fn readFile(b: *std.Build, rel: []const u8) []const u8 {
    return b.root().root_dir.handle.readFileAlloc(
        b.graph.io,
        rel,
        b.allocator,
        .limited(1 << 20),
    ) catch |err| {
        std.debug.panic("failed to read {s}: {t}", .{ rel, err });
    };
}
