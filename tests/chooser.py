"""Exercise the backend on a private bus inside tests/headless.sh."""

from pathlib import Path
import os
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
    if method == 'PrepareInstall':
        interface = 'org.freedesktop.impl.portal.DynamicLauncher'
        args = variant('(osssva{sv})', (path, 'org.example.Browser', '', 'Notes', options.pop('icon'), options))
    elif method == 'GetUserInformation':
        interface = 'org.freedesktop.impl.portal.Account'
        args = variant('(ossa{sv})', (path, 'org.example.Notes', '', options))
    elif method == 'AccessDialog':
        interface = 'org.freedesktop.impl.portal.Access'
        args = variant('(osssssa{sv})', (path, 'org.example.Meet', '', 'Allow camera access?',
                       'Meet wants to use your camera.', '', options))
    elif method == 'ChooseApplication':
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


def check_launcher():
    interface = 'org.freedesktop.impl.portal.DynamicLauncher'
    for app, code in [('org.example.Browser', 2), ('org.kde.discover', 0)]:
        assert bus.call_sync(service, desktop, interface, 'RequestInstallToken',
                             variant('(sa{sv})', (app, {})), None, 0, 2000, None).unpack() == (code,)
    assert result(request('PrepareInstall', icon=variant('s', 'invalid'))) == (2, {})
    icon = Gio.BytesIcon.new(GLib.Bytes.new(
        b'<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">'
        b'<rect width="64" height="64" rx="10" fill="#2675ba"/>'
        b'<path stroke="white" stroke-width="4" d="M14 18h36M14 30h36M14 42h22"/></svg>')).serialize()
    pending = request('PrepareInstall', icon=icon, launcher_type=variant('u', 2),
                      target=variant('s', 'https://notes.example.org/'))
    for key in ['Tab', 'Tab', 'n', 'Tab', 'Tab', 'Return']:
        ctl('key', key)
    assert result(pending) == (0, {'name': 'n', 'icon': icon.unpack()})
    fixed = request('PrepareInstall', icon=icon, editable_name=variant('b', False))
    for key in ['Tab', 'Tab', 'x', 'Tab', 'Return']:
        ctl('key', key)
    assert result(fixed) == (0, {'name': 'Notes', 'icon': icon.unpack()})


def check_account():
    denied = request('GetUserInformation')
    ctl('key', 'Return')
    assert result(denied) == (1, {})

    avatar = Path.home() / '.face'
    avatar.write_bytes(b'P6\n4 4\n255\n' + b'\x11\x33\x55' * 16)
    approved = request('GetUserInformation', reason=variant('s', 'Add your name to shared notes.'))
    for key in ['Tab', 'Tab', 'x', 'Tab', 'y', 'Tab', 'Tab', 'Tab', 'Return']:
        ctl('key', key)
    assert result(approved) == (0, {'id': 'x', 'name': 'y', 'image': avatar.as_uri()})


def check_access():
    choices = variant('a(ssa(ss)s)', [
        ('audio', 'Include microphone', [], 'false'),
        ('device', 'Camera', [('front', 'Front'), ('rear', 'Rear')], 'rear')])
    denied = request('AccessDialog', choices=choices)
    ctl('key', 'Return')  # No implicit consent.
    assert result(denied) == (1, {})

    granted = request('AccessDialog', choices=choices, icon=variant('s', 'camera-web-symbolic'),
                      deny_label=variant('s', '_Cancel'), grant_label=variant('s', '_Allow'))
    for key in ['Tab', 'Tab', 'space', 'Tab', 'Up', 'Tab', 'Tab', 'Return']:
        ctl('key', key)
    assert result(granted) == (0, {'choices': [('audio', 'true'), ('device', 'front')]})

    plain = request('AccessDialog')
    ctl('key', 'Tab')
    ctl('key', 'Return')
    assert result(plain) == (0, {})

    cancelled = request('AccessDialog', choices=choices)
    bus.call_sync(service, handle, 'org.freedesktop.impl.portal.Request', 'Close',
                  None, None, 0, 2000, None)
    assert result(cancelled) == (2, {})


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


with subprocess.Popen([sys.argv[1]], env=dict(os.environ, DBUS_SYSTEM_BUS_ADDRESS='unix:path=/nonexistent')) as backend:
    try:
        subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', service], check=True)
        check_files()
        check_apps()
        check_access()
        check_account()
        check_launcher()
    finally:
        backend.terminate()
