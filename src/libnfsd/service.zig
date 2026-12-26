//! A running set of RPC programs: their listeners and their portmapper
//! registrations; and a portmapper of its own, for hosts without one.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const server = @import("server.zig");
const portmap = @import("portmap.zig");
const sys = @import("sys.zig");
const uncancelable = @import("uncancelable.zig");

/// The port each service listens on, at every bound address; 0 picks one.
pub const Ports = struct {
    nfs: u16 = 2049,
    mount: u16 = 20048,
};

/// The services whose ports programs listen on: `Ports`' fields.
pub const Service = enum { nfs, mount };

/// A program and the service whose port it listens on.
pub const Registration = struct {
    program: server.Program,
    service: Service,
};

/// How `run` listens, registers, and serves.
pub const Config = struct {
    /// Addresses to listen on; their ports are ignored.
    binds: []const net.IpAddress,
    ports: Ports = .{},
    /// `.auto` registers with the portmapper at `portmap_address`, failing
    /// with `error.NoPortmapper` if none answers; `.optional` registers
    /// with it if one answers, else tells `unregistered` and serves
    /// unregistered; `.off` doesn't register.
    portmap: enum { auto, optional, off } = .auto,
    /// Told why, when `.optional` finds no portmapper, before serving.
    unregistered: ?Notice = null,
    /// Where to find the portmapper.
    portmap_address: net.IpAddress = .{ .ip4 = .loopback(portmap.port) },
    /// Largest TCP record accepted.
    max_record: usize = 1024 * 1024 + 4096,
    /// Calls answered at once on one TCP connection.
    max_calls: usize = 16,
    /// Runs once every port is bound and registered, before any request is
    /// served, as for saying it's ready.
    after_bind: ?AfterBind = null,
    /// Told of every call answered.
    observer: ?*const server.Observer = null,
};

/// `Config.unregistered`: `call` is told why `run` serves unregistered.
pub const Notice = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, why: []const u8) void,
};

/// `Config.after_bind`: `call` returns false, having set `diag`, to stop
/// `run` with `error.AfterBindFailed`.
pub const AfterBind = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, diag: *Diagnostic) bool,
};

/// Why `run` or `Portmapper.bind` failed; the `Diagnostic` says more.
pub const Error = error{
    /// A port is taken, e.g., by the host's own NFS services.
    PortInUse,
    /// A program is already registered with the portmapper.
    AlreadyRegistered,
    /// No portmapper answers, for `run` to register with.
    NoPortmapper,
    /// A portmapper already answers, where `Portmapper.bind` would serve one.
    PortmapperRunning,
    /// The portmapper refused a registration.
    RegistrationRefused,
    /// `Config.after_bind` failed, and said why in the diagnostic.
    AfterBindFailed,
} || net.IpAddress.BindError || net.IpAddress.ListenError || Io.ConcurrentError || std.mem.Allocator.Error;

/// Why `run` failed, for its caller to show.
pub const Diagnostic = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn set(d: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const written: []u8 = std.fmt.bufPrint(&d.buf, fmt, args) catch &d.buf;
        d.len = written.len;
    }
};

const Listener = struct {
    /// The portmapper's alone: NFS and MOUNT are served over TCP only.
    udp: ?net.Socket,
    tcp: net.Server,
    programs: []const server.Program,
    /// The bound port, for registration.
    port: u16,

    fn close(l: *Listener, io: Io) void {
        if (l.udp) |udp| udp.close(io);
        l.tcp.deinit(io);
    }
};

