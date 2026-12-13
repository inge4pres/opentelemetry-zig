//! Prometheus Exporter for OpenTelemetry metrics.
//!
//! This exporter converts OpenTelemetry metrics to Prometheus text format
//! following the Prometheus exposition format specification.
//! See: https://prometheus.io/docs/instrumenting/exposition_formats/
//! See: https://opentelemetry.io/docs/specs/otel/metrics/sdk_exporters/prometheus/

const std = @import("std");
const Allocator = std.mem.Allocator;

const Measurements = @import("../../../api/metrics/measurement.zig").Measurements;
const MeasurementsData = @import("../../../api/metrics/measurement.zig").MeasurementsData;
const DataPoint = @import("../../../api/metrics/measurement.zig").DataPoint;
const HistogramDataPoint = @import("../../../api/metrics/measurement.zig").HistogramDataPoint;
const Attribute = @import("../../../attributes.zig").Attribute;
const AttributeValue = @import("../../../attributes.zig").AttributeValue;

/// Naming convention for metric names in Prometheus format.
pub const NamingConvention = enum {
    /// Replace discouraged characters with underscores and add type suffixes.
    /// This is the default recommended by the OpenTelemetry specification.
    UnderscoreEscapingWithSuffixes,

    /// Replace discouraged characters with underscores but don't add suffixes.
    UnderscoreEscapingWithoutSuffixes,

    /// Don't escape UTF-8 characters but add type suffixes.
    NoUTF8EscapingWithSuffixes,

    /// Don't translate metric names at all.
    NoTranslation,
};

/// Configuration for the Prometheus formatter.
pub const FormatterConfig = struct {
    /// Naming convention to use for metric names.
    naming_convention: NamingConvention = .UnderscoreEscapingWithSuffixes,

    /// Include OpenTelemetry scope information as labels.
    include_scope_labels: bool = true,

    /// Include resource attributes as labels on each metric.
    include_resource_attributes: bool = false,
};

