//! The fleet's runtime: every service runs as a systemd unit from its image's
//! exported filesystem, with no container engine running during measurement.
//!
//! compose.yaml (+ compose.cloud.yaml) stays the one description of what runs.
//! Docker is only the packaging tool, and only on the CI runner: `bench images`
//! (images.zig) builds and pulls there, and `exportImages` writes each image's
//! filesystem, its config and the merged, uninterpolated compose spec into
//! `roots/`, which ships in the payload. The fleet has no docker at all:
//! `prepare` unpacks a service's image from `roots/` into a plain directory,
//! and `start` interpolates the spec with the turn's variables and hands it to
//! systemd: cgroup limits (cpus, cpuset, mem_limit), ulimits, bind mounts, the
//! image's entrypoint, user, environment and stop signal. `start` refuses to
//! run if a docker engine is up anyway.
//!
//! What a container added and this does not: overlayfs, docker's default
//! seccomp filter, the per-container network namespace (the cloud already ran
//! host-networked), conntrack on every connection (dockerd's nat and `ct
//! state` rules turned it on host-wide), a log pipe drained by dockerd (a unit's
//! stdout and stderr append to a file), and healthchecks executed inside the
//! measured cgroup every 30s. Everything else — the binaries, their
//! libraries, configs, entrypoints — is byte-for-byte the image's.
//!
//! An image's USER is honoured as docker does, from the image's own passwd
//! and group: systemd's User= would look it up on the host, so the unit
//! starts on this binary (`exec-as`), which drops to the user and becomes the
//! entrypoint.
//!
//! The exporter replaces cAdvisor: it reads the units' cgroups when asked and
//! serves them in cAdvisor's exposition format (series names, `name` label,
//! millisecond timestamps), so `cadvisor.zig` polls it unchanged. The
//! timestamp is the instant of the read, where cAdvisor's was its last
//! housekeeping pass.
//!
//! Every verb runs ON the fleet host, as root (`sudo ./bench native ...`), from
//! the payload directory, where `roots/` lives. `plan` is the exception: it
//! prints what `start` would run, for CI and for reading.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

const cadvisor = @import("cadvisor.zig");
const remote = @import("remote.zig");

const Allocator = std.mem.Allocator;

/// What `exportImages` writes on the runner, in the payload as `roots/`:
///   compose.json             `docker compose config --no-interpolate
///                            --no-path-resolution --format json`: bind sources
///                            stay relative to the payload directory
///   <service>/image.json     `docker image inspect`
///   <service>/image.ref      the image reference the spec named, interpolated
///   images/<id>.tar.gz       `docker export` of a container of that image, one
///                            per image (the nginx proxy and the four backends
///                            share one)
pub const roots_dir = "roots";

/// Everything `prepare` keeps, per service: `<state_root>/<service>/`.
///   rootfs/        the image's filesystem (unpacked with numeric owners)
///   compose.json   roots/compose.json with bind sources made absolute
///   image.json     `docker image inspect`, from the runner
///   image.ref      the image reference the spec named, interpolated
///   turn/          rebuilt by every `start`: tmp/ (the service's /tmp),
///                  hosts (its /etc/hosts), output.log (its stdout and
///                  stderr) and invocation (the systemd invocation id its
///                  journal is filtered by)
pub const state_root = "/var/lib/bench/native";

/// Every measured unit lives here; `isolate` keeps everything else off the
/// cores the proxy is pinned to.
const bench_slice = "bench.slice";

/// The compose files, relative to the repository root. Same pair the suite
/// builds with (suite.zig `Fleet.composeCmd`).
pub const compose_files = "-f compose.yaml -f compose.cloud.yaml";

pub const exporter_unit = "bench-exporter.service";
pub const exporter_port: u16 = 8081;

const usage =
    \\usage: bench native <verb> ...      (on a fleet host, as root, in the payload dir)
    \\
    \\  prepare <service> [K=V...]                 unpack the service's image from roots/ (no-op if current)
    \\  start   <service> [--keep] [K=V...]        run it as a unit; wait until its healthcheck passes
    \\  stop    <service>... | --proxies           stop units and verify they are gone
    \\  up      <service> [K=V...]                 prepare, then start --keep
    \\  ps                                         running bench units (and `docker` if it runs)
    \\  logs    <service> [--tail-bytes N] [path]  this turn's output and journal, then files from its view
    \\  run     <service> <argv...>                one command inside the service's filesystem
    \\  image   <service>                          the image reference it was prepared from
    \\  isolate                                    keep every other process off core 0
    \\  exporter [--port N]                        serve the units' cgroup CPU and memory
    \\  exporter-up [--port N]                     start the exporter as a unit, if not running
    \\  plan    <service> --compose <json> [K=V...] print the unit `start` would create
    \\  exec-as <uid> <gid> <groups> -- <argv...>  (inside a unit) drop to the image's user, exec
    \\
;

// ------------------------------------------------------------ interpolation --

/// The turn's variables, `K=V` from the command line. Nothing else: the suite
/// passes every result-deciding value explicitly (suite.zig `envPrefix`).
pub const Vars = std.StringArrayHashMapUnmanaged([]const u8);

pub fn parseVars(arena: Allocator, args: []const []const u8) !Vars {
    var vars: Vars = .empty;
    for (args) |a| {
        const eq = std.mem.indexOfScalar(u8, a, '=') orelse return error.NotAVariable;
        if (eq == 0) return error.NotAVariable;
        try vars.put(arena, a[0..eq], a[eq + 1 ..]);
    }
    return vars;
}

/// Compose's interpolation: `$$`, `$NAME`, `${NAME}`, and the `-`, `:-`, `+`,
/// `:+`, `?`, `:?` forms, nested in their words. An unset variable with no
/// default becomes empty, as compose makes it (compose warns; a missing
/// backend address is caught by the identity and warm checks downstream).
pub const InterpolateError = error{ UnterminatedVariable, BadVariable, RequiredVariable, OutOfMemory };

