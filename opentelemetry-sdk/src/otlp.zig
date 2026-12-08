//! Encapsulate the transport protocol for the OpenTelemetry Protocol (OTLP).
//! This module provides facilities to export signals via the OpenTelemetry Protocol (OTLP).
//! OTLP is a protocol used for transmitting telemetry data across networks, encoding them with protobuf or JSON.
//! See https://opentelemetry.io/docs/specs/otlp/
//!
//! OTLP transport supports two transports: HTTP and gRPC. The active gRPC
//! backend is selected at build time via `-Dgrpc-provider=<none|libgrpc|...>`;
//! when no real backend is wired in, gRPC exports fail with
//! `error.UnimplementedTransportProtocol`.

const std = @import("std");
const timeout = @import("timeout");
const build_info = @import("build_info");
const http = std.http;
const Uri = std.Uri;
const flate = std.compress.flate;

const EnvMap = std.process.Environ.Map;

const log = std.log.scoped(.otlp);

const proto = @import("opentelemetry-proto");
const protobuf = @import("protobuf");
const grpc_transport = @import("grpc_transport");
const CommaSeparatedAssignmentIterator = @import("sdk/key_value_sequence_iterator.zig").CommaSeparatedAssignmentIterator;

const pbmetrics = proto.metrics_v1;
const pblogs = proto.logs_v1;
const pbtrace = proto.trace_v1;
const pbcommon = proto.common_v1;

const pbcollector_metrics = proto.collector_metrics_v1;
const pbcollector_trace = proto.collector_trace_v1;
const pbcollector_logs = proto.collector_logs_v1;

// Fixed user-agent string for the OTLP transport.
const UserAgent = "zig-o11y_opentelemetry-sdk/" ++ build_info.version;

/// Errors that can occur during the configuration of the OTLP transport.
pub const ConfigError = error{
    ConflictingOptions,
    InvalidEndpoint,
    InvalidScheme,
    InvalidHeadersSyntax,
    InvalidHeadersTooManyBytes,
    InvalidHeadersTooManyItems,
    InvalidTLSOptions,
    InvalidWireFormatForClient,
    InvalidCompression,
    InvalidProtocol,
    TimeoutSecTooBig,
};

/// Error set for the OTLP Export operation.
pub const ExportError = error{
    /// The transport accepted the request and is retrying it asynchronously
    /// (e.g. on a detached background thread). The caller should treat this
    /// as "in flight" and not retry itself.
    RequestEnqueuedForRetry,
    /// The server returned a retryable status, but the transport did not take
    /// ownership of the retry. The caller may retry at its discretion.
    RetryableStatusCodeInResponse,
    UnimplementedTransportProtocol,
    NonRetryableStatusCodeInResponse,
    /// The request did not complete within `ConfigOptions.timeout_sec`.
    Timeout,
};

/// The combination of underlying transport protocol and format used to send the data.
pub const Protocol = enum {
    // In order of precedence: SDK MUST support http/protobuf and SHOULD support grpc and http/json.
    http_protobuf,
    grpc,
    http_json,

    fn fromString(in: []const u8) !Protocol {
        if (std.mem.eql(u8, in, "grpc")) return Protocol.grpc;
        if (std.mem.eql(u8, in, "http/protobuf")) return Protocol.http_protobuf;
        if (std.mem.eql(u8, in, "http/json")) return Protocol.http_json;

        return ConfigError.InvalidProtocol;
    }
};

/// Configure the TLS connection properties.
pub const TLSOptions = struct {
    /// CA chain used to verify server certificate (PEM format).
    certificate_file: ?[]const u8 = null,
    /// Client certificate used to authenticate the client (PEM format).
    client_certificate_file: ?[]const u8 = null,
    /// Client private key used to authenticate the client (PEM format).
    client_private_key_file: ?[]const u8 = null,
};

/// Payload compression algorithm.
pub const Compression = enum {
    none,
    gzip,

    fn encodingHeaderValue(self: Compression) ?[]const u8 {
        switch (self) {
            .none => return null,
            .gzip => return "gzip",
        }
    }

    fn fromString(in: []const u8) !Compression {
        return std.meta.stringToEnum(Compression, in) orelse ConfigError.InvalidCompression;
    }
};

/// OTLP options that each signal can override.
/// For each field, null value falls back to the default from `ConfigOptions`.
/// The signal's endpoint is set in `ConfigOptions.custom_signal_urls` instead.
pub const SignalOverrides = struct {
    protocol: ?Protocol = null,
    compression: ?Compression = null,
    timeout_sec: ?u64 = null,
    insecure: ?bool = null,
    headers: ?[]const u8 = null,
    /// Each file falls back to the general one on its own.
    tls_opts: TLSOptions = .{},
};

/// The type of data being sent to the OTLP endpoint.
pub const Signal = enum {
    metrics,
    logs,
    traces,
    // TODO add other signals when implemented
    // profiles,

    const Self = @This();

    // Names the signal-specific OTEL_EXPORTER_OTLP_<SIGNAL>_* environment variables.
    fn envVarPlaceholder(self: Self) []const u8 {
        switch (self) {
            .metrics => return "METRICS_",
            .logs => return "LOGS_",
            .traces => return "TRACES_",
        }
    }

    fn defaulttHttpPath(self: Self) []const u8 {
        switch (self) {
            .metrics => return "/v1/metrics",
            .logs => return "/v1/logs",
            .traces => return "/v1/traces",
        }
    }

    /// Build the gRPC method path "/<package>.<Service>/<Method>" from the
    /// constants exposed by the protobuf-generated service stub.
    /// Mirrors the comptime resolution used by `cgrpc_wrapper`'s `Stub`.
    fn grpcPath(self: Self) []const u8 {
        switch (self) {
            .metrics => return fullyQualifiedPath(pbcollector_metrics.MetricsService, "Export"),
            .logs => return fullyQualifiedPath(pbcollector_logs.LogsService, "Export"),
            .traces => return fullyQualifiedPath(pbcollector_trace.TraceService, "Export"),
        }
    }

    /// `ServiceFn` is the `fn(comptime UserDataType, comptime ErrorSet) type`
    /// generated by zig-protobuf for each `service`; instantiating it with
    /// dummy types is the cheapest way to reach the `package` and
    /// `service_name` declarations the generator emits on the returned struct.
    fn fullyQualifiedPath(comptime ServiceFn: anytype, comptime method: []const u8) []const u8 {
        const VTable = ServiceFn(struct {}, error{});
        return "/" ++ VTable.package ++ "." ++ VTable.service_name ++ "/" ++ method;
    }

    /// Actual signal data as protobuf messages.
    pub const Data = union(Self) {
        metrics: pbcollector_metrics.ExportMetricsServiceRequest,
        logs: pbcollector_logs.ExportLogsServiceRequest,
        traces: pbcollector_trace.ExportTraceServiceRequest,
        // TODO add other signals when implemented
        // profiles: profiles.ExportProfilesServiceRequest,

        fn toOwnedSlice(self: Data, allocator: std.mem.Allocator, protocol: Protocol) ![]const u8 {
            return switch (protocol) {
                .http_json => {
                    switch (self) {
                        inline else => |data| {
                            return try encodeOtlpJson(data, allocator);
                        },
                    }
                },
                .http_protobuf, .grpc => {
                    switch (self) {
                        // All protobuf-generated structs have a encode method.
                        inline else => |data| {
                            var writer_ctx = std.Io.Writer.Allocating.init(allocator);
                            errdefer writer_ctx.deinit();
                            try data.encode(&writer_ctx.writer, allocator);
                            try writer_ctx.writer.flush();
                            // Note: toOwnedSlice() empties the buffer, so deinit() should be safe,
                            // but we skip it to avoid any potential double-free issues
                            return try writer_ctx.toOwnedSlice();
                        },
                    }
                },
            };
        }

        fn signal(self: Data) Signal {
            return std.meta.activeTag(self);
        }
    };
};