/// Binds, registers, and serves `registrations` until canceled.
pub fn run(io: Io, gpa: std.mem.Allocator, config: Config, registrations: []const Registration, diag: *Diagnostic) (Error || Io.Cancelable)!void {
    // Lest the allocator swallow a cancelation (see `uncancelable`), and
    // `serveAll` wait for good.
    var unblocked: uncancelable.Allocator = .{ .io = io, .child = gpa };
    var arena_state: std.heap.ArenaAllocator = .init(unblocked.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const binds = try effectiveBinds(arena, config.binds);
    var listeners: std.ArrayList(Listener) = .empty;
    defer for (listeners.items) |*l| l.close(io);
    inline for (@typeInfo(Service).@"enum".field_names) |name| {
        const service = @field(Service, name);
        var programs: std.ArrayList(server.Program) = .empty;
        for (registrations) |r| if (r.service == service) try programs.append(arena, r.program);
        if (programs.items.len > 0) {
            // Room first, so a listener bound is always in the list.
            try listeners.ensureUnusedCapacity(arena, binds.len);
            for (binds) |bind| {
                listeners.appendAssumeCapacity(try listenTcp(io, bind, @field(config.ports, name), programs.items, name, diag));
            }
        }
    }

    // Kept open until the registrations are undone, so a root server that
    // drops root after binding still unregisters from its reserved port.
    var registrar: ?portmap.Client = null;
    defer if (registrar) |*client| client.deinit();
    var registered = false;
    defer if (registered) unregister(&registrar.?, registrations);
    if (config.portmap != .off) register: {
        if (!try probe(io, config.portmap_address)) {
            if (config.portmap == .auto) {
                diag.set("no portmapper answers at {f}", .{config.portmap_address});
                return error.NoPortmapper;
            }
            var why: Diagnostic = .{};
            why.set("no portmapper answers at {f}", .{config.portmap_address});
            if (config.unregistered) |n| n.call(n.ptr, why.message());
            break :register;
        }
        registrar = openRegistrar(io, config.portmap_address) catch |err| {
            diag.set("can't open a socket to register with the portmapper: {t}", .{err});
            return err;
        };
        try register(&registrar.?, registrations, listeners.items, diag);
        registered = true;
    }

    if (config.after_bind) |hook| if (!hook.call(hook.ptr, diag)) return error.AfterBindFailed;
    try serveAll(io, gpa, listeners.items, .{
        .max_record = config.max_record,
        .max_calls = config.max_calls,
        .observer = config.observer,
    });
}

fn serveAll(io: Io, gpa: std.mem.Allocator, listeners: []Listener, options: server.ConnectionOptions) (Io.ConcurrentError || Io.Cancelable)!void {
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (listeners) |*l| {
        if (l.udp) |udp| try uncancelable.groupConcurrent(&group, io, server.serveUdp, .{ io, gpa, l.programs, udp, options.observer });
        try uncancelable.groupConcurrent(&group, io, server.serveTcp, .{ io, gpa, l.programs, &l.tcp, options });
    }
    try group.await(io);
}

/// How `Portmapper.bind` listens and serves.
pub const PortmapConfig = struct {
    /// Addresses to listen on; their ports are ignored.
    binds: []const net.IpAddress,
    port: u16 = portmap.port,
    /// Where to look for a portmapper already running; null: loopback at
    /// `port`, unless it's 0 (ephemeral, for tests), where none can be.
    probe_address: ?net.IpAddress = null,
    /// Largest TCP record accepted, and the most room a reply gets, which
    /// a full table's DUMP fits.
    max_record: usize = 64 * 1024,
    /// Calls answered at once on one TCP connection.
    max_calls: usize = 16,
};

/// A portmapper of its own, for hosts without one: `bind`, then, after
/// anything that must come between (dropping root), `serve`.
pub const Portmapper = struct {
    arena_state: std.heap.ArenaAllocator,
    listeners: []Listener,
    options: server.ConnectionOptions,

    /// Binds UDP and TCP at each address for `table`; fails with
    /// `error.PortmapperRunning` if a portmapper already answers, as two
    /// would split registrations between them.
    pub fn bind(io: Io, gpa: std.mem.Allocator, table: *portmap.Server, config: PortmapConfig, diag: *Diagnostic) (Error || Io.Cancelable)!Portmapper {
        const probe_address: ?net.IpAddress = config.probe_address orelse
            if (config.port != 0) .{ .ip4 = .loopback(config.port) } else null;
        if (probe_address) |address| if (try probe(io, address)) {
            diag.set("a portmapper already answers at {f}", .{address});
            return error.PortmapperRunning;
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const programs = try arena.dupe(server.Program, &.{table.program()});
        var listeners: std.ArrayList(Listener) = .empty;
        errdefer for (listeners.items) |*l| l.close(io);
        const binds = try effectiveBinds(arena, config.binds);
        // Room first, so a listener bound is always in the list.
        try listeners.ensureUnusedCapacity(arena, binds.len);
        for (binds) |address| {
            listeners.appendAssumeCapacity(try listen(io, address, config.port, programs, "portmap", diag));
        }
        // Itself, as `rpcbind` lists itself.
        for (listeners.items) |l| for ([_]portmap.Prot{ .udp, .tcp }) |prot| {
            _ = try table.set(io, .{ .prog = portmap.prog, .vers = portmap.vers, .prot = prot, .port = l.port }, .superuser);
        };
        return .{
            .arena_state = arena_state,
            .listeners = listeners.items,
            .options = .{ .max_record = config.max_record, .max_calls = config.max_calls },
        };
    }

    /// Serves until canceled.
    pub fn serve(p: *Portmapper, io: Io, gpa: std.mem.Allocator) (Io.ConcurrentError || Io.Cancelable)!void {
        try serveAll(io, gpa, p.listeners, p.options);
    }

    pub fn deinit(p: *Portmapper, io: Io) void {
        for (p.listeners) |*l| l.close(io);
        p.arena_state.deinit();
    }
};

/// Both unspecified addresses become one dual-stack `::`, since a TCP
/// listener can't be made IPv6-only, and `::` then serves IPv4 too.
fn effectiveBinds(arena: std.mem.Allocator, binds: []const net.IpAddress) std.mem.Allocator.Error![]const net.IpAddress {
    var any4 = false;
    var any6 = false;
    for (binds) |b| switch (b) {
        .ip4 => |a| any4 = any4 or std.mem.allEqual(u8, &a.bytes, 0),
        .ip6 => |a| any6 = any6 or std.mem.allEqual(u8, &a.bytes, 0),
    };
    if (!(any4 and any6)) return binds;
    var out: std.ArrayList(net.IpAddress) = .empty;
    for (binds) |b| switch (b) {
        .ip4 => |a| if (!std.mem.allEqual(u8, &a.bytes, 0)) try out.append(arena, b),
        .ip6 => try out.append(arena, b),
    };
    return out.items;
}

fn isAny6(address: net.IpAddress) bool {
    return address == .ip6 and std.mem.allEqual(u8, &address.ip6.bytes, 0);
}

/// Listens over UDP and TCP, as the portmapper does.
fn listen(io: Io, bind: net.IpAddress, port: u16, programs: []const server.Program, name: []const u8, diag: *Diagnostic) Error!Listener {
    var address = bind;
    address.setPort(port);
    const ip6_only: ?bool = if (isAny6(address)) false else null;
    // With an ephemeral port, UDP takes the port TCP got, TCP first as
    // its ports are the busier; if UDP's is taken, another try.
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        var tcp = address.listen(io, .{ .reuse_address = true }) catch |err| return inUse(err, name, address, diag);
        errdefer tcp.deinit(io);
        var at = address;
        at.setPort(tcp.socket.address.getPort());
        const udp = at.bind(io, .{ .mode = .dgram, .protocol = .udp, .ip6_only = ip6_only }) catch |err| {
            if (port == 0 and err == error.AddressInUse and tries < 16) {
                tcp.deinit(io);
                continue;
            }
            return inUse(err, name, at, diag);
        };
        return .{ .udp = udp, .tcp = tcp, .programs = programs, .port = at.getPort() };
    }
}

/// Listens over TCP alone, as NFS and MOUNT do: over UDP, a forged source
/// would make their large replies (READ, READDIRPLUS) a flood's amplifier.
fn listenTcp(io: Io, bind: net.IpAddress, port: u16, programs: []const server.Program, name: []const u8, diag: *Diagnostic) Error!Listener {
    var address = bind;
    address.setPort(port);
    const tcp = address.listen(io, .{ .reuse_address = true }) catch |err| return inUse(err, name, address, diag);
    return .{ .udp = null, .tcp = tcp, .programs = programs, .port = tcp.socket.address.getPort() };
}

fn inUse(err: anytype, name: []const u8, address: net.IpAddress, diag: *Diagnostic) Error {
    if (err == error.AddressInUse) {
        diag.set("{s}: {f} is in use", .{ name, address });
        return error.PortInUse;
    }
    return err;
}

/// Whether a portmapper answers at `address`, first waking macOS's
/// on-demand `rpcbind`, which can take a few seconds to answer.
fn probe(io: Io, address: net.IpAddress) Io.Cancelable!bool {
    // Only the system's own portmapper, on port 111, is woken.
    const woke = address.getPort() == portmap.port and portmap.wakeMacos(io);
    var client = portmap.Client.init(io, address, .{ .raw = .fromMilliseconds(300), .clock = .awake }) catch return false;
    defer client.deinit();
    // Until `rpcbind` binds its port, a ping can fail at once (connection
    // refused), so retry until a deadline rather than a number of times.
    // launchd won't relaunch a daemon within 10 s of its last launch, and
    // `rpcbind` exits when idle, so a wake can take that long.
    const patience: Io.Clock.Duration = .{ .raw = .fromSeconds(if (woke) 15 else 1), .clock = .awake };
    const deadline: Io.Clock.Timestamp = .fromNow(io, patience);
    while (true) {
        client.ping() catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return false;
            try io.sleep(.fromMilliseconds(200), .awake);
            continue;
        };
        return true;
    }
}