/// Formatter that converts OpenTelemetry measurements to Prometheus text format.
pub const PrometheusFormatter = struct {
    allocator: Allocator,
    config: FormatterConfig,

    const Self = @This();

    pub fn init(allocator: Allocator, config: FormatterConfig) Self {
        return Self{
            .allocator = allocator,
            .config = config,
        };
    }

    /// Format measurements into Prometheus text format.
    /// The writer must be a *std.Io.Writer.
    pub fn format(self: Self, writer: *std.Io.Writer, measurements: []const Measurements) !void {
        for (measurements) |measurement| {
            try self.formatMeasurement(writer, measurement);
        }
    }

    fn formatMeasurement(self: Self, writer: *std.Io.Writer, measurement: Measurements) !void {
        // Translate the metric name according to naming convention
        const base_name = try self.translateName(measurement.instrumentOptions.name, measurement.instrumentOptions.unit, isCounter(measurement));
        defer self.allocator.free(base_name);

        // Get the Prometheus metric type
        const prom_type = getPrometheusType(measurement);

        // Write HELP line if description is provided
        if (measurement.instrumentOptions.description) |desc| {
            if (desc.len > 0) {
                try writer.print("# HELP {s} {s}\n", .{ base_name, desc });
            }
        }

        // Write TYPE line
        try writer.print("# TYPE {s} {s}\n", .{ base_name, prom_type });

        // Format the actual metric data based on type
        switch (measurement.data) {
            .int => |datapoints| try self.formatDataPoints(writer, base_name, measurement, datapoints),
            .double => |datapoints| try self.formatDataPoints(writer, base_name, measurement, datapoints),
            .histogram => |datapoints| try self.formatHistogram(writer, base_name, measurement, datapoints),
            .exponential_histogram => {
                // Exponential histograms are not yet supported
                // TODO: implement conversion to native histogram format
                return;
            },
        }
    }

    fn formatDataPoints(self: Self, writer: *std.Io.Writer, base_name: []const u8, measurement: Measurements, datapoints: anytype) !void {
        // Determine if we need to add suffix based on the aggregated data
        const metric_name = try self.getMetricNameWithSuffix(base_name, isCounter(measurement));
        defer if (metric_name.ptr != base_name.ptr) self.allocator.free(metric_name);

        for (datapoints) |dp| {
            try writer.print("{s}", .{metric_name});

            // Write labels
            try self.writeLabels(writer, measurement, dp.attributes);

            // Write value - use scientific notation for floats, decimal for integers
            const ValueType = @TypeOf(dp.value);
            if (ValueType == f32 or ValueType == f64) {
                try writer.print(" {e}", .{dp.value});
            } else {
                try writer.print(" {d}", .{dp.value});
            }

            // Write timestamp if available (in seconds, not milliseconds)
            if (dp.timestamps) |ts| {
                try writer.print(" {d}", .{ts.time_ns / 1_000_000_000}); // Convert to seconds
            }

            try writer.writeAll("\n");
        }
    }

    fn formatHistogram(self: Self, writer: *std.Io.Writer, base_name: []const u8, measurement: Measurements, datapoints: []const DataPoint(HistogramDataPoint)) !void {
        for (datapoints) |dp| {
            const hist = dp.value;

            // Write cumulative bucket counts as required by the Prometheus exposition format.
            var cumulative_count: u64 = 0;
            for (hist.bucket_counts, 0..) |count, i| {
                cumulative_count += count;

                const le_value = if (i < hist.explicit_bounds.len)
                    try self.allocator.print("{d}", .{hist.explicit_bounds[i]})
                else
                    try self.allocator.dupe(u8, "+Inf");
                defer self.allocator.free(le_value);

                try writer.print("{s}_bucket", .{base_name});
                try self.writeLabelsWithExtra(writer, measurement, dp.attributes, .{
                    .name = "le",
                    .value = le_value,
                });
                try writer.print(" {d}\n", .{cumulative_count});
            }

            // Write sum if available
            if (hist.sum) |sum| {
                try writer.print("{s}_sum", .{base_name});
                try self.writeLabels(writer, measurement, dp.attributes);
                try writer.print(" {d}\n", .{sum});
            }

            // Write count
            try writer.print("{s}_count", .{base_name});
            try self.writeLabels(writer, measurement, dp.attributes);
            try writer.print(" {d}\n", .{hist.count});
        }
    }

    fn writeLabels(self: Self, writer: *std.Io.Writer, measurement: Measurements, attributes: ?[]const Attribute) !void {
        try self.writeLabelsWithExtra(writer, measurement, attributes, null);
    }

    fn writeLabelsWithExtra(
        self: Self,
        writer: *std.Io.Writer,
        measurement: Measurements,
        attributes: ?[]const Attribute,
        extra: ?LabelPair,
    ) !void {
        var labels: std.ArrayList(LabelPair) = .empty;
        defer labels.deinit(self.allocator);

        // Track which values need to be freed (those from attributeValueToString)
        var allocated_values: std.ArrayList([]const u8) = .empty;
        defer {
            for (allocated_values.items) |value| {
                self.allocator.free(value);
            }
            allocated_values.deinit(self.allocator);
        }

        // Add scope labels if configured
        if (self.config.include_scope_labels) {
            try labels.append(self.allocator, .{
                .name = "otel_scope_name",
                .value = measurement.scope.name,
            });

            if (measurement.scope.version) |version| {
                try labels.append(self.allocator, .{
                    .name = "otel_scope_version",
                    .value = version,
                });
            }
        }

        // Add metric attributes
        if (attributes) |attrs| {
            try allocated_values.ensureUnusedCapacity(self.allocator, attrs.len);
            try labels.ensureUnusedCapacity(self.allocator, attrs.len);
            for (attrs) |attr| {
                const value = try self.attributeValueToString(attr.value);
                allocated_values.appendAssumeCapacity(value);
                labels.appendAssumeCapacity(.{
                    .name = attr.key,
                    .value = value,
                });
            }
        }

        if (extra) |label| {
            try labels.append(self.allocator, label);
        }

        try self.writeLabelsFromList(writer, labels.items);
    }

    const LabelPair = struct {
        name: []const u8,
        value: []const u8,
    };

    fn writeLabelsFromList(self: Self, writer: *std.Io.Writer, labels: []const LabelPair) !void {
        if (labels.len == 0) {
            return;
        }

        try writer.writeAll("{");

        for (labels, 0..) |label, i| {
            if (i > 0) try writer.writeAll(",");

            const escaped_value = try self.escapeLabelValue(label.value);
            defer self.allocator.free(escaped_value);

            try writer.print("{s}=\"{s}\"", .{ label.name, escaped_value });
        }

        try writer.writeAll("}");
    }

    /// Translate OTel metric name to Prometheus format.
    fn translateName(self: Self, name: []const u8, unit: ?[]const u8, is_counter: bool) ![]const u8 {
        switch (self.config.naming_convention) {
            .NoTranslation => return try self.allocator.dupe(u8, name),
            .NoUTF8EscapingWithSuffixes, .UnderscoreEscapingWithSuffixes, .UnderscoreEscapingWithoutSuffixes => {
                var result = std.array_list.Managed(u8).init(self.allocator);
                errdefer result.deinit();

                // Translate discouraged characters to underscores if needed
                const escape_unicode = self.config.naming_convention != .NoUTF8EscapingWithSuffixes;

                for (name) |c| {
                    if (isValidPrometheusChar(c, escape_unicode)) {
                        try result.append(c);
                    } else {
                        try result.append('_');
                    }
                }

                // Add unit suffix if present
                if (unit) |u| {
                    if (u.len > 0 and !std.mem.eql(u8, u, "1")) {
                        const unit_suffix = try self.translateUnit(u);
                        defer self.allocator.free(unit_suffix);

                        if (unit_suffix.len > 0) {
                            try result.append('_');
                            try result.appendSlice(unit_suffix);
                        }
                    }
                }

                // Add type suffix if naming convention includes suffixes
                const add_suffixes = self.config.naming_convention != .UnderscoreEscapingWithoutSuffixes;
                if (add_suffixes and is_counter) {
                    try result.appendSlice("_total");
                }

                // Collapse consecutive underscores
                const collapsed = try self.collapseUnderscores(result.items);
                result.deinit(); // Free the intermediate buffer
                return collapsed;
            },
        }
    }

    fn isValidPrometheusChar(c: u8, escape_unicode: bool) bool {
        return (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '_' or
            (!escape_unicode and c >= 128); // Allow UTF-8 if not escaping
    }

    fn translateUnit(self: Self, unit: []const u8) ![]const u8 {
        // Common unit translations per OTel spec
        if (std.mem.eql(u8, unit, "ms")) return try self.allocator.dupe(u8, "milliseconds");
        if (std.mem.eql(u8, unit, "s")) return try self.allocator.dupe(u8, "seconds");
        if (std.mem.eql(u8, unit, "m")) return try self.allocator.dupe(u8, "meters");
        if (std.mem.eql(u8, unit, "By")) return try self.allocator.dupe(u8, "bytes");
        if (std.mem.eql(u8, unit, "1")) return try self.allocator.dupe(u8, "ratio");

        // Convert "/" to "_per_"
        if (std.mem.find(u8, unit, "/")) |_| {
            var result = std.array_list.Managed(u8).init(self.allocator);
            errdefer result.deinit();

            var parts = std.mem.splitScalar(u8, unit, '/');
            var first = true;
            while (parts.next()) |part| {
                if (!first) {
                    try result.appendSlice("_per_");
                }
                try result.appendSlice(part);
                first = false;
            }

            return try result.toOwnedSlice();
        }

        return try self.allocator.dupe(u8, unit);
    }

    fn collapseUnderscores(self: Self, name: []const u8) ![]const u8 {
        var result = std.array_list.Managed(u8).init(self.allocator);
        errdefer result.deinit();

        var prev_underscore = false;
        for (name) |c| {
            if (c == '_') {
                if (!prev_underscore) {
                    try result.append(c);
                    prev_underscore = true;
                }
            } else {
                try result.append(c);
                prev_underscore = false;
            }
        }

        return try result.toOwnedSlice();
    }

    fn getMetricNameWithSuffix(self: Self, base_name: []const u8, is_counter: bool) ![]const u8 {
        const add_suffixes = switch (self.config.naming_convention) {
            .UnderscoreEscapingWithSuffixes, .NoUTF8EscapingWithSuffixes => true,
            .UnderscoreEscapingWithoutSuffixes, .NoTranslation => false,
        };

        if (!add_suffixes) {
            return try self.allocator.dupe(u8, base_name);
        }

        if (is_counter) {
            if (!std.mem.endsWith(u8, base_name, "_total")) {
                return try self.allocator.print("{s}_total", .{base_name});
            }
        }

        return try self.allocator.dupe(u8, base_name);
    }

    /// Views can change the aggregation of an instrument, so the type follows the aggregated data.
    /// See https://opentelemetry.io/docs/specs/otel/compatibility/prometheus_and_openmetrics/#sums
    fn isCounter(measurement: Measurements) bool {
        return switch (measurement.data) {
            .int, .double => !measurement.isLastValue() and measurement.instrumentKind.isMonotonic(),
            .histogram, .exponential_histogram => false,
        };
    }

    fn getPrometheusType(measurement: Measurements) []const u8 {
        return switch (measurement.data) {
            .int, .double => if (isCounter(measurement)) "counter" else "gauge",
            .histogram, .exponential_histogram => "histogram",
        };
    }

    fn escapeLabelValue(self: Self, value: []const u8) ![]const u8 {
        var result = std.array_list.Managed(u8).init(self.allocator);
        errdefer result.deinit();

        for (value) |c| {
            switch (c) {
                '\\' => try result.appendSlice("\\\\"),
                '"' => try result.appendSlice("\\\""),
                '\n' => try result.appendSlice("\\n"),
                else => try result.append(c),
            }
        }

        return try result.toOwnedSlice();
    }

    fn attributeValueToString(self: Self, value: AttributeValue) ![]const u8 {
        return switch (value) {
            .string => |s| try self.allocator.dupe(u8, s),
            .bool => |b| if (b) try self.allocator.dupe(u8, "true") else try self.allocator.dupe(u8, "false"),
            .int => |i| try self.allocator.print("{d}", .{i}),
            .double => |d| try self.allocator.print("{d}", .{d}),
            .baggage => try self.allocator.dupe(u8, "<baggage>"),
        };
    }
};

// ============================================================================
// Prometheus Exporter with HTTP Server
// ============================================================================

const MetricReader = @import("../reader.zig").MetricReader;
const MetricExporter = @import("../exporter.zig").MetricExporter;
const ExporterImpl = @import("../exporter.zig").ExporterImpl;
const MetricReadError = @import("../reader.zig").MetricReadError;
const InMemoryExporter = @import("in_memory.zig").InMemoryExporter;
const MeterProvider = @import("../../../api/metrics/meter.zig").MeterProvider;
const view = @import("../view.zig");

/// Configuration options for the Prometheus exporter HTTP server.
pub const ExporterConfig = struct {
    /// Host address to bind to. Default: "127.0.0.1"
    host: []const u8 = "127.0.0.1",
    /// Port to listen on. Default: 9464 (official Prometheus exporter port)
    port: u16 = 9464,
    /// Formatter configuration
    formatter_config: FormatterConfig = .{},
};

/// Prometheus exporter that exposes metrics via HTTP server.
/// Implements the pull-based model where Prometheus scrapes the /metrics endpoint.
/// This exporter implements the ExporterImpl interface and MUST be used with
/// Cumulative temporality as per OpenTelemetry specification.
pub const PrometheusExporter = struct {
    const Self = @This();

    allocator: Allocator,
    io: std.Io,
    config: ExporterConfig,
    formatter: PrometheusFormatter,
    server_thread: ?std.Thread = null,
    should_stop: std.atomic.Value(bool),
    mutex: std.Io.Mutex,
    // Cached measurements from the last exportBatch call for HTTP serving
    last_measurements: []Measurements = &[_]Measurements{},
    // All measurement arrays collected across collections
    // (needed because temporal aggregator maintains pointers to all of them)
    all_measurements: std.array_list.Managed([]Measurements),
    // Implement the ExporterImpl interface
    exporter: ExporterImpl,

    pub fn init(allocator: Allocator, io: std.Io, config: ExporterConfig) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        self.* = Self{
            .allocator = allocator,
            .io = io,
            .config = config,
            .formatter = PrometheusFormatter.init(allocator, config.formatter_config),
            .should_stop = std.atomic.Value(bool).init(false),
            .mutex = .init,
            .all_measurements = std.array_list.Managed([]Measurements).init(allocator),
            .exporter = ExporterImpl{
                .exportFn = exportBatch,
            },
        };

        return self;
    }

    /// ExporterImpl interface implementation.
    /// This is called by the MetricReader during collection.
    /// The exporter takes ownership of the measurements array and caches them for HTTP serving.
    /// Note: We do NOT deinit the measurements contents because the temporal aggregator
    /// maintains pointers to the attributes in its HashMap across collection cycles.
    /// All measurement arrays are collected and freed during deinit() after the temporal
    /// aggregator has been shut down.
    fn exportBatch(iface: *ExporterImpl, measurements: []Measurements) MetricReadError!void {
        const self: *Self = @fieldParentPtr("exporter", iface);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Store this measurements array for cleanup during shutdown
        self.all_measurements.append(measurements) catch {
            return MetricReadError.ExportFailed;
        };

        // Cache the new measurements for HTTP serving
        self.last_measurements = measurements;
    }

    pub fn deinit(self: *Self) void {
        self.stop();

        // Clean up all collected measurement arrays
        // This is safe to do now because the temporal aggregator has been shut down
        // (shutdown happens before deinit in the proper lifecycle)
        for (self.all_measurements.items) |measurements| {
            for (measurements) |*m| {
                m.deinit(self.allocator);
            }
            self.allocator.free(measurements);
        }
        self.all_measurements.deinit();

        self.allocator.destroy(self);
    }

    /// Start the HTTP server in a background thread.
    pub fn start(self: *Self) !void {
        if (self.server_thread != null) return error.AlreadyStarted;

        self.server_thread = try std.Thread.spawn(.{}, serverLoop, .{self});
    }

    /// Stop the HTTP server and wait for the thread to finish.
    pub fn stop(self: *Self) void {
        if (self.server_thread) |thread| {
            self.should_stop.store(true, .release);

            // Make a dummy connection to wake up the accept() call
            const address = std.Io.net.IpAddress.parse(self.config.host, self.config.port) catch {
                thread.join();
                self.server_thread = null;
                self.should_stop.store(false, .release);
                return;
            };
            const wake_stream = address.connect(self.io, .{ .mode = .stream }) catch {
                // Connection failed, but thread might have already exited
                thread.join();
                self.server_thread = null;
                self.should_stop.store(false, .release);
                return;
            };

            thread.join();
            wake_stream.close(self.io);
            self.server_thread = null;
            // Reset flag so server can be restarted
            self.should_stop.store(false, .release);
        }
    }

    fn serverLoop(self: *Self) void {
        self.serverLoopImpl() catch |err| {
            std.log.err("Prometheus exporter server error: {}", .{err});
        };
    }

    fn serverLoopImpl(self: *Self) !void {
        const address = try std.Io.net.IpAddress.parse(self.config.host, self.config.port);
        var listener = try address.listen(self.io, .{
            .reuse_address = true,
        });
        defer listener.deinit(self.io);

        std.log.info("Prometheus exporter listening on {s}:{d}", .{ self.config.host, self.config.port });

        while (!self.should_stop.load(.acquire)) {
            // Accept connection (will block until we get one or server stops)
            var stream = listener.accept(self.io) catch |err| {
                // If we get an error and should_stop is true, exit gracefully
                if (self.should_stop.load(.acquire)) {
                    return;
                }
                return err;
            };

            // Check if we should stop before handling the connection
            if (self.should_stop.load(.acquire)) {
                stream.close(self.io);
                return;
            }

            // Handle the connection
            self.handleConnection(stream) catch |err| {
                std.log.err("Error handling connection: {}", .{err});
            };
            stream.close(self.io);
        }
    }

    fn handleConnection(self: *Self, stream: std.Io.net.Stream) !void {
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        const request_line = (try reader.interface.takeDelimiter('\n')) orelse return;
        const request = if (request_line.len > 0 and request_line[request_line.len - 1] == '\r')
            request_line[0 .. request_line.len - 1]
        else
            request_line;

        // Simple HTTP request parsing - just check if it's GET /metrics
        if (std.mem.startsWith(u8, request, "GET /metrics")) {
            try self.handleMetricsRequest(stream);
        } else if (std.mem.startsWith(u8, request, "GET /")) {
            try self.handleNotFound(stream);
        } else {
            try self.handleBadRequest(stream);
        }
    }

    fn handleMetricsRequest(self: *Self, stream: std.Io.net.Stream) !void {
        // Serve cached metrics from the last exportBatch call (thread-safe)
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Format metrics to Prometheus text format
        var output = std.ArrayListUnmanaged(u8).empty;
        var writer_alloc = std.Io.Writer.Allocating.fromArrayList(self.allocator, &output);
        defer writer_alloc.deinit();

        try self.formatter.format(&writer_alloc.writer, self.last_measurements);
        try writer_alloc.writer.flush();

        // Send HTTP response
        const headers =
            "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/plain; version=0.0.4; charset=utf-8\r\n" ++
            "Connection: close\r\n" ++
            "\r\n";

        var write_buffer: [4096]u8 = undefined;
        var stream_writer = stream.writer(self.io, &write_buffer);
        try stream_writer.interface.writeAll(headers);
        try stream_writer.interface.writeAll(writer_alloc.writer.buffer[0..writer_alloc.writer.end]);
        try stream_writer.interface.flush();
    }

    fn handleNotFound(self: *Self, stream: std.Io.net.Stream) !void {
        const response =
            "HTTP/1.1 404 Not Found\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "404 Not Found\n" ++
            "Only /metrics endpoint is available\n";
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }

    fn handleBadRequest(self: *Self, stream: std.Io.net.Stream) !void {
        const response =
            "HTTP/1.1 400 Bad Request\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "400 Bad Request\n";
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }
};