pub fn interpolate(arena: Allocator, s: []const u8, vars: *const Vars) InterpolateError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c != '$' or i + 1 >= s.len) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        const n = s[i + 1];
        if (n == '$') {
            try out.append(arena, '$');
            i += 2;
        } else if (n == '{') {
            const close = matchingBrace(s, i + 2) orelse return error.UnterminatedVariable;
            try expandBraced(arena, &out, s[i + 2 .. close], vars);
            i = close + 1;
        } else if (isNameStart(n)) {
            var j = i + 1;
            while (j < s.len and isNameChar(s[j])) j += 1;
            try out.appendSlice(arena, vars.get(s[i + 1 .. j]) orelse "");
            i = j;
        } else {
            try out.append(arena, '$');
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn matchingBrace(s: []const u8, from: usize) ?usize {
    var depth: usize = 1;
    var i = from;
    while (i < s.len) : (i += 1) {
        if (s[i] == '$' and i + 1 < s.len and s[i + 1] == '{') {
            depth += 1;
            i += 1;
        } else if (s[i] == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn expandBraced(arena: Allocator, out: *std.ArrayList(u8), body: []const u8, vars: *const Vars) InterpolateError!void {
    var j: usize = 0;
    while (j < body.len and isNameChar(body[j])) j += 1;
    if (j == 0 or !isNameStart(body[0])) return error.BadVariable;
    const name = body[0..j];
    const value = vars.get(name);
    const rest = body[j..];
    if (rest.len == 0) {
        try out.appendSlice(arena, value orelse "");
        return;
    }
    const colon = rest[0] == ':';
    const op_at: usize = if (colon) 1 else 0;
    if (op_at >= rest.len) return error.BadVariable;
    const op = rest[op_at];
    const word = rest[op_at + 1 ..];
    // With `:`, empty counts as unset.
    const set = if (value) |v| (!colon or v.len > 0) else false;
    switch (op) {
        '-' => try out.appendSlice(arena, if (set) value.? else try interpolate(arena, word, vars)),
        '+' => if (set) try out.appendSlice(arena, try interpolate(arena, word, vars)),
        '?' => {
            if (!set) {
                std.debug.print("bench native: required variable {s} is not set: {s}\n", .{ name, word });
                return error.RequiredVariable;
            }
            try out.appendSlice(arena, value.?);
        },
        else => return error.BadVariable,
    }
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// ------------------------------------------------------------- compose spec --

/// The service keys `start` understands. Anything else in a service is
/// refused, not ignored: a key compose honours and this does not would run a
/// different service than compose.yaml describes (compose.yaml once gained
/// `sysctls`, which a host-networked process cannot have, PR #22).
const known_keys = [_][]const u8{
    "image",        "build",       "container_name", "profiles",
    "environment",  "volumes",     "tmpfs",          "ulimits",
    "cpus",         "cpuset",      "mem_limit",      "extra_hosts",
    "network_mode", "healthcheck", "depends_on",     "restart",
    "entrypoint",   "command",     "ports",          "security_opt",
    "user",         "working_dir",
};

/// A bind mount: host `src` at `dst` inside the service's filesystem.
pub const Bind = struct { src: []const u8, dst: []const u8, ro: bool };

pub const Health = struct {
    /// Run inside the service's filesystem; `CMD-SHELL` becomes `sh -c`.
    argv: []const []const u8,
    interval_ns: u64,
    timeout_ns: u64,
    start_period_ns: u64,
    start_interval_ns: u64,
    retries: u32,

    /// How long `start` waits for a first pass: the grace period plus every
    /// retry compose would allow before calling it unhealthy, capped so the
    /// suite's own start deadline (suite.zig `deadline.start`) always fires
    /// second.
    pub fn budgetNs(self: Health) u64 {
        const b = self.start_period_ns + @as(u64, self.retries) * self.interval_ns;
        return @min(@max(b, 10 * std.time.ns_per_s), max_health_wait_ns);
    }

    /// Between attempts: compose's `start_interval` while in the start period.
    pub fn pauseNs(self: Health, waited_ns: u64) u64 {
        if (waited_ns < self.start_period_ns and self.start_interval_ns > 0) return self.start_interval_ns;
        return @min(self.interval_ns, 2 * std.time.ns_per_s);
    }
};

const max_health_wait_ns: u64 = 100 * std.time.ns_per_s;

/// The image's own runtime config, from `docker image inspect`.
pub const ImageConfig = struct {
    env: []const []const u8 = &.{},
    entrypoint: ?[]const []const u8 = null,
    cmd: ?[]const []const u8 = null,
    user: []const u8 = "",
    working_dir: []const u8 = "",
    stop_signal: []const u8 = "",

    pub fn fromInspect(arena: Allocator, text: []const u8) !ImageConfig {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        // `docker image inspect` prints an array of one.
        const img = switch (v) {
            .array => |a| if (a.items.len == 1) a.items[0] else return error.BadInspect,
            .object => v,
            else => return error.BadInspect,
        };
        const cfg = (img.object.get("Config") orelse return error.BadInspect);
        if (cfg != .object) return error.BadInspect;
        const o = cfg.object;
        return .{
            .env = try strList(arena, o.get("Env")) orelse &.{},
            .entrypoint = try strList(arena, o.get("Entrypoint")),
            .cmd = try strList(arena, o.get("Cmd")),
            .user = strOr(o.get("User"), ""),
            .working_dir = strOr(o.get("WorkingDir"), ""),
            .stop_signal = strOr(o.get("StopSignal"), ""),
        };
    }
};

/// What `start` hands systemd for one service, interpolated.
pub const Plan = struct {
    service: []const u8,
    unit: []const u8,
    rootfs: []const u8,
    /// `-p` properties, in order. Bind mounts are separate: `start` must
    /// create their mount points first.
    props: []const []const u8,
    binds: []const Bind,
    tmpfs: []const []const u8,
    /// Whether the spec mounts its own /tmp; if not, the turn's directory is.
    owns_tmp: bool,
    env: []const []const u8,
    /// argv[0] may be relative: `start` resolves it against the image's PATH
    /// inside `rootfs`, where systemd will exec it.
    argv: []const []const u8,
    /// The image's user (name or id, `user:group`), resolved by `start`
    /// against the filesystem's own /etc/passwd.
    user: []const u8,
    hosts: []const u8,
    health: ?Health,
};

/// Translate one service. `image` is null for `plan` without an image.
pub fn buildPlan(
    arena: Allocator,
    compose_json: []const u8,
    service: []const u8,
    image: ?ImageConfig,
    vars: *const Vars,
) !Plan {
    try checkServiceName(service);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, compose_json, .{});
    if (root != .object) return error.BadCompose;
    const services = root.object.get("services") orelse return error.BadCompose;
    if (services != .object) return error.BadCompose;
    const sv = services.object.get(service) orelse {
        std.debug.print("bench native: compose has no service '{s}'\n", .{service});
        return error.NoSuchService;
    };
    if (sv != .object) return error.BadCompose;
    const s = sv.object;

    // Refuse what this cannot honour.
    {
        var it = s.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            for (known_keys) |k| {
                if (std.mem.eql(u8, k, key)) break;
            } else {
                std.debug.print(
                    "bench native: service '{s}' sets `{s}`, which the native runtime does not implement; " ++
                        "map it in native.zig or keep it out of what the fleet runs\n",
                    .{ service, key },
                );
                return error.UnsupportedKey;
            }
        }
    }
    // Host networking is the only kind a unit has.
    const netmode = strOr(s.get("network_mode"), "");
    if (!std.mem.eql(u8, netmode, "host")) {
        std.debug.print("bench native: service '{s}' must be `network_mode: host` (compose.cloud.yaml): a unit shares the host's network\n", .{service});
        return error.NotHostNetworked;
    }
    if (s.get("restart")) |r| {
        if (r != .string or !std.mem.eql(u8, r.string, "no")) {
            std.debug.print("bench native: service '{s}': only `restart: \"no\"` — a crashed proxy must fail its turn\n", .{service});
            return error.UnsupportedKey;
        }
    }
    if (s.get("security_opt")) |so| {
        // seccomp only: no unit gets a filter (see the module comment).
        for ((try strList(arena, so)) orelse &.{}) |opt| {
            if (!std.mem.startsWith(u8, opt, "seccomp=")) {
                std.debug.print("bench native: service '{s}': security_opt `{s}` is not implemented\n", .{ service, opt });
                return error.UnsupportedKey;
            }
        }
    }

    var props: std.ArrayList([]const u8) = .empty;
    const unit = try unitName(arena, service);
    const rootfs = try std.fmt.allocPrint(arena, "{s}/{s}/rootfs", .{ state_root, service });

    try props.appendSlice(arena, &.{
        // `exec`: systemd-run returns once the binary is executing, and fails
        // if it could not be.
        "Type=exec",
        "Slice=" ++ bench_slice,
        try std.fmt.allocPrint(arena, "RootDirectory={s}", .{rootfs}),
        // /proc, /sys, /dev and an empty /run inside the root.
        "MountAPIVFS=yes",
        // Docker's stop: the signal to the main process, SIGKILL to the
        // rest after 10s (suite.zig teardown used `docker stop -t 10`).
        "KillMode=mixed",
        "TimeoutStopSec=10",
        // Accounting a cgroup reader needs, explicit rather than defaulted.
        "CPUAccounting=yes",
        "MemoryAccounting=yes",
    });

    if (s.get("cpus")) |c| {
        const cpus = try numberOf(arena, c, vars);
        if (cpus <= 0) return error.BadCpus;
        // cpu.max over the default 100ms period, as docker's `--cpus` sets it.
        try props.append(arena, try std.fmt.allocPrint(arena, "CPUQuota={d}%", .{@as(u64, @intFromFloat(@round(cpus * 100)))}));
    }
    if (s.get("cpuset")) |c| {
        const set = try interpolate(arena, strOr(c, ""), vars);
        if (set.len > 0) try props.append(arena, try std.fmt.allocPrint(arena, "AllowedCPUs={s}", .{set}));
    }
    if (s.get("mem_limit")) |m| {
        const bytes = try parseBytes(try scalarString(arena, m, vars));
        try props.append(arena, try std.fmt.allocPrint(arena, "MemoryMax={d}", .{bytes}));
        // The fleet has no swap; say so rather than inherit a default.
        try props.append(arena, "MemorySwapMax=0");
    }
    if (s.get("ulimits")) |u| {
        if (u != .object) return error.BadUlimits;
        var it = u.object.iterator();
        while (it.next()) |e| {
            const prop = limitProperty(e.key_ptr.*) orelse {
                std.debug.print("bench native: ulimit `{s}` is not mapped\n", .{e.key_ptr.*});
                return error.UnsupportedKey;
            };
            const soft, const hard = switch (e.value_ptr.*) {
                .integer => |n| .{ n, n },
                .object => |o| .{ intOr(o.get("soft"), -1), intOr(o.get("hard"), -1) },
                else => return error.BadUlimits,
            };
            try props.append(arena, try std.fmt.allocPrint(arena, "{s}={s}:{s}", .{
                prop, try limitValue(arena, soft), try limitValue(arena, hard),
            }));
        }
    }

    // The image's settings, then compose's on top, as docker merges them.
    const img = image orelse ImageConfig{};
    const stop_signal = if (img.stop_signal.len > 0) img.stop_signal else "SIGTERM";
    try props.append(arena, try std.fmt.allocPrint(arena, "KillSignal={s}", .{stop_signal}));
    const wd = if (s.get("working_dir")) |w| try interpolate(arena, strOr(w, ""), vars) else img.working_dir;
    if (wd.len > 0) try props.append(arena, try std.fmt.allocPrint(arena, "WorkingDirectory={s}", .{wd}));
    const user = if (s.get("user")) |u| try interpolate(arena, strOr(u, ""), vars) else img.user;

    // Environment: image first, compose overrides.
    var env: std.ArrayList([]const u8) = .empty;
    for (img.env) |kv| try setEnv(arena, &env, kv);
    if (s.get("environment")) |e| {
        switch (e) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |kv| {
                    const key = kv.key_ptr.*;
                    const val: ?[]const u8 = switch (kv.value_ptr.*) {
                        // A bare name takes the caller's value, when it has one.
                        .null => vars.get(key),
                        else => try scalarString(arena, kv.value_ptr.*, vars),
                    };
                    if (val) |v| try setEnv(arena, &env, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, v }));
                }
            },
            .array => |a| for (a.items) |item| {
                if (item != .string) return error.BadEnvironment;
                const kv = try interpolate(arena, item.string, vars);
                if (std.mem.indexOfScalar(u8, kv, '=') == null) {
                    if (vars.get(kv)) |v| try setEnv(arena, &env, try std.fmt.allocPrint(arena, "{s}={s}", .{ kv, v }));
                } else try setEnv(arena, &env, kv);
            },
            else => return error.BadEnvironment,
        }
    }

    // argv: docker's rule — an overridden entrypoint drops the image's CMD.
    const s_entry = try interpList(arena, s.get("entrypoint"), vars);
    const s_cmd = try interpList(arena, s.get("command"), vars);
    const entry: []const []const u8 = s_entry orelse (img.entrypoint orelse &.{});
    const command: []const []const u8 = s_cmd orelse (if (s_entry != null) &.{} else (img.cmd orelse &.{}));
    const argv = try std.mem.concat(arena, []const u8, &.{ entry, command });
    if (argv.len == 0 and image != null) {
        std.debug.print("bench native: service '{s}' has no entrypoint or command\n", .{service});
        return error.NoCommand;
    }

    // Mounts.
    var binds: std.ArrayList(Bind) = .empty;
    var owns_tmp = false;
    if (s.get("volumes")) |vs| {
        if (vs != .array) return error.BadVolumes;
        for (vs.array.items) |item| {
            if (item != .object) return error.BadVolumes;
            const o = item.object;
            const typ = strOr(o.get("type"), "");
            if (!std.mem.eql(u8, typ, "bind")) {
                std.debug.print("bench native: service '{s}': only bind mounts are implemented, not `{s}`\n", .{ service, typ });
                return error.UnsupportedKey;
            }
            const b: Bind = .{
                .src = try interpolate(arena, strOr(o.get("source"), ""), vars),
                .dst = try interpolate(arena, strOr(o.get("target"), ""), vars),
                .ro = if (o.get("read_only")) |r| r == .bool and r.bool else false,
            };
            if (b.src.len == 0 or b.dst.len == 0 or b.src[0] != '/' or b.dst[0] != '/') return error.BadVolumes;
            if (std.mem.indexOfScalar(u8, b.src, ':') != null or std.mem.indexOfScalar(u8, b.dst, ':') != null) return error.BadVolumes;
            if (std.mem.eql(u8, b.dst, "/tmp")) owns_tmp = true;
            try binds.append(arena, b);
        }
    }
    var tmpfs: std.ArrayList([]const u8) = .empty;
    if (s.get("tmpfs")) |t| {
        for ((try strList(arena, t)) orelse &.{}) |spec| {
            const path = try interpolate(arena, spec, vars);
            if (path.len == 0 or path[0] != '/') return error.BadTmpfs;
            const bare = path[0 .. std.mem.indexOfScalar(u8, path, ':') orelse path.len];
            if (std.mem.eql(u8, bare, "/tmp")) owns_tmp = true;
            try tmpfs.append(arena, path);
        }
    }

    // /etc/hosts: docker's localhost lines, then extra_hosts.
    var hosts: std.ArrayList(u8) = .empty;
    try hosts.appendSlice(arena, "127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n");
    if (s.get("extra_hosts")) |eh| {
        for ((try strList(arena, eh)) orelse &.{}) |raw| {
            const entry_s = try interpolate(arena, raw, vars);
            // `name:ip` (compose's own form here) or `name=ip`.
            const sep = std.mem.indexOfAny(u8, entry_s, ":=") orelse return error.BadExtraHosts;
            const name = entry_s[0..sep];
            const addr = entry_s[sep + 1 ..];
            if (name.len == 0 or addr.len == 0) {
                std.debug.print("bench native: service '{s}': extra_hosts `{s}` has no address (unset variable?)\n", .{ service, raw });
                return error.BadExtraHosts;
            }
            try hosts.print(arena, "{s}\t{s}\n", .{ addr, name });
        }
    }

    const health: ?Health = if (s.get("healthcheck")) |h| try parseHealth(arena, h, vars) else null;

    return .{
        .service = service,
        .unit = unit,
        .rootfs = rootfs,
        .props = try props.toOwnedSlice(arena),
        .binds = try binds.toOwnedSlice(arena),
        .tmpfs = try tmpfs.toOwnedSlice(arena),
        .owns_tmp = owns_tmp,
        .env = try env.toOwnedSlice(arena),
        .argv = argv,
        .user = user,
        .hosts = try hosts.toOwnedSlice(arena),
        .health = health,
    };
}

fn parseHealth(arena: Allocator, h: std.json.Value, vars: *const Vars) !?Health {
    if (h != .object) return error.BadHealthcheck;
    const o = h.object;
    if (o.get("disable")) |d| if (d == .bool and d.bool) return null;
    const test_argv = (try interpList(arena, o.get("test"), vars)) orelse return null;
    if (test_argv.len == 0) return null;
    const argv: []const []const u8 = if (std.mem.eql(u8, test_argv[0], "CMD"))
        test_argv[1..]
    else if (std.mem.eql(u8, test_argv[0], "CMD-SHELL"))
        try std.mem.concat(arena, []const u8, &.{ &.{ "/bin/sh", "-c" }, test_argv[1..] })
    else if (std.mem.eql(u8, test_argv[0], "NONE"))
        return null
    else
        return error.BadHealthcheck;
    if (argv.len == 0) return null;
    // Compose's defaults where the spec is silent.
    return .{
        .argv = argv,
        .interval_ns = try durationOr(o.get("interval"), 30 * std.time.ns_per_s),
        .timeout_ns = try durationOr(o.get("timeout"), 30 * std.time.ns_per_s),
        .start_period_ns = try durationOr(o.get("start_period"), 0),
        .start_interval_ns = try durationOr(o.get("start_interval"), 0),
        .retries = @intCast(@max(intOr(o.get("retries"), 3), 1)),
    };
}

pub fn unitName(arena: Allocator, service: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "bench-{s}.service", .{service});
}

/// Service names become unit names and paths: compose's own alphabet, minus
/// anything a shell or systemd would read specially.
fn checkServiceName(s: []const u8) !void {
    if (s.len == 0 or s.len > 64) return error.BadServiceName;
    for (s) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return error.BadServiceName;
    }
}

fn setEnv(arena: Allocator, env: *std.ArrayList([]const u8), kv: []const u8) !void {
    const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return;
    const key = kv[0 .. eq + 1];
    for (env.items) |*existing| {
        if (std.mem.startsWith(u8, existing.*, key)) {
            existing.* = kv;
            return;
        }
    }
    try env.append(arena, kv);
}

pub fn envGet(env: []const []const u8, key: []const u8) ?[]const u8 {
    for (env) |kv| {
        if (kv.len > key.len and kv[key.len] == '=' and std.mem.startsWith(u8, kv, key)) return kv[key.len + 1 ..];
    }
    return null;
}

