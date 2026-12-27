"""Run under dbus-run-session. Both buses point at the private test daemon."""

import os
import select
import subprocess
import sys
import tempfile
import time

from gi.repository import Gio, GLib

address = os.environ['DBUS_SESSION_BUS_ADDRESS']
bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
variant = GLib.Variant
service = 'org.freedesktop.impl.portal.desktop.wstk'
desktop = '/org/freedesktop/portal/desktop'
impl = 'org.freedesktop.impl.portal.'
request = desktop + '/request/test/hold'
first = desktop + '/session/test/first'
second = desktop + '/session/test/second'
login = 'org.freedesktop.login1'
login_path = '/org/freedesktop/login1'
saver = 'org.freedesktop.ScreenSaver'
saver_path = '/org/freedesktop/ScreenSaver'
gnome_saver = 'org.gnome.ScreenSaver'
gnome_saver_path = '/org/gnome/ScreenSaver'
manager = 'org.gnome.SessionManager'
client = manager + '.ClientPrivate'
client_path = '/org/gnome/SessionManager/Client1'
events = []
states = []
readers = []
held = []


def wait(predicate):
    deadline = time.monotonic() + 4
    while not predicate():
        assert time.monotonic() < deadline, (events, states)
        GLib.MainContext.default().iteration(False)
        time.sleep(0.002)


def mock(conn, sender, path, iface, method, params, call):
    events.append((method, params.unpack()))
    if method == 'Inhibit' and iface == login + '.Manager':
        reader, writer = os.pipe()
        readers.append(reader)
        fds = Gio.UnixFDList.new()
        index = fds.append(writer)
        os.close(writer)
        call.return_value_with_unix_fd_list(variant('(h)', (index,)), fds)
    elif method == 'Inhibit' and iface == saver:
        held.append(call)
    elif method == 'Inhibit':
        call.return_value(variant('(u)', (42,)))
    elif method == 'GetActive' and iface == gnome_saver:
        held.append(call)
    elif method == 'GetActive':
        call.return_value(variant('(b)', (True,)))
    elif method == 'RegisterClient':
        call.return_value(variant('(o)', (client_path,)))
    else:
        call.return_value(None)


def register(path, iface, **methods):
    xml = f'<node><interface name="{iface}">'
    for method, (inputs, outputs) in methods.items():
        xml += f'<method name="{method}">'
        xml += ''.join(f'<arg type="{t}" direction="in"/>' for t in inputs)
        xml += ''.join(f'<arg type="{t}" direction="out"/>' for t in outputs)
        xml += '</method>'
    info = Gio.DBusNodeInfo.new_for_xml(xml + '</interface></node>')
    bus.register_object(path, info.interfaces[0], mock, None, None)


def own(name):
    result = bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus',
                           'org.freedesktop.DBus', 'RequestName', variant('(su)', (name, 4)),
                           None, 0, 2000, None)
    assert result.unpack() == (1,)


def start(method, args=None, path=desktop, iface='Inhibit', conn=bus):
    pending = []
    conn.call(service, path, impl + iface, method, args, None, 0, 3000, None,
              lambda c, result: pending.append((c, result)))
    return pending


def finish(pending, error=False):
    wait(lambda: pending)
    conn, result = pending.pop()
    try:
        reply = conn.call_finish(result)
    except GLib.Error as exc:
        assert error and Gio.DBusError.is_remote_error(exc), exc
    else:
        assert not error
        return reply.unpack()


def inhibit(flags, conn=bus):
    opts = {'reason': variant('s', 'Playback')}
    return start('Inhibit', variant('(ossua{sv})', (request, 'player', '', flags, opts)), conn=conn)


def monitor(path, conn=bus):
    return finish(start('CreateMonitor', variant('(ooss)', (request, path, 'player', '')), conn=conn))


def close(path, error=False, conn=bus):
    finish(start('Close', None, path, 'Request' if path == request else 'Session', conn), error)


def state(path, number, active=False):
    expected = (path, {'session-state': number, 'screensaver-active': active})
    wait(lambda: expected in states)
    states.remove(expected)


