//! One straight circular band, in millimetres. Only the preview tessellates.
const std = @import("std");
const Io = std.Io;

pub fn build(gpa: std.mem.Allocator, io: Io, out: *Io.Writer, inner_diameter: f64, radial_thickness: f64, width: f64, path: []const u8) !void {
    const inner = inner_diameter / 2;
    const outer = inner + radial_thickness;
    // Factor the difference of squares to avoid cancellation for thin walls.
    const volume = std.math.pi * radial_thickness * (inner_diameter + radial_thickness) * width;
    if (!(inner > 0 and outer > inner and width > 0 and volume > 0 and
        std.math.isFinite(2 * outer) and std.math.isFinite(volume))) return error.InvalidDimensions;
    const ext = std.fs.path.extension(path);
    if ((!std.ascii.eqlIgnoreCase(ext, ".step") and !std.ascii.eqlIgnoreCase(ext, ".stp")) or
        !std.unicode.utf8ValidateSlice(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidFileName;

    var data: Io.Writer.Allocating = .init(gpa);
    defer data.deinit();
    const w = &data.writer;
    try header(w, io, std.fs.path.basename(path));
    var numbers: [3][330]u8 = undefined;
    try w.print(model, .{ try real(&numbers[0], inner), try real(&numbers[1], outer), try real(&numbers[2], width) });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data.written(), .flags = .{ .exclusive = true } });
    try std.json.Stringify.value(.{
        .path = path,
        .units = "mm",
        .inner_diameter = inner_diameter,
        .radial_thickness = radial_thickness,
        .width = width,
        .outer_diameter = 2 * outer,
        .volume_mm3 = volume,
    }, .{}, out);
}

// Part 21 REAL literals require a decimal point even for whole millimetres.
fn real(buf: []u8, value: f64) ![]const u8 {
    const s = try std.fmt.bufPrint(buf, "{d}", .{value});
    if (std.mem.indexOfScalar(u8, s, '.') != null) return s;
    buf[s.len] = '.';
    return buf[0 .. s.len + 1];
}

fn header(w: *Io.Writer, io: Io, name: []const u8) !void {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, Io.Clock.real.now(io).toSeconds())) };
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    try w.writeAll(
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('Straight circular band, AP214'),'2;1');
        \\FILE_NAME('
    );
    // Use a portable exchange name if the basename needs extended encoding.
    for (name) |c| {
        if (!std.ascii.isPrint(c)) {
            try w.writeAll("band.step");
            break;
        }
    } else {
        for (name) |c| {
            if (c == '\'' or c == '\\') try w.writeByte(c);
            try w.writeByte(c);
        }
    }
    try w.print(
        \\','{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z',('Cinnamon'),('Cinnamon'),'Cinnamon STEP writer','Cinnamon','');
        \\FILE_SCHEMA(('AUTOMOTIVE_DESIGN {{ 1 0 10303 214 1 1 1 1 }}'));
        \\ENDSEC;
        \\DATA;
        \\
    , .{ day.year, @backingInt(month.month), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute() });
}

