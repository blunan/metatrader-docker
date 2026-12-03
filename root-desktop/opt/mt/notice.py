#!/usr/bin/python3 -I
# notice.py: Desktop status/progress dialog displayed during MetaTrader setup
# or errors. Receives tab-separated update events over stdin from run-terminal.sh:
#   install <step>            Current installation progress
#   retry <seconds> <reason>  Error state with retry countdown
#   start                     Launch in progress
#   warning <reason>          Non-fatal warning kept above main window
import math
import os

# Disable AT-SPI accessibility bus warnings.
os.environ["NO_AT_BRIDGE"] = "1"

import gi  # noqa: E402

gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("Gtk", "3.0")
from gi.repository import GLib  # noqa: E402

# Set window class before GTK initialization (checked by test suite).
GLib.set_prgname("mt-notice")

from gi.repository import Gdk, GdkPixbuf, Gtk  # noqa: E402

CSS = b"""
window {
  background-color: #f5f5f5;
}
label {
  color: #000000;
  font-family: "Noto Sans", sans-serif;
  font-size: 9pt;
}
label.mt-heading {
  color: #003399;
  font-size: 12pt;
  font-weight: normal;
}
progressbar trough {
  min-height: 8px;
  border: 1px solid #aeaeae;
  border-radius: 0;
  background-color: #ffffff;
  background-image: none;
  box-shadow: none;
}
progressbar progress {
  min-height: 8px;
  margin: 0;
  border: none;
  border-radius: 0;
  background-color: #3096fa;
  background-image: none;
  box-shadow: none;
}
"""

# Width accommodates multi-step install status messages without wrapping.
TEXT_WIDTH = 420


def error_icon(size=32):
    """Draws an anti-aliased error icon without external SVG or Cairo dependencies."""
    top, bottom, rim = (0xF6, 0x47, 0x47), (0xD0, 0x0B, 0x0B), (0xA8, 0x08, 0x08)
    radius = size / 2 - 1.5
    reach, stroke = size * 0.23, size * 0.13
    samples = 4
    pixels = bytearray()
    for py in range(size):
        for px in range(size):
            colours = []
            for sy in range(samples):
                for sx in range(samples):
                    x = px + (sx + 0.5) / samples - size / 2
                    y = py + (sy + 0.5) / samples - size / 2
                    distance = math.hypot(x, y)
                    if distance > radius:
                        continue
                    if max(abs(x), abs(y)) <= reach and abs(abs(x) - abs(y)) <= stroke / math.sqrt(2):
                        colours.append((0xFF, 0xFF, 0xFF))
                    elif distance > radius - 1:
                        colours.append(rim)
                    else:
                        shade = (y + radius) / (2 * radius)
                        colours.append(tuple(a + (b - a) * shade for a, b in zip(top, bottom)))
            if colours:
                pixels += bytes(round(sum(c[i] for c in colours) / len(colours)) for i in range(3))
            else:
                pixels += b"\0\0\0"
            pixels.append(round(255 * len(colours) / samples**2))
    return GdkPixbuf.Pixbuf.new_from_bytes(
        GLib.Bytes.new(bytes(pixels)), GdkPixbuf.Colorspace.RGB, True, 8, size, size, size * 4
    )