test "PrometheusFormatter: format counter with suffix" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{
        .naming_convention = .UnderscoreEscapingWithSuffixes,
    });

    const DataPointType = DataPoint(i64);
    var datapoints = try allocator.alloc(DataPointType, 1);
    defer allocator.free(datapoints);

    datapoints[0] = .{ .value = 42, .timestamps = .{ .time_ns = 1000000000 } };

    var measurements = [_]Measurements{.{
        .scope = .{ .name = "test_scope" },
        .instrumentKind = .Counter,
        .instrumentOptions = .{
            .name = "http_requests",
            .description = "Total HTTP requests",
        },
        .data = .{ .int = datapoints },
    }};

    var output = std.ArrayListUnmanaged(u8).empty;
    var writer_alloc = std.Io.Writer.Allocating.fromArrayList(allocator, &output);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, &measurements);
    try writer_alloc.writer.flush();

    const expected =
        \\# HELP http_requests_total Total HTTP requests
        \\# TYPE http_requests_total counter
        \\http_requests_total{otel_scope_name="test_scope"} 42 1
        \\
    ;

    try std.testing.expectEqualStrings(expected, writer_alloc.writer.buffer[0..writer_alloc.writer.end]);
}

test "PrometheusFormatter: format gauge without suffix" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{
        .naming_convention = .UnderscoreEscapingWithSuffixes,
        .include_scope_labels = false,
    });

    const DataPointType = DataPoint(f64);
    var datapoints = try allocator.alloc(DataPointType, 1);
    defer allocator.free(datapoints);

    datapoints[0] = .{ .value = 3.14 };

    var measurements = [_]Measurements{.{
        .scope = .{ .name = "test_scope" },
        .instrumentKind = .Gauge,
        .instrumentOptions = .{
            .name = "temperature",
            .unit = "celsius",
        },
        .data = .{ .double = datapoints },
    }};

    var output = std.ArrayListUnmanaged(u8).empty;
    var writer_alloc = std.Io.Writer.Allocating.fromArrayList(allocator, &output);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, &measurements);
    try writer_alloc.writer.flush();

    const expected =
        \\# TYPE temperature_celsius gauge
        \\temperature_celsius 3.14e0
        \\
    ;

    try std.testing.expectEqualStrings(expected, writer_alloc.writer.buffer[0..writer_alloc.writer.end]);
}

