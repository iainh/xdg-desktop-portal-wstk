# xdg-desktop-portal-wstk

This is a backend for [xdg-desktop-portal](https://github.com/flatpak/xdg-desktop-portal)
for WayStep. It uses [WSTK](https://github.com/iainh/wstk) for dialogs and
desktop settings, and GIO for D-Bus. Applications keep using the standard portal
service. The backend runs on demand and does not link GTK.

Like WayStep and WSTK, the backend uses the [GNU General Public License,
version 2 or later](LICENSING.md).

## What works

`org.freedesktop.impl.portal.FileChooser` opens native Wayland dialogs for
`OpenFile`, `SaveFile` and `SaveFiles`. It supports files and folders,
multiple selections, image previews, glob and MIME filters, and
application-defined choices. Use Tab and Shift+Tab to move between fields,
filters and choices. Press Space to toggle a checkbox or open a menu.
Open requests return read-only access unless you select **Allow writing**.
The backend doesn't add selected paths to desktop history.
Save asks before replacing an existing file. Batch saves number duplicate
names in request order. The application writes the files.

Press Ctrl+L to edit the folder path, Alt+Up to go up a level and Ctrl+H
to show hidden files. Use Ctrl-click to toggle individual items or Shift-click
to select a range. In folder mode, double-click to enter a folder or select
it once and confirm. With no selection, you get the current folder.

`org.freedesktop.impl.portal.AppChooser` shows the applications that the
portal recommends for a file or URI. It preselects the last choice when
available and keeps your selection when new recommendations arrive. If no
application matches and GNOME Software is installed, you can search for a
handler without closing the chooser. Use the arrow keys
and Enter, or double-click an application. Press Esc to cancel. The backend
returns the desktop ID and, when available, a Wayland activation token.
`xdg-desktop-portal` launches the application.

`org.freedesktop.impl.portal.Access` asks whether to grant an application
access to a resource. **Deny Access** has focus initially. Press Tab to
move between buttons and choices, Space to toggle a checkbox and the arrow
keys to select a radio button. Press Esc to deny access. The dialog returns
your choices only if you grant access. The calling portal enforces the decision.

`org.freedesktop.impl.portal.Account` lets you review your user ID, name
and picture before sharing them. It reads AccountsService when available,
otherwise it uses your local account and `~/.face`. Edit the fields or clear
the picture path to omit it. Edits never change your system account.

`org.freedesktop.impl.portal.DynamicLauncher` previews application and web
launchers. You can edit the name if the caller permits it. The dialog keeps
the supplied icon. Only GNOME Software (including its development build),
AppCenter and Discover can request a token without confirmation.

`org.freedesktop.impl.portal.Email` opens a draft in the default `mailto:`
handler. The mail client decides whether it supports attachments. The
backend never sends mail.

`org.freedesktop.impl.portal.Notification` forwards notifications, icons,
updates and withdrawals to WayStep's `org.freedesktop.Notifications` service.
It routes button actions and activation tokens back to the application.
WayStep displays plain text. If an application supplies only markup, the
backend extracts the text. The notification service decides whether to
honour category, transient and silent hints.

`org.freedesktop.impl.portal.Inhibit` holds WayStep idle inhibitors and
uses logind for suspend and shutdown monitoring. Logout, user switching
and end-session queries require a compatible GNOME session manager.
Without a ScreenSaver service, monitors report the screensaver as inactive.
Closing a request or disconnecting releases its inhibitors.

`org.freedesktop.impl.portal.Settings` serves `org.freedesktop.appearance`.
It reads `AccentColor` from WayStep's `Global` defaults using the same
palette as WSTK controls. It exposes the GTK portal's allowlist of desktop
GSettings schemas when installed. `color-scheme` and `contrast` follow the
desktop preferences and fall back to no preference without those schemas.
It emits `SettingChanged` for these settings, the WayStep accent and the
`org.gnome.fontconfig` serial when Fontconfig reloads.

`org.freedesktop.impl.portal.Print` supports `PreparePrint` and `Print`.
Choose a CUPS queue, copies, page ranges, paper size, orientation, colour
and duplex mode, or save to a new file. The backend preserves custom page
sizes and margins. CUPS receives supported job options such as collation,
page order, pages per sheet, resolution and tray. The application renders
the current page or selection when requested. It renders the selected
PDF, PostScript or SVG format. Direct print requests save the supplied bytes
without conversion. A prepared job token works once for the same application
and D-Bus connection and expires after five minutes.

Printing uses `cat` and `timeout` from coreutils. Install `lpstat` and `lp`
from CUPS for printer queues. PDF and PostScript previews need Ghostscript
and Bubblewrap with user namespaces enabled. Use **Preview** (Ctrl+P), then
the left and right arrow keys to change pages. The preview shows the source
document, before printer settings take effect.

ScreenCast, Screenshot and Secret use separate backends in WayStep.

## Build and test

Use Zig 0.17.1, WSTK's core build dependencies, `wayland-protocols`
with `xdg-dialog-v1`, `pkg-config`, GIO (`gio-unix-2.0`), librsvg, libjpeg,
`gdbus-codegen` and the D-Bus interface XML files from `xdg-desktop-portal`.
Tests also need `dbus-run-session`, `gdbus`, `glib-compile-schemas`,
`gsettings`, Python 3 and PyGObject.

```sh
zig build
zig build test
zig build test-ui
```

Add `--fork=../wstk` to use a sibling checkout instead of the pinned
release. Both test commands use a private session bus and temporary
WayStep defaults. `test` checks desktop services without a display. `test-ui` runs
the portal dialogs in a headless compositor and needs `waystep`
and `waystepctl` on `PATH`.

## Select WSTK as the WayStep backend

Build with `zig build --prefix /usr` and a staging `DESTDIR` when packaging
for `/usr`. Install the executable, D-Bus service and `wstk.portal` together.
The service file names the executable under the configured prefix.

Copy WayStep's installed `waystep-portals.conf` to
`$XDG_CONFIG_HOME/xdg-desktop-portal/waystep-portals.conf` (by default,
`~/.config/xdg-desktop-portal/waystep-portals.conf`) if you don't already
have a user override. Set these entries under `[preferred]`:

```ini
default=wstk
org.freedesktop.impl.portal.Settings=wstk
```

Keep the existing Secret, ScreenCast and Screenshot entries. Sign out and back in,
then read the accent through the application-facing portal:

```sh
gdbus call --session --dest org.freedesktop.portal.Desktop \
  --object-path /org/freedesktop/portal/desktop \
  --method org.freedesktop.portal.Settings.ReadOne org.freedesktop.appearance accent-color
```