fn limitProperty(name: []const u8) ?[]const u8 {
    const map = [_]struct { []const u8, []const u8 }{
        .{ "nofile", "LimitNOFILE" },
        .{ "memlock", "LimitMEMLOCK" },
        .{ "nproc", "LimitNPROC" },
        .{ "core", "LimitCORE" },
        .{ "stack", "LimitSTACK" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return null;
}

fn limitValue(arena: Allocator, v: i64) ![]const u8 {
    return if (v < 0) "infinity" else std.fmt.allocPrint(arena, "{d}", .{v});
}

fn strOr(v: ?std.json.Value, default: []const u8) []const u8 {
    const x = v orelse return default;
    return if (x == .string) x.string else default;
}

fn intOr(v: ?std.json.Value, default: i64) i64 {
    const x = v orelse return default;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => default,
    };
}

/// A JSON string array (or null) as strings; anything else is an error.
fn strList(arena: Allocator, v: ?std.json.Value) !?[]const []const u8 {
    const x = v orelse return null;
    switch (x) {
        .null => return null,
        .array => |a| {
            const out = try arena.alloc([]const u8, a.items.len);
            for (a.items, out) |item, *o| {
                if (item != .string) return error.NotAStringList;
                o.* = item.string;
            }
            return out;
        },
        .string => |s| {
            const out = try arena.alloc([]const u8, 1);
            out[0] = s;
            return out;
        },
        else => return error.NotAStringList,
    }
}

fn interpList(arena: Allocator, v: ?std.json.Value, vars: *const Vars) !?[]const []const u8 {
    // compose normalizes entrypoint/command/test to arrays; a string would
    // need shell-word splitting, which nothing here uses.
    if (v) |x| if (x == .string) return error.StringCommand;
    const list = (try strList(arena, v)) orelse return null;
    const out = try arena.alloc([]const u8, list.len);
    for (list, out) |s, *o| o.* = try interpolate(arena, s, vars);
    return out;
}

fn scalarString(arena: Allocator, v: std.json.Value, vars: *const Vars) ![]const u8 {
    return switch (v) {
        .string => |s| interpolate(arena, s, vars),
        .integer => |i| std.fmt.allocPrint(arena, "{d}", .{i}),
        .float => |f| std.fmt.allocPrint(arena, "{d}", .{f}),
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        else => error.NotAScalar,
    };
}

fn numberOf(arena: Allocator, v: std.json.Value, vars: *const Vars) !f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => std.fmt.parseFloat(f64, try scalarString(arena, v, vars)) catch error.BadNumber,
    };
}

/// compose's byte sizes: `4g`, `512m`, `1gb`, `1024`. Binary multiples.
pub fn parseBytes(s: []const u8) !u64 {
    const t = std.mem.trim(u8, s, " ");
    var end: usize = 0;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    if (end == 0) return error.BadSize;
    const n = try std.fmt.parseUnsigned(u64, t[0..end], 10);
    var unit = t[end..];
    if (unit.len == 2 and std.ascii.toLower(unit[1]) == 'b') unit = unit[0..1];
    if (unit.len == 0) return n;
    if (unit.len != 1) return error.BadSize;
    const shift: u6 = switch (std.ascii.toLower(unit[0])) {
        'b' => 0,
        'k' => 10,
        'm' => 20,
        'g' => 30,
        't' => 40,
        else => return error.BadSize,
    };
    return std.math.shlExact(u64, n, shift) catch error.BadSize;
}

/// Go durations as compose prints them: `30s`, `250ms`, `1m30s`.
pub fn parseDuration(s: []const u8) !u64 {
    if (s.len == 0) return error.BadDuration;
    var total: u64 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const num_start = i;
        while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
        if (i == num_start) return error.BadDuration;
        const n = std.fmt.parseFloat(f64, s[num_start..i]) catch return error.BadDuration;
        const unit_start = i;
        while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
        const unit = s[unit_start..i];
        const mult: f64 = if (std.mem.eql(u8, unit, "ns"))
            1
        else if (std.mem.eql(u8, unit, "us") or std.mem.eql(u8, unit, "µs"))
            std.time.ns_per_us
        else if (std.mem.eql(u8, unit, "ms"))
            std.time.ns_per_ms
        else if (std.mem.eql(u8, unit, "s"))
            std.time.ns_per_s
        else if (std.mem.eql(u8, unit, "m"))
            std.time.ns_per_min
        else if (std.mem.eql(u8, unit, "h"))
            std.time.ns_per_hour
        else
            return error.BadDuration;
        total += @intFromFloat(n * mult);
    }
    return total;
}

fn durationOr(v: ?std.json.Value, default: u64) !u64 {
    const x = v orelse return default;
    return switch (x) {
        .string => |s| parseDuration(s),
        // A bare number is nanoseconds in compose's JSON.
        .integer => |n| @intCast(@max(n, 0)),
        .null => default,
        else => error.BadDuration,
    };
}

/// `systemd-run` for a plan: everything but the bind mounts' preparation,
/// which `start` does on the host first.
/// `shim` is the host path of this binary when `exec_argv` starts with
/// `shim_path` (an image with a user: `execAs`).
pub fn systemdRunArgv(arena: Allocator, plan: Plan, exec_argv: []const []const u8, shim: ?[]const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "systemd-run",
        try std.fmt.allocPrint(arena, "--unit={s}", .{plan.unit}),
        try std.fmt.allocPrint(arena, "--description=bench: {s}", .{plan.service}),
        "--quiet",
        // The command is the image's, verbatim: no `$VAR` expansion by
        // systemd (envoy's command is shell with its own variables).
        "--expand-environment=no",
    });
    for (plan.props) |p| try argv.appendSlice(arena, &.{ "-p", p });
    if (shim) |exe| {
        try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "BindReadOnlyPaths={s}:{s}", .{ exe, shim_path }) });
    }
    for (plan.binds) |b| {
        try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "{s}={s}:{s}", .{
            if (b.ro) "BindReadOnlyPaths" else "BindPaths", b.src, b.dst,
        }) });
    }
    const turn = try turnDir(arena, plan.service);
    if (!plan.owns_tmp) {
        try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "BindPaths={s}/tmp:/tmp", .{turn}) });
    }
    try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "BindReadOnlyPaths={s}/hosts:/etc/hosts", .{turn}) });
    // stdout and stderr to a file, as docker's json-file driver kept them:
    // images that log to /dev/stdout or /dev/stderr (nginx's symlinks) must
    // be able to reopen them, which a journald socket refuses (ENXIO), and
    // journald stays out of the measured path.
    const output = try std.fmt.allocPrint(arena, "{s}/output.log", .{turn});
    try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "StandardOutput=append:{s}", .{output}) });
    try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "StandardError=append:{s}", .{output}) });
    // The host's resolver, as a host-networked container got it.
    try argv.appendSlice(arena, &.{ "-p", "BindReadOnlyPaths=-/etc/resolv.conf:/etc/resolv.conf" });
    for (plan.tmpfs) |t| try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "TemporaryFileSystem={s}", .{t}) });
    for (plan.env) |kv| try argv.append(arena, try std.fmt.allocPrint(arena, "--setenv={s}", .{kv}));
    try argv.append(arena, "--");
    try argv.appendSlice(arena, exec_argv);
    return argv.toOwnedSlice(arena);
}

pub fn turnDir(arena: Allocator, service: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/turn", .{ state_root, service });
}

fn serviceDir(arena: Allocator, service: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ state_root, service });
}

pub const Ids = struct { uid: u32, gid: u32 };

/// Resolve an image's `user[:group]` against its own /etc/passwd and
/// /etc/group, as docker does; systemd would read the host's.
pub fn resolveUser(passwd: []const u8, group: []const u8, spec: []const u8) !?Ids {
    if (spec.len == 0) return null;
    const colon = std.mem.indexOfScalar(u8, spec, ':');
    const user_part = spec[0 .. colon orelse spec.len];
    const group_part: ?[]const u8 = if (colon) |c| spec[c + 1 ..] else null;

    var uid: u32 = undefined;
    var gid: u32 = 0;
    if (std.fmt.parseUnsigned(u32, user_part, 10)) |n| {
        uid = n;
        gid = (lookupColumn(passwd, user_part, 2, 3) catch null) orelse 0;
        if (lookupId(passwd, n)) |g| gid = g;
    } else |_| {
        uid = (try lookupColumn(passwd, user_part, 0, 2)) orelse return error.UnknownUser;
        gid = (try lookupColumn(passwd, user_part, 0, 3)) orelse 0;
    }
    if (group_part) |g| {
        gid = std.fmt.parseUnsigned(u32, g, 10) catch
            (try lookupColumn(group, g, 0, 2)) orelse return error.UnknownGroup;
    }
    return .{ .uid = uid, .gid = gid };
}

/// In a colon-separated database, the numeric column `want` of the line whose
/// column `key_col` equals `key`.
fn lookupColumn(db: []const u8, key: []const u8, key_col: usize, want: usize) !?u32 {
    var lines = std.mem.splitScalar(u8, db, '\n');
    while (lines.next()) |line| {
        var cols: [8][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line, ':');
        while (it.next()) |c| : (n += 1) {
            if (n == cols.len) break;
            cols[n] = c;
        }
        if (n <= @max(key_col, want)) continue;
        if (!std.mem.eql(u8, cols[key_col], key)) continue;
        return std.fmt.parseUnsigned(u32, cols[want], 10) catch return error.BadDatabase;
    }
    return null;
}

/// The primary group of the passwd entry with uid `uid`.
fn lookupId(passwd: []const u8, uid: u32) ?u32 {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{uid}) catch return null;
    return lookupColumn(passwd, s, 2, 3) catch null;
}

/// A text column of the passwd entry with uid `uid`.
fn passwdField(passwd: []const u8, uid: u32, col: usize) ?[]const u8 {
    var buf: [16]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "{d}", .{uid}) catch return null;
    var lines = std.mem.splitScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var cols: [7][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line, ':');
        while (it.next()) |c| : (n += 1) {
            if (n == cols.len) break;
            cols[n] = c;
        }
        if (n > col and n > 2 and std.mem.eql(u8, cols[2], want)) return cols[col];
    }
    return null;
}

/// HOME as docker sets it when the image's env has none: the user's home in
/// the image's passwd, else /.
pub fn homeOf(passwd: []const u8, uid: u32) []const u8 {
    const h = passwdField(passwd, uid, 5) orelse return "/";
    return if (h.len == 0) "/" else h;
}

/// The groups docker gives a user: the primary group, then every group in
/// the image's /etc/group that lists the user as a member. Comma-separated,
/// for `exec-as`.
pub fn groupsOf(arena: Allocator, passwd: []const u8, group: []const u8, ids: Ids) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d}", .{ids.gid});
    const name = passwdField(passwd, ids.uid, 0) orelse return out.items;
    var lines = std.mem.splitScalar(u8, group, '\n');
    while (lines.next()) |line| {
        var cols: [4][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line, ':');
        while (it.next()) |c| : (n += 1) {
            if (n == cols.len) break;
            cols[n] = c;
        }
        if (n < 4) continue;
        const gid = std.fmt.parseUnsigned(u32, cols[2], 10) catch continue;
        if (gid == ids.gid) continue;
        var members = std.mem.tokenizeScalar(u8, cols[3], ',');
        while (members.next()) |m| {
            if (std.mem.eql(u8, std.mem.trim(u8, m, " "), name)) {
                try out.print(arena, ",{d}", .{gid});
                break;
            }
        }
    }
    return out.items;
}

/// The unit's command when the image names a user. systemd resolves User=
/// in the host's user database, which does not know the image's users
/// (haproxy's uid 99 fails with ESRCH), so the unit starts as root on this
/// binary, bound into the image's root, and `exec-as` drops to the user and
/// becomes the entrypoint: what docker's runtime does with USER.
pub fn shimArgv(arena: Allocator, ids: Ids, groups: []const u8, exec_argv: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        shim_path,
        "native",
        "exec-as",
        try std.fmt.allocPrint(arena, "{d}", .{ids.uid}),
        try std.fmt.allocPrint(arena, "{d}", .{ids.gid}),
        groups,
        "--",
    });
    try argv.appendSlice(arena, exec_argv);
    return argv.toOwnedSlice(arena);
}