/// A client to register with the portmapper at `address`: as root, from a
/// reserved port, so the portmapper takes the registrations as the
/// superuser's, which other local users can't undo or replace (§4), where
/// only root binds one.
fn openRegistrar(io: Io, address: net.IpAddress) net.IpAddress.BindError!portmap.Client {
    const timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(1), .clock = .awake };
    if (sys.isRoot()) {
        const skips = portmap.reservedSkips(io);
        return .initReserved(io, address, timeout, &skips);
    }
    return .init(io, address, timeout);
}

fn register(client: *portmap.Client, registrations: []const Registration, listeners: []const Listener, diag: *Diagnostic) (Error || Io.Cancelable)!void {
    for (registrations) |r| {
        var v = r.program.low;
        while (v <= r.program.high) : (v += 1) {
            for ([_]portmap.Prot{ .udp, .tcp }) |prot| {
                const existing = client.getport(r.program.prog, v, prot) catch |err| return noPortmapper(err);
                if (existing != 0) {
                    diag.set("program {d} version {d} is already registered, on port {d}", .{ r.program.prog, v, existing });
                    return error.AlreadyRegistered;
                }
            }
        }
    }
    // None was registered, so any registered from here on is ours. TCP
    // alone, as programs are served over it alone.
    errdefer unregister(client, registrations);
    for (listeners) |l| for (l.programs) |p| {
        var v = p.low;
        while (v <= p.high) : (v += 1) {
            const ok = client.set(.{ .prog = p.prog, .vers = v, .prot = .tcp, .port = l.port }) catch |err| return noPortmapper(err);
            // Several bind addresses share a port, so repeats are expected.
            if (!ok and (client.getport(p.prog, v, .tcp) catch 0) != l.port) {
                diag.set("the portmapper refused program {d} version {d}", .{ p.prog, v });
                return error.RegistrationRefused;
            }
        }
    };
}

