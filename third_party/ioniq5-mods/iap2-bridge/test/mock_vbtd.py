#!/usr/bin/env python3
"""Stand-in for vbtd's D-Bus surface on a private session bus, for the desk test.

Process name starts with "vbtd" so the bridge's /proc lookup finds it. Exposes an Adapter
(ListenSPP), a Device (ConnectSPP) and - on SIGUSR1, i.e. "the phone connected" - a SerialPort
(SendData + UUID attributes). Every call is appended to the log given as argv[1].
Control files next to that log: `listen_fail` = N (the next N ListenSPP calls return 7, as vbtd's
does before its SPP layer is enabled), `bt_connected` (the Device reports Connected).
SIGUSR2 takes the Device off the bus or puts it back (at boot vbtd registers it after the adapter).
"""
import ctypes
import os
import signal
import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

ctypes.CDLL(None).prctl(15, b"vbtd-mock", 0, 0, 0)  # PR_SET_NAME
dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
_name = dbus.service.BusName("org.bluez.Adapter.mock", bus)
LOG = open(sys.argv[1], "a", buffering=1)
CTL = os.path.dirname(os.path.abspath(sys.argv[1]))
DEV = "/org/bluez/hci0/dev_68_A7_29_41_F9_32"


class Adapter(dbus.service.Object):
    @dbus.service.method("org.bluez.Adapter", in_signature="ss", out_signature="i")
    def ListenSPP(self, uuid, name):
        f = os.path.join(CTL, "listen_fail")
        n = int(open(f).read() or 0) if os.path.exists(f) else 0
        if n > 0:
            open(f, "w").write(str(n - 1))
            LOG.write(f"ListenSPP {uuid} {name} -> 7\n")
            return 7
        LOG.write(f"ListenSPP {uuid} {name}\n")
        return 0


class Device(dbus.service.Object):
    @dbus.service.method("org.bluez.Device", in_signature="ss", out_signature="i")
    def ConnectSPP(self, uuid, name):
        LOG.write(f"ConnectSPP {uuid} {name}\n")
        return 0

    @dbus.service.method("org.bluez.Device", in_signature="", out_signature="b")
    def getConnectedAttribute(self):
        return os.path.exists(os.path.join(CTL, "bt_connected"))


class SerialPort(dbus.service.Object):
    @dbus.service.method("org.bluez.SerialPort", in_signature="ay", out_signature="i")
    def SendData(self, data):
        LOG.write("SendData " + bytes(data).hex() + "\n")
        return 0

    @dbus.service.method("org.bluez.SerialPort", in_signature="", out_signature="s")
    def getLocalUUIDAttribute(self):
        return "00000000-DECA-FADE-DECA-DEAFDECACAFF"

    @dbus.service.method("org.bluez.SerialPort", in_signature="", out_signature="s")
    def getRemoteUUIDAttribute(self):
        return ""


Adapter(bus, "/org/bluez/hci0")
DEVICE = Device(bus, DEV)


ON_BUS = [True]


def toggle_device():
    if ON_BUS[0]:
        DEVICE.remove_from_connection()
        LOG.write("device removed\n")
    else:
        DEVICE.add_to_connection(bus, DEV)
        LOG.write("device added\n")
    ON_BUS[0] = not ON_BUS[0]
    return True


PORTS = []


def phone_connected():
    # every connection gets its own object, like vbtd's (serial0, serial1, ...)
    PORTS.append(SerialPort(bus, DEV + "/serial%d" % len(PORTS)))
    LOG.write("serial created\n")
    return True


GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, phone_connected)
GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR2, toggle_device)
GLib.MainLoop().run()