/// `exec-as UID GID GROUPS -- PATH [ARG]...`, run by systemd inside the
/// image's root (`shimArgv`). Never returns: it becomes PATH or fails.
fn execAs(arena: Allocator, environ: std.process.Environ, args: []const []const u8) noreturn {
    const linux = std.os.linux;
    if (args.len < 5 or !std.mem.eql(u8, args[3], "--")) fail("exec-as: UID GID GROUPS -- PATH [ARG]...", .{});
    const uid = std.fmt.parseUnsigned(linux.uid_t, args[0], 10) catch fail("exec-as: bad uid '{s}'", .{args[0]});
    const gid = std.fmt.parseUnsigned(linux.gid_t, args[1], 10) catch fail("exec-as: bad gid '{s}'", .{args[1]});
    var groups: std.ArrayList(linux.gid_t) = .empty;
    var it = std.mem.tokenizeScalar(u8, args[2], ',');
    while (it.next()) |g| {
        const n = std.fmt.parseUnsigned(linux.gid_t, g, 10) catch fail("exec-as: bad group '{s}'", .{g});
        groups.append(arena, n) catch fail("exec-as: out of memory", .{});
    }
    if (groups.items.len == 0) groups.append(arena, gid) catch fail("exec-as: out of memory", .{});
    // Groups first: once the uid is dropped they can no longer be changed.
    switch (linux.errno(linux.setgroups(groups.items.len, groups.items.ptr))) {
        .SUCCESS => {},
        else => |e| fail("exec-as: setgroups: {s}", .{@tagName(e)}),
    }
    switch (linux.errno(linux.setresgid(gid, gid, gid))) {
        .SUCCESS => {},
        else => |e| fail("exec-as: setresgid {d}: {s}", .{ gid, @tagName(e) }),
    }
    switch (linux.errno(linux.setresuid(uid, uid, uid))) {
        .SUCCESS => {},
        else => |e| fail("exec-as: setresuid {d}: {s}", .{ uid, @tagName(e) }),
    }
    const argv = arena.allocSentinel(?[*:0]const u8, args.len - 4, null) catch fail("exec-as: out of memory", .{});
    for (args[4..], 0..) |a, i| argv[i] = (arena.dupeSentinel(u8, a, 0) catch fail("exec-as: out of memory", .{})).ptr;
    const rc = linux.execve(argv[0].?, argv.ptr, environ.block.slice.ptr);
    fail("exec-as: exec {s}: {s}", .{ args[4], @tagName(linux.errno(rc)) });
}

/// Where `shimArgv` finds this binary inside an image's root.
pub const shim_path = "/.bench-exec";

/// This binary's path on the host, for binding it into a unit.
fn selfExe(buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const n = std.os.linux.readlink("/proc/self/exe", buf, buf.len);
    const got: isize = @bitCast(n);
    if (got <= 0) return error.SelfExeUnavailable;
    return buf[0..@intCast(got)];
}

// --------------------------------------------------------------- host verbs --

/// One host command, bounded. Output is captured; `echo` prints it.
fn sh(gpa: Allocator, io: Io, script: []const u8, deadline_ns: u64) !remote.Outcome {
    return remote.exec(gpa, io, &.{ "/bin/sh", "-c", script }, .{ .deadline_ns = deadline_ns });
}

fn run(gpa: Allocator, io: Io, argv: []const []const u8, deadline_ns: u64) !remote.Outcome {
    return remote.exec(gpa, io, argv, .{ .deadline_ns = deadline_ns });
}

/// Run, and fail with both streams printed if it did not succeed.
fn must(gpa: Allocator, io: Io, what: []const u8, argv: []const []const u8, deadline_ns: u64) !remote.Outcome {
    const res = try run(gpa, io, argv, deadline_ns);
    if (!res.ok()) {
        var buf: [64]u8 = undefined;
        std.debug.print("bench native: {s} failed ({s})\n{s}{s}", .{ what, res.describe(&buf), res.stdout, res.stderr });
        return error.HostCommandFailed;
    }
    return res;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn readFile(arena: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20));
}

fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

const Out = struct {
    buf: [16 * 1024]u8 = undefined,
    w: Io.File.Writer = undefined,

    fn init(self: *Out, io: Io) *Io.Writer {
        self.w = Io.File.Writer.init(Io.File.stdout(), io, &self.buf);
        return &self.w.interface;
    }
};

/// A container engine's units. The fleet installs none; a host that has one
/// anyway (a hand-built test box, an image that ships it) must not run it.
const docker_units = [_][]const u8{ "docker.socket", "docker.service", "containerd.service" };

fn dockerActive(gpa: Allocator, io: Io) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "systemctl", "is-active" });
    try argv.appendSlice(gpa, &docker_units);
    const res = try run(gpa, io, argv.items, 30 * std.time.ns_per_s);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    // One state per unit, in order; `active` or a transition means running.
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (lines.next()) |state| {
        if (std.mem.eql(u8, state, "active") or std.mem.eql(u8, state, "activating") or
            std.mem.eql(u8, state, "reloading") or std.mem.eql(u8, state, "deactivating")) return true;
    }
    return false;
}

const Prepared = struct {
    compose: []const u8,
    image: ImageConfig,
    ref: []const u8,
};

fn loadPrepared(arena: Allocator, io: Io, service: []const u8) !Prepared {
    const dir = try serviceDir(arena, service);
    const compose = readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/compose.json", .{dir})) catch {
        std.debug.print("bench native: '{s}' was never prepared (no {s}/compose.json)\n", .{ service, dir });
        return error.NotPrepared;
    };
    const inspect = try readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/image.json", .{dir}));
    const ref = try readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/image.ref", .{dir}));
    return .{
        .compose = compose,
        .image = try ImageConfig.fromInspect(arena, inspect),
        .ref = std.mem.trim(u8, ref, " \n"),
    };
}

/// Unpack the service's image from the payload's `roots/` (`exportImages`)
/// into `<state_root>/<service>/rootfs`. No engine: a plain tar. A no-op when
/// the same image is already unpacked, so `up` can call it every profile.
fn prepare(gpa: Allocator, arena: Allocator, io: Io, service: []const u8, vars: *const Vars) !void {
    try checkServiceName(service);
    const dir = try serviceDir(arena, service);
    const rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{dir});
    const image_json = try std.fmt.allocPrint(arena, "{s}/image.json", .{dir});

    const shipped_inspect = readFile(arena, io, try std.fmt.allocPrint(arena, roots_dir ++ "/{s}/image.json", .{service})) catch {
        std.debug.print("bench native: no image for '{s}' in {s}/: it failed to build on the runner, or `bench images` did not include it\n", .{ service, roots_dir });
        return error.NotShipped;
    };
    const ref = std.mem.trim(u8, try readFile(arena, io, try std.fmt.allocPrint(arena, roots_dir ++ "/{s}/image.ref", .{service})), " \n");
    const id = try imageId(arena, shipped_inspect);

    // Bind sources relative to this payload directory, where the suite runs
    // every verb: the runner's checkout path means nothing here.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try Io.Dir.cwd().realPath(io, &cwd_buf);
    const compose = try absolutize(arena, try readFile(arena, io, roots_dir ++ "/compose.json"), cwd_buf[0..cwd_len]);

    // Validate before unpacking anything: a spec the runtime refuses should
    // fail here, before the turn.
    _ = try buildPlan(arena, compose, service, try ImageConfig.fromInspect(arena, shipped_inspect), vars);

    const fresh = blk: {
        if (!exists(io, rootfs)) break :blk false;
        const old = readFile(arena, io, image_json) catch break :blk false;
        const old_id = imageId(arena, old) catch break :blk false;
        break :blk std.mem.eql(u8, old_id, id);
    };
    if (!fresh) {
        const t0 = Io.Timestamp.now(io, .awake);
        // --numeric-owner: the image's uids, not whatever the host's names map
        // to. Into a scratch directory, then swapped, so a failed unpack never
        // leaves a half-filled rootfs that a later `prepare` would reuse.
        const script = try std.fmt.allocPrint(arena,
            \\set -eu
            \\dir={s}
            \\rm -rf "$dir/rootfs.new"
            \\mkdir -p "$dir/rootfs.new"
            \\tar -xzf '{s}' --numeric-owner -C "$dir/rootfs.new"
            \\rm -rf "$dir/rootfs"
            \\mv "$dir/rootfs.new" "$dir/rootfs"
        , .{ dir, try imageTarball(arena, roots_dir, id) });
        _ = try must(gpa, io, "unpack image", &.{ "/bin/sh", "-c", script }, 600 * std.time.ns_per_s);
        const secs = @as(f64, @floatFromInt(t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds)) / std.time.ns_per_s;
        std.debug.print("bench native: {s}: unpacked {s} in {d:.0}s\n", .{ service, ref, secs });
    } else {
        std.debug.print("bench native: {s}: {s} already unpacked\n", .{ service, ref });
    }

    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/compose.json", .{dir}), compose);
    try writeFile(io, image_json, shipped_inspect);
    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/image.ref", .{dir}), ref);
}

/// `roots/images/<hex>.tar.gz` for an image id `sha256:<hex>`.
pub fn imageTarball(arena: Allocator, roots: []const u8, id: []const u8) ![]const u8 {
    const hex = if (std.mem.startsWith(u8, id, "sha256:")) id["sha256:".len..] else return error.BadImageId;
    if (hex.len != 64) return error.BadImageId;
    for (hex) |c| if (!std.ascii.isHex(c)) return error.BadImageId;
    return std.fmt.allocPrint(arena, "{s}/images/{s}.tar.gz", .{ roots, hex });
}

/// The compose spec with every relative bind source joined onto `base`
/// (compose's `--no-path-resolution` leaves them as written, `./proxies/...`).
pub fn absolutize(arena: Allocator, compose_json: []const u8, base: []const u8) ![]const u8 {
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, compose_json, .{});
    const services = (root.object.getPtr("services") orelse return error.BadCompose);
    if (services.* != .object) return error.BadCompose;
    var it = services.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const vols = e.value_ptr.object.getPtr("volumes") orelse continue;
        if (vols.* != .array) continue;
        for (vols.array.items) |*v| {
            if (v.* != .object) continue;
            const src = v.object.getPtr("source") orelse continue;
            if (src.* != .string or src.string.len == 0 or src.string[0] == '/') continue;
            var rel = src.string;
            while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
            // `..` would leave the payload; nothing in the spec needs it.
            var parts = std.mem.splitScalar(u8, rel, '/');
            while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.BadVolumes;
            src.* = .{ .string = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), rel }) };
        }
    }
    return std.json.Stringify.valueAlloc(arena, root, .{});
}

/// The runner's half of `prepare` (`bench images`): for each service, its
/// image (pulled if compose did not build it) into `out`, as `roots_dir`
/// documents. Needs docker and the compose files in the current directory.
/// A service that fails is reported and skipped; the rest still export.
pub fn exportImages(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: []const u8,
    services: []const []const u8,
    vars: *const Vars,
    failed: *std.StringArrayHashMapUnmanaged([]const u8),
) !void {
    const cfg = try must(gpa, io, "compose config", &.{
        "/bin/sh", "-c", "docker compose " ++ compose_files ++ " --profile '*' config --no-interpolate --no-path-resolution --format json",
    }, 60 * std.time.ns_per_s);
    _ = try must(gpa, io, "roots dir", &.{ "mkdir", "-p", try std.fmt.allocPrint(arena, "{s}/images", .{out}) }, 30 * std.time.ns_per_s);
    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/compose.json", .{out}), cfg.stdout);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, cfg.stdout, .{});
    const specs = root.object.get("services") orelse return error.BadCompose;

    for (services) |service| {
        exportOne(gpa, arena, io, out, specs, service, vars) catch |e| {
            std.debug.print("bench images: [{s}] EXPORT FAILED: {s}\n", .{ service, @errorName(e) });
            try failed.put(arena, service, try std.fmt.allocPrint(arena, "its image could not be pulled or exported on the runner ({s})", .{@errorName(e)}));
        };
    }
}

fn exportOne(gpa: Allocator, arena: Allocator, io: Io, out: []const u8, specs: std.json.Value, service: []const u8, vars: *const Vars) !void {
    try checkServiceName(service);
    const spec = (specs.object.get(service) orelse return error.NoSuchService).object;
    const ref = try interpolate(arena, strOr(spec.get("image"), ""), vars);
    if (ref.len == 0) return error.NoImage;

    var inspect = try run(gpa, io, &.{ "docker", "image", "inspect", ref }, 60 * std.time.ns_per_s);
    if (!inspect.ok()) {
        // Pulled on demand, as `compose up` would; retried, registries flake.
        var attempt: u32 = 1;
        while (true) : (attempt += 1) {
            const pull = try run(gpa, io, &.{ "docker", "pull", "--quiet", ref }, 300 * std.time.ns_per_s);
            if (pull.ok()) break;
            if (attempt >= 3) {
                std.debug.print("bench images: docker pull {s} failed:\n{s}{s}", .{ ref, pull.stdout, pull.stderr });
                return error.PullFailed;
            }
            io.sleep(.fromNanoseconds(10 * std.time.ns_per_s), .awake) catch {};
        }
        inspect = try must(gpa, io, "image inspect", &.{ "docker", "image", "inspect", ref }, 60 * std.time.ns_per_s);
    }
    const id = try imageId(arena, inspect.stdout);
    const tarball = try imageTarball(arena, out, id);
    if (!exists(io, tarball)) {
        const t0 = Io.Timestamp.now(io, .awake);
        // A container's filesystem, as `docker run` would see it (the image's
        // layers flattened, owners numeric in the tar), never started.
        const script = try std.fmt.allocPrint(arena,
            \\set -eu
            \\cid=$(docker create '{s}')
            \\trap 'docker rm -f "$cid" >/dev/null 2>&1 || true' EXIT
            \\docker export "$cid" | gzip -6 > '{s}.part'
            \\mv '{s}.part' '{s}'
        , .{ ref, tarball, tarball, tarball });
        _ = try must(gpa, io, "export image", &.{ "/bin/bash", "-o", "pipefail", "-c", script }, 900 * std.time.ns_per_s);
        const secs = @as(f64, @floatFromInt(t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds)) / std.time.ns_per_s;
        std.debug.print("bench images: [{s}] exported {s} in {d:.0}s\n", .{ service, ref, secs });
    } else {
        std.debug.print("bench images: [{s}] {s} (already exported)\n", .{ service, ref });
    }
    const dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ out, service });
    _ = try must(gpa, io, "service dir", &.{ "mkdir", "-p", dir }, 30 * std.time.ns_per_s);
    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/image.json", .{dir}), inspect.stdout);
    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/image.ref", .{dir}), ref);
}