/// A portmapper call's failure, as `register` reports it: canceled, or
/// no portmapper.
fn noPortmapper(err: portmap.Client.Error) error{ NoPortmapper, Canceled } {
    return if (err == error.Canceled) error.Canceled else error.NoPortmapper;
}

fn unregister(client: *portmap.Client, registrations: []const Registration) void {
    for (registrations) |r| {
        var v = r.program.low;
        while (v <= r.program.high) : (v += 1) _ = client.unset(r.program.prog, v) catch {};
    }
}

const testing = std.testing;
const rpc = @import("rpc.zig");
const xdr = @import("xdr.zig");

fn nullHandler(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
    _ = .{ ptr, ctx, results };
    return if (call.proc == 0) .success else .proc_unavail;
}

// docs/reference.md, serve, Ports: "over TCP alone"; Portmapper,
// Registration.
test "register with an existing portmapper, serve over TCP alone, and unregister" {
    const io = testing.io;

    // A stand-in for the system's portmapper, on an ephemeral port.
    var pmap: portmap.Server = .init(testing.allocator);
    defer pmap.deinit();
    const pmap_programs = [_]server.Program{pmap.program()};
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const pmap_udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer pmap_udp.close(io);
    var pmap_group: Io.Group = .init;
    defer pmap_group.cancel(io);
    try pmap_group.concurrent(io, server.serveUdp, .{ io, testing.allocator, &pmap_programs, pmap_udp, null });

    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 400000, .low = 1, .high = 3, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap_address = pmap_udp.address,
    };
    var diag: Diagnostic = .{};
    var service = try io.concurrent(run, .{ io, testing.allocator, config, &registrations, &diag });
    errdefer _ = service.cancel(io) catch {};

    // Wait for registration, then call the program through its registered port.
    var client: portmap.Client = try .init(io, pmap_udp.address, .{ .raw = .fromSeconds(1), .clock = .awake });
    defer client.deinit();
    const port = for (0..100) |_| {
        const p = try client.getport(400000, 3, .tcp);
        if (p != 0) break p;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NotRegistered;
    try testing.expectEqual(port, try client.getport(400000, 1, .tcp));
    // Root registers from a reserved port, as the superuser where only
    // root can bind one.
    const owner: portmap.Owner = if (sys.isRoot() and portmap.ReservedPorts.host == .root_only) .superuser else .unknown;
    try testing.expectEqual(owner, try pmap.ownerOf(io, 400000, 3, .tcp));

    // Over TCP, in one record.
    var address = loopback;
    address.setPort(@intCast(port));
    var call_buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&call_buf);
    try w.writeInt(u32, 0, .big); // the record mark, filled in below
    const call: rpc.Call = .{ .xid = 5, .prog = 400000, .vers = 3, .proc = 0, .cred = .none, .verf = .none, .args = &.{} };
    try call.encode(.init(&w));
    std.mem.writeInt(u32, call_buf[0..4], 0x8000_0000 | @as(u32, @intCast(w.end - 4)), .big);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out_buf: [64]u8 = undefined;
    var out = stream.writer(io, &out_buf);
    try out.interface.writeAll(w.buffered());
    try out.interface.flush();
    var in_buf: [64]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    const reply = try in.interface.takeArray(4 + 24);
    try testing.expectEqual(0x8000_0000 | 24, std.mem.readInt(u32, reply[0..4], .big));

    // Nothing over UDP: neither registered nor bound, so the port is free.
    try testing.expectEqual(0, try client.getport(400000, 3, .udp));
    const udp = try address.bind(io, .{ .mode = .dgram, .protocol = .udp });
    udp.close(io);

    // A second service collides with the first's registration.
    var diag2: Diagnostic = .{};
    try testing.expectError(error.AlreadyRegistered, run(io, testing.allocator, config, &registrations, &diag2));
    try testing.expectStringStartsWith(diag2.message(), "program 400000 version 1 is already registered");

    _ = service.cancel(io) catch {};
    try testing.expectEqual(0, try client.getport(400000, 3, .tcp));
}