class Notice(Gtk.Window):
    def __init__(self):
        super().__init__(title="MetaTrader")
        self.set_type_hint(Gdk.WindowTypeHint.DIALOG)
        self.set_resizable(False)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.connect("delete-event", self.on_delete)
        # Re-centre on window frame resize or display resolution change.
        self.centred = None
        self.connect("configure-event", self.on_configure)
        Gdk.Screen.get_default().connect("size-changed", lambda *_: self.centre())

        self.icon = Gtk.Image.new_from_pixbuf(error_icon())
        self.icon.set_valign(Gtk.Align.START)
        self.heading = self.text("mt-heading")
        self.detail = self.text()
        self.bar = Gtk.ProgressBar()
        self.bar.set_pulse_step(0.04)
        self.note = self.text()
        self.note.set_margin_top(4)

        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        column.set_size_request(TEXT_WIDTH, -1)
        for widget in (self.heading, self.detail, self.bar, self.note):
            column.pack_start(widget, False, False, 0)
        row = Gtk.Box(spacing=12)
        row.set_border_width(18)
        row.pack_start(self.icon, False, False, 0)
        row.pack_start(column, True, True, 0)
        self.add(row)
        for widget in (row, column, self.heading):
            widget.show()

        self.deadline = None
        self.parent = os.getppid()
        self.input = b""
        self.eof = False
        self.pulsing = False
        GLib.io_add_watch(0, GLib.PRIORITY_DEFAULT, GLib.IOCondition.IN | GLib.IOCondition.HUP, self.read)
        GLib.timeout_add_seconds(1, self.tick)

    @staticmethod
    def text(style=None):
        label = Gtk.Label()
        label.set_xalign(0)
        label.set_line_wrap(True)
        # Wrap within parent column boundary.
        label.set_max_width_chars(1)
        if style:
            label.get_style_context().add_class(style)
        return label

    def read(self, fd, _condition):
        data = os.read(fd, 4096)
        if not data:
            # End of input stream: keep last status visible. Nothing can update the window
            # after this, so closing it ends the process.
            self.eof = True
            return False
        self.input += data
        while b"\n" in self.input:
            line, self.input = self.input.split(b"\n", 1)
            self.update(line.decode("utf-8", "replace").split("\t"))
        return True

    def update(self, fields):
        kind, args = fields[0], fields[1:]
        if kind == "install" and len(args) == 1:
            self.deadline = None
            self.show_state(
                "Installing MetaTrader",
                detail=args[0],
                bar=True,
                note="This takes a couple of minutes. MetaTrader opens here when it's done.",
            )
        elif kind == "retry" and len(args) == 2 and args[0].isdigit():
            self.deadline = GLib.get_monotonic_time() + int(args[0]) * 1_000_000
            self.show_state("MetaTrader can't start yet", icon=True, detail=args[1], note=self.countdown())
        elif kind == "start" and not args:
            self.deadline = None
            self.show_state("Starting MetaTrader", bar=True)
        elif kind == "warning" and len(args) == 1:
            self.deadline = None
            self.show_state(
                "Python couldn't be installed or updated",
                icon=True,
                detail=args[0],
                note="MetaTrader runs all the same, and the next start tries again. "
                "The container's log (docker logs) has the details.",
                above=True,
            )

    def show_state(self, heading, icon=False, detail=None, bar=False, note=None, above=False):
        # Keep visible above maximized windows.
        self.set_keep_above(above)
        self.heading.set_text(heading)
        self.icon.set_visible(icon)
        self.bar.set_visible(bar)
        # The 100 ms timer only runs while the bar shows.
        if bar and not self.pulsing:
            self.pulsing = True
            GLib.timeout_add(100, self.pulse)
        for label, text in ((self.detail, detail), (self.note, note)):
            label.set_text(text or "")
            label.set_visible(bool(text))
        if not self.get_visible():
            self.show()
            self.centre()

    def countdown(self):
        left = math.ceil((self.deadline - GLib.get_monotonic_time()) / 1_000_000)
        if left <= 0:
            when = "Retrying now."
        elif left == 1:
            when = "Retrying in 1 second."
        else:
            when = f"Retrying in {left} seconds."
        return f"{when} The container's log (docker logs) has the details."

    def on_configure(self, *_):
        frame = self.get_window().get_frame_extents()
        if (frame.width, frame.height) != self.centred:
            self.centre()
        return False

    def centre(self):
        if not self.get_visible():
            return
        frame = self.get_window().get_frame_extents()
        self.centred = (frame.width, frame.height)
        display = Gdk.Display.get_default()
        area = (display.get_primary_monitor() or display.get_monitor(0)).get_geometry()
        # Position frame centrally on primary monitor.
        self.move(area.x + (area.width - frame.width) // 2, area.y + (area.height - frame.height) // 2)

    def pulse(self):
        if not self.bar.get_visible():
            self.pulsing = False
            return False
        self.bar.pulse()
        return True

    def on_delete(self, *_):
        if self.eof:
            Gtk.main_quit()
        else:
            self.hide()
        return True

    def tick(self):
        if os.getppid() != self.parent:
            Gtk.main_quit()
            return False
        if self.deadline is not None:
            self.note.set_text(self.countdown())
        return True


def main():
    css = Gtk.CssProvider()
    css.load_from_data(CSS)
    Gtk.StyleContext.add_provider_for_screen(
        Gdk.Screen.get_default(), css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
    )
    Notice()
    Gtk.main()


main()