test "PrometheusFormatter: format with labels and escaping" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{
        .include_scope_labels = false,
    });

    const DataPointType = DataPoint(i64);
    var datapoints = try allocator.alloc(DataPointType, 1);
    defer allocator.free(datapoints);

    var attributes = try allocator.alloc(Attribute, 2);
    defer allocator.free(attributes);

    const method_value = try allocator.dupe(u8, "GET");
    defer allocator.free(method_value);
    const path_value = try allocator.dupe(u8, "/api/\"test\"\n");
    defer allocator.free(path_value);

    attributes[0] = .{ .key = "method", .value = .{ .string = method_value } };
    attributes[1] = .{ .key = "path", .value = .{ .string = path_value } };

    datapoints[0] = .{ .value = 100, .attributes = attributes };

    var measurements = [_]Measurements{.{
        .scope = .{ .name = "test" },
        .instrumentKind = .Counter,
        .instrumentOptions = .{ .name = "requests" },
        .data = .{ .int = datapoints },
    }};

    var output = std.ArrayListUnmanaged(u8).empty;
    var writer_alloc = std.Io.Writer.Allocating.fromArrayList(allocator, &output);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, &measurements);
    try writer_alloc.writer.flush();

    // Verify label escaping
    try std.testing.expect(std.mem.find(u8, writer_alloc.writer.buffer[0..writer_alloc.writer.end], "path=\"/api/\\\"test\\\"\\n\"") != null);
}

