"""Run under dbus-run-session with the backend executable as argv[1]."""

import base64
import os
import subprocess
import sys
import tempfile

from gi.repository import Gio, GLib

V = GLib.Variant
name = 'org.freedesktop.impl.portal.desktop.wstk'
interface = 'org.freedesktop.impl.portal.Notification'
service = 'org.freedesktop.Notifications'
path = '/org/freedesktop/Notifications'
app = 'org.example.Test-App'
bus = Gio.bus_get_sync(Gio.BusType.SESSION)
events = []
loop = GLib.MainLoop()


def receive(connection, sender, object_path, iface, method, args, invocation):
    events.append((method, args.unpack(), invocation))
    loop.quit()


def expect(method):
    if not events:
        timer = GLib.timeout_add_seconds(5, loop.quit)
        loop.run()
        assert events, f'Timed out waiting for {method}'
        GLib.source_remove(timer)
    actual, args, invocation = events.pop(0)
    assert actual == method, (actual, args)
    if method == 'Notify':
        return args, invocation
    if invocation:
        invocation.return_value(None)
    return args


def request_name(destination):
    result = bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus',
                           'org.freedesktop.DBus', 'RequestName', V('(su)', (destination, 4)),
                           None, 0, 5000, None)
    assert result.unpack() == (1,)


def serve(destination, object_path, iface, methods):
    request_name(destination)
    xml = f'<node><interface name="{iface}">{methods}</interface></node>'
    info = Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0]
    bus.register_object(object_path, info, receive, None, None)


def emit(member, number, value):
    signature = '(uu)' if member == 'NotificationClosed' else '(us)'
    bus.emit_signal(None, path, service, member, V(signature, (number, value)))


