//! SDK Configuration Module
//!
//! This module provides environment-variable based configuration for the OpenTelemetry SDK.
//! Configuration is accessed via a thread-safe singleton pattern.
//!
//! Environment variables follow the OpenTelemetry specification:
//! https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/

const std = @import("std");

const semconv = @import("opentelemetry-semconv");
const PercentDecodedCommaSeparatedAssignmentIterator = @import("key_value_sequence_iterator.zig").PercentDecodedCommaSeparatedAssignmentIterator;
const validResourceAttributes = @import("resource.zig").validResourceAttributes;

const EnvMap = std.process.Environ.Map;

const Sampler = @import("trace/sampler.zig").Sampler;
const spec = @import("../api/metrics/spec.zig");

/// Log level for SDK internal logging
pub const LogLevel = enum {
    trace,
    debug,
    info,
    warn,
    @"error",
    fatal,

    fn fromString(s: []const u8) ?LogLevel {
        if (std.ascii.eqlIgnoreCase(s, "trace")) return .trace;
        if (std.ascii.eqlIgnoreCase(s, "debug")) return .debug;
        if (std.ascii.eqlIgnoreCase(s, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(s, "warn")) return .warn;
        if (std.ascii.eqlIgnoreCase(s, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(s, "error")) return .@"error";
        if (std.ascii.eqlIgnoreCase(s, "fatal")) return .fatal;
        return null;
    }
};

/// Trace context propagator types
pub const TracePropagator = enum {
    tracecontext,
    baggage,
    b3,
    b3multi,
    jaeger,
    xray,
    ottrace,
    none,

    fn fromString(s: []const u8) ?TracePropagator {
        if (std.ascii.eqlIgnoreCase(s, "tracecontext")) return .tracecontext;
        if (std.ascii.eqlIgnoreCase(s, "baggage")) return .baggage;
        if (std.ascii.eqlIgnoreCase(s, "b3")) return .b3;
        if (std.ascii.eqlIgnoreCase(s, "b3multi")) return .b3multi;
        if (std.ascii.eqlIgnoreCase(s, "jaeger")) return .jaeger;
        if (std.ascii.eqlIgnoreCase(s, "xray")) return .xray;
        if (std.ascii.eqlIgnoreCase(s, "ottrace")) return .ottrace;
        if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
        return null;
    }
};

/// Trace-specific configuration
pub const TraceConfig = struct {
    /// Sampling strategy, built from OTEL_TRACES_SAMPLER
    sampler: Sampler,
    /// Raw OTEL_TRACES_SAMPLER_ARG value, already applied to `sampler`
    sampler_arg: ?[]const u8,
    /// Exporter type
    exporter: ExporterType,

    // Batch Span Processor settings
    bsp_schedule_delay_ms: u64,
    bsp_export_timeout_ms: u64,
    bsp_max_queue_size: u32,
    bsp_max_export_batch_size: u32,

    // Span Limits
    attribute_value_length_limit: ?u32,
    attribute_count_limit: u32,
    event_count_limit: u32,
    link_count_limit: u32,
    event_attribute_count_limit: u32,
    link_attribute_count_limit: u32,

    pub const ExporterType = enum {
        otlp,
        jaeger,
        zipkin,
        console,
        none,

        fn fromString(s: []const u8) ?ExporterType {
            if (std.ascii.eqlIgnoreCase(s, "otlp")) return .otlp;
            if (std.ascii.eqlIgnoreCase(s, "jaeger")) return .jaeger;
            if (std.ascii.eqlIgnoreCase(s, "zipkin")) return .zipkin;
            if (std.ascii.eqlIgnoreCase(s, "console")) return .console;
            if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
            return null;
        }
    };

    pub fn fromEnv(env_map: *const EnvMap, allocator: std.mem.Allocator) !TraceConfig {
        const sampler_arg = if (env_map.get("OTEL_TRACES_SAMPLER_ARG")) |s|
            try allocator.dupe(u8, s)
        else
            null;
        errdefer if (sampler_arg) |arg| allocator.free(arg);

        return TraceConfig{
            .sampler = if (env_map.get("OTEL_TRACES_SAMPLER")) |name|
                Sampler.fromString(name, sampler_arg) orelse blk: {
                    std.log.warn("OTEL_TRACES_SAMPLER={s} is not a known sampler, using the default", .{name});
                    break :blk Sampler.default();
                }
            else
                Sampler.default(),
            .sampler_arg = sampler_arg,
            .exporter = if (env_map.get("OTEL_TRACES_EXPORTER")) |s|
                ExporterType.fromString(s) orelse .otlp
            else
                .otlp,
            .bsp_schedule_delay_ms = parseInt(u64, env_map, "OTEL_BSP_SCHEDULE_DELAY") orelse 5000,
            .bsp_export_timeout_ms = parseInt(u64, env_map, "OTEL_BSP_EXPORT_TIMEOUT") orelse 30000,
            .bsp_max_queue_size = parseInt(u32, env_map, "OTEL_BSP_MAX_QUEUE_SIZE") orelse 2048,
            .bsp_max_export_batch_size = parseInt(u32, env_map, "OTEL_BSP_MAX_EXPORT_BATCH_SIZE") orelse 512,
            .attribute_value_length_limit = parseInt(u32, env_map, "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT"),
            .attribute_count_limit = parseInt(u32, env_map, "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT") orelse 128,
            .event_count_limit = parseInt(u32, env_map, "OTEL_SPAN_EVENT_COUNT_LIMIT") orelse 128,
            .link_count_limit = parseInt(u32, env_map, "OTEL_SPAN_LINK_COUNT_LIMIT") orelse 128,
            .event_attribute_count_limit = parseInt(u32, env_map, "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT") orelse 128,
            .link_attribute_count_limit = parseInt(u32, env_map, "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT") orelse 128,
        };
    }

    pub fn deinit(self: *TraceConfig, allocator: std.mem.Allocator) void {
        if (self.sampler_arg) |arg| allocator.free(arg);
    }
};

/// Metrics-specific configuration
pub const MetricsConfig = struct {
    /// Exporter type
    exporter: ExporterType,

    // Periodic Exporting Reader settings
    export_interval_ms: u64,
    export_timeout_ms: u64,

    // Exemplar settings
    exemplar_filter: ExemplarFilter,

    // Cardinality limit
    cardinality_limit: u32,

    pub const ExporterType = enum {
        otlp,
        prometheus,
        console,
        none,

        fn fromString(s: []const u8) ?ExporterType {
            if (std.ascii.eqlIgnoreCase(s, "otlp")) return .otlp;
            if (std.ascii.eqlIgnoreCase(s, "prometheus")) return .prometheus;
            if (std.ascii.eqlIgnoreCase(s, "console")) return .console;
            if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
            return null;
        }
    };

    pub const ExemplarFilter = enum {
        trace_based,
        always_on,
        always_off,

        fn fromString(s: []const u8) ?ExemplarFilter {
            if (std.ascii.eqlIgnoreCase(s, "trace_based")) return .trace_based;
            if (std.ascii.eqlIgnoreCase(s, "always_on")) return .always_on;
            if (std.ascii.eqlIgnoreCase(s, "always_off")) return .always_off;
            return null;
        }
    };

    pub fn fromEnv(env_map: *const EnvMap, allocator: std.mem.Allocator) !MetricsConfig {
        _ = allocator; // No allocations needed for metrics config
        return MetricsConfig{
            .exporter = if (env_map.get("OTEL_METRICS_EXPORTER")) |s|
                ExporterType.fromString(s) orelse .otlp
            else
                .otlp,
            .export_interval_ms = parseInt(u64, env_map, "OTEL_METRIC_EXPORT_INTERVAL") orelse 60000,
            .export_timeout_ms = parseInt(u64, env_map, "OTEL_METRIC_EXPORT_TIMEOUT") orelse 30000,
            .exemplar_filter = if (env_map.get("OTEL_METRICS_EXEMPLAR_FILTER")) |s|
                ExemplarFilter.fromString(s) orelse .trace_based
            else
                .trace_based,
            .cardinality_limit = parseInt(u32, env_map, "OTEL_METRICS_CARDINALITY_LIMIT") orelse @intCast(spec.default_cardinality_limit),
        };
    }

    pub fn deinit(self: *MetricsConfig, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Logs-specific configuration
pub const LogsConfig = struct {
    /// Exporter type
    exporter: ExporterType,

    // Batch LogRecord Processor settings
    blrp_schedule_delay_ms: u64,
    blrp_export_timeout_ms: u64,
    blrp_max_queue_size: u32,
    blrp_max_export_batch_size: u32,

    // LogRecord Limits
    attribute_value_length_limit: ?u32,
    attribute_count_limit: u32,

    pub const ExporterType = enum {
        otlp,
        console,
        none,

        fn fromString(s: []const u8) ?ExporterType {
            if (std.ascii.eqlIgnoreCase(s, "otlp")) return .otlp;
            if (std.ascii.eqlIgnoreCase(s, "console")) return .console;
            if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
            return null;
        }
    };

    pub fn fromEnv(env_map: *const EnvMap, allocator: std.mem.Allocator) !LogsConfig {
        _ = allocator; // No allocations needed for logs config
        return LogsConfig{
            .exporter = if (env_map.get("OTEL_LOGS_EXPORTER")) |s|
                ExporterType.fromString(s) orelse .otlp
            else
                .otlp,
            .blrp_schedule_delay_ms = parseInt(u64, env_map, "OTEL_BLRP_SCHEDULE_DELAY") orelse 1000,
            .blrp_export_timeout_ms = parseInt(u64, env_map, "OTEL_BLRP_EXPORT_TIMEOUT") orelse 30000,
            .blrp_max_queue_size = parseInt(u32, env_map, "OTEL_BLRP_MAX_QUEUE_SIZE") orelse 2048,
            .blrp_max_export_batch_size = parseInt(u32, env_map, "OTEL_BLRP_MAX_EXPORT_BATCH_SIZE") orelse 512,
            .attribute_value_length_limit = parseInt(u32, env_map, "OTEL_LOGRECORD_ATTRIBUTE_VALUE_LENGTH_LIMIT"),
            .attribute_count_limit = parseInt(u32, env_map, "OTEL_LOGRECORD_ATTRIBUTE_COUNT_LIMIT") orelse 128,
        };
    }

    pub fn deinit(self: *LogsConfig, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

/// Selects which resource detectors contribute attributes to the resource.
///
/// Every detector is enabled by default: the attributes they provide are marked "Required" or
/// "Recommended" by the semantic conventions, and both requirement levels mean the attribute is
/// expected unless the user opts out.
/// See https://opentelemetry.io/docs/specs/semconv/general/attribute-requirement-level/#requirement-levels
pub const ResourceDetectors = std.EnumSet(ResourceDetector);

/// A resource detector, under the name OTEL_EXPERIMENTAL_RESOURCE_DETECTORS selects it with. A
/// detected attribute is tagged with every detector that provides it, and is added when any of
/// them is enabled.
pub const ResourceDetector = enum {
    /// telemetry.sdk.name, telemetry.sdk.language and telemetry.sdk.version.
    sdk,
    /// host.arch.
    host,
    /// os.type.
    os,
    /// process.runtime.name and process.runtime.version.
    process,
    /// Every attribute known at compile time, which is all of them for now.
    @"comptime",
    /// Every attribute the semantic conventions mark "Required" for its resource.
    required,
    /// Every attribute the semantic conventions mark "Recommended" for its resource.
    recommended,
};

/// Global SDK Configuration
pub const Configuration = @This();

allocator: std.mem.Allocator,

// Global settings
sdk_disabled: bool,
resource_detectors: ResourceDetectors,
service_name: ?[]const u8,
resource_attributes: ?[]const u8,
log_level: LogLevel,
trace_propagators: []const TracePropagator,

// Signal-specific configurations
trace_config: TraceConfig,
metrics_config: MetricsConfig,
logs_config: LogsConfig,

/// Singleton instance.
/// Meant to be immutable after initialization. Stored atomically since this is
/// a single-pointer write-once-then-read pattern; a mutex is unnecessary.
var Instance: std.atomic.Value(?*Configuration) = .init(null);

/// Get the configuration singleton if available.
pub fn get() ?*const Configuration {
    return Instance.load(.acquire);
}

/// Set the global configuration singleton.
pub fn set(cfg: *Configuration) void {
    Instance.store(cfg, .release);
}

/// Initialize configuration from the supplied environment map.
/// Caller owns the returned Configuration instance and must call deinit() when done.
pub fn init(allocator: std.mem.Allocator, io: std.Io, env_map: *const EnvMap) !*Configuration {
    return initWithDefaultServiceName(allocator, io, env_map, null);
}

/// Like `init`, with a service name the application provides in code.
/// `default_service_name` replaces `unknown_service:<executable>` when neither
/// OTEL_SERVICE_NAME nor a service.name entry in OTEL_RESOURCE_ATTRIBUTES sets one.
/// Caller owns the returned Configuration instance and must call deinit() when done.
pub fn initWithDefaultServiceName(allocator: std.mem.Allocator, io: std.Io, env_map: *const EnvMap, default_service_name: ?[]const u8) !*Configuration {
    const cfg = try allocator.create(Configuration);

    cfg.* = Configuration{
        .allocator = allocator,
        .sdk_disabled = parseBool(env_map, "OTEL_SDK_DISABLED") orelse false,
        .resource_detectors = parseResourceDetectors(env_map),
        .service_name = try resolveServiceName(allocator, io, env_map, default_service_name),
        .resource_attributes = if (env_map.get("OTEL_RESOURCE_ATTRIBUTES")) |s|
            try allocator.dupe(u8, s)
        else
            null,
        .log_level = if (env_map.get("OTEL_LOG_LEVEL")) |s|
            LogLevel.fromString(s) orelse .info
        else
            .info,
        .trace_propagators = try parsePropagators(env_map, allocator),
        .trace_config = try TraceConfig.fromEnv(env_map, allocator),
        .metrics_config = try MetricsConfig.fromEnv(env_map, allocator),
        .logs_config = try LogsConfig.fromEnv(env_map, allocator),
    };
    return cfg;
}

/// Deinitialize and destroy the Configuration (for heap-allocated instances).
///
/// This method atomically claims the singleton instance; only the first caller
/// actually frees memory. Subsequent calls are no-ops. However, callers must
/// ensure that no other thread is actively using the Configuration returned by
/// `get()` before calling `deinit()`, because this function does not wait for
/// readers to finish.
///
/// Call this on a Configuration obtained from init().
/// To release the global singleton, use deinitGlobal() instead.
pub fn deinit(self: *Configuration) void {
    // Atomically claim deinitialization rights.
    // - If we were the active singleton (prev == self), proceed to free.
    // - If the singleton was never set (prev == null), we still own our
    //   memory and must free it ourselves.
    // - If another Configuration is active (prev != self and prev != null),
    //   do nothing to avoid use-after-free.
    const prev = Instance.swap(null, .acq_rel);
    if (prev != self and prev != null) return;

    if (self.service_name) |name| self.allocator.free(name);
    if (self.resource_attributes) |attrs| self.allocator.free(attrs);
    self.allocator.free(self.trace_propagators);
    self.trace_config.deinit(self.allocator);
    self.metrics_config.deinit(self.allocator);
    self.logs_config.deinit(self.allocator);

    self.allocator.destroy(self);
}

/// Release the global configuration singleton, if one is installed.
/// Safe to call when no singleton is set, and safe to call twice.
/// Callers must not call deinit() on the same Configuration afterwards.
pub fn deinitGlobal() void {
    if (Instance.load(.acquire)) |cfg| cfg.deinit();
}

// ============================================================================
// Parsing Utilities
// ============================================================================

/// Resolve service.name following the specification precedence:
/// OTEL_SERVICE_NAME, then a service.name entry in OTEL_RESOURCE_ATTRIBUTES,
/// then fallback as described by semantic conventions when service.name is not configured.
/// See https://github.com/open-telemetry/semantic-conventions/blob/main/model/service/registry.yaml.
///
/// Caller owns the returned memory.
fn resolveServiceName(allocator: std.mem.Allocator, io: std.Io, env_map: *const EnvMap, default_name: ?[]const u8) ![]const u8 {
    if (env_map.get("OTEL_SERVICE_NAME")) |name| return allocator.dupe(u8, name);
    if (env_map.get("OTEL_RESOURCE_ATTRIBUTES")) |attrs| {
        if (try serviceNameFromResourceAttributes(allocator, attrs)) |name| return name;
    }
    if (default_name) |name| return allocator.dupe(u8, name);
    return defaultServiceName(allocator, io);
}

/// Extract the service.name value from OTEL_RESOURCE_ATTRIBUTES, if present.
/// A malformed value is discarded as a whole, service.name included.
fn serviceNameFromResourceAttributes(allocator: std.mem.Allocator, attrs: []const u8) !?[]const u8 {
    if (!validResourceAttributes(attrs)) return null;

    // Decoding never grows a string, so `attrs.len` bytes is always enough room
    // for the decoded name and value of any one entry.
    const scratch = try allocator.alloc(u8, attrs.len);
    defer allocator.free(scratch);

    var iter: PercentDecodedCommaSeparatedAssignmentIterator = .init(attrs, scratch);
    while (iter.next() catch unreachable) |entry| {
        if (!std.mem.eql(u8, entry.name, semconv.attribute.service_name.name)) continue;
        // Validated above.
        return try allocator.dupe(u8, entry.value.?);
    }
    return null;
}

fn defaultServiceName(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_name: ?[]const u8 = if (std.process.executablePath(io, &buf)) |len|
        std.fs.path.basename(buf[0..len])
    else |_|
        null;
    if (exe_name) |name| {
        return allocator.print("unknown_service:{s}", .{name});
    } else return allocator.dupe(u8, "unknown_service");
}

/// Parse a boolean environment variable
/// Accepts: "true", "1" for true; "false", "0" for false (case-insensitive)
fn parseBool(env_map: *const EnvMap, key: []const u8) ?bool {
    const value = env_map.get(key) orelse return null;
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0")) {
        return false;
    }
    return null;
}

/// Parse an integer environment variable
fn parseInt(comptime T: type, env_map: *const EnvMap, key: []const u8) ?T {
    const value = env_map.get(key) orelse return null;
    return std.fmt.parseInt(T, value, 10) catch null;
}

/// Parse OTEL_EXPERIMENTAL_RESOURCE_DETECTORS (comma-separated detector names).
/// Detectors are opt-out: when the variable is unset every detector runs, when it is set only the
/// listed ones do.
/// Recognized names: "sdk", "host", "os", "process", "comptime", "required", "recommended", "*"
/// for every detector and "none" for no detector at all. Unknown names are ignored with a warning.
/// An empty value is interpreted as if the variable was unset, as mandated by the specification:
/// https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/#parsing-empty-value
fn parseResourceDetectors(env_map: *const EnvMap) ResourceDetectors {
    const value = env_map.get("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS") orelse return .full;
    const list = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (list.len == 0) return .full;

    var detectors: ResourceDetectors = .empty;
    var iter = std.mem.splitScalar(u8, list, ',');
    names: while (iter.next()) |item| {
        const name = std.mem.trim(u8, item, &std.ascii.whitespace);
        if (name.len == 0) continue;
        if (std.mem.eql(u8, name, "*")) return .full;
        // "none" enables no detector.
        if (std.ascii.eqlIgnoreCase(name, "none")) continue;
        for (std.enums.values(ResourceDetector)) |detector| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(detector))) {
                detectors.insert(detector);
                continue :names;
            }
        }
        // Anything else is a typo or an unsupported detector.
        std.log.warn("Unknown resource detector: {s}", .{name});
    }
    return detectors;
}

/// Parse comma-separated list of propagators
/// Default: "tracecontext,baggage"
fn parsePropagators(env_map: *const EnvMap, allocator: std.mem.Allocator) ![]const TracePropagator {
    const default_propagators = &[_]TracePropagator{ .tracecontext, .baggage };

    const value = env_map.get("OTEL_PROPAGATORS") orelse {
        return allocator.dupe(TracePropagator, default_propagators);
    };

    var list: std.ArrayList(TracePropagator) = .empty;
    errdefer list.deinit(allocator);

    var iter = std.mem.splitScalar(u8, value, ',');
    while (iter.next()) |item| {
        const trimmed = std.mem.trim(u8, item, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;

        if (TracePropagator.fromString(trimmed)) |prop| {
            try list.append(allocator, prop);
        } else {
            // Unknown propagator - log warning and skip
            std.log.warn("Unknown propagator: {s}", .{trimmed});
        }
    }

    // If parsing resulted in empty list, use defaults
    if (list.items.len == 0) {
        list.deinit(allocator);
        return allocator.dupe(TracePropagator, default_propagators);
    }

    return list.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

test "parseBool - valid values" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("TRUE_VAR", "true");
    try env_map.put("FALSE_VAR", "false");
    try env_map.put("ONE_VAR", "1");
    try env_map.put("ZERO_VAR", "0");
    try env_map.put("MIXED_CASE", "TrUe");
    try env_map.put("INVALID_VAR", "maybe");

    try std.testing.expectEqual(@as(?bool, true), parseBool(&env_map, "TRUE_VAR"));
    try std.testing.expectEqual(@as(?bool, false), parseBool(&env_map, "FALSE_VAR"));
    try std.testing.expectEqual(@as(?bool, true), parseBool(&env_map, "ONE_VAR"));
    try std.testing.expectEqual(@as(?bool, false), parseBool(&env_map, "ZERO_VAR"));
    try std.testing.expectEqual(@as(?bool, true), parseBool(&env_map, "MIXED_CASE"));
    try std.testing.expectEqual(@as(?bool, null), parseBool(&env_map, "INVALID_VAR"));
    try std.testing.expectEqual(@as(?bool, null), parseBool(&env_map, "NONEXISTENT"));
}

test "parseInt - valid values" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("U32_VAR", "12345");
    try env_map.put("U64_VAR", "9876543210");
    try env_map.put("ZERO_VAR", "0");
    try env_map.put("INVALID_VAR", "not_a_number");

    try std.testing.expectEqual(@as(?u32, 12345), parseInt(u32, &env_map, "U32_VAR"));
    try std.testing.expectEqual(@as(?u64, 9876543210), parseInt(u64, &env_map, "U64_VAR"));
    try std.testing.expectEqual(@as(?u32, 0), parseInt(u32, &env_map, "ZERO_VAR"));
    try std.testing.expectEqual(@as(?u32, null), parseInt(u32, &env_map, "INVALID_VAR"));
    try std.testing.expectEqual(@as(?u32, null), parseInt(u32, &env_map, "NONEXISTENT"));
}

test "LogLevel.fromString" {
    try std.testing.expectEqual(@as(?LogLevel, .trace), LogLevel.fromString("trace"));
    try std.testing.expectEqual(@as(?LogLevel, .debug), LogLevel.fromString("DEBUG"));
    try std.testing.expectEqual(@as(?LogLevel, .info), LogLevel.fromString("Info"));
    try std.testing.expectEqual(@as(?LogLevel, .warn), LogLevel.fromString("warn"));
    try std.testing.expectEqual(@as(?LogLevel, .warn), LogLevel.fromString("warning"));
    try std.testing.expectEqual(@as(?LogLevel, .@"error"), LogLevel.fromString("error"));
    try std.testing.expectEqual(@as(?LogLevel, .fatal), LogLevel.fromString("FATAL"));
    try std.testing.expectEqual(@as(?LogLevel, null), LogLevel.fromString("invalid"));
}

test "TracePropagator.fromString" {
    try std.testing.expectEqual(@as(?TracePropagator, .tracecontext), TracePropagator.fromString("tracecontext"));
    try std.testing.expectEqual(@as(?TracePropagator, .baggage), TracePropagator.fromString("BAGGAGE"));
    try std.testing.expectEqual(@as(?TracePropagator, .b3), TracePropagator.fromString("b3"));
    try std.testing.expectEqual(@as(?TracePropagator, .b3multi), TracePropagator.fromString("b3multi"));
    try std.testing.expectEqual(@as(?TracePropagator, .jaeger), TracePropagator.fromString("jaeger"));
    try std.testing.expectEqual(@as(?TracePropagator, null), TracePropagator.fromString("invalid"));
}

test "parsePropagators - default" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    const propagators = try parsePropagators(&env_map, allocator);
    defer allocator.free(propagators);

    try std.testing.expectEqual(@as(usize, 2), propagators.len);
    try std.testing.expectEqual(TracePropagator.tracecontext, propagators[0]);
    try std.testing.expectEqual(TracePropagator.baggage, propagators[1]);
}

test "parsePropagators - custom" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_PROPAGATORS", "b3,jaeger,baggage");

    const propagators = try parsePropagators(&env_map, allocator);
    defer allocator.free(propagators);

    try std.testing.expectEqual(@as(usize, 3), propagators.len);
    try std.testing.expectEqual(TracePropagator.b3, propagators[0]);
    try std.testing.expectEqual(TracePropagator.jaeger, propagators[1]);
    try std.testing.expectEqual(TracePropagator.baggage, propagators[2]);
}

