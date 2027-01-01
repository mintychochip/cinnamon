const std = @import("std");
const mesh = @import("mesh.zig");

pub const Material = struct {
    metallic: f64 = 0,
    roughness: f64 = 0.55,
    alpha: f64 = 1,
    alpha_mode: enum { @"opaque", mask, blend } = .mask,
    alpha_cutoff: f64 = 0.5,
    normal_texture: ?u32 = null,
    normal_scale: f64 = 1,
    metallic_roughness_texture: ?u32 = null,

    pub fn opacity(mat: Material, tex_alpha: u8) u8 {
        const a = mat.alpha * @as(f64, @floatFromInt(tex_alpha));
        return switch (mat.alpha_mode) {
            .@"opaque" => 255,
            .mask => if (a >= mat.alpha_cutoff * 255) 255 else 0,
            .blend => @intFromFloat(@round(a)),
        };
    }

    pub fn validate(mat: Material, textures: usize) mesh.Error!void {
        for ([_]f64{ mat.metallic, mat.roughness, mat.alpha }) |v| {
            if (!(v >= 0 and v <= 1)) return error.InvalidCad;
        }
        if (!(mat.alpha_cutoff >= 0 and std.math.isFinite(mat.alpha_cutoff)) or !(@abs(mat.normal_scale) <= 1e6)) return error.InvalidCad;
        for ([_]?u32{ mat.normal_texture, mat.metallic_roughness_texture }) |id| {
            if (id != null and id.? >= textures) return error.InvalidCad;
        }
    }

    /// Wavefront dissolve, transparency, Phong exponent and PBR extensions.
    pub fn mtl(mat: *Material, key: []const u8, value: []const u8) void {
        const eql = std.mem.eql;
        if (!(eql(u8, key, "Pm") or eql(u8, key, "Pr") or eql(u8, key, "Ns") or eql(u8, key, "d") or eql(u8, key, "Tr"))) return;
        var tokens = std.mem.tokenizeAny(u8, value, " \t");
        const v = std.fmt.parseFloat(f64, tokens.next() orelse return) catch return;
        if (!std.math.isFinite(v) or v < 0) return;
        if (eql(u8, key, "Ns")) {
            mat.roughness = @sqrt(2 / (v + 2));
        } else if (v > 1) return else if (eql(u8, key, "Pm")) {
            mat.metallic = v;
        } else if (eql(u8, key, "Pr")) {
            mat.roughness = v;
        } else {
            mat.alpha = if (eql(u8, key, "Tr")) 1 - v else v;
            mat.alpha_mode = .blend;
        }
    }
};

test "MTL preview factors" {
    var mat: Material = .{};
    mat.mtl("Tr", "0.75");
    mat.mtl("Ns", "6");
    mat.mtl("Pm", "1");
    mat.mtl("Pr", "nan");
    try std.testing.expect(mat.alpha_mode == .blend and mat.alpha == 0.25 and mat.roughness == 0.5 and mat.metallic == 1);
}

const Vec = mesh.Vec;
const add = mesh.add;
const sub = mesh.sub;
const mul = mesh.mul;
const dot = mesh.dot;
const unit = mesh.unit;

/// Derive the tangent frame from projected edges (the orthographic view
/// has uniform scale). Preserve mirrored UVs independently of winding.
pub const Frame = struct {
    tangent: Vec,
    bitangent: Vec,

    pub fn init(a: Vec, b: Vec, c: Vec, uv: [3][2]f64) ?Frame {
        const du = uv[1][0] - uv[0][0];
        const dv = uv[1][1] - uv[0][1];
        const eu = uv[2][0] - uv[0][0];
        const ev = uv[2][1] - uv[0][1];
        const det = du * ev - dv * eu;
        if (@abs(det) < 1e-12) return null;
        const ab = sub(b, a);
        const ac = sub(c, a);
        return .{
            .tangent = mul(sub(mul(ab, ev), mul(ac, dv)), std.math.sign(det)),
            .bitangent = mul(sub(mul(ac, du), mul(ab, eu)), std.math.sign(det)),
        };
    }

    pub fn perturb(frame: Frame, normal: Vec, pixel: [4]u8, scale: f64) Vec {
        const n = facing(normal);
        const t = unit(sub(frame.tangent, mul(n, dot(frame.tangent, n))));
        const b = mesh.cross(n, t);
        const x = (channel(pixel[0]) * 2 - 1) * scale;
        const y = (channel(pixel[1]) * 2 - 1) * scale * std.math.sign(dot(b, frame.bitangent));
        return add(add(mul(t, x), mul(b, y)), mul(n, channel(pixel[2]) * 2 - 1));
    }
};

fn facing(normal: Vec) Vec {
    const n = unit(normal);
    return if (n[2] < 0) mul(n, -1) else n;
}

pub fn channel(c: u8) f64 {
    return @as(f64, @floatFromInt(c)) / 255;
}

/// Analytic studio: cool sky, warm floor and a bright softbox. Roughness
/// broadens the reflection; metals tint it instead of scattering diffuse light.
pub fn shade(normal: Vec, color: mesh.Color, metallic: f64, roughness: f64, alpha: u8) [4]u8 {
    const n = facing(normal);
    const key = comptime unit(.{ -0.45, -0.7, 0.75 });
    const reflected = sub(mul(n, 2 * n[2]), .{ 0, 0, 1 });
    const sky = std.math.clamp(0.5 - reflected[1] / (0.15 + 2 * roughness), 0, 1);
    const blur = roughness * roughness;
    const width = 0.035 + 0.45 * blur;
    const lobe = width / (width + 1 - dot(reflected, key));
    const highlight = 4 * lobe * lobe / (1 + 8 * blur);
    const rim = 1 - n[2];
    const fresnel = rim * rim * rim * rim * rim;
    const diffuse = 0.28 - 0.1 * n[1] + 0.65 * @max(0, dot(n, key));
    var out: [4]u8 = .{ 0, 0, 0, alpha };
    for (out[0..3], color, Vec{ 0.23, 0.19, 0.17 }, Vec{ 0.68, 0.81, 1 }) |*dest, c, floor, ceiling| {
        const base = channel(c) * channel(c);
        const f0 = 0.04 * (1 - metallic) + base * metallic;
        const specular = f0 + (1 - f0) * fresnel;
        const env = floor + (ceiling - floor) * sky + highlight;
        const light = base * diffuse * (1 - metallic) * (1 - specular) + env * specular;
        dest.* = @intFromFloat(255 * @sqrt(@min(1, light)));
    }
    return out;
}

/// Source-over on the renderer's straight-alpha samples.
pub fn over(src: [4]u8, dst: [4]u8) [4]u8 {
    if (dst[3] == 0 or src[3] == 255) return src;
    const a = @as(u32, src[3]) * 255;
    const b = @as(u32, dst[3]) * (255 - src[3]);
    var out: [4]u8 = undefined;
    for (out[0..3], src[0..3], dst[0..3]) |*o, s, d| o.* = @intCast((s * a + d * b) / (a + b));
    out[3] = @intCast((a + b + 127) / 255);
    return out;
}