/// OTLP/JSON requires trace and span IDs as hex strings, while protobuf JSON encodes bytes as base64.
/// See https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding
// TODO: drop the rewrite once zig-protobuf can customize bytes encoding (Arwalk/zig-protobuf#176).
fn encodeOtlpJson(data: anytype, allocator: std.mem.Allocator) ![]const u8 {
    const json = try protobuf.json.encode(data, .{}, .{ .emit_oneof_field_name = false }, allocator);
    defer allocator.free(json);

    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, json.len);
    errdefer out.deinit();

    // Quotes inside JSON strings are escaped, so this only matches the end of an object key.
    const key_end = "Id\":\"";
    var cursor: usize = 0;
    while (std.mem.findPos(u8, json, cursor, key_end)) |key_pos| {
        const value_start = key_pos + key_end.len;
        try out.writer.writeAll(json[cursor..value_start]);
        cursor = value_start;

        const key = json[0 .. key_pos + "Id".len];
        if (!std.mem.endsWith(u8, key, "\"traceId") and
            !std.mem.endsWith(u8, key, "\"spanId") and
            !std.mem.endsWith(u8, key, "\"parentSpanId")) continue;

        // Base64 has no quotes, so the next one closes the value.
        const value_end = std.mem.findScalarPos(u8, json, value_start, '"').?;
        const encoded = json[value_start..value_end];
        var id: [16]u8 = undefined;
        const id_len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
        if (id_len > id.len) return error.InvalidOtlpIdentifier;
        try std.base64.standard.Decoder.decode(id[0..id_len], encoded);
        try out.writer.printHex(id[0..id_len], .lower);
        cursor = value_end;
    }
    try out.writer.writeAll(json[cursor..]);
    return out.toOwnedSlice();
}

test "otlp Signal.Data get payload bytes" {
    const allocator = std.testing.allocator;
    var data = Signal.Data{
        .metrics = pbcollector_metrics.ExportMetricsServiceRequest{
            .resource_metrics = .empty,
        },
    };
    const payload = try data.toOwnedSlice(allocator, Protocol.http_protobuf);
    defer allocator.free(payload);

    try std.testing.expectEqual(payload.len, 0);
}

