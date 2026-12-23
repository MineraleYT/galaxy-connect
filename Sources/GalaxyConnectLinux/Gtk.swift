import Foundation
import CGtk

/// A thin layer over GTK 4's C API: widgets as plain pointers, signals as closures.
/// Main thread only, like GTK itself.
typealias Widget = UnsafeMutablePointer<GtkWidget>

/// Reinterprets a GTK object pointer as another type in its class chain (GTK_BOX(w) and friends).
func cast<T>(_ pointer: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<T> {
    pointer!.assumingMemoryBound(to: T.self)
}

/// The same, for GTK types whose struct is private (most widgets): Swift sees those as opaque.
func cast(_ pointer: UnsafeMutableRawPointer?) -> OpaquePointer { OpaquePointer(pointer!) }

/// GObject functions take gpointer; GTK objects with private structs come as OpaquePointer.
func raw(_ pointer: OpaquePointer?) -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(pointer) }

private final class Callback {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// Connects `signal` on `object` to `action`. `arity` is how many arguments the signal passes before
/// user data: 0 (clicked), 1 (notify::…), 2 for a handler returning TRUE (close-request), 3 for a click gesture.
func on(_ object: UnsafeMutableRawPointer?, _ signal: String, arity: Int32 = 0, _ action: @escaping () -> Void) {
    let context = Unmanaged.passRetained(Callback(action)).toOpaque()
    gc_connect(object, signal, arity,
               { Unmanaged<Callback>.fromOpaque($0!).takeUnretainedValue().run() },
               { Unmanaged<Callback>.fromOpaque($0!).release() },
               context)
}

func on(_ object: OpaquePointer?, _ signal: String, arity: Int32 = 0, _ action: @escaping () -> Void) {
    on(raw(object), signal, arity: arity, action)
}

extension UnsafeMutablePointer where Pointee == GtkWidget {
    @discardableResult func css(_ classes: String...) -> Widget {
        for name in classes where !name.isEmpty { gtk_widget_add_css_class(self, name) }
        return self
    }

    @discardableResult func tooltip(_ text: String) -> Widget {
        gtk_widget_set_tooltip_text(self, text)
        return self
    }

    @discardableResult func expand(h: Bool = false, v: Bool = false) -> Widget {
        gtk_widget_set_hexpand(self, h ? 1 : 0)
        gtk_widget_set_vexpand(self, v ? 1 : 0)
        return self
    }

    @discardableResult func align(h: GtkAlign? = nil, v: GtkAlign? = nil) -> Widget {
        if let h { gtk_widget_set_halign(self, h) }
        if let v { gtk_widget_set_valign(self, v) }
        return self
    }

    @discardableResult func size(width: Int32 = -1, height: Int32 = -1) -> Widget {
        gtk_widget_set_size_request(self, width, height)
        return self
    }

    @discardableResult func margins(top: Int32 = 0, bottom: Int32 = 0, start: Int32 = 0, end: Int32 = 0) -> Widget {
        gtk_widget_set_margin_top(self, top)
        gtk_widget_set_margin_bottom(self, bottom)
        gtk_widget_set_margin_start(self, start)
        gtk_widget_set_margin_end(self, end)
        return self
    }

    @discardableResult func sensitive(_ on: Bool) -> Widget {
        gtk_widget_set_sensitive(self, on ? 1 : 0)
        return self
    }