test "PrometheusFormatter: metric name with unit conversion" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{});

    // Test milliseconds conversion
    const name1 = try formatter.translateName("duration", "ms", false);
    defer allocator.free(name1);
    try std.testing.expectEqualStrings("duration_milliseconds", name1);

    // Test ratio (unit "1")
    const name2 = try formatter.translateName("ratio", "1", false);
    defer allocator.free(name2);
    try std.testing.expectEqualStrings("ratio", name2);

    // Test per-unit conversion
    const name3 = try formatter.translateName("speed", "m/s", false);
    defer allocator.free(name3);
    try std.testing.expectEqualStrings("speed_m_per_s", name3);
}

test "PrometheusFormatter: underscore collapsing" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{});

    const name = try formatter.collapseUnderscores("test___multiple____underscores");
    defer allocator.free(name);

    try std.testing.expectEqualStrings("test_multiple_underscores", name);
}

test "PrometheusFormatter: histogram formatting" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{
        .include_scope_labels = false,
    });

    var bounds = try allocator.alloc(f64, 3);
    defer allocator.free(bounds);
    bounds[0] = 0.1;
    bounds[1] = 0.5;
    bounds[2] = 1.0;

    var bucket_counts = try allocator.alloc(u64, 4);
    defer allocator.free(bucket_counts);
    // Per-bucket counts (10 <= 0.1, 15 in (0.1, 0.5], 15 in (0.5, 1.0], 10 > 1.0).
    bucket_counts[0] = 10;
    bucket_counts[1] = 15;
    bucket_counts[2] = 15;
    bucket_counts[3] = 10;

    var datapoints = try allocator.alloc(DataPoint(HistogramDataPoint), 1);
    defer allocator.free(datapoints);

    datapoints[0] = .{
        .value = .{
            .explicit_bounds = bounds,
            .bucket_counts = bucket_counts,
            .sum = 15.5,
            .count = 50,
        },
    };

    var measurements = [_]Measurements{.{
        .scope = .{ .name = "test" },
        .instrumentKind = .Histogram,
        .instrumentOptions = .{ .name = "request_duration" },
        .data = .{ .histogram = datapoints },
    }};

    var output = std.ArrayListUnmanaged(u8).empty;
    var writer_alloc = std.Io.Writer.Allocating.fromArrayList(allocator, &output);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, &measurements);
    try writer_alloc.writer.flush();

    const formatted_output = writer_alloc.writer.buffer[0..writer_alloc.writer.end];

    // Verify histogram output contains cumulative buckets, sum, and count
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_bucket{le=\"0.1\"} 10") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_bucket{le=\"0.5\"} 25") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_bucket{le=\"1\"} 40") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_bucket{le=\"+Inf\"} 50") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_sum 15.5") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "request_duration_count 50") != null);
}