/// Configuration options for the OTLP transport.
pub const ConfigOptions = struct {
    allocator: std.mem.Allocator,

    /// The endpoint to send the data to.
    /// Must be in the form of "host:port", withouth scheme.
    endpoint: []const u8 = "localhost:4318",

    /// Only applicable to HTTP based transports.
    scheme: enum { http, https } = .http,

    /// Only applicable to gRPC based trasnport.
    /// Defines if the gRPC client can use plaintext connection.
    insecure: ?bool = null,

    /// The protocol to use for sending the data.
    protocol: Protocol = .http_protobuf,

    /// Comma-separated list of key=value pairs to include in the request as headers.
    /// Format "key1=value1,key2=value2,...".
    /// They wll be parsed into HTTP headers, or gRPC metadata, and all the values will be treated as strings.
    ///
    /// Keys and values are sent as is: they are not percent-decoded. The W3C Baggage
    /// metadata syntax (`;property`) is not supported, and a `;` is rejected.
    headers: ?[]const u8 = null,

    tls_opts: ?TLSOptions = null,

    compression: Compression = .none,

    /// The maximum duration of batch exporting
    timeout_sec: u64 = 10,

    // Custom signal URLS are used to override the default endpoint + path concat logic for each signals.
    // They should be populated by the user, but they can also be filled in
    // when parsing the config from environment variables.
    custom_signal_urls: std.AutoHashMapUnmanaged(Signal, []const u8) = .empty,

    /// Per-signal values of the other options, which win over the general ones above.
    /// Filled in from the OTEL_EXPORTER_OTLP_{TRACES,METRICS,LOGS}_* environment variables,
    /// so a signal-specific variable also wins over a general value assigned after `init`.
    signal_overrides: std.EnumArray(Signal, SignalOverrides) = .initFill(.{}),

    // Owned copies of the strings read from the general and the signal-specific variables.
    // Kept apart from the public fields that point to them so that callers can
    // reassign those fields without causing invalid frees or leaking these allocations.
    env_strings: EnvStrings = .{},
    signal_env_strings: std.EnumArray(Signal, EnvStrings) = .initFill(.{}),

    retryConfig: ExpBackoffconfig = .{},

    // Tracks whether `endpoint` was allocated by us and must be freed on deinit.
    endpoint_owned: bool = false,

    // The transport security that the scheme of `endpoint` selects, if it had one.
    // Kept apart from `insecure`, which also applies to signal endpoints without a scheme.
    endpoint_insecure: ?bool = null,

    const max_timeout_sec = 600;

    const EnvStrings = struct {
        headers: ?[]const u8 = null,
        tls_opts: TLSOptions = .{},

        fn deinit(self: EnvStrings, allocator: std.mem.Allocator) void {
            if (self.headers) |h| allocator.free(h);
            inline for (@typeInfo(TLSOptions).@"struct".field_names) |name| {
                if (@field(self.tls_opts, name)) |path| allocator.free(path);
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator, env_map: *const EnvMap) !*ConfigOptions {
        const s = try allocator.create(ConfigOptions);
        s.* = ConfigOptions{
            .allocator = allocator,
        };
        errdefer s.deinit();
        try s.mergeFromEnvMap(env_map);
        return s;
    }

    pub fn deinit(self: *ConfigOptions) void {
        if (self.endpoint_owned) self.allocator.free(self.endpoint);
        self.env_strings.deinit(self.allocator);
        for (self.signal_env_strings.values) |strings| strings.deinit(self.allocator);
        var it = self.custom_signal_urls.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.custom_signal_urls.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn validate(self: ConfigOptions) !void {
        // Validate the endpoint.
        if (self.endpoint.len == 0) {
            return ConfigError.InvalidEndpoint;
        }
        if (self.scheme == .https) {
            if (self.insecure) |ins| {
                if (ins) return ConfigError.ConflictingOptions;
            }
        }
        if (self.timeout_sec > max_timeout_sec) {
            return ConfigError.TimeoutSecTooBig;
        }
    }

    const env_var_prefix = "OTEL_EXPORTER_OTLP_";
    /// Retrieves the configuration from the environment variables.
    /// The environment variables are prefixed with "OTEL_EXPORTER_OTLP_",
    /// and they take precedence over the values set in the config.
    fn mergeFromEnvMap(self: *ConfigOptions, environ: *const EnvMap) !void {
        if (entryFromEnvMap(environ, "ENDPOINT")) |endpoint| {
            try self.setEndpointFromUrl(endpoint);
        }
        try self.mergeConfigOptionsFromEnvMap(environ, "", self, &self.env_strings);
        if (!std.meta.eql(self.env_strings.tls_opts, TLSOptions{})) self.tls_opts = self.env_strings.tls_opts;

        inline for (comptime std.enums.values(Signal)) |signal| {
            const placeholder = comptime signal.envVarPlaceholder();
            // Strings from the EnvMap are borrowed: dupe them so they outlive the EnvMap.
            if (entryFromEnvMap(environ, placeholder ++ "ENDPOINT")) |url| {
                const owned = try self.allocator.dupe(u8, url);
                if (try self.custom_signal_urls.fetchPut(self.allocator, signal, owned)) |old| self.allocator.free(old.value);
            }
            const overrides = self.signal_overrides.getPtr(signal);
            const strings = self.signal_env_strings.getPtr(signal);
            try self.mergeConfigOptionsFromEnvMap(environ, placeholder, overrides, strings);
            overrides.tls_opts = strings.tls_opts;
        }
    }

    fn mergeConfigOptionsFromEnvMap(
        self: *ConfigOptions,
        environ: *const EnvMap,
        comptime placeholder: []const u8,
        dst: anytype,
        env_strings: *EnvStrings,
    ) !void {
        if (entryFromEnvMap(environ, placeholder ++ "COMPRESSION")) |compression| {
            dst.compression = try Compression.fromString(compression);
        }
        if (entryFromEnvMap(environ, placeholder ++ "PROTOCOL")) |protocol| {
            dst.protocol = try Protocol.fromString(protocol);
        }
        if (entryFromEnvMap(environ, placeholder ++ "INSECURE")) |insecure_str| {
            const insecure = std.ascii.eqlIgnoreCase(insecure_str, "true");
            dst.insecure = insecure;
            if (!insecure and !std.ascii.eqlIgnoreCase(insecure_str, "false")) {
                log.warn("invalid " ++ env_var_prefix ++ placeholder ++ "INSECURE value '{s}'; using false", .{insecure_str});
            }
        }
        if (entryFromEnvMap(environ, placeholder ++ "TIMEOUT")) |timeout_str| {
            const timeout_ms: ?u64 = std.fmt.parseInt(u64, timeout_str, 10) catch null;
            if (timeout_ms) |ms| {
                // Check the limit before converting, and round up so exports never time out early.
                if (ms <= max_timeout_sec * std.time.ms_per_s) {
                    dst.timeout_sec = (ms + std.time.ms_per_s - 1) / std.time.ms_per_s;
                } else {
                    log.warn(env_var_prefix ++ placeholder ++ "TIMEOUT value '{s}' exceeds the supported maximum; ignoring setting", .{timeout_str});
                }
            } else {
                log.warn("invalid " ++ env_var_prefix ++ placeholder ++ "TIMEOUT value '{s}'; ignoring setting", .{timeout_str});
            }
        }
        if (entryFromEnvMap(environ, placeholder ++ "HEADERS")) |headers_val| {
            const trimmed = std.mem.trim(u8, headers_val, " ");
            if (trimmed.len > 0) {
                // Reject a malformed value now rather than on every export.
                self.allocator.free(try parseHeaders(self.allocator, trimmed));
                env_strings.headers = try self.allocator.dupe(u8, trimmed);
                dst.headers = env_strings.headers;
            }
        }
        if (entryFromEnvMap(environ, placeholder ++ "CERTIFICATE")) |path| {
            env_strings.tls_opts.certificate_file = try self.allocator.dupe(u8, path);
        }
        if (entryFromEnvMap(environ, placeholder ++ "CLIENT_KEY")) |path| {
            env_strings.tls_opts.client_private_key_file = try self.allocator.dupe(u8, path);
        }
        if (entryFromEnvMap(environ, placeholder ++ "CLIENT_CERTIFICATE")) |path| {
            env_strings.tls_opts.client_certificate_file = try self.allocator.dupe(u8, path);
        }
    }

    // The options of `signal`: a copy of self with the signal's overrides in place
    // of the general values. It borrows all its memory from self: must never be deinit'd.
    fn forSignal(self: ConfigOptions, signal: Signal) ConfigOptions {
        const overrides = self.signal_overrides.get(signal);
        var resolved = self;
        inline for (@typeInfo(SignalOverrides).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "tls_opts")) continue;
            if (@field(overrides, name)) |value| @field(resolved, name) = value;
        }
        var tls = self.tls_opts orelse TLSOptions{};
        inline for (@typeInfo(TLSOptions).@"struct".field_names) |name| {
            if (@field(overrides.tls_opts, name)) |value| @field(tls, name) = value;
        }
        if (!std.meta.eql(tls, TLSOptions{})) resolved.tls_opts = tls;
        return resolved;
    }

    const Scheme = @FieldType(ConfigOptions, "scheme");

    // Splits the scheme, if any, from a bare host:port or a full URL.
    fn splitScheme(raw: []const u8) !struct { scheme: ?Scheme, rest: []const u8 } {
        if (std.mem.find(u8, raw, "://") == null) return .{ .scheme = null, .rest = raw };
        const uri = Uri.parse(raw) catch return ConfigError.InvalidEndpoint;
        var buf: ["https".len]u8 = undefined;
        if (uri.scheme.len > buf.len) return ConfigError.InvalidScheme;
        const lower = std.ascii.lowerString(buf[0..uri.scheme.len], uri.scheme);
        return .{
            .scheme = std.meta.stringToEnum(Scheme, lower) orelse return ConfigError.InvalidScheme,
            .rest = raw[uri.scheme.len + "://".len ..],
        };
    }

    // Accepts bare host:port or a full URL; splits any scheme into self.scheme.
    fn setEndpointFromUrl(self: *ConfigOptions, raw: []const u8) !void {
        const split = try splitScheme(raw);
        if (split.scheme) |scheme| {
            self.scheme = scheme;
            // gRPC dials a bare host:port, so for it the scheme is the TLS
            // switch — and per spec it wins: the insecure setting applies only
            // to endpoints given without a scheme.
            self.endpoint_insecure = scheme != .https;
        }
        const value = std.mem.trimEnd(u8, split.rest, "/");
        if (value.len == 0) return ConfigError.InvalidEndpoint;
        const owned = try self.allocator.dupe(u8, value);
        if (self.endpoint_owned) self.allocator.free(self.endpoint);
        self.endpoint = owned;
        self.endpoint_owned = true;
    }

    /// Looks up `env_var_prefix ++ varSuffix`. The suffix is comptime so the full name is built at
    /// compile time, which needs no buffer and so no assumption about the longest variable name.
    /// An empty value is returned as null: the spec treats it as unset.
    fn entryFromEnvMap(environ: *const EnvMap, comptime varSuffix: []const u8) ?[]const u8 {
        const value = environ.get(env_var_prefix ++ varSuffix) orelse return null;
        return if (value.len == 0) null else value;
    }

    // Builds the full HTTP URL for each signal.
    // Allocated memory is owned by the caller.
    fn httpUrlForSignal(self: ConfigOptions, signal: Signal, allocator: std.mem.Allocator) ![]const u8 {
        // When a custom path is specified, use it for the signal.
        // Otherwise, use the default.
        if (self.custom_signal_urls.get(signal)) |path| {
            return allocator.dupe(u8, path);
        }
        return allocator.print("{t}://{s}{s}", .{ self.scheme, self.endpoint, signal.defaulttHttpPath() });
    }

    const GrpcEndpoint = struct {
        endpoint: []const u8,
        insecure: ?bool,
    };

    // Where to send each signal over gRPC: a custom signal URL replaces the
    // endpoint, and is used as is, without appending a path as for HTTP.
    // As for the endpoint, its scheme, if any, decides the transport security.
    // Returned memory is borrowed from self.
    fn grpcEndpointForSignal(self: ConfigOptions, signal: Signal) !GrpcEndpoint {
        const url = self.custom_signal_urls.get(signal) orelse
            return .{ .endpoint = self.endpoint, .insecure = self.endpoint_insecure orelse self.insecure };
        const split = try splitScheme(url);
        const endpoint = std.mem.trimEnd(u8, split.rest, "/");
        if (endpoint.len == 0) return ConfigError.InvalidEndpoint;
        return .{
            .endpoint = endpoint,
            .insecure = if (split.scheme) |scheme| scheme != .https else self.insecure,
        };
    }
};

test "otlp config from env" {
    const allocator = std.testing.allocator;
    var map = EnvMap.init(allocator);
    defer map.deinit();
    // Set the environment variable to test.
    const new_endpoint: []const u8 = "something:1234";
    try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", new_endpoint);
    try map.put("OTEL_EXPORTER_OTLP_COMPRESSION", "gzip");
    try map.put("OTEL_EXPORTER_OTLP_PROTOCOL", "grpc");

    var config = try ConfigOptions.init(allocator, &map);
    defer config.deinit();

    try std.testing.expectEqualStrings(new_endpoint, config.endpoint);
    try std.testing.expectEqual(Compression.gzip, config.compression);
    try std.testing.expectEqual(Protocol.grpc, config.protocol);
    // No scheme in the endpoint: the transport security choice stays unset.
    try std.testing.expectEqual(@as(?bool, null), config.insecure);
}

test "otlp config from env headers" {
    const allocator = std.testing.allocator;

    // Valid headers
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_HEADERS", "api-key=secret,env=prod");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expect(config.headers != null);
        try std.testing.expectEqualStrings("api-key=secret,env=prod", config.headers.?);
    }

    // Empty headers string resets / keeps headers null
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_HEADERS", "   ");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(@as(?[]const u8, null), config.headers);
    }

    // Invalid headers syntax returns ConfigError.InvalidHeadersSyntax
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_HEADERS", "not_a_valid_header");

        try std.testing.expectError(ConfigError.InvalidHeadersSyntax, ConfigOptions.init(allocator, &map));
    }

    // Caller overriding headers with a literal string does not leak or cause invalid free
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_HEADERS", "env=test");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        config.headers = "override=literal";
        try std.testing.expectEqualStrings("override=literal", config.headers.?);
    }
}

test "otlp config from env timeout" {
    const allocator = std.testing.allocator;

    // Standard timeout in milliseconds converted to seconds
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "15000");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(15, config.timeout_sec);
    }

    // Sub-second timeout rounds up to at least 1 second
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "500");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(1, config.timeout_sec);
    }

    // Fractional seconds round up
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "1500");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(2, config.timeout_sec);
    }

    // The limit applies to the millisecond value, before rounding
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "600999");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }

    // Zero timeout
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "0");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(0, config.timeout_sec);
    }

    // Empty timeout string is ignored and preserves default (10s)
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }

    // Invalid non-integer timeout is ignored and preserves default (10s)
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "not_a_number");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }

    // Negative timeout is ignored and preserves default (10s)
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "-500");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }

    // Timeout exceeding max_timeout_sec is ignored and preserves default (10s)
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "700000");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }

    // u64 max value does not overflow and is ignored
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "18446744073709551615");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(10, config.timeout_sec);
    }
}