// Split each circle at ±X. Both half-cylinder faces use the same analytic
// surface; the shared axial edges keep periodic seam cuts off the cap rims.
// #40..43 run from +X to -X about +Z, #50..53 complete the circles.
const model =
    \\#1=APPLICATION_CONTEXT('automotive design');
    \\#2=APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#1);
    \\#3=PRODUCT_CONTEXT('',#1,'mechanical');
    \\#4=PRODUCT('BAND','Straight circular band','Solid annular band',(#3));
    \\#5=PRODUCT_DEFINITION_FORMATION('1','',#4);
    \\#6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');
    \\#7=PRODUCT_DEFINITION('design','',#5,#6);
    \\#8=PRODUCT_DEFINITION_SHAPE('','',#7);
    \\#9=SHAPE_DEFINITION_REPRESENTATION(#8,#10);
    \\#10=ADVANCED_BREP_SHAPE_REPRESENTATION('Straight circular band',(#11,#24),#17);
    \\#11=MANIFOLD_SOLID_BREP('Straight circular band',#12);
    \\#12=CLOSED_SHELL('',(#60,#160,#70,#170,#80,#90));
    \\#13=(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.));
    \\#14=(NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.));
    \\#15=(NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT());
    \\#16=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-7),#13,'distance_accuracy_value','');
    \\#17=(GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#16)) GLOBAL_UNIT_ASSIGNED_CONTEXT((#13,#14,#15)) REPRESENTATION_CONTEXT('Band','3D'));
    \\#18=PRODUCT_RELATED_PRODUCT_CATEGORY('part',$,(#4));
    \\#20=DIRECTION('',(0.,0.,1.));
    \\#21=DIRECTION('',(1.,0.,0.));
    \\#22=CARTESIAN_POINT('',(0.,0.,0.));
    \\#23=CARTESIAN_POINT('',(0.,0.,{2s}));
    \\#24=AXIS2_PLACEMENT_3D('',#22,#20,#21);
    \\#25=AXIS2_PLACEMENT_3D('',#23,#20,#21);
    \\#26=CARTESIAN_POINT('',({0s},0.,0.));
    \\#27=CARTESIAN_POINT('',({0s},0.,{2s}));
    \\#28=CARTESIAN_POINT('',({1s},0.,0.));
    \\#29=CARTESIAN_POINT('',({1s},0.,{2s}));
    \\#30=VERTEX_POINT('',#26);
    \\#31=VERTEX_POINT('',#27);
    \\#32=VERTEX_POINT('',#28);
    \\#33=VERTEX_POINT('',#29);
    \\#34=CIRCLE('',#24,{0s});
    \\#35=CIRCLE('',#25,{0s});
    \\#36=CIRCLE('',#24,{1s});
    \\#37=CIRCLE('',#25,{1s});
    \\#126=CARTESIAN_POINT('',(-{0s},0.,0.));
    \\#127=CARTESIAN_POINT('',(-{0s},0.,{2s}));
    \\#128=CARTESIAN_POINT('',(-{1s},0.,0.));
    \\#129=CARTESIAN_POINT('',(-{1s},0.,{2s}));
    \\#130=VERTEX_POINT('',#126);
    \\#131=VERTEX_POINT('',#127);
    \\#132=VERTEX_POINT('',#128);
    \\#133=VERTEX_POINT('',#129);
    \\#40=EDGE_CURVE('',#30,#130,#34,.T.);
    \\#41=EDGE_CURVE('',#31,#131,#35,.T.);
    \\#42=EDGE_CURVE('',#32,#132,#36,.T.);
    \\#43=EDGE_CURVE('',#33,#133,#37,.T.);
    \\#50=EDGE_CURVE('',#130,#30,#34,.T.);
    \\#51=EDGE_CURVE('',#131,#31,#35,.T.);
    \\#52=EDGE_CURVE('',#132,#32,#36,.T.);
    \\#53=EDGE_CURVE('',#133,#33,#37,.T.);
    \\#55=LINE('',#126,#44);
    \\#56=LINE('',#128,#44);
    \\#57=EDGE_CURVE('',#130,#131,#55,.T.);
    \\#58=EDGE_CURVE('',#132,#133,#56,.T.);
    \\#44=VECTOR('',#20,1.);
    \\#45=LINE('',#26,#44);
    \\#46=LINE('',#28,#44);
    \\#47=EDGE_CURVE('',#30,#31,#45,.T.);
    \\#48=EDGE_CURVE('',#32,#33,#46,.T.);
    \\#60=ADVANCED_FACE('Bore',(#61),#67,.F.);
    \\#61=FACE_OUTER_BOUND('',#62,.T.);
    \\#62=EDGE_LOOP('',(#63,#64,#65,#66));
    \\#63=ORIENTED_EDGE('',*,*,#40,.F.);
    \\#64=ORIENTED_EDGE('',*,*,#47,.T.);
    \\#65=ORIENTED_EDGE('',*,*,#41,.T.);
    \\#66=ORIENTED_EDGE('',*,*,#57,.F.);
    \\#160=ADVANCED_FACE('Bore',(#161),#67,.F.);
    \\#161=FACE_OUTER_BOUND('',#162,.T.);
    \\#162=EDGE_LOOP('',(#163,#164,#165,#166));
    \\#163=ORIENTED_EDGE('',*,*,#50,.F.);
    \\#164=ORIENTED_EDGE('',*,*,#57,.T.);
    \\#165=ORIENTED_EDGE('',*,*,#51,.T.);
    \\#166=ORIENTED_EDGE('',*,*,#47,.F.);
    \\#67=CYLINDRICAL_SURFACE('',#24,{0s});
    \\#70=ADVANCED_FACE('Outside',(#71),#77,.T.);
    \\#71=FACE_OUTER_BOUND('',#72,.T.);
    \\#72=EDGE_LOOP('',(#73,#74,#75,#76));
    \\#73=ORIENTED_EDGE('',*,*,#42,.T.);
    \\#74=ORIENTED_EDGE('',*,*,#58,.T.);
    \\#170=ADVANCED_FACE('Outside',(#171),#77,.T.);
    \\#171=FACE_OUTER_BOUND('',#172,.T.);
    \\#172=EDGE_LOOP('',(#173,#174,#175,#176));
    \\#173=ORIENTED_EDGE('',*,*,#52,.T.);
    \\#174=ORIENTED_EDGE('',*,*,#48,.T.);
    \\#175=ORIENTED_EDGE('',*,*,#53,.F.);
    \\#176=ORIENTED_EDGE('',*,*,#58,.F.);
    \\#75=ORIENTED_EDGE('',*,*,#43,.F.);
    \\#76=ORIENTED_EDGE('',*,*,#48,.F.);
    \\#77=CYLINDRICAL_SURFACE('',#24,{1s});
    \\#183=ORIENTED_EDGE('',*,*,#52,.F.);
    \\#186=ORIENTED_EDGE('',*,*,#50,.T.);
    \\#193=ORIENTED_EDGE('',*,*,#53,.T.);
    \\#196=ORIENTED_EDGE('',*,*,#51,.F.);
    \\#80=ADVANCED_FACE('Bottom',(#81,#84),#87,.F.);
    \\#81=FACE_OUTER_BOUND('',#82,.T.);
    \\#82=EDGE_LOOP('',(#83,#183));
    \\#83=ORIENTED_EDGE('',*,*,#42,.F.);
    \\#84=FACE_BOUND('',#85,.T.);
    \\#85=EDGE_LOOP('',(#86,#186));
    \\#86=ORIENTED_EDGE('',*,*,#40,.T.);
    \\#87=PLANE('',#24);
    \\#90=ADVANCED_FACE('Top',(#91,#94),#97,.T.);
    \\#91=FACE_OUTER_BOUND('',#92,.T.);
    \\#92=EDGE_LOOP('',(#93,#193));
    \\#93=ORIENTED_EDGE('',*,*,#43,.T.);
    \\#94=FACE_BOUND('',#95,.T.);
    \\#95=EDGE_LOOP('',(#96,#196));
    \\#96=ORIENTED_EDGE('',*,*,#41,.F.);
    \\#97=PLANE('',#25);
    \\ENDSEC;
    \\END-ISO-10303-21;
    \\