fn imageId(arena: Allocator, inspect: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, inspect, .{});
    if (v != .array or v.array.items.len != 1) return error.BadInspect;
    const id = v.array.items[0].object.get("Id") orelse return error.BadInspect;
    return if (id == .string) id.string else error.BadInspect;
}

/// Find `name` the way exec would inside `rootfs`: absolute as given, else
/// along the image's PATH. lstat, not stat: an absolute symlink inside the
/// image (alpine's /bin/sh -> /bin/busybox) points nowhere on the host.
fn resolveExec(arena: Allocator, io: Io, rootfs: []const u8, env: []const []const u8, name: []const u8) ![]const u8 {
    if (name.len == 0) return error.NoCommand;
    if (name[0] == '/') return name;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.RelativeCommandPath;
    const path = envGet(env, "PATH") orelse "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| {
        const candidate = try std.fmt.allocPrint(arena, "{s}/{s}", .{ d, name });
        if (exists(io, try std.fmt.allocPrint(arena, "{s}{s}", .{ rootfs, candidate }))) return candidate;
    }
    std.debug.print("bench native: `{s}` is not on the image's PATH ({s})\n", .{ name, path });
    return error.CommandNotFound;
}

fn unitActive(gpa: Allocator, io: Io, unit: []const u8) !bool {
    const res = try run(gpa, io, &.{ "systemctl", "is-active", unit }, 30 * std.time.ns_per_s);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const state = std.mem.trim(u8, res.stdout, " \n");
    return std.mem.eql(u8, state, "active") or std.mem.eql(u8, state, "activating") or
        std.mem.eql(u8, state, "reloading") or std.mem.eql(u8, state, "deactivating");
}

fn unitState(gpa: Allocator, arena: Allocator, io: Io, unit: []const u8) ![]const u8 {
    const res = try run(gpa, io, &.{ "systemctl", "is-active", unit }, 30 * std.time.ns_per_s);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return arena.dupe(u8, std.mem.trim(u8, res.stdout, " \n"));
}

/// The healthcheck, once, inside the service's filesystem but outside its
/// cgroup: under docker it ran in the container and cost the measured proxy
/// CPU every 30s through the ramp; here it runs only while starting.
fn healthOnce(gpa: Allocator, arena: Allocator, io: Io, plan: Plan, env: []const []const u8, h: Health) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "/usr/bin/env", "-i" });
    try argv.appendSlice(arena, env);
    try argv.appendSlice(arena, &.{ "/usr/sbin/chroot", plan.rootfs });
    try argv.appendSlice(arena, h.argv);
    const res = try run(gpa, io, argv.items, h.timeout_ns);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return res.ok();
}

/// Why a start failed: the service's own output, then systemd's verdict.
fn failureTail(gpa: Allocator, arena: Allocator, io: Io, service: []const u8, unit: []const u8) void {
    const turn = turnDir(arena, service) catch return;
    const path = std.fmt.allocPrint(arena, "{s}/output.log", .{turn}) catch return;
    if (readFile(arena, io, path)) |text| {
        std.debug.print("bench native: --- {s} output, last 4 KiB ---\n{s}\n", .{ service, text[text.len -| 4096..] });
    } else |_| {}
    const res = run(gpa, io, &.{ "journalctl", "-u", unit, "--no-pager", "-o", "cat", "-n", "10" }, 30 * std.time.ns_per_s) catch return;
    std.debug.print("bench native: --- {s}, last 10 journal lines ---\n{s}", .{ unit, res.stdout });
}

fn start(gpa: Allocator, arena: Allocator, io: Io, service: []const u8, vars: *const Vars, keep: bool) !void {
    try checkServiceName(service);
    const prep = try loadPrepared(arena, io, service);
    const plan = try buildPlan(arena, prep.compose, service, prep.image, vars);

    // The point of the runtime: nothing of the engine's shares the host.
    if (try dockerActive(gpa, io)) {
        std.debug.print("bench native: refusing to start {s}: docker or containerd is running on this host (systemctl stop docker.socket docker.service containerd.service)\n", .{service});
        return error.DockerRunning;
    }

    if (try unitActive(gpa, io, plan.unit)) {
        if (keep) {
            if (plan.health) |h| {
                if (try healthOnce(gpa, arena, io, plan, plan.env, h)) {
                    std.debug.print("bench native: {s}: already running and healthy\n", .{service});
                    return;
                }
            } else return;
        }
        try stop(gpa, arena, io, service);
    }
    // A failed unit of the same name blocks a new one until reset.
    if (run(gpa, io, &.{ "systemctl", "reset-failed", plan.unit }, 30 * std.time.ns_per_s)) |r| {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    } else |_| {}

    // This turn's writable state; the last turn's is discarded.
    const turn = try turnDir(arena, service);
    const prep_script = try std.fmt.allocPrint(arena,
        \\set -eu
        \\rm -rf {s}
        \\mkdir -p {s}/tmp
        \\chmod 1777 {s}/tmp
    , .{ turn, turn, turn });
    _ = try must(gpa, io, "turn directory", &.{ "/bin/sh", "-c", prep_script }, 60 * std.time.ns_per_s);
    try writeFile(io, try std.fmt.allocPrint(arena, "{s}/hosts", .{turn}), plan.hosts);

    // Mount points must exist inside the image's filesystem: a file for a
    // file, a directory for a directory, as docker creates them.
    for (plan.binds) |b| {
        const target = try std.fmt.allocPrint(arena, "{s}{s}", .{ plan.rootfs, b.dst });
        const src_is_dir = blk: {
            const st = Io.Dir.cwd().statFile(io, b.src, .{}) catch |e| {
                std.debug.print("bench native: {s}: bind source {s} is missing ({s})\n", .{ service, b.src, @errorName(e) });
                return error.MissingBindSource;
            };
            break :blk st.kind == .directory;
        };
        const mk = if (src_is_dir)
            try std.fmt.allocPrint(arena, "mkdir -p '{s}'", .{target})
        else
            try std.fmt.allocPrint(arena, "mkdir -p \"$(dirname '{s}')\" && {{ [ -e '{s}' ] || [ -L '{s}' ] || : > '{s}'; }}", .{ target, target, target, target });
        _ = try must(gpa, io, "mount point", &.{ "/bin/sh", "-c", mk }, 30 * std.time.ns_per_s);
    }
    for ([_][]const u8{ "/tmp", "/etc/hosts", "/etc/resolv.conf" }) |p| {
        const target = try std.fmt.allocPrint(arena, "{s}{s}", .{ plan.rootfs, p });
        const mk = if (std.mem.eql(u8, p, "/tmp"))
            try std.fmt.allocPrint(arena, "mkdir -p '{s}'", .{target})
        else
            try std.fmt.allocPrint(arena, "mkdir -p \"$(dirname '{s}')\" && {{ [ -e '{s}' ] || [ -L '{s}' ] || : > '{s}'; }}", .{ target, target, target, target });
        _ = try must(gpa, io, "mount point", &.{ "/bin/sh", "-c", mk }, 30 * std.time.ns_per_s);
    }

    const passwd = readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/etc/passwd", .{plan.rootfs})) catch "";
    const group = readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/etc/group", .{plan.rootfs})) catch "";
    const ids: ?Ids = resolveUser(passwd, group, plan.user) catch |e| {
        std.debug.print("bench native: {s}: cannot resolve the image's user '{s}' ({s})\n", .{ service, plan.user, @errorName(e) });
        return e;
    };

    var run_plan = plan;
    if (envGet(plan.env, "HOME") == null) {
        const home = homeOf(passwd, if (ids) |u| u.uid else 0);
        var env: std.ArrayList([]const u8) = .empty;
        try env.appendSlice(arena, plan.env);
        try env.append(arena, try std.fmt.allocPrint(arena, "HOME={s}", .{home}));
        run_plan.env = env.items;
    }

    var exec_argv = try arena.dupe([]const u8, plan.argv);
    exec_argv[0] = try resolveExec(arena, io, plan.rootfs, plan.env, exec_argv[0]);
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    var shim: ?[]const u8 = null;
    if (ids) |u| {
        shim = try selfExe(&exe_buf);
        const target = try std.fmt.allocPrint(arena, "{s}{s}", .{ plan.rootfs, shim_path });
        const mk = try std.fmt.allocPrint(arena, "[ -e '{s}' ] || : > '{s}'", .{ target, target });
        _ = try must(gpa, io, "mount point", &.{ "/bin/sh", "-c", mk }, 30 * std.time.ns_per_s);
        exec_argv = @constCast(try shimArgv(arena, u, try groupsOf(arena, passwd, group, u), exec_argv));
    }
    const argv = try systemdRunArgv(arena, run_plan, exec_argv, shim);
    const res = try run(gpa, io, argv, 60 * std.time.ns_per_s);
    if (!res.ok()) {
        var buf: [64]u8 = undefined;
        std.debug.print("bench native: systemd-run {s} failed ({s})\n{s}{s}", .{ plan.unit, res.describe(&buf), res.stdout, res.stderr });
        failureTail(gpa, arena, io, service, plan.unit);
        return error.StartFailed;
    }

    // The invocation id filters this turn's journal from earlier turns'.
    if (run(gpa, io, &.{ "systemctl", "show", "-p", "InvocationID", "--value", plan.unit }, 30 * std.time.ns_per_s)) |r| {
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        writeFile(io, try std.fmt.allocPrint(arena, "{s}/invocation", .{turn}), std.mem.trim(u8, r.stdout, " \n")) catch {};
    } else |_| {}

    const h = plan.health orelse {
        std.debug.print("bench native: {s}: started (no healthcheck)\n", .{service});
        return;
    };
    const t0 = Io.Timestamp.now(io, .awake);
    while (true) {
        const waited: u64 = @intCast(@max(t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds, 0));
        const state = try unitState(gpa, arena, io, plan.unit);
        if (!std.mem.eql(u8, state, "active") and !std.mem.eql(u8, state, "activating")) {
            std.debug.print("bench native: {s} is {s}, not running\n", .{ plan.unit, state });
            failureTail(gpa, arena, io, service, plan.unit);
            return error.ExitedDuringStart;
        }
        if (try healthOnce(gpa, arena, io, plan, plan.env, h)) {
            std.debug.print("bench native: {s}: healthy after {d:.1}s\n", .{ service, @as(f64, @floatFromInt(waited)) / std.time.ns_per_s });
            return;
        }
        if (waited >= h.budgetNs()) {
            std.debug.print("bench native: {s}: healthcheck never passed in {d}s\n", .{ service, h.budgetNs() / std.time.ns_per_s });
            failureTail(gpa, arena, io, service, plan.unit);
            return error.Unhealthy;
        }
        io.sleep(.fromNanoseconds(h.pauseNs(waited)), .awake) catch {};
    }
}

fn stop(gpa: Allocator, arena: Allocator, io: Io, service: []const u8) !void {
    try checkServiceName(service);
    const unit = try unitName(arena, service);
    // TimeoutStopSec bounds it; this deadline is the backstop.
    const res = try run(gpa, io, &.{ "systemctl", "stop", unit }, 60 * std.time.ns_per_s);
    gpa.free(res.stdout);
    gpa.free(res.stderr);
    const reset = try run(gpa, io, &.{ "systemctl", "reset-failed", unit }, 30 * std.time.ns_per_s);
    gpa.free(reset.stdout);
    gpa.free(reset.stderr);
    // The post-condition, not the exit status: a unit still holding the
    // port would answer the next proxy's probe.
    if (try unitActive(gpa, io, unit)) {
        std.debug.print("bench native: {s} is still running after stop\n", .{unit});
        return error.StillRunning;
    }
    const cg = try std.fmt.allocPrint(arena, "/sys/fs/cgroup/{s}/{s}", .{ bench_slice, unit });
    if (populated(cg)) {
        std.debug.print("bench native: {s} still has processes after stop\n", .{unit});
        return error.StillRunning;
    }
}