test "otlp config from env insecure" {
    const allocator = std.testing.allocator;

    // "true" (case-insensitive)
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_INSECURE", "True");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(@as(?bool, true), config.insecure);
    }

    // "false"
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_INSECURE", "false");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(@as(?bool, false), config.insecure);
    }

    // Empty string behaves as unset
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_INSECURE", "");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(@as(?bool, null), config.insecure);
    }

    // Invalid boolean string falls back to false
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_INSECURE", "maybe");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqual(@as(?bool, false), config.insecure);
    }

    // Explicit endpoint scheme takes precedence in gRPC rather than failing config init
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com:4317");
        try map.put("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "metrics.example.com:4317");
        try map.put("OTEL_EXPORTER_OTLP_INSECURE", "true");

        const config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        // Explicit scheme wins for traces
        const traces = try config.grpcEndpointForSignal(.traces);
        try std.testing.expectEqual(@as(?bool, false), traces.insecure);

        // Scheme-less endpoint honors insecure setting
        const metrics = try config.grpcEndpointForSignal(.metrics);
        try std.testing.expectEqual(@as(?bool, true), metrics.insecure);
    }
}

test "otlp config from env with URL scheme in endpoint" {
    const allocator = std.testing.allocator;

    const Case = struct {
        env: []const u8,
        endpoint: []const u8,
        scheme: @FieldType(ConfigOptions, "scheme"),
        insecure: ?bool,
        url: []const u8,
        signal: Signal,
    };
    const cases = [_]Case{
        .{
            .env = "http://localhost:4318",
            .endpoint = "localhost:4318",
            .scheme = .http,
            .insecure = true,
            .signal = .traces,
            .url = "http://localhost:4318/v1/traces",
        },
        .{
            .env = "https://collector.example.com:4318/",
            .endpoint = "collector.example.com:4318",
            .scheme = .https,
            .insecure = false,
            .signal = .metrics,
            .url = "https://collector.example.com:4318/v1/metrics",
        },
        // Uppercase scheme is still a valid URI per RFC 3986.
        .{
            .env = "HTTPS://collector:4318",
            .endpoint = "collector:4318",
            .scheme = .https,
            .insecure = false,
            .signal = .logs,
            .url = "https://collector:4318/v1/logs",
        },
        // Path prefix must be preserved; spec appends /v1/{signal} to it.
        .{
            .env = "http://host:4318/mycollector/",
            .endpoint = "host:4318/mycollector",
            .scheme = .http,
            .insecure = true,
            .signal = .traces,
            .url = "http://host:4318/mycollector/v1/traces",
        },
        // Multiple trailing slashes all trimmed.
        .{
            .env = "http://host:4318///",
            .endpoint = "host:4318",
            .scheme = .http,
            .insecure = true,
            .signal = .traces,
            .url = "http://host:4318/v1/traces",
        },
    };

    for (cases) |c| {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", c.env);

        var config = try ConfigOptions.init(allocator, &map);
        defer config.deinit();

        try std.testing.expectEqualStrings(c.endpoint, config.endpoint);
        try std.testing.expect(config.scheme == c.scheme);
        try std.testing.expectEqual(c.insecure, (try config.grpcEndpointForSignal(c.signal)).insecure);
        // Left for the signal endpoints without a scheme
        try std.testing.expectEqual(@as(?bool, null), config.insecure);

        const url = try config.httpUrlForSignal(c.signal, allocator);
        defer allocator.free(url);
        try std.testing.expectEqualStrings(c.url, url);
    }

    // Scheme-only input has no host and must be rejected.
    {
        var map = EnvMap.init(allocator);
        defer map.deinit();
        try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", "http://");

        try std.testing.expectError(ConfigError.InvalidEndpoint, ConfigOptions.init(allocator, &map));
    }
}

test "otlp config custom endpoint for singals" {
    const allocator = std.testing.allocator;
    // Sanity check
    var empty_map = EnvMap.init(allocator);
    defer empty_map.deinit();
    const cfg = try ConfigOptions.init(allocator, &empty_map);
    defer cfg.deinit();

    const traces = try cfg.httpUrlForSignal(Signal.traces, allocator);
    defer allocator.free(traces);

    try std.testing.expectEqualStrings("http://localhost:4318/v1/traces", traces);
    // Assert that some signals' HTTP path can be overridden from env.

    var map = EnvMap.init(allocator);
    defer map.deinit();
    try map.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "https://another.com:1234/traces");
    try map.put("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "http://metrics-new:1234");
    // logs are left untouched

    var config = try ConfigOptions.init(allocator, &map);
    defer config.deinit();

    const customTraces = try config.httpUrlForSignal(Signal.traces, allocator);
    const customMetrics = try config.httpUrlForSignal(Signal.metrics, allocator);
    const standardLogs = try config.httpUrlForSignal(Signal.logs, allocator);
    defer allocator.free(customTraces);
    defer allocator.free(customMetrics);
    defer allocator.free(standardLogs);
    try std.testing.expectEqualStrings("https://another.com:1234/traces", customTraces);
    try std.testing.expectEqualStrings("http://metrics-new:1234", customMetrics);
    try std.testing.expectEqualStrings("http://localhost:4318/v1/logs", standardLogs);
}

test "otlp config custom endpoint for signals over gRPC" {
    const allocator = std.testing.allocator;

    var map = EnvMap.init(allocator);
    defer map.deinit();
    try map.put("OTEL_EXPORTER_OTLP_ENDPOINT", "http://collector:4317");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "https://traces.example.com:4317/");
    try map.put("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "metrics:4317");
    // logs are left untouched

    var config = try ConfigOptions.init(allocator, &map);
    defer config.deinit();

    // The scheme decides the transport security, and no path is appended.
    const traces = try config.grpcEndpointForSignal(.traces);
    try std.testing.expectEqualStrings("traces.example.com:4317", traces.endpoint);
    try std.testing.expectEqual(@as(?bool, false), traces.insecure);
    // Without a scheme, the insecure setting applies, not the scheme of the endpoint it replaces.
    const metrics = try config.grpcEndpointForSignal(.metrics);
    try std.testing.expectEqualStrings("metrics:4317", metrics.endpoint);
    try std.testing.expectEqual(@as(?bool, null), metrics.insecure);
    const logs = try config.grpcEndpointForSignal(.logs);
    try std.testing.expectEqualStrings("collector:4317", logs.endpoint);
    try std.testing.expectEqual(@as(?bool, true), logs.insecure);

    // Still unset with TLS files configured, so that they select SSL credentials.
    config.tls_opts = .{ .certificate_file = "/some/ca.pem" };
    try std.testing.expectEqual(@as(?bool, null), (try config.grpcEndpointForSignal(.metrics)).insecure);
    config.insecure = false;
    try std.testing.expectEqual(@as(?bool, false), (try config.grpcEndpointForSignal(.metrics)).insecure);
    // While the scheme of an endpoint still wins over it.
    try std.testing.expectEqual(@as(?bool, true), (try config.grpcEndpointForSignal(.logs)).insecure);

    try config.custom_signal_urls.put(allocator, .logs, try allocator.dupe(u8, "ftp://logs:4317"));
    try std.testing.expectError(ConfigError.InvalidScheme, config.grpcEndpointForSignal(.logs));
}

