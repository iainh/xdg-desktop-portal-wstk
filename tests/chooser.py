"""Exercise the backend on a private bus inside tests/headless.sh."""

from pathlib import Path
import subprocess
import sys
import time

from gi.repository import Gio, GLib

bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
service = 'org.freedesktop.impl.portal.desktop.wstk'
desktop = '/org/freedesktop/portal/desktop'
handle = desktop + '/request/test/chooser'
folder = Path.home() / 'Documents'
variant = GLib.Variant


def request(method, path=handle, apps=None, **options):
    if method == 'ChooseApplication':
        interface = 'org.freedesktop.impl.portal.AppChooser'
        args = variant('(ossasa{sv})', (path, 'test', '', apps, options))
    else:
        interface = 'org.freedesktop.impl.portal.FileChooser'
        options['current_folder'] = variant('ay', bytes(folder) + b'\0')
        args = variant('(osssa{sv})', (path, 'test', '', method, options))
    pending = []
    bus.call(service, desktop, interface, method,
             args, None, 0, 5000, None, lambda conn, result: pending.append(result))
    # Let the compositor configure and focus the new window before sending keys.
    time.sleep(0.25)
    return pending


def result(pending):
    while not pending:
        GLib.MainContext.default().iteration(True)
    return bus.call_finish(pending.pop()).unpack()


def ctl(*args):
    subprocess.run(['waystepctl', *args], check=True, stdout=subprocess.DEVNULL)


def check_apps():
    entries = Path.home() / '.local/share/applications'
    entries.mkdir(parents=True, exist_ok=True)
    a, b, c = ('org.example.Reader', 'org.example.Editor', 'org.example.Viewer')
    for app in (a, b, c):
        (entries / (app + '.desktop')).write_text(
            f'[Desktop Entry]\nType=Application\nName={app}\nExec=/bin/true %U\n')

    def update(ids):
        bus.call_sync(service, desktop, 'org.freedesktop.impl.portal.AppChooser',
                      'UpdateChoices', variant('(oas)', (handle, ids)), None, 0, 2000, None)

    first = request('ChooseApplication', apps=[a, b], last_choice=variant('s', b),
                    filename=variant('s', 'Notes.txt'), activation_token=variant('s', 'incoming'))
    ctl('key', 'Return')
    code, values = result(first)
    assert code == 0 and values['choice'] == b
    assert values['activation_token'] and values['activation_token'] != 'incoming'

    changed = request('ChooseApplication', apps=[a, a, 'missing', b])
    ctl('key', 'Down')
    update([c, a, b])  # The selected application moved from row two to three.
    ctl('key', 'Return')
    assert result(changed)[1]['choice'] == b

    empty = request('ChooseApplication', apps=[])
    ctl('key', 'Return')  # No selection to confirm until the update arrives.
    update([c])
    ctl('key', 'Return')
    assert result(empty)[1]['choice'] == c

    cancelled = request('ChooseApplication', apps=[a])
    bus.call_sync(service, handle, 'org.freedesktop.impl.portal.Request', 'Close',
                  None, None, 0, 2000, None)
    assert result(cancelled) == (1, {})


def check_files():
    folder.mkdir()
    for name in ['File #1.png', 'File 2.JPG', 'Notes.txt', '.hidden.png']:
        (folder / name).touch()
    images = ('Images', [(0, '*.[jJ][pP][gG]'), (1, 'image/png')])
    opened = request('OpenFile', multiple=variant('b', True),
                     filters=variant('a(sa(us))', [('Text', [(0, '*.txt')]), images]),
                     current_filter=variant('(sa(us))', images),
                     choices=variant('a(ssa(ss)s)', [('keep', 'Keep', [], 'true')]))
    ctl('mods', 'ctrl')
    ctl('key', 'a')
    ctl('mods', 'none')
    ctl('key', 'Return')
    assert result(opened) == (0, {
        'uris': [(folder / name).as_uri() for name in ['File #1.png', 'File 2.JPG']],
        'current_filter': images, 'choices': [('keep', 'true')], 'writable': False})

    saved = request('SaveFile', current_name=variant('s', 'Notes.txt'))
    ctl('key', 'Return')
    ctl('key', 'Escape')  # Decline replacement, then edit just the stem.
    ctl('key', 'x')
    ctl('key', 'Return')
    assert result(saved) == (0, {'uris': [(folder / 'x.txt').as_uri()]})
    assert not (folder / 'x.txt').exists()

    batch = request('SaveFiles', files=variant('aay', [b'Notes.txt\0', b'Notes.txt\0']))
    ctl('key', 'Return')
    assert result(batch) == (0, {'uris': [folder.as_uri() + '/Notes%20(1).txt',
                                        folder.as_uri() + '/Notes%20(2).txt']})
    assert result(request('SaveFiles', files=variant('aay', [b'../escape\0']))) == (2, {})

    cancelled = request('OpenFile')
    other = request('OpenFile', handle + '2', directory=variant('b', True))
    bus.call_sync(service, handle, 'org.freedesktop.impl.portal.Request', 'Close',
                  None, None, 0, 2000, None)
    assert result(cancelled) == (1, {})
    ctl('key', 'Return')
    assert result(other) == (0, {'uris': [folder.as_uri()], 'writable': False})


with subprocess.Popen([sys.argv[1]]) as backend:
    try:
        subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', service], check=True)
        check_files()
        check_apps()
    finally:
        backend.terminate()