/// Active bench units on this host, by service name, then `docker` if the
/// engine runs.
fn ps(gpa: Allocator, io: Io, w: *Io.Writer) !void {
    const res = try must(gpa, io, "list units", &.{
        "systemctl", "list-units", "--plain", "--no-legend", "--all", "bench-*.service",
    }, 30 * std.time.ns_per_s);
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        // UNIT LOAD ACTIVE SUB DESCRIPTION...
        var cols = std.mem.tokenizeAny(u8, line, " \t");
        const unit = cols.next() orelse continue;
        _ = cols.next();
        const active = cols.next() orelse continue;
        if (std.mem.eql(u8, active, "inactive") or std.mem.eql(u8, active, "failed")) continue;
        if (std.mem.eql(u8, unit, exporter_unit)) continue;
        const svc = unit["bench-".len .. unit.len - ".service".len];
        try w.print("{s}\n", .{svc});
    }
    if (try dockerActive(gpa, io)) try w.writeAll("docker\n");
}

/// This turn's journal, then each `path` as the service saw it: /tmp is the
/// turn's directory, anything else its filesystem. Survives the unit.
fn logs(gpa: Allocator, arena: Allocator, io: Io, service: []const u8, paths: []const []const u8, tail: usize, w: *Io.Writer) !void {
    try checkServiceName(service);
    const unit = try unitName(arena, service);
    const turn = try turnDir(arena, service);
    const inv = readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/invocation", .{turn})) catch "";
    const id = std.mem.trim(u8, inv, " \n");
    // systemd's messages about the unit carry INVOCATION_ID; anything the
    // unit's processes sent the journal, _SYSTEMD_INVOCATION_ID.
    const argv: []const []const u8 = if (id.len > 0)
        &.{
            "journalctl",                                              "--no-pager", "-o",                                                               "cat",
            try std.fmt.allocPrint(arena, "INVOCATION_ID={s}", .{id}), "+",          try std.fmt.allocPrint(arena, "_SYSTEMD_INVOCATION_ID={s}", .{id}),
        }
    else
        &.{ "journalctl", "--no-pager", "-o", "cat", "-u", unit, "-n", "500" };
    // What `docker logs` showed: the service's stdout and stderr.
    try w.print("=== {s} output ===\n", .{service});
    if (readFile(arena, io, try std.fmt.allocPrint(arena, "{s}/output.log", .{turn}))) |text| {
        try w.writeAll(text[text.len -| tail..]);
    } else |_| {}
    // And systemd's account of the unit: exit status, signals, OOM kills.
    try w.print("\n=== systemd {s} ===\n", .{unit});
    if (run(gpa, io, argv, 60 * std.time.ns_per_s)) |r| {
        try w.writeAll(r.stdout[r.stdout.len -| tail..]);
    } else |_| {}
    for (paths) |p| {
        if (p.len == 0 or p[0] != '/' or std.mem.indexOf(u8, p, "..") != null) continue;
        const host_path = if (std.mem.startsWith(u8, p, "/tmp/"))
            try std.fmt.allocPrint(arena, "{s}/tmp/{s}", .{ turn, p["/tmp/".len..] })
        else
            try std.fmt.allocPrint(arena, "{s}/{s}/rootfs{s}", .{ state_root, service, p });
        try w.print("\n=== {s}:{s} ===\n", .{ service, p });
        const text = readFile(arena, io, host_path) catch continue;
        try w.writeAll(text[text.len -| tail..]);
    }
}

/// One command in the service's filesystem, in its own transient unit: the
/// proxy's cgroup is not charged. Exits with the command's status.
fn runIn(arena: Allocator, io: Io, service: []const u8, command: []const []const u8) !u8 {
    try checkServiceName(service);
    // The image alone: a version probe needs its filesystem and PATH, not
    // the turn's variables.
    const prep = try loadPrepared(arena, io, service);
    const rootfs = try std.fmt.allocPrint(arena, "{s}/{s}/rootfs", .{ state_root, service });
    const plan = struct {
        rootfs: []const u8,
        env: []const []const u8,
    }{ .rootfs = rootfs, .env = prep.image.env };
    const exe = try resolveExec(arena, io, plan.rootfs, plan.env, command[0]);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "systemd-run",             "--quiet", "--wait",                                                           "--pipe", "--collect",
        "--expand-environment=no", "-p",      try std.fmt.allocPrint(arena, "RootDirectory={s}", .{plan.rootfs}), "-p",     "MountAPIVFS=yes",
    });
    if (envGet(plan.env, "PATH")) |p| try argv.append(arena, try std.fmt.allocPrint(arena, "--setenv=PATH={s}", .{p}));
    try argv.append(arena, "--");
    try argv.append(arena, exe);
    try argv.appendSlice(arena, command[1..]);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |c| c,
        else => 1,
    };
}

fn isolate(gpa: Allocator, arena: Allocator, io: Io) !void {
    const online = readSmall(arena, "/sys/devices/system/cpu/online") orelse return error.NoCpuList;
    const last = lastCpu(std.mem.trim(u8, online, " \n")) orelse return error.NoCpuList;
    if (last == 0) {
        std.debug.print("bench native: one CPU: nothing to keep off core 0\n", .{});
        return;
    }
    const rest = if (last == 1) "1" else try std.fmt.allocPrint(arena, "1-{d}", .{last});
    // Runtime-only: the fleet is torn down after the run. bench.slice keeps
    // every core; its units pin themselves (compose's `cpuset`).
    for ([_][]const u8{ "system.slice", "user.slice", "init.scope" }) |unit| {
        _ = try must(gpa, io, "isolate", &.{
            "systemctl", "set-property", "--runtime", unit, try std.fmt.allocPrint(arena, "AllowedCPUs={s}", .{rest}),
        }, 30 * std.time.ns_per_s);
    }
    std.debug.print("bench native: system.slice, user.slice and init.scope kept to CPUs {s}\n", .{rest});
}

/// The highest CPU in a kernel cpulist (`0-3`, `0,2-5`).
fn lastCpu(list: []const u8) ?u32 {
    var best: ?u32 = null;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |r| {
        const tail = if (std.mem.indexOfScalar(u8, r, '-')) |d| r[d + 1 ..] else r;
        const n = std.fmt.parseUnsigned(u32, tail, 10) catch return null;
        best = if (best) |b| @max(b, n) else n;
    }
    return best;
}

fn exporterUp(gpa: Allocator, arena: Allocator, io: Io, environ: std.process.Environ, port: u16) !void {
    if (try unitActive(gpa, io, exporter_unit)) {
        std.debug.print("bench native: exporter already running\n", .{});
        return;
    }
    const reset = try run(gpa, io, &.{ "systemctl", "reset-failed", exporter_unit }, 30 * std.time.ns_per_s);
    gpa.free(reset.stdout);
    gpa.free(reset.stderr);
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try selfExe(&exe_buf);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "systemd-run", "--unit=" ++ exporter_unit, "--description=bench: cgroup exporter", "--quiet",
        // system.slice: off the measured cores once `isolate` has run.
        "-p",          "Slice=system.slice",       "-p",                                   "Type=exec",
    });
    // Not root: it reads world-readable cgroup files and serves them.
    if (std.process.Environ.getPosix(environ, "SUDO_UID")) |uid| {
        try argv.appendSlice(arena, &.{ "-p", try std.fmt.allocPrint(arena, "User={s}", .{uid}) });
    }
    try argv.appendSlice(arena, &.{ "--", exe, "native", "exporter", "--port", try std.fmt.allocPrint(arena, "{d}", .{port}) });
    _ = try must(gpa, io, "start exporter", argv.items, 60 * std.time.ns_per_s);
    std.debug.print("bench native: exporter serving :{d}\n", .{port});
}

// ---------------------------------------------------------------- exporter --

/// Read a small pseudo-file (cgroupfs, /proc, /sys) in full. Raw syscalls:
/// these files report a size of 0, and a read sized by it comes back empty.
fn readSmall(arena: Allocator, path: []const u8) ?[]u8 {
    var pbuf: [512]u8 = undefined;
    const z = std.mem.printSentinel(&pbuf, "{s}", .{path}, 0) catch return null;
    const fd = std.os.linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (@as(isize, @bitCast(fd)) < 0) return null;
    const handle: i32 = @intCast(fd);
    defer _ = std.os.linux.close(handle);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.os.linux.read(handle, &buf, buf.len);
        const got: isize = @bitCast(n);
        if (got < 0) return null;
        if (got == 0) break;
        out.appendSlice(arena, buf[0..@intCast(got)]) catch return null;
        if (out.items.len > 1 << 20) break;
    }
    return out.items;
}

/// `key value` lines (cpu.stat, memory.stat): the value of `key`.
pub fn statValue(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len and line[key.len] == ' ' and std.mem.startsWith(u8, line, key)) {
            return std.fmt.parseUnsigned(u64, std.mem.trim(u8, line[key.len + 1 ..], " "), 10) catch null;
        }
    }
    return null;
}

fn populated(cg: []const u8) bool {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const p = std.fmt.allocPrint(fba.allocator(), "{s}/cgroup.events", .{cg}) catch return false;
    const ev = readSmall(fba.allocator(), p) orelse return false;
    return (statValue(ev, "populated") orelse 0) == 1;
}

/// One unit's sample in cAdvisor's terms: CPU seconds (cpu.stat usage_usec)
/// and working set (memory.current less inactive file pages, cAdvisor's own
/// cgroup v2 definition).
pub const UnitSample = struct { cpu_seconds: f64, working_set: u64 };

pub fn sampleOf(cpu_stat: []const u8, mem_current: []const u8, mem_stat: []const u8) ?UnitSample {
    const usec = statValue(cpu_stat, "usage_usec") orelse return null;
    const current = std.fmt.parseUnsigned(u64, std.mem.trim(u8, mem_current, " \n"), 10) catch return null;
    const inactive = statValue(mem_stat, "inactive_file") orelse 0;
    return .{
        .cpu_seconds = @as(f64, @floatFromInt(usec)) / 1e6,
        .working_set = current -| inactive,
    };
}

/// The exposition: every running proxy unit, by its compose service name,
/// stamped with the read's own wall clock.
fn exposition(arena: Allocator, io: Io) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "# bench native exporter: the proxies' cgroups, read on request\n");
    for (cadvisor.known_proxies) |name| {
        const cg = try std.fmt.allocPrint(arena, "/sys/fs/cgroup/{s}/bench-{s}.service", .{ bench_slice, name });
        if (!populated(cg)) continue;
        const cpu = readSmall(arena, try std.fmt.allocPrint(arena, "{s}/cpu.stat", .{cg})) orelse continue;
        const cur = readSmall(arena, try std.fmt.allocPrint(arena, "{s}/memory.current", .{cg})) orelse continue;
        const mst = readSmall(arena, try std.fmt.allocPrint(arena, "{s}/memory.stat", .{cg})) orelse continue;
        const s = sampleOf(cpu, cur, mst) orelse continue;
        const ms = @divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms);
        try out.print(arena, "container_cpu_usage_seconds_total{{name=\"{s}\"}} {d:.6} {d}\n", .{ name, s.cpu_seconds, ms });
        try out.print(arena, "container_memory_working_set_bytes{{name=\"{s}\"}} {d} {d}\n", .{ name, s.working_set, ms });
    }
    return out.toOwnedSlice(arena);
}

fn serveExporter(gpa: Allocator, io: Io, port: u16) !void {
    const addr = try net.IpAddress.parse("0.0.0.0", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("bench native: exporter listening on :{d}\n", .{port});
    while (true) {
        var stream = server.accept(io) catch continue;
        defer stream.close(io);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        serveOne(arena_state.allocator(), io, stream) catch {};
    }
}

fn serveOne(arena: Allocator, io: Io, stream: net.Stream) !void {
    // Any request gets the exposition; read the head so the client's write
    // completes before we answer and close.
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var seen: usize = 0;
    while (seen < 8192) {
        const line = r.interface.takeDelimiterInclusive('\n') catch break;
        seen += line.len;
        if (std.mem.eql(u8, std.mem.trim(u8, line, "\r\n"), "")) break;
    }
    const body = try exposition(arena, io);
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{body.len},
    );
    try w.interface.writeAll(body);
    try w.interface.flush();
}

// -------------------------------------------------------------------- verbs --

