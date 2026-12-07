//! The proxies' images: built (or pulled) BEFORE any measurement, and in the
//! cloud before the fleet exists.
//!
//! `bench images` runs on the CI runner. It resolves tonight's zoxy, builds
//! every image compose builds, and exports each service's filesystem and the
//! merged compose spec into `roots/` (native.zig `exportImages`), which ships
//! in the payload. The fleet installs no docker: `bench native prepare`
//! unpacks from `roots/`, and the suite reads `roots/manifest.json` for what
//! built and from which zoxy. Locally, `bench suite --local` builds the same
//! way into the machine's own docker (`buildProxies`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const commands = @import("commands.zig");
const native = @import("native.zig");
const redact = @import("redact.zig");
const remote = @import("remote.zig");
const suite = @import("suite.zig");

/// Must match the `FROM` in proxies/zoxy/Dockerfile. A mismatch fails zoxy's
/// build loudly on a missing image, which is the right way for it to fail.
pub const zig_toolchain_tag = "zoxy-bench/zig:0.17.1";

/// The cache tag for a proxy whose image is a pure function of this repo, else
/// null. zoxy is excluded: it tracks a moving ref, and a wrongly-keyed cache
/// would silently benchmark a stale binary. The CI cache key is the hash of
/// the files that make it (nightly.yml).
pub fn cacheableImage(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "pingora")) return "zoxy-bench/pingora-http:0.9";
    return null;
}

/// Where `bench images` leaves the manifest, relative to the payload root.
pub const manifest_path = native.roots_dir ++ "/manifest.json";

/// What the runner built, for the suite on the fleet.
pub const Manifest = struct {
    /// The zoxy every profile of the run measures; null when zoxy was not in
    /// the set or could not be resolved (then it is also in `failed`).
    zoxy: ?Zoxy = null,
    /// Proxies with no image, and why. The suite records each as a build
    /// failure; every other proxy still runs.
    failed: []const Failure = &.{},

    pub const Zoxy = struct {
        flavour: []const u8,
        ref: []const u8,
        cpu: []const u8,
        optimize: ?[]const u8 = null,
        /// What `ref` pointed at before the build: the stale-build check
        /// compares it with the commit the image baked.
        ref_sha: ?[]const u8 = null,

        pub fn source(self: Zoxy) suite.ZoxySource {
            return .{ .flavour = self.flavour, .ref = self.ref, .cpu = self.cpu, .optimize = self.optimize };
        }
    };

    pub const Failure = struct { name: []const u8, reason: []const u8 };

    pub fn read(arena: Allocator, io: Io, path: []const u8) !Manifest {
        const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        return std.json.parseFromSliceLeaky(Manifest, arena, text, .{ .ignore_unknown_fields = true });
    }

    pub fn reasonFor(self: Manifest, name: []const u8) ?[]const u8 {
        for (self.failed) |f| if (std.mem.eql(u8, f.name, name)) return f.reason;
        return null;
    }
};

pub const BuildOptions = struct {
    host: remote.Host,
    /// The directory holding compose.yaml, on `host`.
    dir: []const u8,
    /// `docker compose -f ...`, the files the images are built from.
    compose_cmd: []const u8,
    proxies: []const []const u8,
    /// Null when zoxy is in `proxies` but could not be resolved.
    zoxy: ?suite.ZoxySource,
    /// `docker save` tarballs of the `cacheableImage`s and the zig toolchain,
    /// `<dir>/<name>.tar`, on `host`. Null: no cache.
    cache_dir: ?[]const u8 = null,
};

