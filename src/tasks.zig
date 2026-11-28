//! Complete process generations and read-only Desktop data for the Tasks view.
const std = @import("std");
const r4os = @import("r4os");
const wire = @import("desktop_check");
const a = r4os.abi;
const rows = r4os.inventory_reader;
const Allocator = std.mem.Allocator;
const paging = @import("window_list");
const Windows = struct { status: a.WindowServiceStatus, records: []const a.WindowServiceRecord };

pub const Tasks = struct {
    windows: ?Windows = null,
    window_rows: std.ArrayList(a.WindowServiceRecord) = .empty,
    window_staging: std.ArrayList(a.WindowServiceRecord) = .empty,
    render: ?wire.RenderStats = null,
    render_sampled: bool = false,
    status: a.ProgramStatus = .{},
    processes: std.ArrayList(a.ProgramInstanceSnapshot) = .empty,
    staging: std.ArrayList(a.ProgramInstanceSnapshot) = .empty,
    current: bool = false,

    pub fn deinit(self: *Tasks, allocator: Allocator) void {
        self.window_rows.deinit(allocator);
        self.window_staging.deinit(allocator);
        self.processes.deinit(allocator);
        self.staging.deinit(allocator);
    }

    pub fn refresh(self: *Tasks, app: *r4os.App2, allocator: Allocator) void {
        const sys = app.system();
        sys.programStatus(&self.status);
        self.current = if (self.collect(app, allocator)) true else |_| false;
        self.render = null;
        self.render_sampled = false;
        var service: a.ServiceInfo = .{};
        if (sys.serviceOpen(wire.service, &service) != 0) return;
        defer _ = sys.serviceClose(service.handle);
        const timeout = sys.ticksFromMilliseconds(350);
        self.readWindows(&sys, service, timeout, allocator) catch return;
    }

    fn readWindows(self: *Tasks, sys: *const r4os.r4sys.Context, service: a.ServiceInfo, timeout: u64, alloc: Allocator) !void {
        for (0..3) |_| {
            self.window_staging.clearRetainingCapacity();
            var query: paging.Query = .{};
            while (true) {
                var header: a.ServiceMessageHeader = .{};
                var page: paging.Page(a) = .{};
                const got = sys.serviceCall(service.handle, paging.operation, std.mem.asBytes(&query), &header, std.mem.asBytes(&page), timeout);
                if (query.cursor == 0 and (header.status == a.service_api_result_bad_op or got == a.service_api_result_bad_op)) {
                    var legacy: a.WindowServiceSnapshot = .{};
                    header = .{};
                    const n = sys.serviceCall(service.handle, a.window_service_op_snapshot, "", &header, std.mem.asBytes(&legacy), timeout);
                    if (n != @sizeOf(@TypeOf(legacy)) or header.status != 0 or legacy.magic != a.window_service_snapshot_magic or
                        legacy.version != a.window_service_snapshot_version or legacy.status.magic != a.window_service_status_magic or
                        legacy.status.version != a.window_service_status_version or legacy.status.window_count > legacy.records.len) return error.InvalidWindowList;
                    try self.window_staging.appendSlice(alloc, legacy.records[0..legacy.status.window_count]);
                    self.publishWindows(legacy.status);
                    return;
                }
                if (got != @sizeOf(@TypeOf(page)) or header.status != 0 or page.version != 1 or page.size != @sizeOf(@TypeOf(page))) return error.InvalidWindowList;
                if (page.result == paging.restart) break;
                if (page.result != paging.ok or page.service != service.instance_id or page.generation == 0 or page.revision == 0 or
                    page.count > query.limit or page.status.magic != a.window_service_status_magic or page.status.version != a.window_service_status_version or
                    (query.cursor != 0 and (page.revision != query.revision or page.generation != query.generation)) or
                    self.window_staging.items.len + page.count > page.status.window_count) return error.InvalidWindowList;
                try self.window_staging.appendSlice(alloc, page.records[0..page.count]);
                if (page.next == 0) {
                    if (self.window_staging.items.len != page.status.window_count) return error.InvalidWindowList;
                    self.publishWindows(page.status);
                    return;
                }
                if (page.next <= query.cursor or page.count == 0) return error.InvalidWindowList;
                query = .{ .cursor = page.next, .revision = page.revision, .generation = page.generation, .service = page.service };
            }
        }
        return error.WindowListChanged;
    }
    fn publishWindows(self: *Tasks, status: a.WindowServiceStatus) void {
        std.mem.swap(std.ArrayList(a.WindowServiceRecord), &self.window_rows, &self.window_staging);
        self.windows = .{ .status = status, .records = self.window_rows.items };
    }

    pub fn refreshRender(self: *Tasks, app: *r4os.App2) void {
        self.render_sampled = true;
        const sys = app.system();
        var service: a.ServiceInfo = .{};
        if (sys.serviceOpen(wire.service, &service) != 0) return;
        defer _ = sys.serviceClose(service.handle);
        var caller: a.ProgramProcessHandle = .{};
        if (sys.programOpenHandle(@intCast(app.raw.instance_id), &caller) != 0) return;
        const render_timeout = sys.ticksFromMilliseconds(1000);
        var request: [wire.request_size]u8 = undefined;
        wire.encodeRequest(&request, .{
            .op = .render_status,
            .caller = .{ .instance = caller.instance_id, .generation = caller.generation },
            .deadline_tick = sys.ticks() +| render_timeout,
        });
        var response: [wire.response_size]u8 = undefined;
        var header: a.ServiceMessageHeader = .{};
        if (sys.serviceCall(service.handle, wire.operation, &request, &header, &response, render_timeout) != response.len or header.status != 0) return;
        const value = wire.decodeResponse(&response) catch return;
        if (value.op == .render_status and value.result == 0) self.render = value.render;
    }

    fn collect(self: *Tasks, app: *r4os.App2, allocator: Allocator) !void {
        const provider = try app.inventoryProvider(.full);
        var clock = try app.clock();
        var budget = try r4os.rpc_budget.Budget.fromTimeout(clock.read, r4os.time_contract.timeoutFinite(.{ .nanoseconds = 250 * std.time.ns_per_ms }));
        try self.staging.ensureTotalCapacity(allocator, a.program_inventory_page_max);
        grow: while (true) {
            _ = try budget.remainingTicks();
            const memory = self.staging.allocatedSlice();
            var reader = try rows.Reader.initAbsolute(.full, .{
                .address = @intFromPtr(memory.ptr),
                .length = std.mem.sliceAsBytes(memory).len,
            }, @intCast(memory.len), a.program_inventory_page_max, provider, budget.deadline);
            while (true) {
                const progress = try reader.step(app.shouldClose(), rows.PlatformClock.sample, &clock);
                switch (@as(rows.Status, @enumFromInt(progress.status))) {
                    .complete => {
                        self.staging.items.len = (try reader.fullView()).len;
                        std.mem.swap(std.ArrayList(a.ProgramInstanceSnapshot), &self.processes, &self.staging);
                        self.staging.clearRetainingCapacity();
                        return;
                    },
                    .initial, .more => {},
                    .restart => _ = try reader.restart(),
                    .capacity => {
                        if (progress.total <= memory.len) return error.InconsistentCount;
                        try self.staging.ensureTotalCapacity(allocator, progress.total);
                        continue :grow;
                    },
                    else => return error.Unavailable,
                }
            }
        }
    }
};

pub fn role(value: u8) []const u8 {
    return switch (value) {
        @intFromEnum(a.ProgramInstanceRole.foreground) => "Vordergr.",
        @intFromEnum(a.ProgramInstanceRole.shell) => "Shell",
        @intFromEnum(a.ProgramInstanceRole.background) => "Hintergr.",
        else => "?",
    };
}

pub fn class(value: u8) []const u8 {
    return switch (value) {
        @intFromEnum(a.ProgramInstanceClass.console) => "Konsole",
        @intFromEnum(a.ProgramInstanceClass.gui) => "GUI",
        @intFromEnum(a.ProgramInstanceClass.service) => "Dienst",
        else => "?",
    };
}

pub fn state(value: u8) []const u8 {
    return switch (value) {
        @intFromEnum(a.ProgramInstanceState.running) => "läuft",
        @intFromEnum(a.ProgramInstanceState.close_requested) => "schließt",
        @intFromEnum(a.ProgramInstanceState.done) => "beendet",
        else => "?",
    };
}