test "a refused registration undoes the others" {
    const io = testing.io;

    // A portmapper that refuses to register one program.
    const Refusing = struct {
        pmap: portmap.Server,
        refused: u32,

        fn handle(ptr: *anyopaque, ctx: server.Context, call: rpc.Call, results: *Io.Writer) rpc.Reply {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            if (call.proc == @backingInt(portmap.Proc.set)) {
                var d: xdr.Decoder = .init(call.args);
                const m = portmap.Mapping.decode(&d) catch return .garbage_args;
                if (m.prog == r.refused) {
                    xdr.Encoder.init(results).boolean(false) catch return .system_err;
                    return .success;
                }
            }
            var program = r.pmap.program();
            return program.handle(program.ptr, ctx, call, results);
        }
    };
    var refusing: Refusing = .{ .pmap = .init(testing.allocator), .refused = 400001 };
    defer refusing.pmap.deinit();
    const pmap_programs = [_]server.Program{.{ .prog = portmap.prog, .low = 2, .high = 2, .ptr = &refusing, .handle = Refusing.handle }};
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const pmap_udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer pmap_udp.close(io);
    var pmap_group: Io.Group = .init;
    defer pmap_group.cancel(io);
    try pmap_group.concurrent(io, server.serveUdp, .{ io, testing.allocator, &pmap_programs, pmap_udp, null });

    // NFS's listeners come first, so program 400002 is registered before
    // 400001 is refused.
    var dummy: u8 = 0;
    const registrations = [_]Registration{
        .{ .program = .{ .prog = 400001, .low = 1, .high = 1, .ptr = &dummy, .handle = nullHandler }, .service = .mount },
        .{ .program = .{ .prog = 400002, .low = 1, .high = 1, .ptr = &dummy, .handle = nullHandler }, .service = .nfs },
    };
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap_address = pmap_udp.address,
    };
    var diag: Diagnostic = .{};
    try testing.expectError(error.RegistrationRefused, run(io, testing.allocator, config, &registrations, &diag));
    var client: portmap.Client = try .init(io, pmap_udp.address, .{ .raw = .fromSeconds(1), .clock = .awake });
    defer client.deinit();
    try testing.expectEqual(0, try client.getport(400002, 1, .udp));
    try testing.expectEqual(0, try client.getport(400002, 1, .tcp));
}