test "PrometheusFormatter: histogram includes scope labels on buckets and accumulates SDK counts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const mp = try MeterProvider.init(allocator, io, null);
    defer mp.deinit();

    try mp.addView(.{
        .instrument_selector = .{ .name = "request_duration" },
        .aggregation = .{ .ExplicitBucketHistogram = .{ .buckets = &.{ 0.5, 1.0 } } },
        .temporality = .Cumulative,
    });

    const me = try MetricExporter.InMemory(allocator, io, null, null);
    defer me.in_memory.deinit();

    const reader = try MetricReader.init(allocator, io, me.exporter);
    defer reader.deinit();
    try mp.addReader(reader);

    const meter = try mp.getMeter(.{
        .name = "my.service",
        .version = "1.2.3",
    });
    const hist = try meter.createHistogram(f64, .{
        .name = "request_duration",
        .unit = "s",
    });

    const endpoint: []const u8 = "/api/users";
    try hist.record(0.2, .{ "endpoint", endpoint });
    try hist.record(0.4, .{ "endpoint", endpoint });
    try hist.record(2.0, .{ "endpoint", endpoint });

    try reader.collect();

    const collected = try me.in_memory.fetch(allocator);
    defer {
        for (collected) |*m| m.deinit(allocator);
        allocator.free(collected);
    }

    const formatter = PrometheusFormatter.init(allocator, .{});
    var writer_alloc = std.Io.Writer.Allocating.init(allocator);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, collected);
    try writer_alloc.writer.flush();

    const expected =
        \\# TYPE request_duration_seconds histogram
        \\request_duration_seconds_bucket{otel_scope_name="my.service",otel_scope_version="1.2.3",endpoint="/api/users",le="0.5"} 2
        \\request_duration_seconds_bucket{otel_scope_name="my.service",otel_scope_version="1.2.3",endpoint="/api/users",le="1"} 2
        \\request_duration_seconds_bucket{otel_scope_name="my.service",otel_scope_version="1.2.3",endpoint="/api/users",le="+Inf"} 3
        \\request_duration_seconds_sum{otel_scope_name="my.service",otel_scope_version="1.2.3",endpoint="/api/users"} 2.6
        \\request_duration_seconds_count{otel_scope_name="my.service",otel_scope_version="1.2.3",endpoint="/api/users"} 3
        \\
    ;
    try std.testing.expectEqualStrings(expected, writer_alloc.written());
}