test "parsePropagators - with whitespace" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_PROPAGATORS", " tracecontext , baggage , b3 ");

    const propagators = try parsePropagators(&env_map, allocator);
    defer allocator.free(propagators);

    try std.testing.expectEqual(@as(usize, 3), propagators.len);
    try std.testing.expectEqual(TracePropagator.tracecontext, propagators[0]);
    try std.testing.expectEqual(TracePropagator.baggage, propagators[1]);
    try std.testing.expectEqual(TracePropagator.b3, propagators[2]);
}

test "parseResourceDetectors - unset enables every detector" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try std.testing.expectEqual(ResourceDetectors.full, parseResourceDetectors(&env_map));
}

test "parseResourceDetectors - only the listed detectors are enabled" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", " OS , process ");

    try std.testing.expectEqual(
        ResourceDetectors.init(.{ .os = true, .process = true }),
        parseResourceDetectors(&env_map),
    );
}

test "parseResourceDetectors - wildcard enables every detector" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "*");

    try std.testing.expectEqual(ResourceDetectors.full, parseResourceDetectors(&env_map));
}

test "parseResourceDetectors - none disables every detector" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "none");

    try std.testing.expectEqual(ResourceDetectors.empty, parseResourceDetectors(&env_map));
}

test "parseResourceDetectors - an empty value is the same as unset" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "");
    try std.testing.expectEqual(ResourceDetectors.full, parseResourceDetectors(&env_map));

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "  ");
    try std.testing.expectEqual(ResourceDetectors.full, parseResourceDetectors(&env_map));
}