/// Build every image compose builds, one proxy at a time. A failure marks only
/// that proxy (`failed`, name -> reason); the stock images are pulled later,
/// by whoever runs them. Retried: builds hit the network, and one transient
/// failure would cost the night (run 30749146321).
pub fn buildProxies(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    o: BuildOptions,
    failed: *std.StringArrayHashMapUnmanaged([]const u8),
) !void {
    // The Zig toolchain zoxy's Dockerfile builds `FROM`. Only a source build
    // needs it: BuildKit skips unreached stages.
    for (o.proxies) |name| {
        if (!std.mem.eql(u8, name, "zoxy")) continue;
        const z = o.zoxy orelse break;
        if (!std.mem.eql(u8, z.flavour, "source")) break;
        redact.log("bench: [zig] toolchain", .{});
        const how = try cachedBuild(gpa, arena, io, o, "zig", zig_toolchain_tag, try std.fmt.allocPrint(
            arena,
            "cd {s} && docker build -t {s} proxies/zig",
            .{ o.dir, zig_toolchain_tag },
        ));
        // zoxy's build then fails loudly on the missing FROM; every other
        // proxy is unaffected.
        redact.log("bench: [zig] toolchain {s}", .{how});
        break;
    }

    for (o.proxies) |name| {
        if (std.mem.eql(u8, name, "zoxy") and o.zoxy == null) {
            try failed.put(arena, name, "image build skipped: tonight's zoxy could not be resolved");
            redact.log("bench: [zoxy] BUILD SKIPPED — no resolved source", .{});
            continue;
        }
        redact.log("bench: [{s}] building", .{name});
        const t0 = Io.Timestamp.now(io, .awake);
        const cmd = try std.fmt.allocPrint(arena, "cd {s} && {s}{s} --profile {s} build {s}", .{
            o.dir,
            if (std.mem.eql(u8, name, "zoxy")) try zoxyEnv(arena, o.zoxy) else "",
            o.compose_cmd,
            name,
            name,
        });
        const how = if (cacheableImage(name)) |tag|
            try cachedBuild(gpa, arena, io, o, name, tag, cmd)
        else
            try retriedBuild(gpa, arena, io, o.host, name, cmd);
        const secs = @as(f64, @floatFromInt(
            t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds,
        )) / std.time.ns_per_s;
        // Say which, so a failed build never reads as "built" (run #21).
        if (std.mem.eql(u8, how, "FAILED")) {
            try failed.put(arena, name, "image build failed");
            redact.log("bench: [{s}] BUILD FAILED after {d:.0}s", .{ name, secs });
        } else {
            redact.log("bench: [{s}] {s} in {d:.0}s", .{ name, how, secs });
        }
    }
}

/// `ZOXY_FLAVOUR=.. ZOXY_REF=.. ZOXY_CPU=.. [ZOXY_OPTIMIZE=..] `: all of them
/// form zoxy's image tag, so its build, export and start must agree; without
/// them compose builds a floating main.
pub fn zoxyEnv(arena: Allocator, zoxy: ?suite.ZoxySource) ![]const u8 {
    const z = zoxy orelse return "";
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "ZOXY_FLAVOUR={s} ZOXY_REF={s} ZOXY_CPU={s} ", .{ z.flavour, z.ref, z.cpu });
    if (z.optimize) |mode| try buf.print(arena, "ZOXY_OPTIMIZE={s} ", .{mode});
    return buf.items;
}

/// "built" or "FAILED".
fn retriedBuild(gpa: Allocator, arena: Allocator, io: Io, host: remote.Host, name: []const u8, cmd: []const u8) ![]const u8 {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        if (remote.check(gpa, arena, io, host, try std.fmt.allocPrint(arena, "build {s}", .{name}), cmd, build_deadline)) |_| {
            return "built";
        } else |_| {
            if (attempt >= build_attempts) return "FAILED";
            redact.log("bench: [{s}] build attempt {d}/{d} failed, retrying", .{ name, attempt, build_attempts });
            io.sleep(.fromNanoseconds(build_retry_backoff), .awake) catch {};
        }
    }
}