fn formatHistogramForAllocTest(allocator: std.mem.Allocator) !void {
    var bounds = [_]f64{ 0.5, 1.0 };
    var counts = [_]u64{ 2, 0, 1 };
    var attrs = [_]Attribute{.{ .key = "endpoint", .value = .{ .string = "/api" } }};
    var datapoints = [_]DataPoint(HistogramDataPoint){.{
        .attributes = &attrs,
        .value = .{
            .explicit_bounds = &bounds,
            .bucket_counts = &counts,
            .sum = 2.6,
            .count = 3,
        },
    }};
    var measurements = [_]Measurements{.{
        .scope = .{ .name = "my.service", .version = "1.2.3" },
        .instrumentKind = .Histogram,
        .instrumentOptions = .{ .name = "request_duration" },
        .data = .{ .histogram = &datapoints },
    }};

    const formatter = PrometheusFormatter.init(allocator, .{});
    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try formatter.format(&writer, &measurements);
}

test "PrometheusFormatter: histogram formatting does not leak on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, formatHistogramForAllocTest, .{});
}

test "PrometheusFormatter: type follows the aggregated data" {
    const allocator = std.testing.allocator;

    var formatter = PrometheusFormatter.init(allocator, .{
        .include_scope_labels = false,
    });

    // A view can aggregate a counter into a histogram, and a histogram into a sum.
    var bucket_counts = [_]u64{ 1, 0 };
    var histogram_points = [_]DataPoint(HistogramDataPoint){.{ .value = .{
        .count = 1,
        .sum = 0.5,
        .bucket_counts = &bucket_counts,
        .explicit_bounds = &.{1.0},
    } }};
    var sum_points = [_]DataPoint(i64){.{ .value = 42 }};

    var measurements = [_]Measurements{
        .{
            .scope = .{ .name = "test" },
            .instrumentKind = .Counter,
            .instrumentOptions = .{ .name = "counter_as_histogram" },
            .data = .{ .histogram = &histogram_points },
            .aggregation = .ExplicitBucketHistogram,
        },
        .{
            .scope = .{ .name = "test" },
            .instrumentKind = .Histogram,
            .instrumentOptions = .{ .name = "histogram_as_sum" },
            .data = .{ .int = &sum_points },
            .aggregation = .Sum,
        },
    };

    var output = std.ArrayListUnmanaged(u8).empty;
    var writer_alloc = std.Io.Writer.Allocating.fromArrayList(allocator, &output);
    defer writer_alloc.deinit();

    try formatter.format(&writer_alloc.writer, &measurements);
    try writer_alloc.writer.flush();

    const formatted_output = writer_alloc.writer.buffer[0..writer_alloc.writer.end];

    try std.testing.expect(std.mem.find(u8, formatted_output, "# TYPE counter_as_histogram histogram\n") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "counter_as_histogram_count 1\n") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "# TYPE histogram_as_sum_total counter\n") != null);
    try std.testing.expect(std.mem.find(u8, formatted_output, "histogram_as_sum_total 42\n") != null);
}

// HTTP Server Lifecycle Tests

test "PrometheusExporter: server start and stop" {
    // TODO: Switch to port 0 + discovery to eliminate flakes under parallel tests.
    // This requires exposing the bound port from the Server socket.
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29465, // Use unique port for test
    });
    defer exporter.deinit();

    // Server should not be running initially
    try std.testing.expectEqual(@as(?std.Thread, null), exporter.server_thread);

    // Start the server
    try exporter.start();
    try std.testing.expect(exporter.server_thread != null);

    // Wait a bit for server to be ready
    std.Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    // Stop the server (should not block)
    exporter.stop();
    try std.testing.expectEqual(@as(?std.Thread, null), exporter.server_thread);
}

test "PrometheusExporter: double start returns error" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29466, // Use unique port for test
    });
    defer exporter.deinit();

    // Start the server
    try exporter.start();
    defer exporter.stop();

    // Trying to start again should return error
    try std.testing.expectError(error.AlreadyStarted, exporter.start());
}

test "PrometheusExporter: repeated start/stop cycles" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29467, // Use unique port for test
    });
    defer exporter.deinit();

    // Perform multiple start/stop cycles
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        try exporter.start();
        std.Io.sleep(io, .fromNanoseconds(50 * std.time.ns_per_ms), .awake) catch {};
        exporter.stop();
        std.Io.sleep(io, .fromNanoseconds(50 * std.time.ns_per_ms), .awake) catch {};
    }

    // Verify server is stopped
    try std.testing.expectEqual(@as(?std.Thread, null), exporter.server_thread);
}