test "parseResourceDetectors - unknown detectors are ignored" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "container,sdk");

    try std.testing.expectEqual(
        ResourceDetectors.initOne(.sdk),
        parseResourceDetectors(&env_map),
    );
}

test "parseResourceDetectors - comptime is a detector name" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_EXPERIMENTAL_RESOURCE_DETECTORS", "Comptime");

    try std.testing.expectEqual(ResourceDetectors.initOne(.@"comptime"), parseResourceDetectors(&env_map));
}

test "TraceConfig.fromEnv - defaults" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    var config = try TraceConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(Sampler.default(), config.sampler);
    try std.testing.expectEqual(@as(?[]const u8, null), config.sampler_arg);
    try std.testing.expectEqual(TraceConfig.ExporterType.otlp, config.exporter);
    try std.testing.expectEqual(@as(u64, 5000), config.bsp_schedule_delay_ms);
    try std.testing.expectEqual(@as(u64, 30000), config.bsp_export_timeout_ms);
    try std.testing.expectEqual(@as(u32, 2048), config.bsp_max_queue_size);
    try std.testing.expectEqual(@as(u32, 512), config.bsp_max_export_batch_size);
    try std.testing.expectEqual(@as(u32, 128), config.attribute_count_limit);
}

test "TraceConfig.fromEnv - custom values" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_TRACES_SAMPLER", "always_on");
    try env_map.put("OTEL_TRACES_SAMPLER_ARG", "0.5");
    try env_map.put("OTEL_TRACES_EXPORTER", "jaeger");
    try env_map.put("OTEL_BSP_SCHEDULE_DELAY", "1000");
    try env_map.put("OTEL_BSP_MAX_QUEUE_SIZE", "4096");

    var config = try TraceConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(Sampler.always_on, config.sampler);
    try std.testing.expectEqualStrings("0.5", config.sampler_arg.?);
    try std.testing.expectEqual(TraceConfig.ExporterType.jaeger, config.exporter);
    try std.testing.expectEqual(@as(u64, 1000), config.bsp_schedule_delay_ms);
    try std.testing.expectEqual(@as(u32, 4096), config.bsp_max_queue_size);
}