test "a failed after_bind stops the service, saying why, and unregisters" {
    const io = testing.io;
    var pmap: portmap.Server = .init(testing.allocator);
    defer pmap.deinit();
    const pmap_programs = [_]server.Program{pmap.program()};
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const pmap_udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer pmap_udp.close(io);
    var pmap_group: Io.Group = .init;
    defer pmap_group.cancel(io);
    try pmap_group.concurrent(io, server.serveUdp, .{ io, testing.allocator, &pmap_programs, pmap_udp, null });

    const Failing = struct {
        registered: u32 = 0,
        pmap: *portmap.Server,
        io: Io,

        fn call(ptr: *anyopaque, diag: *Diagnostic) bool {
            const f: *@This() = @ptrCast(@alignCast(ptr));
            // Registered by now, as `after_bind` runs after registering.
            f.registered = f.pmap.getport(f.io, 400000, 1, .tcp) catch 0;
            diag.set("can't say hal is ready", .{});
            return false;
        }
    };
    var failing: Failing = .{ .pmap = &pmap, .io = io };
    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 400000, .low = 1, .high = 1, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap_address = pmap_udp.address,
        .after_bind = .{ .ptr = &failing, .call = Failing.call },
    };
    var diag: Diagnostic = .{};
    try testing.expectError(error.AfterBindFailed, run(io, testing.allocator, config, &registrations, &diag));
    try testing.expectEqualStrings("can't say hal is ready", diag.message());
    try testing.expect(failing.registered != 0);
    try testing.expectEqual(0, try pmap.getport(io, 400000, 1, .udp));
    try testing.expectEqual(0, try pmap.getport(io, 400000, 1, .tcp));
}

test "a portmapper of its own serves UDP and TCP" {
    const io = testing.io;
    // A port free a moment ago, as the probe needs one known in advance.
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const free = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    var address = free.address;
    free.close(io);

    var table: portmap.Server = .init(testing.allocator);
    defer table.deinit();
    var diag: Diagnostic = .{};
    var pmap: Portmapper = try .bind(io, testing.allocator, &table, .{ .binds = &.{loopback}, .port = address.getPort() }, &diag);
    defer pmap.deinit(io);
    var task = try io.concurrent(Portmapper.serve, .{ &pmap, io, testing.allocator });
    defer _ = task.cancel(io) catch {};

    var client: portmap.Client = try .init(io, address, .{ .raw = .fromMilliseconds(200), .clock = .awake });
    defer client.deinit();
    for (0..50) |_| {
        client.ping() catch {
            try io.sleep(.fromMilliseconds(50), .awake);
            continue;
        };
        break;
    } else return error.NotServing;
    try testing.expectEqual(address.getPort(), try client.getport(portmap.prog, portmap.vers, .udp));
    try testing.expect(try client.set(.{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 2049 }));

    // GETPORT over TCP, in one record.
    var call_buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&call_buf);
    try w.writeInt(u32, 0, .big); // the record mark, filled in below
    var args: [16]u8 = undefined;
    var args_w: Io.Writer = .fixed(&args);
    try portmap.Mapping.encode(.{ .prog = 100003, .vers = 3, .prot = .tcp, .port = 0 }, .init(&args_w));
    const call: rpc.Call = .{ .xid = 7, .prog = portmap.prog, .vers = portmap.vers, .proc = @backingInt(portmap.Proc.getport), .cred = .none, .verf = .none, .args = &args };
    try call.encode(.init(&w));
    std.mem.writeInt(u32, call_buf[0..4], 0x8000_0000 | @as(u32, @intCast(w.end - 4)), .big);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out_buf: [64]u8 = undefined;
    var out = stream.writer(io, &out_buf);
    try out.interface.writeAll(w.buffered());
    try out.interface.flush();
    var in_buf: [64]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    const reply = try in.interface.takeArray(4 + 28);
    try testing.expectEqual(0x8000_0000 | 28, std.mem.readInt(u32, reply[0..4], .big));
    try testing.expectEqual(2049, std.mem.readInt(u32, reply[28..32], .big));
}

