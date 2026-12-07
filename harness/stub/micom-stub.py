#!/usr/bin/env python3
"""Stand-in for com.lge.car.micom on the system bus: accepts the calls the bridge/apps make and logs
them, so veh-ctl and the launcher can be exercised without a vehicle."""
import dbus, dbus.service, dbus.mainloop.glib
from gi.repository import GLib

BUS = "com.lge.car.micom"

class Can(dbus.service.Object):
    @dbus.service.method("com.lge.car.micom.can", in_signature="ay", out_signature="b")
    def SetCANMicomRecv(self, frame):
        print("SetCANMicomRecv", " ".join("%02x" % b for b in frame), flush=True)
        return True

    @dbus.service.method("com.lge.car.micom.can", in_signature="", out_signature="b")
    def GetCANMicomRecv(self):
        return True

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SystemBus()
name = dbus.service.BusName(BUS, bus)
can = Can(bus, "/Can")
print("micom stub up as", BUS, "/Can", flush=True)
GLib.MainLoop().run()