/// A build whose result is a pure function of this repo: loaded from the cache
/// when it has `tag`, else built and saved. "restored from cache", "built" or
/// "FAILED".
fn cachedBuild(gpa: Allocator, arena: Allocator, io: Io, o: BuildOptions, name: []const u8, tag: []const u8, cmd: []const u8) ![]const u8 {
    const cache = o.cache_dir orelse return retriedBuild(gpa, arena, io, o.host, name, cmd);
    const file = try std.fmt.allocPrint(arena, "{s}/{s}.tar", .{ cache, name });
    // `|| true`: a miss is normal, not a failure; the HIT marker decides.
    const restored = remote.check(gpa, arena, io, o.host, try std.fmt.allocPrint(arena, "cache restore {s}", .{name}), try std.fmt.allocPrint(
        arena,
        "test -s {s} && docker load -i {s} >/dev/null && docker image inspect {s} >/dev/null && echo HIT || true",
        .{ file, file, tag },
    ), build_deadline) catch null;
    if (restored) |r| {
        if (std.mem.indexOf(u8, r.stdout, "HIT") != null) return "restored from cache";
    }
    const how = try retriedBuild(gpa, arena, io, o.host, name, cmd);
    // Populate the cache only from a build that succeeded.
    if (std.mem.eql(u8, how, "built")) {
        _ = remote.check(gpa, arena, io, o.host, try std.fmt.allocPrint(arena, "cache save {s}", .{name}), try std.fmt.allocPrint(
            arena,
            "mkdir -p {s} && docker save {s} -o {s}.part && mv {s}.part {s}",
            .{ cache, tag, file, file, file },
        ), build_deadline) catch {};
    }
    return how;
}

const build_deadline: u64 = 900 * std.time.ns_per_s;
/// `build_deadline` bounds one attempt.
const build_attempts: u32 = 2;
const build_retry_backoff: u64 = 15 * std.time.ns_per_s;

/// The origins every fleet runs, whatever the proxy set.
const backends = [_][]const u8{ "backend0", "backend1", "backend2", "backend3" };

const usage =
    \\usage: bench images --out <dir> [--proxies a,b,...] [--zoxy-ref <ref>] [--cache <dir>]
    \\
    \\Build (or pull) every image tonight's fleet runs and export it for
    \\`bench native prepare`, with roots/manifest.json for the suite. Runs on
    \\the CI runner, in the repository root, with docker. --proxies defaults to
    \\BENCH_PROXIES, --zoxy-ref to BENCH_ZOXY_REF (empty: the latest release).
    \\
;