def check():
    subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', name], check=True)
    portal = Gio.DBusProxy.new_sync(bus, 0, None, name, '/org/freedesktop/portal/desktop', interface)
    destinations = []

    def observe(connection, message, incoming, data):
        if incoming and message.get_interface() == interface and message.get_member() == 'ActionInvoked':
            destinations.append(message.get_destination())
        return message

    bus.add_filter(observe, None)
    portal.connect('g-signal', lambda p, sender, method, args:
                   receive(bus, sender, None, interface, method, args, None))
    assert portal.get_cached_property('version').unpack() == 2
    assert portal.get_cached_property('SupportedOptions').unpack() == {}
    data = {'title': V('s', 'Meeting'), 'body': V('s', 'Room 3'), 'priority': V('s', 'urgent'),
            'icon': V('(sv)', ('themed', V('as', ['calendar', 'fallback']))),
            'default-action': V('s', 'app.open'), 'default-action-target': V('u', 42),
            'buttons': V('aa{sv}', [{'label': V('s', 'Later'), 'action': V('s', 'snooze'),
                                     'target': V('s', 'hour')}])}
    portal.AddNotification('(ssa{sv})', app, 'event', data)
    args, first = expect('Notify')
    key = args[5][2]
    assert key and key != 'default' and 'hour' not in key and 'snooze' not in key
    assert args == ('', 0, 'calendar', 'Meeting', 'Room 3',
                    ['default', '', key, 'Later'],
                    {'desktop-entry': app, 'urgency': 2}, -1), args
    # Hold the reply until both an update and an unrelated withdrawal arrive.
    portal.AddNotification('(ssa{sv})', app, 'event', dict(data, priority=V('s', 'low')))
    portal.AddNotification('(ssa{sv})', 'org.example.Other', 'event', {})
    args, other = expect('Notify')
    assert args[1] == 0 and args[6]['urgency'] == 1
    portal.RemoveNotification('(ss)', 'org.example.Other', 'event')
    other.return_value(V('(u)', (11,)))
    assert expect('CloseNotification') == (11,)
    first.return_value(V('(u)', (12,)))
    args, update = expect('Notify')
    assert args[1] == 12 and args[6]['urgency'] == 0
    update.return_value(V('(u)', (13,)))
    emit('ActivationToken', 13, 'token')
    emit('ActionInvoked', 13, 'app.not-requested')
    emit('ActionInvoked', 13, 'default')
    platform = {'activation-token': 'token', 'desktop-startup-id': 'token'}
    assert expect('ActivateAction') == ('open', [42], platform)
    emit('ActionInvoked', 13, 'default')
    portal.AddNotification('(ssa{sv})', app, 'event', data)
    args, again = expect('Notify')
    assert args[1] == 0
    again.return_value(V('(u)', (14,)))
    emit('ActivationToken', 14, 'token')
    emit('ActionInvoked', 14, args[5][2])
    assert expect('Activate') == (platform,)
    assert expect('ActionInvoked') == (app, 'event', 'snooze', ['hour', platform])
    assert destinations == [bus.get_unique_name()]

    hints = {'category': V('s', 'im.received'), 'sound': V('s', 'silent'),
             'priority': V('s', 'high'), 'display-hint': V('as', ['transient', 'show-as-new']),
             'markup-body': V('s', 'Read <a href="https://example.org">A &amp; <b>B</b></a>.'),
             'buttons': V('aa{sv}', [{'label': V('s', 'First'), 'action': V('s', 'default')},
                                      {'action': V('s', 'app.hidden')},
                                      {'label': V('s', 'Next'), 'action': V('s', 'app.next')}])}
    portal.AddNotification('(ssa{sv})', app, 'hint', {})
    _, old = expect('Notify')
    portal.AddNotification('(ssa{sv})', app, 'hint', hints)
    old.return_value(V('(u)', (21,)))
    assert expect('CloseNotification') == (21,)
    args, replacement = expect('Notify')
    assert args[1] == 0 and args[4] == 'Read A & B.'
    assert args[6] == {'desktop-entry': app, 'urgency': 1, 'transient': True,
                       'category': 'im.received', 'suppress-sound': True}
    first_key, first_label, second_key, second_label = args[5]
    assert first_label == 'First' and second_label == 'Next'
    assert first_key != second_key and 'default' not in (first_key, second_key)
    replacement.return_value(V('(u)', (22,)))
    emit('ActionInvoked', 22, 'default')
    emit('ActionInvoked', 22, first_key)
    assert expect('Activate') == ({},)
    assert expect('ActionInvoked') == (app, 'hint', 'default', [{}])
    hints['body'] = V('s', 'Plain & <literal>')
    portal.AddNotification('(ssa{sv})', app, 'hint', hints)
    args, current = expect('Notify')
    assert args[4] == 'Plain & <literal>'
    current.return_value(V('(u)', (23,)))
    emit('ActionInvoked', 23, first_key)
    emit('ActionInvoked', 23, args[5][2])
    assert expect('ActivateAction') == ('next', [], {})

    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
                           '+A8AAQUBAScY42YAAAAASUVORK5CYII=')
    portal.AddNotification('(ssa{sv})', app, 'event', {'icon': V('(sv)', ('bytes', V('ay', png)))})
    args, image = expect('Notify')
    pixels = args[6]['image-data']
    assert pixels[:6] == (1, 1, 4, True, 8, 4) and len(pixels[6]) == 4, pixels
    image.return_value(V('(u)', (15,)))
    emit('NotificationClosed', 15, 2)
    portal.RemoveNotification('(ss)', app, 'event')
    fd = os.memfd_create('icon', os.MFD_ALLOW_SEALING)
    try:
        os.write(fd, png)
        fds = Gio.UnixFDList.new()
        icon = V('(sv)', ('file-descriptor', V('h', fds.append(fd))))
        params = V('(ssa{sv})', (app, 'event', {'icon': icon}))
        portal.call_with_unix_fd_list_sync('AddNotification', params, 0, 5000, fds, None)
    finally:
        os.close(fd)
    args, image = expect('Notify')
    assert args[1] == 0 and args[6]['image-data'] == pixels
    image.return_value(V('(u)', (16,)))
    portal.RemoveNotification('(ss)', app, 'event')
    assert expect('CloseNotification') == (16,)

    # An id from a previous owner must never replace or close a new owner's notification.
    portal.AddNotification('(ssa{sv})', app, 'event', data)
    _, pending = expect('Notify')
    bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus',
                  'ReleaseName', V('(s)', (service,)), None, 0, 5000, None)
    request_name(service)
    pending.return_value(V('(u)', (17,)))
    portal.AddNotification('(ssa{sv})', app, 'event', {})
    args, fresh = expect('Notify')
    assert args[1] == 0
    fresh.return_value(V('(u)', (17,)))
    portal.RemoveNotification('(ss)', app, 'event')
    assert expect('CloseNotification') == (17,)


serve(service, path, service, '''
    <method name="Notify"><arg type="s"/><arg type="u"/><arg type="s"/><arg type="s"/>
      <arg type="s"/><arg type="as"/><arg type="a{sv}"/><arg type="i"/>
      <arg type="u" direction="out"/></method>
    <method name="CloseNotification"><arg type="u"/></method>''')
serve(app, '/org/example/Test_App', 'org.freedesktop.Application', '''
    <method name="Activate"><arg type="a{sv}"/></method>
    <method name="ActivateAction"><arg type="s"/><arg type="av"/><arg type="a{sv}"/></method>''')
with tempfile.TemporaryDirectory() as config:
    env = dict(os.environ, XDG_CONFIG_HOME=config, HOME=config, G_DEBUG='fatal-warnings')
    with subprocess.Popen([sys.argv[1]], env=env) as backend:
        try:
            check()
        finally:
            backend.terminate()