test "MetricsConfig.fromEnv - defaults" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    var config = try MetricsConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(MetricsConfig.ExporterType.otlp, config.exporter);
    try std.testing.expectEqual(@as(u64, 60000), config.export_interval_ms);
    try std.testing.expectEqual(@as(u64, 30000), config.export_timeout_ms);
    try std.testing.expectEqual(MetricsConfig.ExemplarFilter.trace_based, config.exemplar_filter);
}

test "MetricsConfig.fromEnv - custom values" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_METRICS_EXPORTER", "prometheus");
    try env_map.put("OTEL_METRIC_EXPORT_INTERVAL", "30000");
    try env_map.put("OTEL_METRICS_EXEMPLAR_FILTER", "always_on");

    var config = try MetricsConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(MetricsConfig.ExporterType.prometheus, config.exporter);
    try std.testing.expectEqual(@as(u64, 30000), config.export_interval_ms);
    try std.testing.expectEqual(MetricsConfig.ExemplarFilter.always_on, config.exemplar_filter);
}

test "LogsConfig.fromEnv - defaults" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    var config = try LogsConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(LogsConfig.ExporterType.otlp, config.exporter);
    try std.testing.expectEqual(@as(u64, 1000), config.blrp_schedule_delay_ms);
    try std.testing.expectEqual(@as(u64, 30000), config.blrp_export_timeout_ms);
    try std.testing.expectEqual(@as(u32, 2048), config.blrp_max_queue_size);
}

