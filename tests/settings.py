"""Run under dbus-run-session with the backend executable as argv[1]."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile

from gi.repository import Gio, GLib

name = 'org.freedesktop.impl.portal.desktop.wstk'
path = '/org/freedesktop/portal/desktop'
interface = 'org.freedesktop.impl.portal.Settings'
appearance = 'org.freedesktop.appearance'


def check(domain):
    subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', name], check=True)
    proxy = Gio.DBusProxy.new_for_bus_sync(
        Gio.BusType.SESSION, Gio.DBusProxyFlags.NONE, None, name, path, interface, None)
    green = (90 / 255, 176 / 255, 72 / 255)
    expected = {appearance: {'accent-color': green, 'color-scheme': 0, 'contrast': 0}}
    for filters in ([], [''], [appearance], ['other', 'org.freedesktop.*']):
        assert proxy.ReadAll('(as)', filters) == expected
    assert proxy.ReadAll('(as)', ['org.freedesktop', '*.appearance']) == {}
    for namespace, key in [('other', 'contrast'), (appearance, 'unknown')]:
        try:
            proxy.Read('(ss)', namespace, key)
        except GLib.Error as error:
            assert Gio.DBusError.get_remote_error(error) == 'org.freedesktop.portal.Error.NotFound'
        else:
            raise AssertionError('unknown setting succeeded')

    loop = GLib.MainLoop()
    changes = []

    def signal(proxy, sender, member, parameters):
        changes.append((member, parameters.unpack()))
        loop.quit()

    proxy.connect('g-signal', signal)
    replacement = domain.with_suffix('.new')
    replacement.write_text('{ AccentColor = blue; }')
    replacement.replace(domain)
    GLib.timeout_add_seconds(5, loop.quit)
    loop.run()
    blue = (70 / 255, 128 / 255, 212 / 255)
    assert changes == [('SettingChanged', (appearance, 'accent-color', blue))], changes
    assert proxy.Read('(ss)', appearance, 'accent-color') == blue


with tempfile.TemporaryDirectory() as config:
    domain = Path(config, 'waystep', 'Global')
    domain.parent.mkdir()
    domain.write_text('{ AccentColor = green; }')
    env = dict(os.environ, XDG_CONFIG_HOME=config, G_DEBUG='fatal-warnings')
    with subprocess.Popen([sys.argv[1]], env=env) as backend:
        try:
            check(domain)
        finally:
            backend.terminate()