test "otlp config from env signal-specific options" {
    const allocator = std.testing.allocator;

    var map = EnvMap.init(allocator);
    defer map.deinit();
    try map.put("OTEL_EXPORTER_OTLP_COMPRESSION", "gzip");
    try map.put("OTEL_EXPORTER_OTLP_TIMEOUT", "5000");
    try map.put("OTEL_EXPORTER_OTLP_HEADERS", "general=1");
    try map.put("OTEL_EXPORTER_OTLP_CERTIFICATE", "/general/ca.pem");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", "none");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "grpc");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_TIMEOUT", "2000");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_INSECURE", "true");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_HEADERS", "traces=1");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_CLIENT_KEY", "/traces/key.pem");
    try map.put("OTEL_EXPORTER_OTLP_TRACES_CLIENT_CERTIFICATE", "/traces/cert.pem");
    // An empty value is unset, so it falls back to the general one.
    try map.put("OTEL_EXPORTER_OTLP_METRICS_COMPRESSION", "");
    try map.put("OTEL_EXPORTER_OTLP_METRICS_CERTIFICATE", "/metrics/ca.pem");

    const config = try ConfigOptions.init(allocator, &map);
    defer config.deinit();

    const traces = config.forSignal(.traces);
    try std.testing.expectEqual(Compression.none, traces.compression);
    try std.testing.expectEqual(Protocol.grpc, traces.protocol);
    try std.testing.expectEqual(2, traces.timeout_sec);
    try std.testing.expectEqual(@as(?bool, true), traces.insecure);
    try std.testing.expectEqualStrings("traces=1", traces.headers.?);
    try std.testing.expectEqualStrings("/general/ca.pem", traces.tls_opts.?.certificate_file.?);
    try std.testing.expectEqualStrings("/traces/key.pem", traces.tls_opts.?.client_private_key_file.?);
    try std.testing.expectEqualStrings("/traces/cert.pem", traces.tls_opts.?.client_certificate_file.?);

    const metrics = config.forSignal(.metrics);
    try std.testing.expectEqual(Compression.gzip, metrics.compression);
    try std.testing.expectEqual(Protocol.http_protobuf, metrics.protocol);
    try std.testing.expectEqual(5, metrics.timeout_sec);
    try std.testing.expectEqual(@as(?bool, null), metrics.insecure);
    try std.testing.expectEqualStrings("general=1", metrics.headers.?);
    try std.testing.expectEqualStrings("/metrics/ca.pem", metrics.tls_opts.?.certificate_file.?);
    try std.testing.expectEqual(@as(?[]const u8, null), metrics.tls_opts.?.client_private_key_file);

    // A signal-specific variable also wins over a general value assigned in code.
    config.protocol = .http_json;
    try std.testing.expectEqual(Protocol.grpc, config.forSignal(.traces).protocol);
    try std.testing.expectEqual(Protocol.http_json, config.forSignal(.logs).protocol);

    // Invalid signal-specific values fail like the general ones.
    const invalid = [_]struct { name: []const u8, value: []const u8, err: anyerror }{
        .{ .name = "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", .value = "deflate", .err = ConfigError.InvalidCompression },
        .{ .name = "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL", .value = "http", .err = ConfigError.InvalidProtocol },
        .{ .name = "OTEL_EXPORTER_OTLP_LOGS_HEADERS", .value = "novalue", .err = ConfigError.InvalidHeadersSyntax },
    };
    for (invalid) |c| {
        var invalid_map = EnvMap.init(allocator);
        defer invalid_map.deinit();
        try invalid_map.put(c.name, c.value);
        try std.testing.expectError(c.err, ConfigOptions.init(allocator, &invalid_map));
    }
}

test "otlp config from env compression none" {
    const allocator = std.testing.allocator;
    var map = EnvMap.init(allocator);
    defer map.deinit();
    try map.put("OTEL_EXPORTER_OTLP_COMPRESSION", "none");

    const config = try ConfigOptions.init(allocator, &map);
    defer config.deinit();

    try std.testing.expectEqual(Compression.none, config.compression);
}

test "otlp config validation" {
    const allocator = std.testing.allocator;
    var empty_map = EnvMap.init(allocator);
    defer empty_map.deinit();

    // Test invalid endpoint
    var cfg = try ConfigOptions.init(allocator, &empty_map);
    cfg.endpoint = "";
    try std.testing.expectError(ConfigError.InvalidEndpoint, cfg.validate());
    cfg.deinit();

    // Test conflicting options
    var cfg2 = try ConfigOptions.init(allocator, &empty_map);
    cfg2.scheme = .https;
    cfg2.insecure = true;
    try std.testing.expectError(ConfigError.ConflictingOptions, cfg2.validate());
    cfg2.deinit();

    // Test valid configuration
    var cfg3 = try ConfigOptions.init(allocator, &empty_map);
    cfg3.endpoint = "anything:1234";
    cfg3.scheme = .http;
    cfg3.insecure = null;
    try cfg3.validate();
    cfg3.deinit();
}

// Configures the behavior of the Exponential Backoff Retry strategy.
// The default values are not dictated by the OTLP spec.
pub const ExpBackoffconfig = struct {
    max_retries: u32 = 20,
    base_delay_ms: u64 = 100,
    max_delay_ms: u64 = 60000,
};

/// Compress data using gzip format via std.compress.flate.
/// Returns allocated slice owned by the caller.
fn compressGzip(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out_alloc = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer out_alloc.deinit();

    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);

    var compress = try flate.Compress.init(&out_alloc.writer, window, .gzip, .level_9);
    try compress.writer.writeAll(input);
    try compress.finish();

    return try out_alloc.toOwnedSlice();
}

