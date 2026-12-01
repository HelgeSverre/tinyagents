const std = @import("std");
const c = @import("c.zig");

pub const PROMPT_CODER = @embedFile("prompts/coder.md");
pub const PROMPT_PLANNER = @embedFile("prompts/planner.md");
pub const PROMPT_EXPLORER = @embedFile("prompts/explorer.md");

pub const AgentKind = enum {
    explorer,
    planner,
    coder,

    pub fn name(self: AgentKind) []const u8 {
        return switch (self) {
            .explorer => "explorer",
            .planner => "planner",
            .coder => "coder",
        };
    }

    pub fn fromStr(s: []const u8) ?AgentKind {
        if (std.mem.eql(u8, s, "explorer")) return .explorer;
        if (std.mem.eql(u8, s, "planner")) return .planner;
        if (std.mem.eql(u8, s, "coder")) return .coder;
        return null;
    }

    pub fn promptTemplate(self: AgentKind) []const u8 {
        return switch (self) {
            .explorer => PROMPT_EXPLORER,
            .planner => PROMPT_PLANNER,
            .coder => PROMPT_CODER,
        };
    }

    pub fn defaultModel(self: AgentKind, prov: ProviderKind) []const u8 {
        return switch (prov) {
            .openai => "gpt-6-luna",
            .anthropic => switch (self) {
                .explorer => "claude-haiku-5-5",
                .planner, .coder => "claude-opus-5-5",
            },
        };
    }

    pub fn envProviderVar(self: AgentKind) [:0]const u8 {
        return switch (self) {
            .explorer => "TINYAGENT_EXPLORER_PROVIDER",
            .planner => "TINYAGENT_PLANNER_PROVIDER",
            .coder => "TINYAGENT_CODER_PROVIDER",
        };
    }

    pub fn envModelVar(self: AgentKind) [:0]const u8 {
        return switch (self) {
            .explorer => "TINYAGENT_EXPLORER_MODEL",
            .planner => "TINYAGENT_PLANNER_MODEL",
            .coder => "TINYAGENT_CODER_MODEL",
        };
    }
};

pub const ProviderKind = enum {
    openai,
    anthropic,

    pub fn name(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "openai",
            .anthropic => "anthropic",
        };
    }

    pub fn fromStr(s: []const u8) ?ProviderKind {
        if (std.mem.eql(u8, s, "openai")) return .openai;
        if (std.mem.eql(u8, s, "anthropic")) return .anthropic;
        return null;
    }

    pub fn keyEnvVar(self: ProviderKind) [:0]const u8 {
        return switch (self) {
            .openai => "OPENAI_API_KEY",
            .anthropic => "ANTHROPIC_API_KEY",
        };
    }
};

pub const AgentConfig = struct {
    provider: ProviderKind,
    model: []const u8,
};

pub const Config = struct {
    explorer: AgentConfig,
    planner: AgentConfig,
    coder: AgentConfig,
    openai_base_url: []const u8,
    anthropic_base_url: []const u8,
    openai_api_key: ?[]const u8,
    anthropic_api_key: ?[]const u8,
    openai_reasoning_effort: ?[]const u8, // null = omit field
    context_window: i64,
    idle_timeout_s: i64,
    home_dir: []u8,
    sessions_dir: []u8,

    pub fn forAgent(self: *const Config, kind: AgentKind) AgentConfig {
        return switch (kind) {
            .explorer => self.explorer,
            .planner => self.planner,
            .coder => self.coder,
        };
    }

    pub fn apiKey(self: *const Config, prov: ProviderKind) ?[]const u8 {
        return switch (prov) {
            .openai => self.openai_api_key,
            .anthropic => self.anthropic_api_key,
        };
    }

    pub fn baseUrl(self: *const Config, prov: ProviderKind) []const u8 {
        return switch (prov) {
            .openai => self.openai_base_url,
            .anthropic => self.anthropic_base_url,
        };
    }

    /// Validate that every provider resolved by any agent has an API key set.
    /// Returns error message string (static/descriptive) if missing.
    pub fn checkKeys(self: *const Config) ?[]const u8 {
        const agents = [_]AgentConfig{ self.explorer, self.planner, self.coder };
        for (agents) |ac| {
            if (self.apiKey(ac.provider) == null) {
                return switch (ac.provider) {
                    .openai => "error: OPENAI_API_KEY is not set",
                    .anthropic => "error: ANTHROPIC_API_KEY is not set",
                };
            }
        }
        return null;
    }

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        alloc.free(self.home_dir);
        alloc.free(self.sessions_dir);
    }
};