test "a portmapper of its own refuses to start where one answers" {
    const io = testing.io;
    var incumbent: portmap.Server = .init(testing.allocator);
    defer incumbent.deinit();
    const programs = [_]server.Program{incumbent.program()};
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const udp = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer udp.close(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, server.serveUdp, .{ io, testing.allocator, &programs, udp, null });

    var table: portmap.Server = .init(testing.allocator);
    defer table.deinit();
    var diag: Diagnostic = .{};
    const config: PortmapConfig = .{ .binds = &.{loopback}, .port = 0, .probe_address = udp.address };
    try testing.expectError(error.PortmapperRunning, Portmapper.bind(io, testing.allocator, &table, config, &diag));
    try testing.expectStringStartsWith(diag.message(), "a portmapper already answers at 127.0.0.1:");
}

test "both unspecified addresses become one dual-stack address" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const any4: net.IpAddress = .{ .ip4 = .unspecified(0) };
    const any6: net.IpAddress = .{ .ip6 = .unspecified(0) };
    const lo: net.IpAddress = .{ .ip4 = .loopback(0) };
    const both = try effectiveBinds(arena.allocator(), &.{ any4, any6, lo });
    try testing.expectEqual(2, both.len);
    try testing.expect(isAny6(both[0]));
    try testing.expectEqual(1, (try effectiveBinds(arena.allocator(), &.{any4})).len);
}

test "no portmapper fails, as root too, unless optional, which says so, or off" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const silent = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 100005, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap_address = silent.address,
    };
    var diag: Diagnostic = .{};
    try testing.expectError(error.NoPortmapper, run(io, testing.allocator, config, &registrations, &diag));
    try testing.expectStringStartsWith(diag.message(), "no portmapper answers");

    var off = config;
    off.portmap = .off;
    var service = try io.concurrent(run, .{ io, testing.allocator, off, &registrations, &diag });
    try io.sleep(.fromMilliseconds(20), .awake);
    _ = service.cancel(io) catch {};

    // Optional: told why, it serves on, unregistered, as `after_bind` shows.
    const Seen = struct {
        why: [64]u8 = undefined,
        len: usize = 0,
        bound: bool = false,

        fn told(ptr: *anyopaque, why: []const u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.len = @min(why.len, s.why.len);
            @memcpy(s.why[0..s.len], why[0..s.len]);
        }

        fn after(ptr: *anyopaque, _: *Diagnostic) bool {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            @atomicStore(bool, &s.bound, true, .release);
            return true;
        }
    };
    var seen: Seen = .{};
    var optional = config;
    optional.portmap = .optional;
    optional.unregistered = .{ .ptr = &seen, .call = Seen.told };
    optional.after_bind = .{ .ptr = &seen, .call = Seen.after };
    var served = try io.concurrent(run, .{ io, testing.allocator, optional, &registrations, &diag });
    for (0..200) |_| {
        if (@atomicLoad(bool, &seen.bound, .acquire)) break;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    _ = served.cancel(io) catch {};
    try testing.expect(seen.bound);
    try testing.expectStringStartsWith(seen.why[0..seen.len], "no portmapper answers at 127.0.0.1:");
}

test "a port taken over TCP fails the start, naming it" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 100005, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    var tcp = try loopback.listen(io, .{});
    defer tcp.deinit(io);
    const taken = tcp.socket.address.getPort();
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = taken },
        .portmap = .off,
    };
    var diag: Diagnostic = .{};
    try testing.expectError(error.PortInUse, run(io, testing.allocator, config, &registrations, &diag));
    var want_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "mount: 127.0.0.1:{d} is in use", .{taken}), diag.message());
}

test "canceled while probing for a portmapper, run returns Canceled" {
    const io = testing.io;
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const silent = try loopback.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer silent.close(io);
    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 100005, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    const config: Config = .{
        .binds = &.{loopback},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap_address = silent.address,
    };
    var diag: Diagnostic = .{};
    var service = try io.concurrent(run, .{ io, testing.allocator, config, &registrations, &diag });
    // The probe waits about a second before giving up.
    try io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectError(error.Canceled, service.cancel(io));
}

/// How many descriptors are open, as sockets needn't take the lowest free.
fn openDescriptors() usize {
    var n: usize = 0;
    for (0..1 << 16) |fd| {
        if (std.c.fcntl(@intCast(fd), std.c.F.GETFD) != -1) n += 1;
    }
    return n;
}