    @discardableResult func visible(_ on: Bool) -> Widget {
        gtk_widget_set_visible(self, on ? 1 : 0)
        return self
    }
}

func box(_ orientation: GtkOrientation, spacing: Int32 = 0, _ children: [Widget?] = []) -> Widget {
    let box = gtk_box_new(orientation, spacing)!
    for case let child? in children { gtk_box_append(cast(box), child) }
    return box
}

func vbox(spacing: Int32 = 0, _ children: [Widget?] = []) -> Widget { box(GTK_ORIENTATION_VERTICAL, spacing: spacing, children) }
func hbox(spacing: Int32 = 0, _ children: [Widget?] = []) -> Widget { box(GTK_ORIENTATION_HORIZONTAL, spacing: spacing, children) }

func append(_ parent: Widget, _ child: Widget) { gtk_box_append(cast(parent), child) }

/// Removes every child of a box.
func clear(_ parent: Widget) {
    while let child = gtk_widget_get_first_child(parent) { gtk_box_remove(cast(parent), child) }
}

func spacer() -> Widget { vbox().expand(h: true, v: true) }

/// Text shown as given (never markup), aligned left.
func label(_ text: String, _ classes: String..., wrap: Bool = false, lines: Int32 = 0) -> Widget {
    let label = gtk_label_new(nil)!
    gtk_label_set_text(cast(label), text)
    gtk_label_set_xalign(cast(label), 0)
    if wrap {
        gtk_label_set_wrap(cast(label), 1)
        gtk_label_set_wrap_mode(cast(label), PANGO_WRAP_WORD_CHAR)
        // Wrapping labels otherwise ask for their whole text's width.
        gtk_label_set_width_chars(cast(label), 1)
    }
    if lines > 0 {
        gtk_label_set_lines(cast(label), lines)
        gtk_label_set_ellipsize(cast(label), PANGO_ELLIPSIZE_END)
    }
    for name in classes where !name.isEmpty { gtk_widget_add_css_class(label, name) }
    return label
}

func icon(_ name: String, size: Int32 = 16, _ classes: String...) -> Widget {
    let image = gtk_image_new_from_icon_name(name)!
    gtk_image_set_pixel_size(cast(image), size)
    for name in classes where !name.isEmpty { gtk_widget_add_css_class(image, name) }
    return image
}

func button(_ text: String, _ classes: String..., action: @escaping () -> Void) -> Widget {
    let button = gtk_button_new_with_label(text)!
    for name in classes where !name.isEmpty { gtk_widget_add_css_class(button, name) }
    on(button, "clicked", action)
    return button
}

/// A button showing `child` (an icon, or icon and text).
func button(_ child: Widget, _ classes: String..., action: @escaping () -> Void) -> Widget {
    let button = gtk_button_new()!
    gtk_button_set_child(cast(button), child)
    for name in classes where !name.isEmpty { gtk_widget_add_css_class(button, name) }
    on(button, "clicked", action)
    return button
}

func toggle(_ isOn: Bool, action: @escaping (Bool) -> Void) -> Widget {
    let toggle = gtk_switch_new()!
    gtk_switch_set_active(cast(toggle), isOn ? 1 : 0)
    gtk_widget_set_valign(toggle, GTK_ALIGN_CENTER)
    on(toggle, "notify::active", arity: 1) { action(gtk_switch_get_active(cast(toggle)) != 0) }
    return toggle
}

/// A pop-up list of `options`; `action` gets the chosen index.
func dropdown(_ options: [String], selected: Int, action: @escaping (Int) -> Void) -> Widget {
    var pointers = options.map { strdup($0) } + [nil]
    defer { pointers.forEach { free($0) } }
    let list = pointers.withUnsafeMutableBufferPointer { buffer in
        buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) { gtk_string_list_new($0) }
    }
    let dropdown = gtk_drop_down_new(list, nil)!
    gtk_drop_down_set_selected(cast(dropdown), guint(max(0, selected)))
    gtk_widget_set_valign(dropdown, GTK_ALIGN_CENTER)
    on(dropdown, "notify::selected", arity: 1) { action(Int(gtk_drop_down_get_selected(cast(dropdown)))) }
    return dropdown
}

/// Linked buttons, one of them pressed (SwiftUI's segmented picker).
func segmented(_ options: [String], selected: Int, action: @escaping (Int) -> Void) -> Widget {
    let row = hbox([]).css("segmented")
    var first: UnsafeMutablePointer<GtkToggleButton>?
    for (index, title) in options.enumerated() {
        let button = gtk_toggle_button_new_with_label(title)!
        let toggle: UnsafeMutablePointer<GtkToggleButton> = cast(button)
        if let first { gtk_toggle_button_set_group(toggle, first) } else { first = toggle }
        gtk_toggle_button_set_active(toggle, index == selected ? 1 : 0)
        on(button, "toggled") { if gtk_toggle_button_get_active(toggle) != 0 { action(index) } }
        append(row, button)
    }
    gtk_widget_set_valign(row, GTK_ALIGN_CENTER)
    return row
}

func entry(_ text: String, placeholder: String, action: @escaping (String) -> Void) -> Widget {
    let entry = gtk_entry_new()!
    gtk_editable_set_text(cast(entry), text)
    gtk_entry_set_placeholder_text(cast(entry), placeholder)
    gtk_widget_set_valign(entry, GTK_ALIGN_CENTER)
    let commit = { action(String(cString: gtk_editable_get_text(cast(entry)))) }
    on(entry, "activate", commit)
    // Also when focus leaves the field: there is no Save button.
    let focus = gtk_event_controller_focus_new()!
    on(focus, "leave", commit)
    gtk_widget_add_controller(entry, focus)
    return entry
}

func spinner() -> Widget {
    let spinner = gtk_spinner_new()!
    gtk_spinner_start(cast(spinner))
    return spinner
}

/// Calls `action` on a click anywhere on `widget`.
func onClick(_ widget: Widget, _ action: @escaping () -> Void) {
    let gesture = gtk_gesture_click_new()!
    on(gesture, "released", arity: 3, action)
    gtk_widget_add_controller(widget, gesture)
}

/// Runs `action` when `trigger` ("Escape", "<Control>q") is pressed anywhere in `widget`'s window.
func shortcut(_ widget: Widget, _ trigger: String, _ action: @escaping () -> Void) {
    final class Run { let action: () -> Void; init(_ action: @escaping () -> Void) { self.action = action } }
    let controller = gtk_shortcut_controller_new()!
    let callback = gtk_callback_action_new({ _, _, context in
        Unmanaged<Run>.fromOpaque(context!).takeUnretainedValue().action()
        return 1
    }, Unmanaged.passRetained(Run(action)).toOpaque(), { Unmanaged<Run>.fromOpaque($0!).release() })
    gtk_shortcut_controller_add_shortcut(controller, gtk_shortcut_new(gtk_shortcut_trigger_parse_string(trigger), callback))
    gtk_shortcut_controller_set_scope(controller, GTK_SHORTCUT_SCOPE_GLOBAL)
    gtk_widget_add_controller(widget, controller)
}