/// `bench images`. Exit 0 when the origins exported, whatever happened to
/// the proxies (each failure is in the manifest, and the suite records it);
/// 1 when the fleet could not run at all.
pub fn main(init: std.process.Init, args: []const [:0]const u8) !void {
    // One shot: every command's output lives until exit, so the helpers that
    // hand back gpa-owned output (remote.check, native's run) get the arena.
    const arena = init.arena.allocator();
    const gpa = arena;
    const io = init.io;
    const environ = init.minimal.environ;

    var out: ?[]const u8 = null;
    var proxies_spec: []const u8 = commands.Env.get(environ, "BENCH_PROXIES");
    var zoxy_ref: []const u8 = commands.Env.get(environ, "BENCH_ZOXY_REF");
    var cache_dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (i + 1 >= args.len) {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
        const v = args[i + 1];
        if (std.mem.eql(u8, a, "--out")) {
            out = v;
        } else if (std.mem.eql(u8, a, "--proxies")) {
            proxies_spec = v;
        } else if (std.mem.eql(u8, a, "--zoxy-ref")) {
            zoxy_ref = v;
        } else if (std.mem.eql(u8, a, "--cache")) {
            cache_dir = v;
        } else {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
        i += 1;
    }
    const out_dir = out orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const proxies = commands.parseProxies(arena, if (proxies_spec.len > 0) proxies_spec else "zoxy,haproxy,nginx,pingora,envoy") catch {
        std.process.exit(2);
    };

    // Resolved once per run, here: every profile measures this zoxy, so a
    // release published mid-run cannot split the run.
    const here: suite.Fleet = .{ .proxy_ip = "127.0.0.1", .backend_ips = &.{}, .ssh = null, .remote_dir = "." };
    var manifest: Manifest = .{};
    var failed: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    const wants_zoxy = for (proxies) |name| {
        if (std.mem.eql(u8, name, "zoxy")) break true;
    } else false;
    var zoxy_src: ?suite.ZoxySource = null;
    if (wants_zoxy) {
        zoxy_src = if (zoxy_ref.len > 0) suite.zoxyOverride(zoxy_ref) else suite.resolveZoxySource(gpa, arena, io, here, 60 * std.time.ns_per_s);
        if (zoxy_src) |z| {
            redact.log("bench: [zoxy] {s} build at {s} (cpu {s})", .{ z.flavour, z.ref, z.cpu });
            // Resolved BEFORE the build, so a legitimate push during it isn't
            // mistaken for a stale build.
            const sha = suite.resolveRef(gpa, arena, io, here, z.ref, 60 * std.time.ns_per_s);
            if (sha) |s| {
                redact.log("bench: [zoxy] ref {s} -> {s}", .{ z.ref, s });
            } else {
                redact.log("bench: [zoxy] could not resolve ref {s}; freshness unchecked", .{z.ref});
            }
            manifest.zoxy = .{ .flavour = z.flavour, .ref = z.ref, .cpu = z.cpu, .optimize = z.optimize, .ref_sha = sha };
        } else if (zoxy_ref.len > 0) {
            redact.log("bench: [zoxy] BENCH_ZOXY_REF '{s}' is not a commit or tag an image can be tagged with — zoxy cannot build", .{zoxy_ref});
        } else {
            redact.log("bench: [zoxy] could not resolve the latest release — zoxy cannot build", .{});
        }
    }

    try buildProxies(gpa, arena, io, .{
        .host = .local,
        .dir = ".",
        .compose_cmd = "docker compose " ++ native.compose_files,
        .proxies = proxies,
        .zoxy = zoxy_src,
        .cache_dir = cache_dir,
    }, &failed);

    // Export what built, and the origins. zoxy's tag needs its variables.
    var services: std.ArrayList([]const u8) = .empty;
    for (proxies) |name| if (!failed.contains(name)) try services.append(arena, name);
    try services.appendSlice(arena, &backends);
    var vars: native.Vars = .empty;
    if (zoxy_src) |z| {
        try vars.put(arena, "ZOXY_FLAVOUR", z.flavour);
        try vars.put(arena, "ZOXY_REF", z.ref);
        try vars.put(arena, "ZOXY_CPU", z.cpu);
        if (z.optimize) |mode| try vars.put(arena, "ZOXY_OPTIMIZE", mode);
    }
    try native.exportImages(gpa, arena, io, out_dir, services.items, &vars, &failed);

    var failures: std.ArrayList(Manifest.Failure) = .empty;
    var it = failed.iterator();
    while (it.next()) |e| try failures.append(arena, .{ .name = e.key_ptr.*, .reason = e.value_ptr.* });
    manifest.failed = failures.items;
    const text = try std.json.Stringify.valueAlloc(arena, manifest, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/manifest.json", .{out_dir}), .data = text });

    for (backends) |b| {
        if (failed.contains(b)) {
            redact.log("bench: [{s}] the origin's image did not export: the fleet cannot run", .{b});
            std.process.exit(1);
        }
    }
    redact.log("bench: images ready in {s}: {d} of {d} proxies", .{ out_dir, proxies.len - (failures.items.len), proxies.len });
}

test "the manifest round-trips, and names each failure's reason" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const m: Manifest = .{
        .zoxy = .{ .flavour = "release", .ref = "v2.1.1", .cpu = "x86_64_v3", .ref_sha = "10382c17f900bfd66b9d10216ed54155a52ee77a" },
        .failed = &.{.{ .name = "pingora", .reason = "image build failed" }},
    };
    const text = try std.json.Stringify.valueAlloc(arena, m, .{});
    const back = try std.json.parseFromSliceLeaky(Manifest, arena, text, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("v2.1.1", back.zoxy.?.ref);
    try std.testing.expectEqualStrings("x86_64_v3", back.zoxy.?.source().cpu);
    try std.testing.expect(back.zoxy.?.optimize == null);
    try std.testing.expectEqualStrings("image build failed", back.reasonFor("pingora").?);
    try std.testing.expect(back.reasonFor("zoxy") == null);

    // No zoxy in the set: the field is null, not an empty object.
    const none = try std.json.parseFromSliceLeaky(Manifest, arena, "{\"zoxy\":null,\"failed\":[]}", .{});
    try std.testing.expect(none.zoxy == null);
}

test "zoxy's build variables name its whole image tag" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings(
        "ZOXY_FLAVOUR=source ZOXY_REF=abc123 ZOXY_CPU=x86_64_v3 ZOXY_OPTIMIZE=ReleaseSafe ",
        try zoxyEnv(a.allocator(), suite.zoxyOverride("abc123")),
    );
    try std.testing.expectEqualStrings("", try zoxyEnv(a.allocator(), null));
}