test "LogsConfig.fromEnv - custom values" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_LOGS_EXPORTER", "console");
    try env_map.put("OTEL_BLRP_SCHEDULE_DELAY", "2000");
    try env_map.put("OTEL_BLRP_MAX_QUEUE_SIZE", "1024");

    var config = try LogsConfig.fromEnv(&env_map, allocator);
    defer config.deinit(allocator);

    try std.testing.expectEqual(LogsConfig.ExporterType.console, config.exporter);
    try std.testing.expectEqual(@as(u64, 2000), config.blrp_schedule_delay_ms);
    try std.testing.expectEqual(@as(u32, 1024), config.blrp_max_queue_size);
}

test "Configuration.init - defaults" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    var config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    try std.testing.expectEqual(false, config.sdk_disabled);
    try std.testing.expect(std.mem.startsWith(u8, config.service_name.?, "unknown_service"));
    try std.testing.expectEqual(LogLevel.info, config.log_level);
    try std.testing.expectEqual(@as(usize, 2), config.trace_propagators.len);
}

test "Configuration.init - custom values" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    try env_map.put("OTEL_SDK_DISABLED", "false");
    try env_map.put("OTEL_SERVICE_NAME", "test-service");
    try env_map.put("OTEL_LOG_LEVEL", "debug");
    try env_map.put("OTEL_TRACES_SAMPLER", "always_on");

    var config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    try std.testing.expectEqual(false, config.sdk_disabled);
    try std.testing.expectEqualStrings("test-service", config.service_name.?);
    try std.testing.expectEqual(LogLevel.debug, config.log_level);
    try std.testing.expectEqual(Sampler.always_on, config.trace_config.sampler);
}

