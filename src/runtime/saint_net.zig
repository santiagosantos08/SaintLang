const std = @import("std");
const rt = @import("saint_rt.zig");
const SaintString = rt.SaintString;
const SaintResult = rt.SaintResult;

pub const SaintTcpStream = struct {
    stream: std.Io.net.Stream,
    connected: bool = true,

    pub fn connect(addr_str: SaintString) SaintResult(SaintTcpStream, SaintString) {
        const addr = std.Io.net.IpAddress.parseLiteral(addr_str.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpStream::connect('{s}') invalid address: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        const stream = addr.connect(rt.rt_io, .{ .mode = .stream }) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpStream::connect('{s}') failed: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = .{ .stream = stream, .connected = true } };
    }

    pub fn write(self: *SaintTcpStream, data: SaintString) SaintResult(i64, SaintString) {
        if (!self.connected) return .{ .err = SaintString.fromLiteral("TcpStream is closed") };
        var wbuf: [1024]u8 = undefined;
        var w = self.stream.writer(rt.rt_io, &wbuf);
        w.interface.writeAll(data.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpStream.write() failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        w.interface.flush() catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpStream.write() flush failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = @intCast(data.data.len) };
    }

    pub fn read(self: *SaintTcpStream) SaintResult(SaintString, SaintString) {
        if (!self.connected) return .{ .err = SaintString.fromLiteral("TcpStream is closed") };
        var rbuf: [4096]u8 = undefined;
        var r = self.stream.reader(rt.rt_io, &rbuf);
        var out_buf: [4096]u8 = undefined;
        const n = r.interface.readSliceShort(&out_buf) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpStream.read() failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        const owned = rt.allocator().dupe(u8, out_buf[0..n]) catch @panic("OOM");
        return .{ .ok = SaintString.fromOwned(owned) };
    }

    pub fn close(self: *SaintTcpStream) void {
        if (self.connected) {
            self.stream.close(rt.rt_io);
            self.connected = false;
        }
    }

    pub fn deinit(self: *SaintTcpStream) void {
        self.close();
    }
};

pub const SaintTcpListener = struct {
    server: std.Io.net.Server,
    open: bool = true,

    pub fn bind(addr_str: SaintString) SaintResult(SaintTcpListener, SaintString) {
        const addr = std.Io.net.IpAddress.parseLiteral(addr_str.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpListener::bind('{s}') invalid address: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        const srv = addr.listen(rt.rt_io, .{ .reuse_address = true }) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpListener::bind('{s}') failed: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = .{ .server = srv, .open = true } };
    }

    pub fn port(self: *const SaintTcpListener) i64 {
        return @intCast(self.server.socket.address.getPort());
    }

    pub fn accept(self: *SaintTcpListener) SaintResult(SaintTcpStream, SaintString) {
        if (!self.open) return .{ .err = SaintString.fromLiteral("TcpListener is closed") };
        const stream = self.server.accept(rt.rt_io) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "TcpListener.accept() failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = .{ .stream = stream, .connected = true } };
    }

    pub fn close(self: *SaintTcpListener) void {
        if (self.open) {
            self.server.deinit(rt.rt_io);
            self.open = false;
        }
    }

    pub fn deinit(self: *SaintTcpListener) void {
        self.close();
    }
};

pub const SaintUdpSocket = struct {
    socket: std.Io.net.Socket,
    open: bool = true,

    pub fn bind(addr_str: SaintString) SaintResult(SaintUdpSocket, SaintString) {
        const addr = std.Io.net.IpAddress.parseLiteral(addr_str.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "UdpSocket::bind('{s}') invalid address: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        const sock = addr.bind(rt.rt_io, .{ .mode = .dgram }) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "UdpSocket::bind('{s}') failed: {s}", .{ addr_str.data, @errorName(err) }) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = .{ .socket = sock, .open = true } };
    }

    pub fn port(self: *const SaintUdpSocket) i64 {
        return @intCast(self.socket.address.getPort());
    }

    pub fn send_to(self: *SaintUdpSocket, addr_str: SaintString, data: SaintString) SaintResult(i64, SaintString) {
        if (!self.open) return .{ .err = SaintString.fromLiteral("UdpSocket is closed") };
        const addr = std.Io.net.IpAddress.parseLiteral(addr_str.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "UdpSocket.send_to invalid addr: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        self.socket.send(rt.rt_io, &addr, data.data) catch |err| {
            const msg = std.fmt.allocPrint(rt.allocator(), "UdpSocket.send_to failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(msg) };
        };
        return .{ .ok = @intCast(data.data.len) };
    }

    pub fn recv_from(self: *SaintUdpSocket) SaintResult(SaintString, SaintString) {
        if (!self.open) return .{ .err = SaintString.fromLiteral("UdpSocket is closed") };
        var buf: [4096]u8 = undefined;
        const msg = self.socket.receive(rt.rt_io, &buf) catch |err| {
            const em = std.fmt.allocPrint(rt.allocator(), "UdpSocket.recv_from failed: {s}", .{@errorName(err)}) catch @panic("OOM");
            return .{ .err = SaintString.fromOwned(em) };
        };
        const owned = rt.allocator().dupe(u8, msg.data) catch @panic("OOM");
        return .{ .ok = SaintString.fromOwned(owned) };
    }

    pub fn close(self: *SaintUdpSocket) void {
        if (self.open) {
            self.socket.close(rt.rt_io);
            self.open = false;
        }
    }

    pub fn deinit(self: *SaintUdpSocket) void {
        self.close();
    }
};

pub fn http_get(url: SaintString) SaintResult(SaintString, SaintString) {
    return httpRequest("GET", url, SaintString.fromLiteral(""));
}

pub fn http_post(url: SaintString, body: SaintString) SaintResult(SaintString, SaintString) {
    return httpRequest("POST", url, body);
}

fn httpRequest(method: []const u8, url: SaintString, body: SaintString) SaintResult(SaintString, SaintString) {
    const raw = url.data;
    const without_scheme = if (std.mem.startsWith(u8, raw, "http://"))
        raw["http://".len..]
    else
        return .{ .err = SaintString.fromLiteral("only http:// URLs are supported in bootstrap http client") };

    const slash_idx = std.mem.indexOfScalar(u8, without_scheme, '/') orelse without_scheme.len;
    const host_port = without_scheme[0..slash_idx];
    const path = if (slash_idx < without_scheme.len) without_scheme[slash_idx..] else "/";

    var addr_buf: [256]u8 = undefined;
    const connect_addr = if (std.mem.indexOfScalar(u8, host_port, ':') != null)
        host_port
    else
        std.fmt.bufPrint(&addr_buf, "{s}:80", .{host_port}) catch return .{ .err = SaintString.fromLiteral("host too long") };

    var stream = switch (SaintTcpStream.connect(SaintString.fromLiteral(connect_addr))) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    defer stream.close();

    const req = std.fmt.allocPrint(
        rt.allocator(),
        "{s} {s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ method, path, host_port, body.data.len, body.data },
    ) catch @panic("OOM");
    defer rt.allocator().free(req);

    switch (stream.write(SaintString.fromLiteral(req))) {
        .ok => {},
        .err => |e| return .{ .err = e },
    }
    return stream.read();
}
