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
    if method == 'PreparePrint':
        interface = 'org.freedesktop.impl.portal.Print'
        settings = {k: variant('s', v) for k, v in options.pop('settings', {}).items()}
        args = variant('(osssa{sv}a{sv}a{sv})', (path, 'test', '', 'Print notes', settings, {}, options))
    elif method == 'PrepareInstall':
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
    assert result(denied) == (1, {'id': '', 'name': '', 'image': ''})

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
    update([c, a])  # An incremental update must not discard the selected app.
    ctl('key', 'Return')
    assert result(changed)[1]['choice'] == b

    empty = request('ChooseApplication', apps=[])
    ctl('key', 'Return')  # No selection to confirm until the update arrives.
    update([c])
    ctl('key', 'Return')
    assert result(empty)[1]['choice'] == c

    dismissed = request('ChooseApplication', apps=[a])
    ctl('key', 'Escape')
    assert result(dismissed) == (1, {'choice': ''})

    cancelled = request('ChooseApplication', apps=[a])
    bus.call_sync(service, handle, 'org.freedesktop.impl.portal.Request', 'Close',
                  None, None, 0, 2000, None)
    assert result(cancelled) == (2, {})


def check_files():
    folder.mkdir()
    for name in ['File #1.png', 'File 2.JPG', 'Notes.txt', '.hidden.png']:
        (folder / name).touch()
    images = ('Images', [(0, '*.[jJ][pP][gG]'), (1, 'image/png')])
    opened = request('OpenFile', multiple=variant('b', True),
                     filters=variant('a(sa(us))', [('Text', [(0, '*.txt')]), images]),
                     current_filter=variant('(sa(us))', ('Images', [(0, '*.png')])),
                     choices=variant('a(ssa(ss)s)', [('keep', 'Keep', [], 'true')]))
    ctl('mods', 'ctrl')
    ctl('key', 'a')
    ctl('mods', 'none')
    ctl('key', 'Return')
    assert result(opened) == (0, {
        'uris': [(folder / name).as_uri() for name in ['File #1.png', 'File 2.JPG']],
        'current_filter': images, 'choices': [('keep', 'true')], 'writable': False})

    editable = request('OpenFile', choices=variant('a(ssa(ss)s)', [('keep', 'Keep', [], 'false')]))
    for key in ['Down', 'Tab', 'Tab', 'space', 'Tab', 'space', 'Return']:
        ctl('key', key)
    assert result(editable) == (0, {'uris': [(folder / 'File #1.png').as_uri()],
                                   'choices': [('keep', 'true')], 'writable': True})

    saved = request('SaveFile', current_name=variant('s', 'Fallback.pdf'),
                    current_file=variant('ay', bytes(folder / 'Notes.txt') + b'\0'))
    ctl('key', 'Return')
    ctl('key', 'Escape')  # Decline replacement, then edit just the stem.
    ctl('key', 'x')
    ctl('key', 'Return')
    assert result(saved) == (0, {'uris': [(folder / 'x.txt').as_uri()], 'writable': True, 'choices': []})
    assert not (folder / 'x.txt').exists()

    batch = request('SaveFiles', files=variant('aay', [b'Notes.txt\0', b'Notes.txt\0']))
    ctl('key', 'Return')
    assert result(batch) == (0, {'writable': True, 'choices': [], 'uris': [folder.as_uri() + '/Notes%20(1).txt',
                                        folder.as_uri() + '/Notes%20(2).txt']})
    assert result(request('SaveFiles', files=variant('aay', [b'../escape\0']))) == (2, {})

    cancelled = request('OpenFile')
    other = request('OpenFile', handle + '2', directory=variant('b', True))
    bus.call_sync(service, handle, 'org.freedesktop.impl.portal.Request', 'Close',
                  None, None, 0, 2000, None)
    assert result(cancelled) == (2, {})
    ctl('key', 'Return')
    assert result(other) == (0, {'uris': [folder.as_uri()], 'writable': False, 'choices': []})