test "PrometheusExporter: concurrent HTTP requests" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29468, // Use unique port for test
    });
    defer exporter.deinit();

    try exporter.start();
    defer exporter.stop();

    // Wait for server to be ready
    std.Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    // Make multiple concurrent requests
    const RequestThread = struct {
        fn makeRequest(port: u16, io_inst: std.Io) void {
            const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
            const stream = address.connect(io_inst, .{ .mode = .stream }) catch return;
            defer stream.close(io_inst);

            const request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
            var write_buffer: [1024]u8 = undefined;
            var writer = stream.writer(io_inst, &write_buffer);
            writer.interface.writeAll(request) catch return;
            writer.interface.flush() catch return;

            var read_buffer: [1024]u8 = undefined;
            var response_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io_inst, &read_buffer);
            _ = reader.interface.readSliceShort(&response_buffer) catch return;
        }
    };

    var threads: [3]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, RequestThread.makeRequest, .{ 29468, io });
    }

    // Wait for all threads to complete
    for (threads) |thread| {
        thread.join();
    }

    // Server should still be running after concurrent requests
    try std.testing.expect(exporter.server_thread != null);
}

test "PrometheusExporter: shutdown does not block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29469, // Use unique port for test
    });
    defer exporter.deinit();

    try exporter.start();
    std.Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    // Measure shutdown time (should be fast, not blocked)
    const start_time = std.Io.Clock.real.now(io).toMilliseconds();
    exporter.stop();
    const end_time = std.Io.Clock.real.now(io).toMilliseconds();

    const shutdown_time = end_time - start_time;
    // Shutdown should complete within 1 second (generous timeout)
    try std.testing.expect(shutdown_time < 1000);
}

test "PrometheusExporter: server handles invalid path with 404" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const exporter = try PrometheusExporter.init(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29470, // Use unique port for test
    });
    defer exporter.deinit();

    try exporter.start();
    defer exporter.stop();

    std.Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    // Make request to invalid path
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 29470);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const request = "GET /invalid HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    var read_buffer: [1024]u8 = undefined;
    var response_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const n = try reader.interface.readSliceShort(&response_buffer);
    const response = response_buffer[0..n];

    // Should return 404
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 404"));
}

test "PrometheusExporter e2e" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const mp = try MeterProvider.init(allocator, io, null);
    defer mp.deinit();

    // Create Prometheus exporter using factory function
    const result = try MetricExporter.Prometheus(allocator, io, .{
        .host = "127.0.0.1",
        .port = 29471, // Unique port for this test
        .formatter_config = .{
            .naming_convention = .UnderscoreEscapingWithSuffixes,
            .include_scope_labels = true,
        },
    });
    defer result.prometheus.deinit();

    // The reader owns the exporter: shutting the reader down also shuts the exporter down.
    const reader = try MetricReader.init(allocator, io, result.exporter);
    defer reader.deinit();
    try mp.addReader(reader);

    const meter = try mp.getMeter(.{
        .name = "test.memory.leak",
        .version = "1.0.0",
    });

    // Create instruments matching the integration test
    const request_counter = try meter.createCounter(u64, .{
        .name = "http_requests",
        .description = "Total HTTP requests",
    });
    const temperature_gauge = try meter.createGauge(f64, .{
        .name = "temperature",
        .description = "Temperature in Celsius",
        .unit = "C",
    });
    const response_time = try meter.createHistogram(f64, .{
        .name = "response_time",
        .description = "Response time",
        .unit = "s",
    });

    try request_counter.add(10, .{ "path", @as([]const u8, "/api/users"), "method", @as([]const u8, "GET") });
    try request_counter.add(5, .{ "path", @as([]const u8, "/api/posts"), "method", @as([]const u8, "POST") });
    try temperature_gauge.record(23.5, .{ "location", @as([]const u8, "office") });
    try response_time.record(0.015, .{ "endpoint", @as([]const u8, "/api/users") });
    try response_time.record(0.025, .{ "endpoint", @as([]const u8, "/api/users") });
    try response_time.record(0.012, .{ "endpoint", @as([]const u8, "/api/posts") });

    try result.prometheus.start();
    defer result.prometheus.stop();

    // Wait for server to be ready
    std.Io.sleep(io, .fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};

    try reader.collect();

    // Verify we have cached measurements
    result.prometheus.mutex.lockUncancelable(io);
    const cached_count = result.prometheus.last_measurements.len;
    result.prometheus.mutex.unlock(io);
    try std.testing.expect(cached_count > 0);

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 29471);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    // Read response to ensure it works
    var read_buffer: [1024]u8 = undefined;
    var response_reader = stream.reader(io, &read_buffer);
    var buf: [4096]u8 = undefined;
    var total_read: usize = 0;
    while (true) {
        const n = try response_reader.interface.readSliceShort(&buf);
        if (n == 0) break;
        total_read += n;
    }

    // Cleanup happens via defer in reverse order:
    // 1. result.prometheus.stop()
    // 2. reader.shutdown()
    // 3. result.prometheus.deinit()
    // 4. mp.shutdown()
}