/// Handles the data transfer for HTTP-based OTLP.
const HTTPClient = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    config: *ConfigOptions,
    // Default HTTP Client
    client: http.Client,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: *ConfigOptions) !*Self {
        try config.validate();
        const tls = config.tls_opts orelse TLSOptions{};
        if (tls.client_certificate_file != null or tls.client_private_key_file != null) {
            log.err("the HTTP transport cannot authenticate with a client certificate: use gRPC for mTLS", .{});
            return ConfigError.InvalidTLSOptions;
        }

        var client = try newClient(allocator, io, tls.certificate_file);
        errdefer client.deinit();
        const s = try allocator.create(Self);

        s.* = Self{
            .allocator = allocator,
            .config = config,
            .client = client,
        };

        return s;
    }

    // When `certificate_file` is set, it is the only trusted CA: a non-null `now`
    // keeps the client from loading the system roots on its first HTTPS request.
    fn newClient(allocator: std.mem.Allocator, io: std.Io, certificate_file: ?[]const u8) !http.Client {
        var client: http.Client = .{ .allocator = allocator, .io = io };
        const path = certificate_file orelse return client;
        if (http.Client.disable_tls) return ConfigError.InvalidTLSOptions;
        errdefer client.deinit();
        const now = std.Io.Clock.real.now(io);
        try client.ca_bundle.addCertsFromFilePath(allocator, io, now, .cwd(), path);
        client.now = now;
        return client;
    }

    pub fn deinit(self: *Self) void {
        self.client.deinit();
        self.allocator.destroy(self);
    }

    fn extraHeaders(allocator: std.mem.Allocator, config: *ConfigOptions) ![]http.Header {
        var extra_headers = std.ArrayList(http.Header).empty;
        if (config.headers) |h| {
            const parsed_headers = try parseHeaders(allocator, h);
            defer allocator.free(parsed_headers);
            try extra_headers.appendSlice(allocator, parsed_headers);
        }
        if (config.compression.encodingHeaderValue()) |comp| {
            const ce: http.Header = .{ .name = "content-encoding", .value = comp };
            try extra_headers.append(allocator, ce);
        }
        return extra_headers.toOwnedSlice(allocator);
    }

    fn requestOptions(allocator: std.mem.Allocator, config: *ConfigOptions) !http.Client.RequestOptions {
        const headers: http.Client.Request.Headers = .{
            .accept_encoding = if (config.compression.encodingHeaderValue()) |v| .{ .override = v } else .default,
            .content_type = .{ .override = switch (config.protocol) {
                .http_protobuf => "application/x-protobuf",
                .http_json => "application/json",
                else => return ConfigError.InvalidWireFormatForClient,
            } },
            .user_agent = .{ .override = UserAgent },
        };
        const request_options: http.Client.RequestOptions = .{
            .headers = headers,
            .extra_headers = try extraHeaders(allocator, config),
        };

        return request_options;
    }

    // std.http.Client has no request timeout: the only `timeout` field
    // is on ConnectTcpOptions and is never forwarded to the connect call,
    // so the deadline has to be imposed from outside.
    fn fetchBounded(self: *Self, opts: http.Client.FetchOptions) !http.Client.FetchResult {
        if (self.config.timeout_sec == 0) {
            return self.client.fetch(opts);
        }
        return timeout.callTimeout(
            self.client.io,
            self.config.timeout_sec * std.time.ms_per_s,
            http.Client.fetch,
            .{ &self.client, opts },
        );
    }

    // Send the OTLP data to the url using the client's configuration.
    // Data passed as argument should either be protobuf or JSON encoded, as specified in the config.
    // Data will be compressed here.
    fn send(self: *Self, url: []const u8, input_data: []const u8) !void {
        const req_body = req: {
            switch (self.config.compression) {
                .none => break :req try self.allocator.dupe(u8, input_data),
                .gzip => {
                    // Compress with max level (9), favor minimum network transfer over CPU usage.
                    break :req try compressGzip(self.allocator, input_data);
                },
            }
        };
        defer self.allocator.free(req_body);

        const req_opts = try requestOptions(self.allocator, self.config);
        defer {
            if (req_opts.extra_headers.len > 0) self.allocator.free(req_opts.extra_headers);
        }

        const fetch_request = http.Client.FetchOptions{
            .location = .{ .url = url },
            // We always send a POST request to write OTLP data.
            .method = .POST,
            .headers = req_opts.headers,
            .extra_headers = if (req_opts.extra_headers.len > 0) req_opts.extra_headers else &.{},
            .payload = req_body,
        };

        const response = self.fetchBounded(fetch_request) catch |err| {
            // Handle connection errors that occur before getting a response
            switch (err) {
                error.HttpConnectionClosing, error.ReadFailed, error.ConnectionResetByPeer => {
                    // These are connection-level errors that should be treated as non-retryable
                    return ExportError.NonRetryableStatusCodeInResponse;
                },
                error.Timeout => return ExportError.Timeout,
                else => return err,
            }
        };

        switch (response.status) {
            // TODO: handle partial success.
            // See https://opentelemetry.io/docs/specs/otlp/#partial-success-1
            .ok, .accepted => return,
            // We must handle retries for a subset of status codes.
            // See https://opentelemetry.io/docs/specs/otlp/#otlphttp-response
            .too_many_requests, .bad_gateway, .service_unavailable, .gateway_timeout => {
                // Use page_allocator for retry thread to avoid lifetime issues with the caller's allocator
                // The retry thread is detached and may outlive the caller's scope
                const retry_allocator = std.heap.page_allocator;
                // Scoped so the errdefers cover setup failures only: once spawned, the thread owns these.
                {
                    const cloned_req = try cloneFetchOptions(retry_allocator, fetch_request);
                    errdefer freeFetchOptions(retry_allocator, cloned_req);
                    const ca_file = (self.config.tls_opts orelse TLSOptions{}).certificate_file;
                    const certificate_file = if (ca_file) |f| try retry_allocator.dupe(u8, f) else null;
                    errdefer if (certificate_file) |f| retry_allocator.free(f);
                    const t = try std.Thread.spawn(.{}, retryRequest, .{
                        retry_allocator,
                        self.client.io,
                        self.config.retryConfig,
                        certificate_file,
                        cloned_req,
                    });
                    t.detach();
                }

                return ExportError.RequestEnqueuedForRetry;
            },
            else => {
                // Do not retry and report the status code and the message.
                // TODO implement error handling, parsing Status message.
                log.err("Non-retryable status code: {} for URL: {s}", .{ response.status, url });
                return ExportError.NonRetryableStatusCodeInResponse;
            },
        }
    }

    fn retryRequest(
        allocator: std.mem.Allocator,
        io: std.Io,
        retry_config: ExpBackoffconfig,
        certificate_file: ?[]const u8,
        req_opts: http.Client.FetchOptions,
    ) void {
        defer freeFetchOptions(allocator, req_opts);
        defer if (certificate_file) |f| allocator.free(f);

        var retry_count: u32 = 0;
        while (retry_count < retry_config.max_retries) {
            defer retry_count += 1;

            var client = newClient(allocator, io, certificate_file) catch |err| {
                log.err("transport (retry): failed to initialize retry HTTP client: {}", .{err});
                return;
            };
            const response = client.fetch(req_opts) catch |err| {
                client.deinit();
                log.err("transport (retry): error connecting to server: {}", .{err});
                continue;
            };
            client.deinit();

            switch (response.status) {
                .ok, .accepted => {
                    return;
                },
                .too_many_requests, .bad_gateway, .service_unavailable, .gateway_timeout => {
                    // This retry runs in a dedicated OS thread (see retryRequest spawn above).
                    // For Io.Evented users, the spawned thread still blocks the OS thread,
                    // which is less efficient than an evented delay but correct.
                    std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms * calculateDelayMillisec(
                        io,
                        retry_config.base_delay_ms,
                        retry_config.max_delay_ms,
                        retry_count,
                    )), .awake) catch {};
                    continue;
                },
                else => |status| {
                    log.err("transport (retry): request failed with status code: {}", .{status});
                    return;
                },
            }
        }
    }

    fn cloneFetchOptions(allocator: std.mem.Allocator, opts: http.Client.FetchOptions) !http.Client.FetchOptions {
        var cloned = opts;
        cloned.location = .{ .url = try allocator.dupe(u8, opts.location.url) };
        if (opts.payload) |payload| {
            cloned.payload = try allocator.dupe(u8, payload);
        }
        cloned.extra_headers = try allocator.dupe(http.Header, opts.extra_headers);

        return cloned;
    }

    fn freeFetchOptions(allocator: std.mem.Allocator, req: http.Client.FetchOptions) void {
        allocator.free(req.location.url);
        if (req.payload) |payload| {
            allocator.free(payload);
        }
        allocator.free(req.extra_headers);
    }
};

fn calculateDelayMillisec(io: std.Io, base_delay_ms: u64, max_delay_ms: u64, attempt: u32) u64 {
    // Exponential backoff with jitter: delay = min(max_delay, base * 2^attempt) + random(0, 10%)
    const delay: u64 = @min(
        max_delay_ms,
        base_delay_ms * std.math.pow(u64, 2, attempt),
    );
    var prng = std.Random.DefaultPrng.init(@bitCast(std.Io.Clock.real.now(io).toSeconds()));
    const jitter = prng.random().intRangeAtMost(u64, 0, @intCast(@divTrunc(delay, 10)));
    return delay + jitter;
}

// Parses the key-value, comma separated list of headers from the config.
//
// The format is the one of a W3C Baggage header, without its `;property` metadata:
// whitespace around keys, values and commas is ignored, blank entries are skipped,
// a value may be empty or hold further `=`. A missing `=`, an empty key or a `;` is
// invalid. Keys and values are not percent-decoded: they are sent as is.
//
// The returned names and values point into `key_values`.
// Caller owns the returned slice and must free it.
fn parseHeaders(allocator: std.mem.Allocator, key_values: []const u8) ![]std.http.Header {
    // Maximum 64 items are allowd in the W3C baggage
    var headers = try allocator.alloc(std.http.Header, 64);
    defer allocator.free(headers);

    var entries: CommaSeparatedAssignmentIterator = .init(key_values);

    var idx: usize = 0;
    // The sum of all characters in the key and value must be less than 8192 bytes (2^13).
    var cum_bytes: u13 = 0;
    while (entries.next()) |entry| {
        // Fail if there are more than 64 headers.
        if (idx == headers.len) {
            return ConfigError.InvalidHeadersTooManyItems;
        }
        const key = entry.name;
        if (key.len == 0) {
            return ConfigError.InvalidHeadersSyntax;
        }
        const value = entry.value orelse return ConfigError.InvalidHeadersSyntax;
        if (std.mem.findScalar(u8, key, ';') != null or std.mem.findScalar(u8, value, ';') != null) {
            return ConfigError.InvalidHeadersSyntax;
        }
        // Fail when the sum of all bytes for the headers overflows.
        // Each header is accompanied by 3 more bytes: a colon, a space and a newline.
        cum_bytes = std.math.add(u13, cum_bytes, @intCast(key.len + value.len + 3)) catch return ConfigError.InvalidHeadersTooManyBytes;

        headers[idx] = std.http.Header{ .name = key, .value = value };
        idx += 1;
    }
    const ret = try allocator.alloc(std.http.Header, idx);
    @memmove(ret, headers[0..idx]);
    return ret;
}

/// Repeats `str` `n` times at comptime.
inline fn repeatString(comptime n: usize, comptime str: []const u8) []const u8 {
    const buf: [n][str.len]u8 = @splat(str[0..str.len].*);
    return @ptrCast(&buf);
}

