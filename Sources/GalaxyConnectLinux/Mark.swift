import Foundation
import CGtk

/// The app's mark (the Mac's MenuBarIcon): the computer as an orb, a tilted orbit and the device
/// riding it, solid while one is connected and an outline otherwise. Drawn with cairo on an
/// 18 × 18 grid, y up as in Core Graphics.
enum Mark {
    static func draw(_ cr: OpaquePointer, connected: Bool, size: Double, red: Double = 1, green: Double = 1, blue: Double = 1) {
        cairo_save(cr)
        cairo_scale(cr, size / 18, size / 18)
        cairo_translate(cr, 0, 18)
        cairo_scale(cr, 1, -1)
        // Clear margins are cut out of a group, then the group is painted over what is below.
        cairo_push_group(cr)
        cairo_set_source_rgb(cr, red, green, blue)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)

        let cx = 8.8, cy = 9.6, tilt = 0.38, a = 8.3, b = 2.9, planet = 5.0, moon = 1.9, theta = 0.5
        let dx = cx + cos(theta) * a * cos(tilt) - sin(theta) * b * sin(tilt)
        let dy = cy + cos(theta) * a * sin(tilt) + sin(theta) * b * cos(tilt)

        func orbit(front: Bool) {
            for i in 0...48 {
                let t = (front ? Double.pi : 0) + Double(i) / 48 * .pi
                let x = cos(t) * a, y = sin(t) * b
                let px = cx + x * cos(tilt) - y * sin(tilt), py = cy + x * sin(tilt) + y * cos(tilt)
                if i == 0 { cairo_move_to(cr, px, py) } else { cairo_line_to(cr, px, py) }
            }
        }
        func circle(_ x: Double, _ y: Double, _ r: Double) {
            cairo_new_sub_path(cr)
            cairo_arc(cr, x, y, r, 0, 2 * .pi)
        }
        func clear(_ body: () -> Void) {
            cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR)
            body()
            cairo_set_operator(cr, CAIRO_OPERATOR_OVER)
        }

        // Back of the orbit, then the orb over it with a clear margin.
        cairo_set_line_width(cr, 1.2)
        orbit(front: false)
        cairo_stroke(cr)
        clear { circle(cx, cy, planet + 1.3); cairo_fill(cr) }
        circle(cx, cy, planet)
        cairo_fill(cr)

        // The front of the orbit crosses the orb, set off by a clear outline over the orb only.
        cairo_save(cr)
        circle(cx, cy, planet)
        cairo_clip(cr)
        clear { cairo_set_line_width(cr, 3); orbit(front: true); cairo_stroke(cr) }
        cairo_restore(cr)
        cairo_set_line_width(cr, 1.2)
        orbit(front: true)
        cairo_stroke(cr)

        // The device, with a clear margin.
        clear { circle(dx, dy, moon + 1.2); cairo_fill(cr) }
        if connected {
            circle(dx, dy, moon)
            cairo_fill(cr)
        } else {
            cairo_set_line_width(cr, 1.1)
            circle(dx, dy, moon - 0.55)
            cairo_stroke(cr)
        }
        cairo_pop_group_to_source(cr)
        cairo_paint(cr)
        cairo_restore(cr)
    }

    /// ARGB32 pixels in network byte order, as a StatusNotifierItem's IconPixmap wants them.
    static func pixmap(connected: Bool, size: Int32, light: Bool) -> [UInt8] {
        let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, size, size)!
        defer { cairo_surface_destroy(surface) }
        let cr = cairo_create(surface)!
        let shade = light ? 1.0 : 0.0
        draw(cr, connected: connected, size: Double(size), red: shade, green: shade, blue: shade)
        cairo_destroy(cr)
        cairo_surface_flush(surface)
        let stride = Int(cairo_image_surface_get_stride(surface))
        let data = cairo_image_surface_get_data(surface)!
        var out: [UInt8] = []
        out.reserveCapacity(Int(size * size) * 4)
        for row in 0..<Int(size) {
            for column in 0..<Int(size) {
                // Cairo keeps native-endian 32-bit words; D-Bus wants A, R, G, B bytes.
                let pixel = data.advanced(by: row * stride + column * 4).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }
                out += [UInt8(pixel >> 24), UInt8((pixel >> 16) & 0xFF), UInt8((pixel >> 8) & 0xFF), UInt8(pixel & 0xFF)]
            }
        }
        return out
    }
}

/// A GtkDrawingArea painted by a Swift closure.
func drawing(width: Int32, height: Int32, animated: Bool = false, _ draw: @escaping (OpaquePointer, Double, Double) -> Void) -> Widget {
    final class Painter {
        let draw: (OpaquePointer, Double, Double) -> Void
        init(_ draw: @escaping (OpaquePointer, Double, Double) -> Void) { self.draw = draw }
    }
    let area = gtk_drawing_area_new()!
    gtk_drawing_area_set_content_width(cast(area), width)
    gtk_drawing_area_set_content_height(cast(area), height)
    gc_set_draw(area,
                { context, cr, width, height in
                    Unmanaged<Painter>.fromOpaque(context!).takeUnretainedValue().draw(cr!, Double(width), Double(height))
                },
                { Unmanaged<Painter>.fromOpaque($0!).release() },
                Unmanaged.passRetained(Painter(draw)).toOpaque())
    if animated { gc_animate(area) }
    return area
}

/// A widget drawn through GtkSnapshot (on the GPU) by a Swift closure.
func painted(animated: Bool = false, _ draw: @escaping (Snap, Double, Double) -> Void) -> Widget {
    final class Painter {
        let draw: (Snap, Double, Double) -> Void
        init(_ draw: @escaping (Snap, Double, Double) -> Void) { self.draw = draw }
    }
    let widget = gc_canvas_new({ context, snapshot, width, height in
                                   Unmanaged<Painter>.fromOpaque(context!).takeUnretainedValue().draw(Snap(snapshot: snapshot!), width, height)
                               },
                               { Unmanaged<Painter>.fromOpaque($0!).release() },
                               Unmanaged.passRetained(Painter(draw)).toOpaque())!
    if animated { gc_animate(widget) }
    return widget
}

/// The mark on its dark orb with a blue-violet rim, at title-bar size (the Mac's AppMark).
func appMark() -> Widget {
    drawing(width: 22, height: 22) { cr, width, height in
        let r = min(width, height) / 2
        cairo_arc(cr, width / 2, height / 2, r, 0, 2 * .pi)
        cairo_set_source_rgb(cr, 0.04, 0.04, 0.08)
        cairo_fill(cr)
        let rim = cairo_pattern_create_linear(0, 0, width, height)!
        cairo_pattern_add_color_stop_rgb(rim, 0, 0.25, 0.45, 1)
        cairo_pattern_add_color_stop_rgb(rim, 0.5, 0.55, 0.38, 0.98)
        cairo_pattern_add_color_stop_rgb(rim, 1, 0.25, 0.45, 1)
        cairo_set_source(cr, rim)
        cairo_set_line_width(cr, 1.5)
        cairo_arc(cr, width / 2, height / 2, r - 0.75, 0, 2 * .pi)
        cairo_stroke(cr)
        cairo_pattern_destroy(rim)
        cairo_translate(cr, (width - 14) / 2, (height - 14) / 2)
        Mark.draw(cr, connected: true, size: 14)
    }
}