fn stripTrailingSlash(url: []const u8) []const u8 {
    if (url.len > 0 and url[url.len - 1] == '/') return url[0 .. url.len - 1];
    return url;
}

fn resolveAgentConfig(kind: AgentKind) !AgentConfig {
    const prov_var = kind.envProviderVar();
    var prov: ProviderKind = .openai;
    if (c.getEnv(prov_var)) |s| {
        prov = ProviderKind.fromStr(s) orelse {
            c.printStderr("error: unknown provider '{s}' in {s}\n", .{ s, prov_var });
            return error.InvalidProvider;
        };
    } else if (c.getEnv("TINYAGENT_PROVIDER")) |s| {
        prov = ProviderKind.fromStr(s) orelse {
            c.printStderr("error: unknown provider '{s}' in TINYAGENT_PROVIDER\n", .{s});
            return error.InvalidProvider;
        };
    }

    const model = c.getEnv(kind.envModelVar()) orelse
        c.getEnv("TINYAGENT_MODEL") orelse
        kind.defaultModel(prov);

    return .{ .provider = prov, .model = model };
}

pub fn loadConfig(alloc: std.mem.Allocator) !Config {
    const explorer = try resolveAgentConfig(.explorer);
    const planner = try resolveAgentConfig(.planner);
    const coder = try resolveAgentConfig(.coder);

    const openai_base = stripTrailingSlash(c.getEnv("OPENAI_BASE_URL") orelse "https://api.openai.com/v1");
    const anthropic_base = stripTrailingSlash(c.getEnv("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com");

    const reasoning_effort: ?[]const u8 = blk: {
        if (c.getEnvRaw("OPENAI_REASONING_EFFORT")) |raw_val| {
            if (raw_val.len == 0) break :blk null;
            break :blk raw_val;
        }
        break :blk "none";
    };

    const ctx_win: i64 = blk: {
        if (c.getEnv("TINYAGENT_CONTEXT_WINDOW")) |s| {
            if (std.fmt.parseInt(i64, s, 10)) |v| {
                if (v > 0) break :blk v;
            } else |_| {}
        }
        break :blk 1_000_000;
    };

    const idle_s: i64 = blk: {
        if (c.getEnv("TINYAGENT_IDLE_TIMEOUT")) |s| {
            if (std.fmt.parseInt(i64, s, 10)) |v| {
                if (v > 0) break :blk v;
            } else |_| {}
        }
        break :blk 120;
    };

    const home = try c.getHome(alloc);
    errdefer alloc.free(home);
    const sessions = try std.fmt.allocPrint(alloc, "{s}/.tinyagent/sessions", .{home});

    return .{
        .explorer = explorer,
        .planner = planner,
        .coder = coder,
        .openai_base_url = openai_base,
        .anthropic_base_url = anthropic_base,
        .openai_api_key = c.getEnv("OPENAI_API_KEY"),
        .anthropic_api_key = c.getEnv("ANTHROPIC_API_KEY"),
        .openai_reasoning_effort = reasoning_effort,
        .context_window = ctx_win,
        .idle_timeout_s = idle_s,
        .home_dir = home,
        .sessions_dir = sessions,
    };
}

pub const Usage = struct {
    in_tokens: i64 = 0,
    out_tokens: i64 = 0,
    cache_read: i64 = 0,

    pub fn total(self: Usage) i64 {
        return self.in_tokens + self.out_tokens;
    }
};

pub const ToolCall = struct {
    call_id: []const u8,
    name: []const u8,
    input_json: []const u8, // raw JSON object string
};

pub const ToolResult = struct {
    content: []u8,
    is_error: bool = false,
    truncated: bool = false,
    original_bytes: usize = 0,

    pub fn deinit(self: *ToolResult, alloc: std.mem.Allocator) void {
        alloc.free(self.content);
    }
};

pub const TurnOutcome = enum {
    end_turn,
    max_tokens,
    loop_cap,
    cancelled,
    provider_error,
};