test "otlp config parse headers" {
    const allocator = std.testing.allocator;

    const single_header = "test-header=test-value";
    const single_parsed = try parseHeaders(allocator, single_header);
    defer allocator.free(single_parsed);

    try std.testing.expectEqual(1, single_parsed.len);
    try std.testing.expectEqualSlices(u8, "test-header", single_parsed[0].name);
    try std.testing.expectEqualSlices(u8, "test-value", single_parsed[0].value);

    const valid_headers = "a=b,123=456,key1=value1  ,  key2=value2";
    const parsed = try parseHeaders(allocator, valid_headers);
    defer allocator.free(parsed);

    try std.testing.expectEqual(parsed.len, 4);
    try std.testing.expectEqualSlices(u8, "a", parsed[0].name);
    try std.testing.expectEqualSlices(u8, "b", parsed[0].value);
    try std.testing.expectEqualSlices(u8, "123", parsed[1].name);
    try std.testing.expectEqualSlices(u8, "456", parsed[1].value);
    try std.testing.expectEqualSlices(u8, "key1", parsed[2].name);
    try std.testing.expectEqualSlices(u8, "value1", parsed[2].value);
    try std.testing.expectEqualSlices(u8, "key2", parsed[3].name);
    try std.testing.expectEqualSlices(u8, "value2", parsed[3].value);

    // Blank entries are skipped, and whitespace of any kind around the separators is ignored.
    const blanks = try parseHeaders(allocator, " a=b ,, \t, c\t=\td ,");
    defer allocator.free(blanks);

    try std.testing.expectEqual(2, blanks.len);
    try std.testing.expectEqualSlices(u8, "a", blanks[0].name);
    try std.testing.expectEqualSlices(u8, "b", blanks[0].value);
    try std.testing.expectEqualSlices(u8, "c", blanks[1].name);
    try std.testing.expectEqualSlices(u8, "d", blanks[1].value);

    // A value may be empty, or hold further '=' (a legal W3C Baggage octet).
    const odd_values = try parseHeaders(allocator, "empty=,equation=a=b=c,token=dGVzdA==");
    defer allocator.free(odd_values);

    try std.testing.expectEqual(3, odd_values.len);
    try std.testing.expectEqualSlices(u8, "empty", odd_values[0].name);
    try std.testing.expectEqualSlices(u8, "", odd_values[0].value);
    try std.testing.expectEqualSlices(u8, "a=b=c", odd_values[1].value);
    try std.testing.expectEqualSlices(u8, "dGVzdA==", odd_values[2].value);

    // Values are sent as is, never percent-decoded.
    const encoded = try parseHeaders(allocator, "Authorization=Bearer%20abc,plus=a+b");
    defer allocator.free(encoded);

    try std.testing.expectEqualSlices(u8, "Bearer%20abc", encoded[0].value);
    try std.testing.expectEqualSlices(u8, "a+b", encoded[1].value);

    // An empty key, a missing '=' and the unsupported ';' metadata are invalid.
    const invalid_headers = [_][]const u8{ "=b", "a=b,=c=d", "novalue", "a=b,novalue", "a=b;c", "a=b;c=d", "a;b=c" };
    for (invalid_headers) |header| {
        try std.testing.expectError(ConfigError.InvalidHeadersSyntax, parseHeaders(allocator, header));
    }

    // 150 bytes * 60 == 9000 bytes
    const invalid_too_many_bytes: []const u8 = repeatString(60, "key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA,");
    try std.testing.expectError(ConfigError.InvalidHeadersTooManyBytes, parseHeaders(allocator, invalid_too_many_bytes));

    const invalid_too_many_items: []const u8 = repeatString(65, "key=val,");
    try std.testing.expectError(ConfigError.InvalidHeadersTooManyItems, parseHeaders(allocator, invalid_too_many_items));
}

test "otlp HTTPClient extra headers" {
    const allocator = std.testing.allocator;
    var empty_map = EnvMap.init(allocator);
    defer empty_map.deinit();
    var config = try ConfigOptions.init(allocator, &empty_map);
    defer config.deinit();

    config.headers = "key1=value1,key2=value2";
    const headers = try HTTPClient.extraHeaders(allocator, config);
    defer allocator.free(headers);

    try std.testing.expectEqual(2, headers.len);
    try std.testing.expectEqualSlices(u8, "key1", headers[0].name);
    try std.testing.expectEqualSlices(u8, "value1", headers[0].value);
    try std.testing.expectEqualSlices(u8, "key2", headers[1].name);
    try std.testing.expectEqualSlices(u8, "value2", headers[1].value);
}

test "otlp HTTPClient TLS files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var empty_map = EnvMap.init(allocator);
    defer empty_map.deinit();
    var config = try ConfigOptions.init(allocator, &empty_map);
    defer config.deinit();

    // std.crypto.tls.Client cannot present a client certificate.
    config.tls_opts = .{ .client_certificate_file = "cert.pem", .client_private_key_file = "key.pem" };
    try std.testing.expectError(ConfigError.InvalidTLSOptions, HTTPClient.init(allocator, io, config));

    config.tls_opts = .{ .certificate_file = "missing-ca.pem" };
    try std.testing.expectError(error.FileNotFound, HTTPClient.init(allocator, io, config));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Self-signed, expires in 2126.
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBhTCCASugAwIBAgIUKL7yiPM1y/D+povkCWkPHqY0fPswCgYIKoZIzj0EAwIw
        \\FzEVMBMGA1UEAwwMb3RscC10ZXN0LWNhMCAXDTI2MTIwODE2MTExOVoYDzIxMjYx
        \\MTE0MTYxMTE5WjAXMRUwEwYDVQQDDAxvdGxwLXRlc3QtY2EwWTATBgcqhkjOPQIB
        \\BggqhkjOPQMBBwNCAATaG0VXzPxj8eA0n4x7tTqJR36H9X1d5AtsRr+9vy4ILR4D
        \\IE0e8rQeHaupoVU/DMip2R6KimLWqOu2Ho7smDx+o1MwUTAdBgNVHQ4EFgQUfVpq
        \\ZincYAeKpH4V4qoF13MYCOQwHwYDVR0jBBgwFoAUfVpqZincYAeKpH4V4qoF13MY
        \\COQwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiBmhImsEfR2ecnR
        \\x5h3qGkyDgw/2xYXWx+z0mSK0zn2aQIhAIAvmxqANCHbmkbthPiVfMeoW2kJDsJ7
        \\fwxOiN4yLdK0
        \\-----END CERTIFICATE-----
        \\
    });
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/ca.pem", .{tmp.sub_path});
    defer allocator.free(path);
    config.tls_opts = .{ .certificate_file = path };

    const client = try HTTPClient.init(allocator, io, config);
    defer client.deinit();
    // The file is the only trusted CA: the system roots are never loaded.
    try std.testing.expectEqual(1, client.client.ca_bundle.map.count());
    try std.testing.expect(client.client.now != null);
}

test "otlp exp backoff delay calculation" {
    const config = ExpBackoffconfig{
        .max_retries = 10,
        .base_delay_ms = 5,
        .max_delay_ms = 30000,
    };

    const first_backoff = calculateDelayMillisec(std.testing.io, config.base_delay_ms, config.max_delay_ms, 1);
    const second_backoff = calculateDelayMillisec(std.testing.io, config.base_delay_ms, config.max_delay_ms, 2);

    try std.testing.expect(first_backoff >= 10 and first_backoff <= 12);
    try std.testing.expect(second_backoff >= 20 and second_backoff <= 23);

    try std.testing.expect(second_backoff > first_backoff);
    try std.testing.expect(second_backoff < config.max_delay_ms);
}

// This test is here to allow compiling all the code paths of ExpBackoffRetry struct.
// In itself, it does not provide much value other than ensuring that the code compiles,
// and there is no memory leak.
test "otlp HTTPClient send fails for missing server" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var empty_map = EnvMap.init(allocator);
    defer empty_map.deinit();
    var config = try ConfigOptions.init(allocator, &empty_map);
    defer config.deinit();

    const client = try HTTPClient.init(allocator, io, config);
    defer client.deinit();

    const url = try config.httpUrlForSignal(.metrics, allocator);
    defer allocator.free(url);

    var payload: [1024]u8 = @splat(0);
    const result = client.send(url, &payload);
    try std.testing.expectError(error.ConnectionRefused, result);
}