test Configuration {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    var config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    Configuration.set(config);

    // First access creates instance
    const config1 = Configuration.get();

    // Second access returns same instance
    const config2 = Configuration.get();

    try std.testing.expectEqual(config1, config2);
}

test "deinitGlobal releases the singleton and is idempotent" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    const config = try Configuration.init(allocator, std.testing.io, &env_map);
    Configuration.set(config);

    // Verify the singleton was released.
    deinitGlobal();
    try std.testing.expectEqual(@as(?*const Configuration, null), Configuration.get());

    // Verify a second call is a no-op.
    deinitGlobal();
    try std.testing.expectEqual(@as(?*const Configuration, null), Configuration.get());
}

test "Configuration OTEL_SERVICE_NAME default is unknown_service:<executable>" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    const config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    const name = config.service_name.?;
    try std.testing.expect(std.mem.startsWith(u8, name, "unknown_service"));
    if (name.len > "unknown_service".len) {
        try std.testing.expectEqual(@as(u8, ':'), name["unknown_service".len]);
        // The concatenated part is a bare executable name, never a path.
        try std.testing.expect(std.mem.findScalar(u8, name, std.fs.path.sep) == null);
    }
}

test "Configuration service.name falls back to OTEL_RESOURCE_ATTRIBUTES before unknown_service" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", "host.name=server-1,service.name=checkout");

    const config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    try std.testing.expectEqualStrings("checkout", config.service_name.?);
}

