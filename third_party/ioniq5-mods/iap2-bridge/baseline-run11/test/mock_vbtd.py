#!/usr/bin/env python3
"""Stand-in for vbtd's D-Bus surface on a private session bus, for the desk test.

Process name starts with "vbtd" so the bridge's /proc lookup finds it. Exposes an Adapter
(ListenSPP), a Device (ConnectSPP) and - on SIGUSR1, i.e. "the phone connected" - a SerialPort
(SendData + UUID attributes). Every call is appended to the log given as argv[1].
"""
import ctypes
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
DEV = "/org/bluez/hci0/dev_68_A7_29_41_F9_32"


class Adapter(dbus.service.Object):
    @dbus.service.method("org.bluez.Adapter", in_signature="ss", out_signature="i")
    def ListenSPP(self, uuid, name):
        LOG.write(f"ListenSPP {uuid} {name}\n")
        return 0


class Device(dbus.service.Object):
    @dbus.service.method("org.bluez.Device", in_signature="ss", out_signature="i")
    def ConnectSPP(self, uuid, name):
        LOG.write(f"ConnectSPP {uuid} {name}\n")
        return 0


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
Device(bus, DEV)


PORTS = []


def phone_connected():
    # every connection gets its own object, like vbtd's (serial0, serial1, ...)
    PORTS.append(SerialPort(bus, DEV + "/serial%d" % len(PORTS)))
    LOG.write("serial created\n")
    return True


GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, phone_connected)
GLib.MainLoop().run()