def check():
    subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', service], check=True)
    bus.signal_subscribe(service, impl + 'Inhibit', 'StateChanged', desktop, None, 0,
                         lambda *args: states.append(args[5].unpack()))
    for invalid in (0, 1, 2, 16):
        finish(inhibit(invalid), error=True)

    peer = Gio.DBusConnection.new_for_address_sync(
        address, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
        None, None)
    for flags, what in [(4, 'sleep'), (8, 'idle'), (12, 'sleep:idle')]:
        finish(inhibit(flags))
        assert events.pop() == ('Inhibit', (what, 'player', 'Playback', 'block'))
        finish(inhibit(flags), error=True)
        close(request, error=True, conn=peer)
        reader = readers.pop()
        assert not select.select([reader], [], [], 0)[0]
        close(request)
        assert select.select([reader], [], [], 1)[0] and os.read(reader, 1) == b''
        os.close(reader)
        close(request, error=True)

    assert monitor(first) == (0,) and monitor(first) == (2,)
    state(first, 1)
    for ending in (True, False):
        bus.emit_signal(None, login_path, login + '.Manager', 'PrepareForShutdown', variant('(b)', (ending,)))
        state(first, 3 if ending else 1)

    own(saver)
    state(first, 1, True)
    bus.emit_signal(None, saver_path, saver, 'ActiveChanged', variant('(b)', (False,)))
    state(first, 1)
    pending = inhibit(8)
    wait(lambda: held)
    close(request)  # The cookie has not arrived yet.
    held.pop().return_value(variant('(u)', (0,)))
    finish(pending, error=True)
    wait(lambda: ('UnInhibit', (0,)) in events)

    # A newer signal supersedes GetActive even if it matches the default.
    own(gnome_saver)
    wait(lambda: held)
    bus.emit_signal(None, gnome_saver_path, gnome_saver, 'ActiveChanged', variant('(b)', (False,)))
    held.pop().return_value(variant('(b)', (True,)))
    assert monitor(second) == (0,)
    state(second, 1)
    close(second)
    assert not states, states

    # Only changes to the combined screensaver state should be signalled.
    for iface, path in [(saver, saver_path), (gnome_saver, gnome_saver_path)]:
        bus.emit_signal(None, path, iface, 'ActiveChanged', variant('(b)', (True,)))
    state(first, 1, True)
    for iface, path in [(saver, saver_path), (gnome_saver, gnome_saver_path)]:
        bus.emit_signal(None, path, iface, 'ActiveChanged', variant('(b)', (False,)))
    state(first, 1)
    assert not states, states

    bus.emit_signal(None, login_path, login + '.Manager', 'PrepareForShutdown', variant('(b)', (True,)))
    state(first, 3)
    own(manager)
    wait(lambda: ('RegisterClient', ('org.freedesktop.portal', '')) in events)
    state(first, 1)
    finish(inhibit(15, peer))
    assert ('Inhibit', ('player', 0, 'Playback', 15)) in events
    assert monitor(second, peer) == (0,)
    state(second, 1)
    close(second, error=True)
    ack = ('EndSessionResponse', (True, ''))
    bus.emit_signal(None, client_path, client, 'QueryEndSession', variant('(u)', (0,)))
    state(first, 2)
    state(second, 2)
    finish(start('QueryEndResponse', variant('(o)', (first,))))
    # A repeated query notifies both monitors without resetting the first reply.
    bus.emit_signal(None, client_path, client, 'QueryEndSession', variant('(u)', (0,)))
    state(first, 2)
    state(second, 2)
    assert ack not in events
    peer.close_sync(None)  # Releases both its inhibitor and pending monitor.
    wait(lambda: ('Uninhibit', (42,)) in events and ack in events)
    close(second, error=True)
    bus.emit_signal(None, client_path, client, 'CancelEndSession', None)
    state(first, 1)
    started = time.monotonic()
    bus.emit_signal(None, client_path, client, 'QueryEndSession', variant('(u)', (0,)))
    state(first, 2)
    wait(lambda: events.count(ack) == 2)  # One-second fallback.
    assert time.monotonic() - started >= 0.95
    bus.emit_signal(None, client_path, client, 'EndSession', variant('(u)', (0,)))
    wait(lambda: states or events.count(ack) == 3)
    assert states, 'EndSessionResponse preceded the Ending signal'
    state(first, 3)
    wait(lambda: events.count(ack) == 3)
    bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus',
                  'ReleaseName', variant('(s)', (manager,)), None, 0, 2000, None)
    assert monitor(second) == (0,)
    state(second, 3)  # logind is still shutting down.
    close(second)
    bus.emit_signal(None, login_path, login + '.Manager', 'PrepareForShutdown', variant('(b)', (False,)))
    state(first, 1)
    close(first)
    close(first, error=True)
    finish(start('QueryEndResponse', variant('(o)', (first,))), error=True)
    assert not states, states


register(login_path, login + '.Manager', Inhibit=('ssss', 'h'))
register(saver_path, saver, Inhibit=('ss', 'u'), UnInhibit=('u', ''), GetActive=('', 'b'))
register(gnome_saver_path, gnome_saver, GetActive=('', 'b'))
register('/org/gnome/SessionManager', manager, RegisterClient=('ss', 'o'),
         Inhibit=('susu', 'u'), Uninhibit=('u', ''))
register(client_path, client, EndSessionResponse=('bs', ''))
own(login)
with tempfile.TemporaryDirectory() as tmp:
    env = dict(os.environ, HOME=tmp, XDG_CONFIG_HOME=tmp, XDG_RUNTIME_DIR=tmp,
               DBUS_SYSTEM_BUS_ADDRESS=address, G_DEBUG='fatal-warnings')
    for key in ('WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'DISPLAY'):
        env.pop(key, None)
    backend = subprocess.Popen([sys.argv[1]], env=env)
    try:
        check()
    finally:
        backend.terminate()
        backend.wait()