test "Configuration service.name ignores a malformed OTEL_RESOURCE_ATTRIBUTES" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", "service.name=checkout,invalid_token");

    const config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    try std.testing.expect(std.mem.startsWith(u8, config.service_name.?, "unknown_service"));
}

test "Configuration default_service_name replaces unknown_service" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    const config = try Configuration.initWithDefaultServiceName(allocator, std.testing.io, &env_map, "my-service");
    defer config.deinit();

    try std.testing.expectEqualStrings("my-service", config.service_name.?);
}

test "Configuration default_service_name loses to the environment" {
    const allocator = std.testing.allocator;
    var named = EnvMap.init(allocator);
    defer named.deinit();
    try named.put("OTEL_SERVICE_NAME", "from-env");
    const from_service_name = try Configuration.initWithDefaultServiceName(allocator, std.testing.io, &named, "my-service");
    defer from_service_name.deinit();
    try std.testing.expectEqualStrings("from-env", from_service_name.service_name.?);

    var attributes = EnvMap.init(allocator);
    defer attributes.deinit();
    try attributes.put("OTEL_RESOURCE_ATTRIBUTES", "service.name=checkout");
    const from_attributes = try Configuration.initWithDefaultServiceName(allocator, std.testing.io, &attributes, "my-service");
    defer from_attributes.deinit();
    try std.testing.expectEqualStrings("checkout", from_attributes.service_name.?);
}

test "Configuration default_service_name applies when OTEL_RESOURCE_ATTRIBUTES is malformed" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", "service.name=checkout,invalid_token");

    const config = try Configuration.initWithDefaultServiceName(allocator, std.testing.io, &env_map, "my-service");
    defer config.deinit();

    try std.testing.expectEqualStrings("my-service", config.service_name.?);
}