/// Export the data to the OTLP endpoint using the options configured with ConfigOptions,
/// with those overridden for the signal of the data in their place.
pub fn Export(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: *ConfigOptions,
    otlp_payload: Signal.Data,
) !void {
    var signal_options = options.forSignal(otlp_payload.signal());
    const config = &signal_options;
    const payload = otlp_payload.toOwnedSlice(allocator, config.protocol) catch |err| {
        log.err("failed to encode payload via {t}: {}", .{ config.protocol, err });
        return err;
    };
    defer allocator.free(payload);

    return switch (config.protocol) {
        // FIXME better polymorphism here.
        .http_json, .http_protobuf => blk: {
            const http_client = try HTTPClient.init(allocator, io, config);
            defer http_client.deinit();

            const url = try config.httpUrlForSignal(otlp_payload.signal(), allocator);
            defer allocator.free(url);

            break :blk http_client.send(url, payload);
        },
        .grpc => blk: {
            const target = try config.grpcEndpointForSignal(otlp_payload.signal());
            const headers: []const std.http.Header = if (config.headers) |h| try parseHeaders(allocator, h) else &.{};
            defer allocator.free(headers);

            break :blk grpc_transport.send(allocator, io, otlp_payload.signal().grpcPath(), payload, .{
                .endpoint = target.endpoint,
                .insecure = target.insecure,
                .timeout_sec = config.timeout_sec,
                .headers = headers,
                .compression = switch (config.compression) {
                    .none => .none,
                    .gzip => .gzip,
                },
                .server_root_certificates_filename = if (config.tls_opts) |tls| tls.certificate_file else null,
                .client_certificate_filename = if (config.tls_opts) |tls| tls.client_certificate_file else null,
                .client_private_key_filename = if (config.tls_opts) |tls| tls.client_private_key_file else null,
            });
        },
    } catch |err| {
        // Both retry-related variants are signaling state, not failure: the
        // HTTP transport owns its retry loop ("Enqueued"), while the gRPC
        // transport surfaces a retryable status without retrying itself
        // ("Retryable"). Don't pollute logs with either.
        if (err != ExportError.RequestEnqueuedForRetry and err != ExportError.RetryableStatusCodeInResponse)
            log.err("failed to send payload via {t}: {t}", .{ config.protocol, err });
        return err;
    };
}

pub fn ExportFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    otlp_payload: Signal.Data,
    file: *std.Io.File,
) !void {
    // We always want the JSON format for file export.
    // Single-line output for each entry is concatenated with newline before flushing.
    const payload = otlp_payload.toOwnedSlice(allocator, .http_json) catch |err| {
        log.err("failed to encode payload to JSON: {}", .{err});
        return err;
    };
    defer allocator.free(payload);

    // The caller is expected to hold an open-time advisory lock (e.g. via
    // std.Io.Dir.CreateFileOptions{ .lock = .exclusive }) when concurrent
    // access is possible.  We do NOT lock here because POSIX flock is not
    // ref-counted: an unlock in this function would permanently release the
    // fd-level lock that the caller intended to hold for the file's lifetime.
    const stat = try file.stat(io);
    const offset = stat.size;

    try file.writePositionalAll(io, payload, offset);
    try file.writePositionalAll(io, "\n", offset + payload.len);
    try file.sync(io);
}

test "otlp http_json encodes trace and span IDs as lowercase hex" {
    const allocator = std.testing.allocator;
    const trace_id = [16]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe };
    const span_id = [8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef };
    const parent_span_id = [8]u8{ 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10 };

    var attributes = [_]pbcommon.KeyValue{.{ .key = "bytes", .value = .{ .value = .{ .bytes_value = &span_id } } }};
    var links = [_]pbtrace.Span.Link{.{ .trace_id = &trace_id, .span_id = &span_id }};
    var spans = [_]pbtrace.Span{.{
        .trace_id = &trace_id,
        .span_id = &span_id,
        .parent_span_id = &parent_span_id,
        .attributes = .fromOwnedSlice(&attributes),
        .links = .fromOwnedSlice(&links),
    }};
    var scope_spans = [_]pbtrace.ScopeSpans{.{ .spans = .fromOwnedSlice(&spans) }};
    var resource_spans = [_]pbtrace.ResourceSpans{.{ .scope_spans = .fromOwnedSlice(&scope_spans) }};
    const traces = try (Signal.Data{ .traces = .{ .resource_spans = .fromOwnedSlice(&resource_spans) } }).toOwnedSlice(allocator, .http_json);
    defer allocator.free(traces);

    try std.testing.expectEqual(2, std.mem.count(u8, traces, "\"traceId\":\"0123456789abcdef1032547698badcfe\""));
    try std.testing.expectEqual(2, std.mem.count(u8, traces, "\"spanId\":\"0123456789abcdef\""));
    try std.testing.expect(std.mem.find(u8, traces, "\"parentSpanId\":\"fedcba9876543210\"") != null);
    // Other bytes fields keep the protobuf JSON base64 encoding.
    try std.testing.expect(std.mem.find(u8, traces, "\"bytesValue\":\"ASNFZ4mrze8=\"") != null);

    var log_records = [_]pblogs.LogRecord{
        .{ .trace_id = &trace_id, .span_id = &span_id, .body = .{ .value = .{ .string_value = "\"traceId\":\"AAAA\"" } } },
        // Logs emitted outside a span carry empty IDs, which the protobuf JSON encoding omits.
        .{},
    };
    var scope_logs = [_]pblogs.ScopeLogs{.{ .log_records = .fromOwnedSlice(&log_records) }};
    var resource_logs = [_]pblogs.ResourceLogs{.{ .scope_logs = .fromOwnedSlice(&scope_logs) }};
    const logs = try (Signal.Data{ .logs = .{ .resource_logs = .fromOwnedSlice(&resource_logs) } }).toOwnedSlice(allocator, .http_json);
    defer allocator.free(logs);

    try std.testing.expect(std.mem.find(u8, logs, "\"traceId\":\"0123456789abcdef1032547698badcfe\",\"spanId\":\"0123456789abcdef\"") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, logs, "\"traceId\":"));
    try std.testing.expectEqual(1, std.mem.count(u8, logs, "\"spanId\":"));
    // A key-like sequence inside a string value is left untouched.
    try std.testing.expect(std.mem.find(u8, logs, "\"stringValue\":\"\\\"traceId\\\":\\\"AAAA\\\"\"") != null);
}

// Integration tests
test {
    _ = @import("otlp_test.zig");
}

test "exemplar/otlp JSON exports hexadecimal IDs and original measurement values" {
    const allocator = std.testing.allocator;
    var filtered = [_]pbcommon.KeyValue{.{ .key = "request_id", .value = .{ .value = .{ .string_value = "abc" } } }};
    var samples = [_]pbmetrics.Exemplar{.{
        .value = .{ .as_int = 7 },
        .time_unix_nano = 150,
        .trace_id = &@as([16]u8, @splat(1)),
        .span_id = &@as([8]u8, @splat(2)),
        .filtered_attributes = .fromOwnedSlice(&filtered),
    }};
    var points = [_]pbmetrics.NumberDataPoint{.{ .value = .{ .as_int = 8 }, .exemplars = .fromOwnedSlice(&samples) }};
    const metric = pbmetrics.Metric{ .name = "example", .data = .{ .sum = .{ .data_points = .fromOwnedSlice(&points) } } };
    var metrics = [_]pbmetrics.Metric{metric};
    var scopes = [_]pbmetrics.ScopeMetrics{.{ .metrics = .fromOwnedSlice(&metrics) }};
    var resources = [_]pbmetrics.ResourceMetrics{.{ .scope_metrics = .fromOwnedSlice(&scopes) }};
    const payload = try (Signal.Data{ .metrics = .{ .resource_metrics = .fromOwnedSlice(&resources) } }).toOwnedSlice(allocator, .http_json);
    defer allocator.free(payload);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const resource = parsed.value.object.get("resourceMetrics").?.array.items[0];
    const scope = resource.object.get("scopeMetrics").?.array.items[0];
    const data = scope.object.get("metrics").?.array.items[0].object.get("sum").?;
    const point = data.object.get("dataPoints").?.array.items[0];
    const sample = point.object.get("exemplars").?.array.items[0];
    try std.testing.expectEqualStrings("01010101010101010101010101010101", sample.object.get("traceId").?.string);
    try std.testing.expectEqualStrings("0202020202020202", sample.object.get("spanId").?.string);
    try std.testing.expectEqualStrings("7", sample.object.get("asInt").?.string);
    try std.testing.expectEqualStrings("150", sample.object.get("timeUnixNano").?.string);
    const attribute = sample.object.get("filteredAttributes").?.array.items[0];
    try std.testing.expectEqualStrings("request_id", attribute.object.get("key").?.string);
    try std.testing.expectEqualStrings("abc", attribute.object.get("value").?.object.get("stringValue").?.string);
}