test "an allocation failing as listeners are bound leaves none open" {
    // src/libnfsd/README.md, Errors (a failed start holds no port)
    const io = testing.io;
    var dummy: u8 = 0;
    const registrations = [_]Registration{
        .{ .program = .{ .prog = 100003, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler }, .service = .nfs },
        .{ .program = .{ .prog = 100005, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler }, .service = .mount },
    };
    const Stop = struct {
        fn call(_: *anyopaque, _: *Diagnostic) bool {
            return false;
        }
    };
    // Enough binds that the listeners' list grows more than once.
    const binds: [25]net.IpAddress = @splat(.{ .ip4 = .loopback(0) });
    const config: Config = .{
        .binds = &binds,
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap = .off,
        .after_bind = .{ .ptr = &dummy, .call = Stop.call },
    };
    const open = openDescriptors();
    var failed: usize = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        var diag: Diagnostic = .{};
        const result = run(io, failing.allocator(), config, &registrations, &diag);
        try testing.expectEqual(open, openDescriptors());
        if (result) |_| return error.TestUnexpectedResult else |err| switch (err) {
            error.OutOfMemory => failed += 1,
            error.AfterBindFailed => break,
            else => |e| return e,
        }
    }
    try testing.expect(failed > 0);

    // The portmapper's own, likewise.
    var table: portmap.Server = .init(testing.allocator);
    defer table.deinit();
    index = 0;
    while (true) : (index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        var diag: Diagnostic = .{};
        var pmap = Portmapper.bind(io, failing.allocator(), &table, .{ .binds = &binds, .port = 0 }, &diag) catch |err| {
            if (err != error.OutOfMemory) return err;
            try testing.expectEqual(open, openDescriptors());
            continue;
        };
        pmap.deinit(io);
        break;
    }
    try testing.expectEqual(open, openDescriptors());
}

/// Runs the service once `gate` is set, so a test can arm its allocator
/// first.
fn gatedRun(gate: *Io.Event, io: Io, gpa: std.mem.Allocator, config: Config, registrations: []const Registration, diag: *Diagnostic) (Error || Io.Cancelable)!void {
    try gate.wait(io);
    return run(io, gpa, config, registrations, diag);
}

test "an allocator swallowing a cancelation as the service starts doesn't keep it serving" {
    const io = testing.io;
    var dummy: u8 = 0;
    const registrations = [_]Registration{.{
        .program = .{ .prog = 100005, .low = 3, .high = 3, .ptr = &dummy, .handle = nullHandler },
        .service = .mount,
    }};
    const config: Config = .{
        .binds = &.{.{ .ip4 = .loopback(0) }},
        .ports = .{ .nfs = 0, .mount = 0 },
        .portmap = .off,
    };
    var diag: Diagnostic = .{};
    var swallowing: uncancelable.Swallowing = .{ .io = io, .child = testing.allocator };
    var gate: Io.Event = .unset;
    var service = try io.concurrent(gatedRun, .{ &gate, io, swallowing.allocator(), config, &registrations, &diag });
    var canceler = try swallowing.cancelWhenEntered(&service);
    // Its arena's first allocation swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}

/// Serves `p` once `gate` is set, so a test can arm its allocator first.
fn gatedPortmapper(gate: *Io.Event, p: *Portmapper, io: Io) (Io.ConcurrentError || Io.Cancelable)!void {
    try gate.wait(io);
    return p.serve(io, testing.allocator);
}

test "an allocator swallowing a cancelation as listeners' tasks start doesn't keep them serving" {
    var swallowing: uncancelable.Swallowing = .{ .child = testing.allocator };
    var threaded: Io.Threaded = .init(swallowing.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    swallowing.io = io;
    var table: portmap.Server = .init(testing.allocator);
    defer table.deinit();
    var diag: Diagnostic = .{};
    var pmap: Portmapper = try .bind(io, testing.allocator, &table, .{ .binds = &.{.{ .ip4 = .loopback(0) }}, .port = 0 }, &diag);
    defer pmap.deinit(io);
    var gate: Io.Event = .unset;
    var serving = try io.concurrent(gatedPortmapper, .{ &gate, &pmap, io });
    var canceler = try swallowing.cancelWhenEntered(&serving);
    // `std.Io`'s allocation of the first listener's task swallows.
    gate.set(io);
    try swallowing.expectEnded(&canceler);
}