pub fn dispatch(init: std.process.Init, args: []const [:0]const u8) !void {
    // Verbs are short-lived: their captured output lives in the arena. Only
    // the exporter, which runs for the night, allocates per request from gpa.
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    if (args.len == 0) usageExit();
    const verb: []const u8 = args[0];
    const rest = args[1..];

    var out: Out = .{};
    const w = out.init(io);
    defer w.flush() catch {};

    if (std.mem.eql(u8, verb, "prepare") or std.mem.eql(u8, verb, "start") or std.mem.eql(u8, verb, "up")) {
        if (rest.len == 0) usageExit();
        var flags = std.StringHashMapUnmanaged(void).empty;
        var kvs: std.ArrayList([]const u8) = .empty;
        for (rest[1..]) |a| {
            if (std.mem.startsWith(u8, a, "--")) try flags.put(arena, a, {}) else try kvs.append(arena, a);
        }
        const vars = parseVars(arena, kvs.items) catch fail("{s}: arguments after the service are K=V", .{verb});
        const svc: []const u8 = rest[0];
        if (std.mem.eql(u8, verb, "prepare")) {
            prepare(arena, arena, io, svc, &vars) catch |e| fail("prepare {s}: {s}", .{ svc, @errorName(e) });
        } else if (std.mem.eql(u8, verb, "start")) {
            start(arena, arena, io, svc, &vars, flags.contains("--keep")) catch |e| fail("start {s}: {s}", .{ svc, @errorName(e) });
        } else {
            prepare(arena, arena, io, svc, &vars) catch |e| fail("up {s}: prepare: {s}", .{ svc, @errorName(e) });
            start(arena, arena, io, svc, &vars, true) catch |e| fail("up {s}: start: {s}", .{ svc, @errorName(e) });
        }
        return;
    }
    if (std.mem.eql(u8, verb, "stop")) {
        if (rest.len == 0) usageExit();
        var failed = false;
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "--proxies")) {
            for (cadvisor.known_proxies) |p| stop(arena, arena, io, p) catch {
                failed = true;
            };
        } else for (rest) |s| stop(arena, arena, io, s) catch {
            failed = true;
        };
        if (failed) std.process.exit(1);
        return;
    }
    if (std.mem.eql(u8, verb, "ps")) return ps(arena, io, w) catch |e| fail("ps: {s}", .{@errorName(e)});
    if (std.mem.eql(u8, verb, "logs")) {
        if (rest.len == 0) usageExit();
        var tail: usize = 256 * 1024;
        var paths: std.ArrayList([]const u8) = .empty;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--tail-bytes") and i + 1 < rest.len) {
                tail = std.fmt.parseUnsigned(usize, rest[i + 1], 10) catch fail("logs: bad --tail-bytes", .{});
                i += 1;
            } else try paths.append(arena, rest[i]);
        }
        return logs(arena, arena, io, rest[0], paths.items, tail, w) catch |e| fail("logs: {s}", .{@errorName(e)});
    }
    if (std.mem.eql(u8, verb, "run")) {
        if (rest.len < 2) usageExit();
        w.flush() catch {};
        const argv = try arena.alloc([]const u8, rest.len - 1);
        for (rest[1..], argv) |a, *o| o.* = a;
        const code = runIn(arena, io, rest[0], argv) catch |e| fail("run: {s}", .{@errorName(e)});
        std.process.exit(code);
    }
    if (std.mem.eql(u8, verb, "image")) {
        if (rest.len != 1) usageExit();
        const prep = loadPrepared(arena, io, rest[0]) catch |e| fail("image: {s}", .{@errorName(e)});
        try w.print("{s}\n", .{prep.ref});
        return;
    }
    if (std.mem.eql(u8, verb, "exec-as")) execAs(arena, init.minimal.environ, rest);
    if (std.mem.eql(u8, verb, "isolate")) return isolate(arena, arena, io) catch |e| fail("isolate: {s}", .{@errorName(e)});
    if (std.mem.eql(u8, verb, "exporter") or std.mem.eql(u8, verb, "exporter-up")) {
        var port = exporter_port;
        if (rest.len == 2 and std.mem.eql(u8, rest[0], "--port")) {
            port = std.fmt.parseUnsigned(u16, rest[1], 10) catch fail("{s}: bad --port", .{verb});
        } else if (rest.len != 0) usageExit();
        if (std.mem.eql(u8, verb, "exporter")) return serveExporter(gpa, io, port);
        return exporterUp(arena, arena, io, init.minimal.environ, port) catch |e| fail("exporter-up: {s}", .{@errorName(e)});
    }
    if (std.mem.eql(u8, verb, "plan")) {
        if (rest.len < 3 or !std.mem.eql(u8, rest[1], "--compose")) usageExit();
        const raw = Io.Dir.cwd().readFileAlloc(io, rest[2], arena, .limited(64 << 20)) catch |e| fail("plan: {s}: {s}", .{ rest[2], @errorName(e) });
        // Relative bind sources resolve against the current directory, as
        // `prepare` resolves them against the payload directory.
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buf) catch |e| fail("plan: {s}", .{@errorName(e)});
        const compose = absolutize(arena, raw, cwd_buf[0..cwd_len]) catch |e| fail("plan: {s}", .{@errorName(e)});
        var kvs: std.ArrayList([]const u8) = .empty;
        for (rest[3..]) |a| try kvs.append(arena, a);
        const vars = parseVars(arena, kvs.items) catch fail("plan: arguments after the compose file are K=V", .{});
        const plan = buildPlan(arena, compose, rest[0], null, &vars) catch |e| fail("plan {s}: {s}", .{ rest[0], @errorName(e) });
        const exec_argv = if (plan.argv.len > 0) plan.argv else &[_][]const u8{"<the image's entrypoint and command>"};
        const argv = try systemdRunArgv(arena, plan, exec_argv, null);
        for (argv) |a| try w.print("{s}\n", .{a});
        if (plan.user.len > 0) try w.print("# user {s}, resolved in the image\n", .{plan.user});
        try w.print("# /etc/hosts\n{s}", .{plan.hosts});
        if (plan.health) |h| {
            try w.writeAll("# healthcheck:");
            for (h.argv) |a| try w.print(" {s}", .{a});
            try w.print(" (waits up to {d}s)\n", .{h.budgetNs() / std.time.ns_per_s});
        }
        return;
    }
    usageExit();
}

fn usageExit() noreturn {
    std.debug.print("{s}", .{usage});
    std.process.exit(2);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("bench native: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

// -------------------------------------------------------------------- tests --

const test_vars_list = [_][]const u8{
    "BACKEND0_IP=10.10.0.13", "BACKEND1_IP=10.10.0.14", "BACKEND2_IP=10.10.0.15", "BACKEND3_IP=10.10.0.16",
    "PROXY_PORT=18080",
};

fn testVars(arena: Allocator, extra: []const []const u8) !Vars {
    return parseVars(arena, try std.mem.concat(arena, []const u8, &.{ &test_vars_list, extra }));
}

test "interpolation follows compose: defaults, alternates, escapes" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars = try parseVars(arena, &.{ "SET=v", "EMPTY=" });
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "${SET}", "v" },
        .{ "$SET-x", "v-x" },
        .{ "${UNSET}", "" },
        .{ "${UNSET:-d}", "d" },
        .{ "${EMPTY:-d}", "d" },
        .{ "${EMPTY-d}", "" },
        .{ "${SET:-d}", "v" },
        .{ "${SET:+0.0.0.0:}${SET:-}", "0.0.0.0:v" },
        .{ "${UNSET:+0.0.0.0:}${UNSET:-}", "" },
        .{ "${EMPTY+alt}", "alt" },
        .{ "${UNSET:-${SET}}", "v" },
        // `$$` is a literal dollar: envoy's shell variables survive.
        .{ "sed -e \"$$h3\" 's/@PORT@/${PROXY_PORT:-8080}/'", "sed -e \"$h3\" 's/@PORT@/8080/'" },
        .{ "cost: 5$", "cost: 5$" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try interpolate(arena, c[0], &vars));
    try std.testing.expectError(error.UnterminatedVariable, interpolate(arena, "${SET", &vars));
    try std.testing.expectError(error.RequiredVariable, interpolate(arena, "${UNSET:?needed}", &vars));
}

test "sizes and durations read as compose writes them" {
    try std.testing.expectEqual(@as(u64, 4 << 30), try parseBytes("4g"));
    try std.testing.expectEqual(@as(u64, 1 << 30), try parseBytes("1GB"));
    try std.testing.expectEqual(@as(u64, 512 << 20), try parseBytes("512m"));
    try std.testing.expectEqual(@as(u64, 1024), try parseBytes("1024"));
    try std.testing.expectError(error.BadSize, parseBytes("lots"));
    try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_s), try parseDuration("30s"));
    try std.testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), try parseDuration("250ms"));
    try std.testing.expectEqual(@as(u64, 90 * std.time.ns_per_s), try parseDuration("1m30s"));
    try std.testing.expectError(error.BadDuration, parseDuration("soon"));
}

/// Trimmed from `docker compose -f compose.yaml -f compose.cloud.yaml
/// --profile '*' config --no-interpolate --format json`.
const test_compose =
    \\{"name":"benchmark","services":{
    \\ "nginx":{"container_name":"nginx","cpus":1,"cpuset":"0",
    \\  "depends_on":{"backend0":{"condition":"service_healthy","required":false}},
    \\  "environment":{"NGINX_ENVSUBST_OUTPUT_DIR":"/etc/nginx","NGINX_HTTP2":"${PROXY_H2:-off}",
    \\   "PROXY_H3":"${PROXY_H3:-}","PROXY_PORT":"${PROXY_PORT:-8080}","PROXY_TLS_PORT":"${PROXY_TLS_PORT:-}"},
    \\  "extra_hosts":["backend0:${BACKEND0_IP}","backend1:${BACKEND1_IP}"],
    \\  "healthcheck":{"interval":"30s","retries":3,"start_interval":"250ms","start_period":"30s",
    \\   "test":["CMD","wget","-q","-O","/dev/null","http://127.0.0.1:${PROXY_PORT:-8080}/10k"],"timeout":"2s"},
    \\  "image":"nginx:1.31-alpine","mem_limit":"${PROXY_MEM:-4g}","network_mode":"host",
    \\  "profiles":["nginx"],"restart":"no",
    \\  "ulimits":{"nofile":{"hard":1048576,"soft":1048576}},
    \\  "volumes":[{"bind":{"create_host_path":true},"read_only":true,
    \\   "source":"/home/ubuntu/bench/proxies/nginx/nginx.conf.template",
    \\   "target":"/etc/nginx/templates/nginx.conf.template","type":"bind"}]},
    \\ "haproxy":{"command":["exec docker-entrypoint.sh haproxy -f /usr/local/etc/haproxy/haproxy.cfg >> /tmp/access.log"],
    \\  "entrypoint":["sh","-c"],"environment":["BACKEND0_ADDR=${BACKEND0_IP}:9000","PROXY_PORT=${PROXY_PORT:-8080}"],
    \\  "image":"haproxy:3.4-alpine","network_mode":"host","cpus":1,"cpuset":"0"},
    \\ "zoxy":{"image":"zoxy-bench/zoxy:${ZOXY_REF:-main}-${ZOXY_FLAVOUR:-source}","network_mode":"host",
    \\  "security_opt":["seccomp=./proxies/zoxy/seccomp-iouring.json"],
    \\  "environment":{"ZOXY_WORKERS":1,"ZOXY_CONN_SLOTS":"${ZOXY_CONN_SLOTS:-}"},
    \\  "ulimits":{"memlock":-1,"nofile":{"hard":1048576,"soft":1048576}}},
    \\ "backend0":{"cpus":"${BACKEND_CPUS:-2}","mem_limit":"${BACKEND_MEM:-1g}","network_mode":"host",
    \\  "image":"nginx:1.31-alpine","tmpfs":["/srv/bodies"],
    \\  "healthcheck":{"interval":"2s","retries":15,"timeout":"2s","test":["CMD","wget","-q","-O","/dev/null","http://127.0.0.1:9000/10k"]}},
    \\ "bridged":{"image":"x","network_mode":"bridge"},
    \\ "sysctl":{"image":"x","network_mode":"host","sysctls":{"net.core.somaxconn":65535}},
    \\ "cadvisor":{"image":"x","network_mode":"host","privileged":true}
    \\}}
;

const nginx_image =
    \\[{"Id":"sha256:abc","Config":{"User":"","Env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin","NGINX_VERSION=1.31.3"],
    \\ "Entrypoint":["/docker-entrypoint.sh"],"Cmd":["nginx","-g","daemon off;"],"WorkingDir":"/","StopSignal":"SIGQUIT"}}]