test "Configuration OTEL_SERVICE_NAME wins over OTEL_RESOURCE_ATTRIBUTES" {
    const allocator = std.testing.allocator;
    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_SERVICE_NAME", "checkout");
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", "service.name=ignored");

    const config = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config.deinit();

    try std.testing.expectEqualStrings("checkout", config.service_name.?);
}

const TracerProvider = @import("trace/provider.zig").TracerProvider;
const RandomIDGenerator = @import("trace/id_generator.zig").RandomIDGenerator;

const MeterProvider = @import("../api/metrics/meter.zig").MeterProvider;

const LoggerProvider = @import("../api/logs/logger_provider.zig").LoggerProvider;
const Context = @import("../api/context/context.zig").Context;

test "Configuration TracerProvider with SDK disabled" {
    const allocator = std.testing.allocator;
    var testMap = EnvMap.init(allocator);
    defer testMap.deinit();
    try testMap.put("OTEL_SDK_DISABLED", "true");

    // Create configuration with SDK disabled
    var config_from_env = try Configuration.init(allocator, std.testing.io, &testMap);
    defer config_from_env.deinit();
    Configuration.set(config_from_env);

    // Create TracerProvider
    const seed = 0;
    var default_prng = std.Random.DefaultPrng.init(seed);
    const random_generator = RandomIDGenerator.init(default_prng.random());
    const id_gen = IDGenerator{ .Random = random_generator };

    const io = std.testing.io;
    var provider = try TracerProvider.init(allocator, io, id_gen, null);
    defer provider.deinit();

    // Verify SDK is disabled
    try std.testing.expect(provider.sdk_disabled);

    // Verify resource is empty
    try std.testing.expectEqual(null, provider.resource);

    // Verify no processors are called (sdk_disabled check should prevent it)
    const tracer = try provider.getTracer(.{ .name = "test", .version = "1.0.0" });
    var span = try tracer.startSpan(allocator, "test-span", .{});
    defer span.deinit();

    // Spans should be created but not processed
    try std.testing.expectEqualStrings("test-span", span.name);
}

test "ConfigurationMeterProvider with SDK disabled" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    // Create configuration with SDK disabled
    var config_from_env = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config_from_env.deinit();

    config_from_env.sdk_disabled = true;
    Configuration.set(config_from_env);

    // Create MeterProvider
    var provider = try MeterProvider.init(allocator, std.testing.io, null);
    defer provider.deinit();

    // Verify SDK is disabled
    try std.testing.expect(provider.sdk_disabled);

    // Verify resource is empty
    try std.testing.expectEqual(null, provider.resource);

    // Meters should still be created but won't record metrics
    const meter = try provider.getMeter(.{ .name = "test", .version = "1.0.0" });
    try std.testing.expectEqualStrings("test", meter.scope.name);
}

test "Configuration LoggerProvider with SDK disabled" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    // Create configuration with SDK disabled
    var config_from_env = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config_from_env.deinit();

    config_from_env.sdk_disabled = true;
    Configuration.set(config_from_env);

    // Create LoggerProvider
    var provider = try LoggerProvider.init(allocator, std.testing.io, null);
    defer provider.deinit();

    // Verify SDK is disabled
    try std.testing.expect(provider.sdk_disabled);

    // Verify resource is empty (null)
    try std.testing.expect(provider.resource == null);

    // Get logger
    const logger = try provider.getLogger(.{ .name = "test", .version = "1.0.0" });

    // Verify enabled() returns false when SDK disabled
    const ctx = Context.init();
    try std.testing.expect(!logger.enabled(.{ .context = ctx }));

    // Emit should do nothing (no crash, no processing)
    logger.emit(.info, "test message", .{});
}

const IDGenerator = @import("trace/id_generator.zig").IDGenerator;

test "Configuration SDK disabled with OTEL_SDK_DISABLED=false" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    // Create configuration with SDK explicitly enabled
    var config_from_env = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config_from_env.deinit();

    config_from_env.sdk_disabled = false;
    Configuration.set(config_from_env);

    // Create providers
    const seed = 0;
    var default_prng = std.Random.DefaultPrng.init(seed);
    const random_generator = RandomIDGenerator.init(default_prng.random());
    const id_gen = IDGenerator{ .Random = random_generator };

    const io = std.testing.io;
    var tracer_provider = try TracerProvider.init(allocator, io, id_gen, null);
    defer tracer_provider.deinit();

    var meter_provider = try MeterProvider.init(allocator, io, null);
    defer meter_provider.deinit();

    var logger_provider = try LoggerProvider.init(allocator, io, null);
    defer logger_provider.deinit();

    // Verify SDK is NOT disabled
    try std.testing.expect(!tracer_provider.sdk_disabled);
    try std.testing.expect(!meter_provider.sdk_disabled);
    try std.testing.expect(!logger_provider.sdk_disabled);
}

test "Configuration SDK disabled by default is false" {
    const allocator = std.testing.allocator;

    var env_map = EnvMap.init(allocator);
    defer env_map.deinit();

    // Don't set OTEL_SDK_DISABLED - should default to false
    var config_from_env = try Configuration.init(allocator, std.testing.io, &env_map);
    defer config_from_env.deinit();

    // Verify SDK is enabled by default
    try std.testing.expect(!config_from_env.sdk_disabled);
}