;

test "band reimports as a complete, closed, measurable STEP solid" {
    const cad = @import("tui").cad;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/band.step";
    var buf: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try build(t.allocator, t.io, &out, 18.25, 1.875, 5, path);
    try t.expectError(error.PathAlreadyExists, build(t.allocator, t.io, &out, 10, 1, 2, path));
    try t.expect(std.mem.endsWith(u8, out.buffered(), "}"));
    const report = try std.json.parseFromSlice(struct { volume_mm3: f64 }, t.allocator, out.buffered(), .{ .ignore_unknown_fields = true });
    defer report.deinit();
    try t.expectApproxEqRel(@as(f64, std.math.pi * (121 - 9.125 * 9.125) * 5), report.value.volume_mm3, 1e-14);

    const bytes = try tmp.dir.readFileAlloc(t.io, "band.step", t.allocator, .limited(16384));
    defer t.allocator.free(bytes);
    try t.expect(cad.completeStep(bytes));
    try t.expect(std.mem.indexOf(u8, bytes, "FILE_NAME('band.step','") != null);
    try t.expect(std.mem.indexOf(u8, bytes, "SI_UNIT(.MILLI.,.METRE.)") != null);
    try t.expectEqual(2, std.mem.count(u8, bytes, "CYLINDRICAL_SURFACE("));
    try t.expectEqual(4, std.mem.count(u8, bytes, "CIRCLE("));
    var scene = try cad.load(t.allocator, bytes, null);
    defer scene.deinit();
    const m = &scene.geometry;
    const raster = try m.render(t.allocator, 240, 160);
    defer t.allocator.free(raster.rgba);
    try t.expectEqual(0, raster.skipped_faces);
    const ring = try cad.ring.measure(t.allocator, m);
    try t.expectApproxEqAbs(18.25, ring.inner_diameter, 1e-8);
    try t.expectApproxEqAbs(1.875, ring.radial_thickness, 1e-8);
    try t.expectApproxEqAbs(5, ring.axial_width, 1e-8);
    const mesh = try cad.inspection.inspect(t.allocator, m);
    try t.expectEqual(0, mesh.boundary_edges);
    try t.expectEqual(0, mesh.nonmanifold_edges);
    try t.expectEqual(0, mesh.winding_conflicts);
    try t.expectApproxEqRel(report.value.volume_mm3, mesh.volume orelse return error.OpenBand, 0.01);
}

test "band rejects invalid and unrepresentable dimensions before writing" {
    const t = std.testing;
    var out = Io.Writer.fixed(&.{});
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64), 1e300 }) |bad| {
        try t.expectError(error.InvalidDimensions, build(t.allocator, t.io, &out, bad, 2, 5, ""));
        try t.expectError(error.InvalidDimensions, build(t.allocator, t.io, &out, 18, bad, 5, ""));
    }
    try t.expectError(error.InvalidDimensions, build(t.allocator, t.io, &out, 18, 2, 0, ""));
    try t.expectError(error.InvalidFileName, build(t.allocator, t.io, &out, 18, 2, 5, "band.stl"));
}