;

fn hasProp(plan: Plan, want: []const u8) bool {
    for (plan.props) |p| if (std.mem.eql(u8, p, want)) return true;
    return false;
}

test "nginx becomes a pinned, capped unit running the image's entrypoint" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars = try testVars(arena, &.{"PROXY_TLS_PORT=19080"});
    const img = try ImageConfig.fromInspect(arena, nginx_image);
    const plan = try buildPlan(arena, test_compose, "nginx", img, &vars);

    try std.testing.expectEqualStrings("bench-nginx.service", plan.unit);
    try std.testing.expect(hasProp(plan, "CPUQuota=100%"));
    try std.testing.expect(hasProp(plan, "AllowedCPUs=0"));
    try std.testing.expect(hasProp(plan, "MemoryMax=4294967296"));
    try std.testing.expect(hasProp(plan, "LimitNOFILE=1048576:1048576"));
    try std.testing.expect(hasProp(plan, "KillSignal=SIGQUIT"));
    try std.testing.expect(hasProp(plan, "Slice=bench.slice"));
    try std.testing.expect(hasProp(plan, "RootDirectory=" ++ state_root ++ "/nginx/rootfs"));

    // Image entrypoint + image CMD, as docker runs it.
    try std.testing.expectEqual(@as(usize, 4), plan.argv.len);
    try std.testing.expectEqualStrings("/docker-entrypoint.sh", plan.argv[0]);
    try std.testing.expectEqualStrings("daemon off;", plan.argv[3]);

    // Image env first, compose's interpolated on top.
    try std.testing.expectEqualStrings("1.31.3", envGet(plan.env, "NGINX_VERSION").?);
    try std.testing.expectEqualStrings("18080", envGet(plan.env, "PROXY_PORT").?);
    try std.testing.expectEqualStrings("19080", envGet(plan.env, "PROXY_TLS_PORT").?);
    try std.testing.expectEqualStrings("off", envGet(plan.env, "NGINX_HTTP2").?);

    try std.testing.expect(std.mem.indexOf(u8, plan.hosts, "10.10.0.13\tbackend0\n") != null);
    try std.testing.expectEqual(@as(usize, 1), plan.binds.len);
    try std.testing.expect(plan.binds[0].ro);
    try std.testing.expect(!plan.owns_tmp);

    const h = plan.health.?;
    try std.testing.expectEqualStrings("http://127.0.0.1:18080/10k", h.argv[h.argv.len - 1]);
    try std.testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), h.pauseNs(0));
    try std.testing.expectEqual(@as(u64, 100 * std.time.ns_per_s), h.budgetNs());
}

test "an overridden entrypoint drops the image's CMD, and list environments work" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars = try testVars(arena, &.{});
    const img: ImageConfig = .{ .entrypoint = &.{"docker-entrypoint.sh"}, .cmd = &.{ "haproxy", "-f", "x" }, .user = "haproxy" };
    const plan = try buildPlan(arena, test_compose, "haproxy", img, &vars);
    try std.testing.expectEqual(@as(usize, 3), plan.argv.len);
    try std.testing.expectEqualStrings("sh", plan.argv[0]);
    try std.testing.expectEqualStrings("-c", plan.argv[1]);
    try std.testing.expectEqualStrings("10.10.0.13:9000", envGet(plan.env, "BACKEND0_ADDR").?);
    try std.testing.expectEqualStrings("haproxy", plan.user);
}

test "zoxy: memlock is unlimited, seccomp is dropped, numbers become strings" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars = try testVars(arena, &.{"ZOXY_CONN_SLOTS=1386"});
    const plan = try buildPlan(arena, test_compose, "zoxy", .{ .entrypoint = &.{"/usr/local/bin/zoxy-entrypoint"} }, &vars);
    try std.testing.expect(hasProp(plan, "LimitMEMLOCK=infinity:infinity"));
    try std.testing.expectEqualStrings("1", envGet(plan.env, "ZOXY_WORKERS").?);
    try std.testing.expectEqualStrings("1386", envGet(plan.env, "ZOXY_CONN_SLOTS").?);
}

test "a backend: cpus from a variable's default, its tmpfs, no pinning" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars: Vars = .empty;
    const plan = try buildPlan(arena, test_compose, "backend0", ImageConfig.fromInspect(arena, nginx_image) catch unreachable, &vars);
    try std.testing.expect(hasProp(plan, "CPUQuota=200%"));
    try std.testing.expect(hasProp(plan, "MemoryMax=1073741824"));
    for (plan.props) |p| try std.testing.expect(!std.mem.startsWith(u8, p, "AllowedCPUs="));
    try std.testing.expectEqualStrings("/srv/bodies", plan.tmpfs[0]);
    try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_s), plan.health.?.budgetNs());
}

test "what a unit cannot honour is refused, not ignored" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars: Vars = .empty;
    try std.testing.expectError(error.NotHostNetworked, buildPlan(arena, test_compose, "bridged", null, &vars));
    // PR #22's failure mode: caught at prepare, before the night.
    try std.testing.expectError(error.UnsupportedKey, buildPlan(arena, test_compose, "sysctl", null, &vars));
    try std.testing.expectError(error.UnsupportedKey, buildPlan(arena, test_compose, "cadvisor", null, &vars));
    try std.testing.expectError(error.NoSuchService, buildPlan(arena, test_compose, "missing", null, &vars));
    try std.testing.expectError(error.BadServiceName, buildPlan(arena, test_compose, "../etc", null, &vars));
}

test "the systemd-run line carries mounts, env and the command verbatim" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const vars = try testVars(arena, &.{});
    const plan = try buildPlan(arena, test_compose, "nginx", try ImageConfig.fromInspect(arena, nginx_image), &vars);
    const argv = try systemdRunArgv(arena, plan, try shimArgv(arena, .{ .uid = 101, .gid = 101 }, "101,7", plan.argv), "/home/ubuntu/bench/bench");
    const joined = try std.mem.join(arena, "\n", argv);
    for ([_][]const u8{
        "--unit=bench-nginx.service",
        "--expand-environment=no",
        "BindReadOnlyPaths=/home/ubuntu/bench/proxies/nginx/nginx.conf.template:/etc/nginx/templates/nginx.conf.template",
        "BindPaths=" ++ state_root ++ "/nginx/turn/tmp:/tmp",
        "BindReadOnlyPaths=" ++ state_root ++ "/nginx/turn/hosts:/etc/hosts",
        "BindReadOnlyPaths=/home/ubuntu/bench/bench:" ++ shim_path,
        "--setenv=PROXY_PORT=18080",
        "--\n" ++ shim_path ++ "\nnative\nexec-as\n101\n101\n101,7\n--\n/docker-entrypoint.sh\nnginx\n-g\ndaemon off;",
    }) |want| {
        if (std.mem.indexOf(u8, joined, want) == null) {
            std.debug.print("missing: {s}\nin:\n{s}\n", .{ want, joined });
            return error.TestExpectedEqual;
        }
    }
}

test "the shipped spec's relative bind sources land in the payload directory" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const shipped =
        \\{"services":{"nginx":{"image":"nginx:1.31-alpine","network_mode":"host",
        \\  "volumes":[{"type":"bind","source":"./proxies/nginx/nginx.conf.template","target":"/etc/nginx/templates/nginx.conf.template","read_only":true},
        \\             {"type":"bind","source":"/etc/ssl/certs","target":"/etc/ssl/certs","read_only":true}]},
        \\ "backend0":{"image":"nginx:1.31-alpine"}}}
    ;
    const out = try absolutize(arena, shipped, "/home/ubuntu/bench/");
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{});
    const vols = v.object.get("services").?.object.get("nginx").?.object.get("volumes").?.array.items;
    try std.testing.expectEqualStrings("/home/ubuntu/bench/proxies/nginx/nginx.conf.template", vols[0].object.get("source").?.string);
    // Absolute stays as written.
    try std.testing.expectEqualStrings("/etc/ssl/certs", vols[1].object.get("source").?.string);

    // `..` would reach outside the payload.
    const escaping = "{\"services\":{\"x\":{\"volumes\":[{\"type\":\"bind\",\"source\":\"./../etc\",\"target\":\"/x\"}]}}}";
    try std.testing.expectError(error.BadVolumes, absolutize(arena, escaping, "/home/ubuntu/bench"));
}

test "one tarball per image, named by its id" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const id = "sha256:" ++ "abababababababababababababababababababababababababababababababab";
    try std.testing.expectEqualStrings("roots/images/" ++ "abababababababababababababababababababababababababababababababab" ++ ".tar.gz", try imageTarball(a.allocator(), roots_dir, id));
    try std.testing.expectError(error.BadImageId, imageTarball(a.allocator(), roots_dir, "sha256:../../etc"));
    try std.testing.expectError(error.BadImageId, imageTarball(a.allocator(), roots_dir, "abc"));
}

test "an image's user is resolved in its own passwd, not the host's" {
    const passwd = "root:x:0:0:root:/root:/bin/sh\nhaproxy:x:99:99:haproxy:/var/lib/haproxy:/sbin/nologin\n";
    const group = "root:x:0:\nhaproxy:x:99:\nnet:x:42:\n";
    try std.testing.expectEqual(Ids{ .uid = 99, .gid = 99 }, (try resolveUser(passwd, group, "haproxy")).?);
    try std.testing.expectEqual(Ids{ .uid = 99, .gid = 42 }, (try resolveUser(passwd, group, "haproxy:net")).?);
    try std.testing.expectEqual(Ids{ .uid = 1000, .gid = 7 }, (try resolveUser(passwd, group, "1000:7")).?);
    try std.testing.expect((try resolveUser(passwd, group, "")) == null);
    try std.testing.expectError(error.UnknownUser, resolveUser(passwd, group, "nobody-here"));
    // What docker derives besides the ids: HOME and the supplementary groups.
    try std.testing.expectEqualStrings("/var/lib/haproxy", homeOf(passwd, 99));
    try std.testing.expectEqualStrings("/root", homeOf(passwd, 0));
    try std.testing.expectEqualStrings("/", homeOf(passwd, 1000));
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const with_member = "root:x:0:\nhaproxy:x:99:\nnet:x:42:haproxy\nwheel:x:10:root, haproxy\n";
    try std.testing.expectEqualStrings("99,42,10", try groupsOf(a.allocator(), passwd, with_member, .{ .uid = 99, .gid = 99 }));
    try std.testing.expectEqualStrings("7", try groupsOf(a.allocator(), passwd, with_member, .{ .uid = 1000, .gid = 7 }));
}

test "a cgroup reads as cAdvisor's working set and CPU seconds" {
    const cpu = "usage_usec 12345678\nuser_usec 10000000\nsystem_usec 2345678\n";
    const mem_stat = "anon 1000\nfile 9000\nactive_file 3000\ninactive_file 6000\n";
    const s = sampleOf(cpu, "31539200\n", mem_stat).?;
    try std.testing.expectApproxEqAbs(@as(f64, 12.345678), s.cpu_seconds, 1e-9);
    try std.testing.expectEqual(@as(u64, 31539200 - 6000), s.working_set);
    // `usage_usec` must match whole keys: not `user_usec`.
    try std.testing.expectEqual(@as(?u64, 10000000), statValue(cpu, "user_usec"));
    try std.testing.expect(sampleOf("nothing 1\n", "1\n", "") == null);
}

test "the cpu list's last core" {
    try std.testing.expectEqual(@as(?u32, 3), lastCpu("0-3"));
    try std.testing.expectEqual(@as(?u32, 0), lastCpu("0"));
    try std.testing.expectEqual(@as(?u32, 5), lastCpu("0,2-5"));
    try std.testing.expect(lastCpu("x") == null);
}

test "the exposition parses as cAdvisor's, with its timestamp and identity" {
    // What `exposition` prints for a running nginx while haproxy also runs.
    const body =
        \\# bench native exporter: the proxies' cgroups, read on request
        \\container_cpu_usage_seconds_total{name="nginx"} 12.345678 1796536782824
        \\container_memory_working_set_bytes{name="nginx"} 31533200 1796536782824
        \\container_cpu_usage_seconds_total{name="haproxy"} 1.000000 1796536782824
        \\
    ;
    const obs = cadvisor.observe("nginx", body);
    try std.testing.expect(obs.found);
    try std.testing.expectApproxEqAbs(@as(f64, 12.345678), obs.cpu_seconds_total, 1e-9);
    try std.testing.expectEqual(@as(u64, 31533200), obs.mem_ws);
    try std.testing.expectEqual(@as(i64, 1796536782824), obs.cadvisor_ms);
    // Another proxy's live unit is the identity witness's intruder.
    try std.testing.expectEqualStrings("haproxy", obs.intruder.?);
}
