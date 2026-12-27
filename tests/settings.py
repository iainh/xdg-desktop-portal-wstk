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
    desktop = 'org.gnome.desktop.interface'
    expected = {appearance: {'accent-color': green, 'color-scheme': 1, 'contrast': 1}}
    for filters in ([appearance], ['other', 'org.freedesktop.*']):
        assert proxy.ReadAll('(as)', filters) == expected
    all_settings = proxy.ReadAll('(as)', [])
    assert all_settings == proxy.ReadAll('(as)', [''])
    assert all_settings[desktop]['color-scheme'] == 'prefer-dark'
    assert all_settings['org.gnome.fontconfig'] == {'serial': 0}
    assert proxy.Read('(ss)', desktop, 'color-scheme') == 'prefer-dark'
    assert proxy.Read('(ss)', appearance, 'contrast') == 1
    assert proxy.ReadAll('(as)', ['org.gnome.desktop.*']) == {
        desktop: {'color-scheme': 'prefer-dark'}, 'org.gnome.desktop.a11y.interface': {'high-contrast': True}}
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
        if parameters.unpack()[0] == appearance:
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
    changes.clear()
    subprocess.run(['gsettings', 'set', desktop, 'color-scheme', 'prefer-light'], env=env, check=True)
    loop.run()
    assert ('SettingChanged', (desktop, 'color-scheme', 'prefer-light')) in changes
    assert ('SettingChanged', (appearance, 'color-scheme', 2)) in changes
    assert proxy.Read('(ss)', appearance, 'color-scheme') == 2


with tempfile.TemporaryDirectory() as config:
    domain = Path(config, 'waystep', 'Global')
    domain.parent.mkdir()
    domain.write_text('{ AccentColor = green; }')
    Path(config, 'test.gschema.xml').write_text('''<schemalist>
      <enum id="test.Scheme"><value nick="prefer-dark" value="1"/><value nick="prefer-light" value="2"/></enum>
      <schema id="org.gnome.desktop.interface" path="/test/desktop/">
        <key name="color-scheme" enum="test.Scheme"><default>'prefer-dark'</default></key>
      </schema>
      <schema id="org.gnome.desktop.a11y.interface" path="/test/a11y/">
        <key name="high-contrast" type="b"><default>true</default></key>
      </schema>
      <schema id="org.gnome.desktop.private" path="/test/private/">
        <key name="hidden" type="b"><default>true</default></key>
      </schema>
    </schemalist>''')
    subprocess.run(['glib-compile-schemas', '--strict', config], check=True)
    env = dict(os.environ, XDG_CONFIG_HOME=config, G_DEBUG='fatal-warnings', XDG_DATA_DIRS=config,
               GSETTINGS_SCHEMA_DIR=config, GSETTINGS_BACKEND='keyfile')
    with subprocess.Popen([sys.argv[1]], env=env) as backend:
        try:
            check(domain)
        finally:
            backend.terminate()
