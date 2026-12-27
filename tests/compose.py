"""Run under dbus-run-session with the backend executable as argv[1]."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, unquote, urlsplit

from gi.repository import Gio, GLib

name = 'org.freedesktop.impl.portal.desktop.wstk'
path = '/org/freedesktop/portal/desktop'
interface = 'org.freedesktop.impl.portal.Email'


def check(home, with_mailer):
    # Hide both system and user mailers, including for the no-handler case.
    env = dict(HOME=str(home), PATH=os.environ['PATH'], G_DEBUG='fatal-warnings',
               DBUS_SESSION_BUS_ADDRESS=os.environ['DBUS_SESSION_BUS_ADDRESS'],
               XDG_ACTIVATION_TOKEN='stale-backend-token',
               XDG_DATA_HOME=str(home), XDG_DATA_DIRS=str(home / 'empty'),
               XDG_CONFIG_HOME=str(home), XDG_CONFIG_DIRS=str(home / 'empty'))
    if with_mailer:
        apps = home / 'applications'
        apps.mkdir()
        mock = home / 'mock.py'
        mock.write_text('''import json, os, sys
from pathlib import Path
tmp = Path.home() / 'result.tmp'
tmp.write_text(json.dumps([sys.argv[1:], os.getenv('XDG_ACTIVATION_TOKEN')]))
tmp.rename(Path.home() / 'result')
''')
        (apps / 'mock.desktop').write_text(f'''[Desktop Entry]
Type=Application
Name=Mock
Exec="{sys.executable}" "{mock}" %u
MimeType=x-scheme-handler/mailto;
''')
        (home / 'mimeapps.list').write_text(
            '[Default Applications]\nx-scheme-handler/mailto=mock.desktop;\n')

    def compose(valid=True, **options):
        values = {k: GLib.Variant('as' if isinstance(v, list) else 's', v)
                  for k, v in options.items()}
        reply = proxy.ComposeEmail('(ossa{sv})', path + '/request/test', '', '', values)
        assert reply == (0 if with_mailer and valid else 2, {}), reply
        if not with_mailer or not valid:
            return
        result = home / 'result'
        deadline = time.monotonic() + 5
        while not result.exists():
            assert time.monotonic() < deadline, 'mock mailer did not run'
            time.sleep(0.01)
        [uri], token = json.loads(result.read_text())
        result.unlink()
        assert token == options.get('activation_token')
        parts = urlsplit(uri)
        assert parts.scheme == 'mailto' and not parts.netloc and not parts.fragment
        to = ([options['address']] if 'address' in options else []) + options.get('addresses', [])
        assert unquote(parts.path) == ','.join(to), uri
        expected = {key: [options.get(key, '')] for key in ('subject', 'body')}
        for key in ('cc', 'bcc'):
            if options.get(key):
                expected[key] = [','.join(options[key])]
        if options.get('attachments'):
            expected['attachment'] = [GLib.filename_to_uri(file) if file.startswith('/') else file
                                      for file in options['attachments']]
        assert parse_qs(parts.query, keep_blank_values=True, strict_parsing=True) == expected, uri

    with subprocess.Popen([sys.argv[1]], env=env) as backend:
        try:
            subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', name], check=True)
            proxy = Gio.DBusProxy.new_for_bus_sync(
                Gio.BusType.SESSION, Gio.DBusProxyFlags.NONE, None, name, path, interface, None)
            if with_mailer:
                compose(address='a?b#c@example.org', addresses=['a+b@example.org', 'z@example.org'],
                        cc=['x&y@example.org', 'b@example.org'], bcc=['p+q@example.org'],
                        subject='Café &bcc=other@example.org', body='line\n"$HOME" # % +',
                        attachments=['/tmp/a &b#c', 'file:///tmp/a%20b'], activation_token='test')
                compose(addresses=['solo@example.org'], cc=[], bcc=[])
                compose(address='solo@example.org', attachments=['/tmp/a%20b?+é', 'file:///tmp/a&b'])
                compose(valid=False, subject='Test\r\nBcc: other@example.org')
                compose(valid=False, cc=['a@example.org\nBcc: other@example.org'])
                compose(valid=False, attachments=['relative.txt'])
            compose()
        finally:
            backend.terminate()


for with_mailer in (False, True):
    with tempfile.TemporaryDirectory() as home:
        check(Path(home), with_mailer)