def check_print():
    source = folder / 'source.ps'
    source.write_bytes(b'%!PS\n/Helvetica findfont 36 scalefont setfont 80 640 moveto (Notes) show showpage\n')

    def submit(token, app='test'):
        pending = []
        fds = Gio.UnixFDList.new()
        with source.open('rb') as stream:
            index = fds.append(stream.fileno())
        args = variant('(osssha{sv})', (handle, app, '', 'Print notes', index, {'token': variant('u', token)}))
        bus.call_with_unix_fd_list(service, desktop, 'org.freedesktop.impl.portal.Print', 'Print',
                                   args, None, 0, 5000, fds, None, lambda conn, res: pending.append(res))
        return pending

    def finish(pending):
        while not pending:
            GLib.MainContext.default().iteration(True)
        return bus.call_with_unix_fd_list_finish(pending.pop())[0].unpack()

    def prepare(setup=None, **options):
        if setup is None:
            pending = request('PreparePrint', **options)
        else:
            settings = {k: variant('s', v) for k, v in options.pop('settings').items()}
            page = {k: variant('s' if isinstance(v, str) else 'd', v) for k, v in setup.items()}
            args = variant('(osssa{sv}a{sv}a{sv})', (handle, 'test', '', 'Print notes', settings, page, options))
            pending = []
            bus.call(service, desktop, 'org.freedesktop.impl.portal.Print', 'PreparePrint',
                     args, None, 0, 5000, None, lambda conn, res: pending.append(res))
            time.sleep(0.25)
        ctl('key', 'Return')
        code, data = result(pending)
        assert code == 0 and data['token']
        return data

    output = Path.home() / 'Notes.ps'
    data = prepare(settings={'output-basename': 'Notes', 'output-uri': source.as_uri(),
                             'print-pages': 'ranges', 'page-ranges': '0-2', 'n-copies': '2'},
                   supported_output_file_formats=variant('as', ['ps']))
    assert data['settings']['output-uri'] == output.as_uri()
    assert data['settings']['print-pages'] == 'ranges' and data['settings']['page-ranges'] == '0-2'
    assert data['settings']['n-copies'] == '2'
    assert data['page-setup']['Width'] == 210
    token = data['token']
    for app in ['other', 'test']:
        pending = submit(token, app)
        time.sleep(0.25)
        ctl('key', 'Escape')
        assert finish(pending) == (1, {})
        if app == 'other':
            assert not output.exists()
            assert finish(submit(token)) == (0, {})
            assert output.read_bytes() == source.read_bytes()

    token = prepare()['token']
    existing = Path.home() / 'Print.pdf'
    existing.write_bytes(b'original')
    assert finish(submit(token)) == (2, {})
    assert existing.read_bytes() == b'original'

    data = prepare(settings={'printer': 'Office', 'n-copies': '3', 'print-pages': 'ranges',
                             'page-ranges': '0,2-4', 'orientation': 'reverse_landscape', 'duplex': 'vertical'})
    assert data['settings']['page-ranges'] == '0,2-4'
    assert data['page-setup']['Orientation'] == 'reverse-landscape'
    assert finish(submit(data['token'])) == (0, {})
    assert (Path.home() / 'printed').read_bytes() == source.read_bytes()
    args = (Path.home() / 'args').read_text().splitlines()
    for flag, value in [('-d', 'Office'), ('-n', '3'), ('-P', '1,3-5')]:
        assert args[args.index(flag) + 1] == value
    assert 'orientation-requested=5' in args and 'sides=two-sided-long-edge' in args

    page = {'Name': 'Card', 'DisplayName': 'Postcard', 'Width': 105.5, 'Height': 148.0,
            'MarginTop': 0.0, 'MarginBottom': 4.5, 'Orientation': 'reverse-portrait'}
    data = prepare(setup=page, settings={
        'printer': 'Office', 'paper-format': 'na_letter', 'orientation': 'landscape',
        'print-pages': 'selection', 'page-ranges': '1-3', 'page-set': 'odd', 'collate': 'true',
        'reverse': 'true', 'number-up': '4', 'number-up-layout': 'btrl', 'quality': 'high',
        'resolution': '300', 'resolution-x': '600', 'resolution-y': '1200', 'use-color': 'false',
        'default-source': 'tray-2', 'media-type': 'cardstock', 'output-bin': 'top copies=999',
        'finishings': '3', 'duplex': 'horizontal', 'scale': '90', 'output-uri': source.as_uri()})
    assert page.items() <= data['page-setup'].items()
    settings = data['settings']
    assert settings['paper-format'] == 'custom-Card' and settings['paper-width'] == '105.5'
    assert settings['paper-height'] == '148' and settings['orientation'] == 'reverse_portrait'
    assert settings['print-pages'] == 'selection' and settings['scale'] == '90' and 'output-uri' not in settings
    assert finish(submit(data['token'])) == (0, {})
    args = (Path.home() / 'args').read_text().splitlines()
    assert '-P' not in args and not any('copies=999' in arg for arg in args)
    assert {'media=Custom.105.5x148mm', 'orientation-requested=6', 'page-set=odd', 'Collate=True',
            'outputorder=reverse', 'number-up=4', 'number-up-layout=btrl', 'print-quality=5',
            'printer-resolution=600x1200dpi', 'media-source=tray-2', 'media-type=cardstock',
            'finishings=3', 'print-color-mode=monochrome', 'sides=two-sided-short-edge'} <= set(args)

    data = prepare(settings=settings)
    assert data['page-setup']['Name'] == 'Card' and data['page-setup']['Width'] == 105.5
    data = prepare(settings=settings, setup={'PPDName': 'Legal', 'Width': 215.9, 'Height': 355.6})
    assert data['page-setup']['PPDName'] == 'Legal' and data['settings']['paper-format'] == 'na_legal'
    assert 'paper-width' not in data['settings'] and 'paper-height' not in data['settings']


tools = Path.home() / 'bin'
tools.mkdir()
for name, script in [('lpstat', 'echo Office accepting requests'),
                     ('lp', 'printf "%s\\n" "$@" > "$HOME/args"; for f do :; done; cat "$f" > "$HOME/printed"')]:
    (tools / name).write_text('#!/bin/sh\n' + script + '\n')
    (tools / name).chmod(0o700)
env = dict(os.environ, DBUS_SYSTEM_BUS_ADDRESS='unix:path=/nonexistent', PATH=f'{tools}:{os.environ["PATH"]}')
with subprocess.Popen([sys.argv[1]], env=env) as backend:
    try:
        subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', service], check=True)
        check_files()
        check_apps()
        check_access()
        check_account()
        check_launcher()
        check_print()
    finally:
        backend.terminate()
