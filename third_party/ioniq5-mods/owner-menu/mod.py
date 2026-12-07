#!/usr/bin/env python3
"""owner-menu: an extra "Owner" entry in the home screen's menu, with its own icon and page.

A mod is a script that turns firmware files into modified copies:   mod.py <firmware-root> <out-dir>
It reads originals below <firmware-root> and writes the changed files to the same relative path
below <out-dir>/root/, and files of its own to <out-dir>/assets/.  When the mod is enabled
(MODS=owner-menu ./start.sh) the VM bind-mounts the copies over the originals; the firmware's
partitions are not changed.  Inside the unit the mod's directory is /usr/src/mods/owner-menu.

How the home menu works (AppHomeScreen; plain QML under /app/share/AppHomeScreen/qml_eco3.0):
  * On this unit (-gui:3, wide display) the home screen is HomeScreen/QHMI_HomeScreenMain_Advanced.qml:
    a pager with the dashboard and up to three menu pages of 6x2 entries (component/QMenuPageNoDrag).
  * Each page is a C++ list model (AllMenuPage1Display..3Display) of C++ objects (AppHomeDataModel:
    itemID, label, iconN/P/F/D, visible, tonedown, ...).  The set of entries is compiled into the
    application; QML cannot create such an object.
  * A page draws every entry with one delegate (QMenuItemNoDrag -> QMenuItemNoDragComp): the label
    goes through TranslationsModel.getDefineLocalize(label), the icon is imgPath + iconN from the
    theme's image provider (image://AppHomeScreen/home/99x99/<name>.png).
  * A tap on an entry runs
        QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_MAIN_LIST_ITEMCLICKED, itemID)
    and the C++ side starts the application that belongs to the id.

What this mod changes (three QML files):
  * QMenuPageNoDrag gets a property `extraEntries`: entries described in QML, drawn with the page's
    own delegate in the cells the firmware leaves free.
  * QMenuItemNoDragComp accepts an icon that is a file: URL (not only a theme image name).
  * The home screen gives the last menu page one extra entry ("Owner", id 9001), handles its tap
    itself, and contains the Owner page.
"""
import os, sys
src, out = sys.argv[1], sys.argv[2]
Q = "app/share/AppHomeScreen/qml_eco3.0/"
UNIT_DIR = "/usr/src/mods/owner-menu"


def edit(rel, fn):
    s = open(os.path.join(src, rel), encoding="utf-8").read()
    n = fn(s)
    assert n != s, rel + ": nothing changed"
    p = os.path.join(out, "root", rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w", encoding="utf-8").write(n)
    print("  modified", rel)


def once(s, old, new):
    assert s.count(old) == 1, "anchor found %dx: %r" % (s.count(old), old[:70])
    return s.replace(old, new)


# ---- 1. the menu page: entries that come from QML -------------------------------------------
PAGE = '''
    // ---- MOD owner-menu: entries described in QML ------------------------------------------
    // extraEntries is a list of {itemID, label, iconN, ...}.  A page model always has one row per
    // cell; the cells the firmware does not use hold rows with visible === false.  The extra
    // entries are drawn in those free cells by the page's own delegate, from a ListModel with the
    // same role names that is laid out in a grid on top of the page (a placeholder row for every
    // cell the firmware uses).  Entries that do not fit on the page are left out.
    property var extraEntries: []
    ListModel { id: extraModel }
    function rebuildExtra()
    {
        extraModel.clear()
        if (!extraEntries || extraEntries.length === 0 || !pageModel)
            return
        var blank = { itemID: -1, label: "", iconN: "", iconP: "", iconF: "", iconD: "", visible: false,
                      visibleForEdit: false, tonedown: false, isAVSelected: false, isdummy: false, pos: -1 }
        var next = 0
        for (var i = 0; i < pageModel.getCount(); i++) {
            var e = {}
            for (var k in blank)
                e[k] = blank[k]
            if (next < extraEntries.length && pageModel.getItem(i).visible !== true) {
                for (k in blank)
                    if (extraEntries[next][k] !== undefined)
                        e[k] = extraEntries[next][k]
                e.visible = true
                next++
            }
            extraModel.append(e)
        }
    }
    onExtraEntriesChanged: rebuildExtra()
    onCountChanged: rebuildExtra()
    Component.onCompleted: rebuildExtra()
    Connections {
        target: root.pageModel ? root.pageModel : null
        ignoreUnknownSignals: true
        onDataChanged: root.rebuildExtra()
        onModelReset: root.rebuildExtra()
    }
    Grid {
        z: 2
        columns: Math.max(1, Math.floor(root.width / root.cellWidth))
        Repeater { model: extraModel; delegate: root.delegate }
    }
    // ---- end MOD ---------------------------------------------------------------------------
'''



def page_switch(active, y):
    """Segmented Owner | Logs switch, drawn at the same spot on both pages."""
    seg = []
    for i, (key, label) in enumerate((("owner", "Owner"), ("logs", "Logs"))):
        on = key == active
        mid = "ps_%s_%s" % (active, key)
        seg.append(
            '            Rectangle { x: %d; y: 4; width: 184; height: 56; radius: 9\n'
            '                color: %s\n'
            '                Text { anchors.centerIn: parent; font.pixelSize: 30; font.bold: %s; color: "%s"; text: "%s" }\n'
            '                MouseArea { id: %s; anchors.fill: parent%s } }\n'
            % (4 + i * 188, '"#27c08a"' if on else '%s.pressed ? "#2a6f8f" : "transparent"' % mid,
               "true" if on else "false", "#06130d" if on else "#e6e8ea", label, mid,
               "" if on else '; onClicked: root.showPage("%s")' % key))
    return ('        // ---- Owner | Logs page switch ----\n'
            '        Rectangle {\n'
            '            x: 1316; y: %d; width: 384; height: 64; radius: 12\n' % y +
            ''
            '            color: "#14161b"; border.width: 1; border.color: "#2d313a"\n'
            + "".join(seg) + '        }\n')

def page(s):
    return once(s, "    model: pageModel\n", "    model: pageModel\n" + PAGE)


# ---- 2. the entry: icon from a file ----------------------------------------------------------
def item(s):
    return once(s,
        "property var iconSource: [imgPath+iconN,imgPath+iconP, imgPath+iconF, imgPath+iconD]",
        "// MOD owner-menu: an icon name that is a file: URL is used as it is\n"
        "    function iconUrl(name) { return name.indexOf(\"file:\") === 0 ? name : imgPath + name }\n"
        "    property var iconSource: [iconUrl(iconN), iconUrl(iconP), iconUrl(iconF), iconUrl(iconD)]")


# ---- 3. the home screen: the Owner entry and its page ------------------------------------------
HOME = '''
    // ---- MOD owner-menu ---------------------------------------------------------------------
    property int ownerItemId: 9001
    property int logsItemId: 9003
    property string ownerIcon: "file://@DIR@/assets/owner_99.png"
    property string logsIcon: "file://@DIR@/assets/logs_99.png"
    property string logDir: "file:///rw_data/om"
    property string runSelectedUrl: ""      // the file picked in the Run-from-USB panel
    property string runSelectedName: ""
    property var ownerEntries: [ { itemID: ownerItemId, label: "Owner", iconN: ownerIcon, iconP: ownerIcon,
                                   iconF: ownerIcon, iconD: ownerIcon },
                                 { itemID: logsItemId, label: "Logs", iconN: logsIcon, iconP: logsIcon,
                                   iconF: logsIcon, iconD: logsIcon } ]

    // Owner <-> Logs in one tap (the switch at the top right of both pages). Logs re-reads the folder
    // and the open file, so a log that has just started (e.g. can-log.log) shows up at once.
    function showPage(p)
    {
        ownerPanel.visible = (p === "owner")
        logsPanel.visible = (p === "logs")
        if (p === "owner")
            root.refreshToggles()
        else
            root.refreshLogs()
    }

    // Every tap on a menu entry comes through here: ours opens the page below, the others go to
    // the firmware as before.
    function ownerMenuTapped(itemId)
    {
        if (itemId === ownerItemId) {
            ownerPanel.visible = true
            root.refreshToggles()
        }
        else if (itemId === logsItemId) {
            logsPanel.visible = true
            root.refreshLogs()
        }
        else
            QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_MAIN_LIST_ITEMCLICKED, itemId)
    }

    // The Logs page list: every exportable file on the head unit (/rw_data/om, plus the CAN captures
    // in can/ and camera clips in cam/), as the service lists them: "<relative path> <bytes>" per
    // line. Ticks survive a refresh (matched by name); the open file is re-read.
    property string logOpen: ""             // relative path of the file shown on the right
    property int logSelCount: 0
    function refreshLogs()
    {
        var keep = {}
        for (var i = 0; i < logFiles.count; i++)
            if (logFiles.get(i).sel) keep[logFiles.get(i).name] = true
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            logFiles.clear(); root.logSelCount = 0
            if (xhr.status !== 200 && xhr.status !== 0) { logsEmpty.text = "(no helper service - status " + xhr.status + ")"; return }
            logsEmpty.text = "(no logs on the head unit)"
            var lines = ("" + xhr.responseText).split("\\n")
            for (var j = 0; j < lines.length; j++) {
                var w = lines[j].split(" ")
                if (w.length < 2 || !w[0].length) continue
                var on = keep[w[0]] === true
                logFiles.append({ name: w[0], size: parseInt(w[1]), sel: on })
                if (on) root.logSelCount++
            }
            if (root.logOpen.length) {
                for (var k = 0; k < logFiles.count; k++)
                    if (logFiles.get(k).name === root.logOpen) { root.showLog(root.logOpen, logFiles.get(k).size); return }
            }
        }
        try { xhr.open("GET", "http://127.0.0.1:8771/files", true); xhr.send(null) }
        catch (e) { logsEmpty.text = "(error: " + e + ")" }
    }
    function sizeText(b)
    {
        return b < 1024 ? (b + " B") : b < 1048576 ? (Math.round(b / 1024) + " KB")
             : ((Math.round(b / 104857.6) / 10) + " MB")
    }
    function toggleLog(i)
    {
        root.deleteArmed = false
        var on = !logFiles.get(i).sel
        logFiles.setProperty(i, "sel", on)
        root.logSelCount += on ? 1 : -1
    }
    function selectAllLogs(on)
    {
        root.deleteArmed = false
        for (var i = 0; i < logFiles.count; i++) logFiles.setProperty(i, "sel", on)
        root.logSelCount = on ? logFiles.count : 0
    }

    // Read a local file and show it on the Logs page.  Qt 5.4 QML does NOT allow synchronous
    // XMLHttpRequest, so this reads asynchronously and fills logsText from the callback.  file://
    // lets a plain GET read /rw_data/om, so the logs need not be retrieved over USB. Clips, packet
    // captures and files over 4 MB are not loaded (the Text view would stall); they export as usual.
    function showLog(rel, size)
    {
        root.logOpen = rel
        logsTitle.text = rel
        logsFlick.contentY = 0
        logsImage.source = ""
        if (/\\.jpg$/.test(rel)) { logsText.text = ""; logsImage.source = root.logDir + "/" + rel; return }
        if (/\\.(mp4|pcap)$/.test(rel)) { logsText.text = "(" + root.sizeText(size) + " binary file - tick it and Export to USB to open it)"; return }
        if (size > 4194304) {
            logsText.text = "(" + root.sizeText(size) + " - too big to show here; tick it and Export to USB."
                          + (rel.indexOf("can/") === 0 ? "\\n can-log.log shows the latest CAN lines.)" : ")")
            return
        }
        var url = root.logDir + "/" + rel
        logsText.text = "(loading ...)"
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                if (xhr.status === 200 || xhr.status === 0)
                    logsText.text = (xhr.responseText && xhr.responseText.length) ? xhr.responseText : "(empty)"
                else
                    logsText.text = "(status " + xhr.status + " reading " + url + ")"
                logsFlick.contentY = 0
            }
        }
        try { xhr.open("GET", url, true); xhr.send(null) }
        catch (e) { logsText.text = "(error reading " + url + ": " + e + ")" }
    }

    // Copy the ticked files (none ticked: all of them) onto a USB stick, via the helper service,
    // which remounts the stick rw if the automounter left it read-only. The list goes base64-encoded,
    // one path per line. The reply names how many files + where.
    function exportLogs()
    {
        var names = []
        for (var i = 0; i < logFiles.count; i++)
            if (logFiles.get(i).sel) names.push(logFiles.get(i).name)
        exportStatus.text = "Exporting " + (names.length ? names.length + " file(s)" : "all") + " to USB ..."
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE)
                exportStatus.text = (xhr.status === 200 || xhr.status === 0)
                    ? ("" + xhr.responseText).replace(/\\s+$/, "") : ("export failed: no helper service (status " + xhr.status + ")")
        }
        var q = names.length ? ("?b64=" + Qt.btoa(names.join("\\n") + "\\n")) : ""
        try { xhr.open("GET", "http://127.0.0.1:8771/exportlog" + q, true); xhr.send(null) }
        catch (e) { exportStatus.text = "error: " + e }
    }

    // The red button: with files ticked it deletes those, with none it clears all logs and captures
    // (keeps the menu's own scripts + patched binaries). Either way the first tap only arms it; a
    // second tap within 4 s does it. Then the list is re-read.
    property bool deleteArmed: false
    function deleteTapped()
    {
        var names = []
        for (var i = 0; i < logFiles.count; i++)
            if (logFiles.get(i).sel) names.push(logFiles.get(i).name)
        if (!root.deleteArmed) {
            root.deleteArmed = true; deleteDisarm.restart()
            exportStatus.text = names.length ? ("Tap again to delete " + names.length + " file(s) from the head unit")
                                             : "Tap again to delete ALL logs and captures from the head unit"
            return
        }
        root.deleteArmed = false; deleteDisarm.stop()
        exportStatus.text = names.length ? "Deleting ..." : "Clearing logs ..."
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                exportStatus.text = (xhr.status === 200 || xhr.status === 0)
                    ? ("" + xhr.responseText).replace(/\\s+$/, "") : ("delete failed (status " + xhr.status + ")")
                if (!names.length || names.indexOf(root.logOpen) >= 0) {
                    root.logOpen = ""; logsTitle.text = "/rw_data/om"; logsText.text = "(select a file on the left)"; logsImage.source = ""
                }
                root.refreshLogs()
            }
        }
        var path = names.length ? ("/deletelog?b64=" + Qt.btoa(names.join("\\n") + "\\n")) : "/clearlogs"
        try { xhr.open("GET", "http://127.0.0.1:8771" + path, true); xhr.send(null) }
        catch (e) { exportStatus.text = "error: " + e }
    }

    // Open the "Run from USB" picker and point it at the stick. The service reports where the
    // stick is mounted (/media/usb, /run/media, ...); if it can't, fall back to /media/usb.
    function openRunPanel()
    {
        runPanel.visible = true
        root.runSelectedUrl = ""; root.runSelectedName = ""; runStatus.text = ""
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE) {
                var p = (xhr.status === 200 || xhr.status === 0) ? ("" + xhr.responseText) : ""
                while (p.length && (p.charAt(p.length - 1) === "\\n" || p.charAt(p.length - 1) === "\\r"
                       || p.charAt(p.length - 1) === " " || p.charAt(p.length - 1) === "\\t"))
                    p = p.substring(0, p.length - 1)
                runFolder.folder = (p && p.length) ? ("file://" + p) : "file:///media/usb"
            }
        }
        try { xhr.open("GET", "http://127.0.0.1:8771/usbpath", true); xhr.send(null) }
        catch (e) { runFolder.folder = "file:///media/usb" }
    }

    // Run the selected file off the USB, as root, via the service. The file URL is base64-encoded
    // (Qt.btoa) so any characters in the path survive the plain HTTP request untouched. Output goes
    // to the Logs page (usb-run.log). Works for shell scripts and binaries alike.
    function runFile(fileUrl)
    {
        var u = "" + fileUrl
        runStatus.text = "Running " + u.substring(u.lastIndexOf("/") + 1) + " ..."
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE)
                runStatus.text = (xhr.status === 200 || xhr.status === 0)
                    ? ("" + xhr.responseText) : ("run failed: no helper service (status " + xhr.status + ")")
        }
        try { xhr.open("GET", "http://127.0.0.1:8771/runfile?b64=" + Qt.btoa(u), true); xhr.send(null) }
        catch (e) { runStatus.text = "error: " + e }
    }

    // Call the localhost helper service (om_svc, running as root) that does the privileged work the
    // menu itself cannot: send raw CAN frames, run dbus-monitor. localhost carries no Smack label,
    // so App::home can reach it. Results are written to /rw_data/om and shown by the Logs page.
    property bool cpBootOn: false
    property bool sshOn: false
    property string sshNet: ""              // "<ssid>|<ip>|own|shared", from /state (om_ssh .ssh_net)
    property bool canlogOn: false
    property bool precondOn: false
    property bool confirmOn: false
    property bool starOn: false             // the star button opens this page
    property bool starPre: false            // the star button starts / stops pre-conditioning
    property bool stateSeen: false
    // one read fills every switch with the real on/off state when the Owner page opens (and once
    // after the home screen starts, retried until the service answers, for the star button)
    function refreshToggles()
    {
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && (xhr.status === 200 || xhr.status === 0)) {
                var t = "" + xhr.responseText
                if (t.indexOf("autostart=") < 0) return
                root.stateSeen = true
                root.starOn    = (t.indexOf("starkey=owner") >= 0)
                root.starPre   = (t.indexOf("starkey=precond") >= 0)
                if (root.starOn) root.starWait(-1)
                root.cpBootOn  = (t.indexOf("autostart=on") >= 0)
                root.sshOn     = (t.indexOf("ssh=on") >= 0)
                var n = t.indexOf("sshnet=")
                root.sshNet    = n >= 0 ? t.substring(n + 7).replace(/\\s+$/, "") : ""
                root.canlogOn  = (t.indexOf("canlog=on") >= 0)
                root.precondOn = (t.indexOf("precond=on") >= 0)
                root.confirmOn = (t.indexOf("confirm=on") >= 0)
            }
        }
        try { xhr.open("GET", "http://127.0.0.1:8771/state", true); xhr.send(null) }
        catch (e) { }
    }
    Timer { interval: 5000; repeat: true; triggeredOnStart: true; running: !root.stateSeen; onTriggered: root.refreshToggles() }

    // The star button: while it is on, one request at a time waits at the service for the next press
    // (/starkey?wait=<count seen>, answered at a press or after ~24 s) and a press opens the Owner
    // page. -1 answers at once: the first call of a home screen that was just loaded - it is, each time
    // it comes forward from another app, so a press made from there opens Owner if it is <= 3 s old.
    // The stock "Home" action of the button brings the home screen forward at the same moment and may
    // switch the page, so the page stays open for 3 s after a press.
    property bool starWaiting: false
    property double starAt: 0
    function starWait(n)
    {
        if (root.starWaiting && n < 0) return
        root.starWaiting = true
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return
            root.starWaiting = false
            if (!root.starOn) return
            var w = ("" + xhr.responseText).split(" ")
            var c = parseInt(w[0]), age = parseInt(w[1])
            if ((xhr.status !== 200 && xhr.status !== 0) || isNaN(c)) { starRetry.restart(); return }
            if (n >= 0 ? c !== n : (c > 0 && age <= 3)) root.openOwnerFromStar()
            root.starWait(c)
        }
        try { xhr.open("GET", "http://127.0.0.1:8771/starkey?wait=" + n, true); xhr.send(null) }
        catch (e) { root.starWaiting = false; starRetry.restart() }
    }
    Timer { id: starRetry; interval: 5000; onTriggered: if (root.starOn) root.starWait(-1) }
    function openOwnerFromStar()
    {
        root.starAt = Date.now()
        logsPanel.visible = false; runPanel.visible = false
        ownerPanel.visible = true
        root.refreshToggles()
    }
    function starHold() { return Date.now() - root.starAt < 3000 }
    // the two star-button switches: at most one is on, turning one on turns the other off
    function setStarMode(m)
    {
        root.starOn = (m === "owner"); root.starPre = (m === "precond")
        root.ownerCall("/starkey?mode=" + m, m === "owner" ? "Star button: Owner page"
                                           : m === "precond" ? "Star button: pre-conditioning" : "Star button off")
        if (root.starOn) root.starWait(-1)
    }
    function ownerCall(path, label)
    {
        ownerStatus.text = label + " ..."
        var xhr = new XMLHttpRequest()
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE)
                ownerStatus.text = (xhr.status === 200 || xhr.status === 0)
                    ? (xhr.responseText ? ("" + xhr.responseText) : (label + " sent"))
                    : (label + ": no helper service (status " + xhr.status + ")")
        }
        try { xhr.open("GET", "http://127.0.0.1:8771" + path, true); xhr.send(null) }
        catch (e) { ownerStatus.text = label + ": error " + e }
    }
    Connections { target: homepage; onCurrentIndexChanged: if (!root.starHold()) { ownerPanel.visible = false; logsPanel.visible = false; runPanel.visible = false } }
    onVisibleChanged: if (!visible && !root.starHold()) { ownerPanel.visible = false; logsPanel.visible = false; runPanel.visible = false }

    Rectangle {
        id: ownerPanel
        visible: false
        z: 1000
        anchors.fill: parent
        color: "#060709"
        // cool background: dark vertical gradient + two soft radial glows (teal + blue), drawn
        // with a Canvas (core QtQuick, no assets). Cards render opaque on top; the glow shows
        // around the header and in the gaps.
        Canvas {
            id: ownerBg
            anchors.fill: parent
            onPaint: {
                var ctx = getContext("2d")
                var g = ctx.createLinearGradient(0, 0, 0, height)
                g.addColorStop(0.0, "#0c1a1e"); g.addColorStop(0.45, "#08090d"); g.addColorStop(1.0, "#060709")
                ctx.fillStyle = g; ctx.fillRect(0, 0, width, height)
                var r1 = ctx.createRadialGradient(340, 150, 0, 340, 150, 760)
                r1.addColorStop(0, "rgba(39,192,138,0.20)"); r1.addColorStop(1, "rgba(39,192,138,0.0)")
                ctx.fillStyle = r1; ctx.fillRect(0, 0, width, height)
                var r2 = ctx.createRadialGradient(1680, 640, 0, 1680, 640, 680)
                r2.addColorStop(0, "rgba(44,168,255,0.14)"); r2.addColorStop(1, "rgba(44,168,255,0.0)")
                ctx.fillStyle = r2; ctx.fillRect(0, 0, width, height)
                // faint diagonal sheen
                var s = ctx.createLinearGradient(0, height, width, 0)
                s.addColorStop(0, "rgba(255,255,255,0.0)"); s.addColorStop(0.5, "rgba(255,255,255,0.02)")
                s.addColorStop(1, "rgba(255,255,255,0.0)")
                ctx.fillStyle = s; ctx.fillRect(0, 0, width, height)
            }
        }
        MouseArea { anchors.fill: parent }          // swallow touches to the menu beneath

        // ---- header ----
        Image { x: 64; y: 104; width: 64; height: 64; source: root.ownerIcon }
        Text { x: 148; y: 104; color: "#f2f4f6"; font.pixelSize: 50; font.bold: true; text: "Owner" }
        Text { x: 150; y: 164; color: "#7b818a"; font.pixelSize: 26; text: "Battery pre-conditioning & diagnostics" }
        Rectangle {
            x: 1716; y: 108; width: 140; height: 64; radius: 12
            color: backArea.pressed ? "#2a6f8f" : "#1b1e25"; border.width: 1; border.color: "#2d313a"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 30; text: "Back" }
            MouseArea { id: backArea; anchors.fill: parent; onClicked: ownerPanel.visible = false }
        }
@PAGESWITCH_owner@
        // ---- scrollable row of cards: 3 fit on screen, swipe left for the USB Script card ----
        Flickable {
            id: ownerCards
            x: 64; y: 214; width: 1792; height: 360; clip: true
            contentWidth: cardsRow.width; contentHeight: height
            flickableDirection: Flickable.HorizontalFlick
            Row {
                id: cardsRow
                spacing: 24
                // --- card: battery pre-conditioning ---
                Rectangle {
                    width: 720; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 32; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2
                           text: "BATTERY PRE-CONDITIONING" }
                    // the request only works with the car's "Battery conditioning mode" on (EV settings)
                    Rectangle { x: 32; y: 82; width: 18; height: 18; radius: 9
                                color: AppPHEVModel.batteryConditionMode ? "#2bc48a" : "#e0b341" }
                    Text { x: 62; y: 75; width: 640; elide: Text.ElideRight; color: "#cfd3d8"; font.pixelSize: 23
                           text: AppPHEVModel.batteryConditionMode ? "Battery conditioning mode: on"
                                                                   : "Conditioning mode off - enable in EV settings" }
                    Rectangle {
                        x: 32; y: 126; width: 320; height: 130; radius: 14
                        color: startArea.pressed ? "#1f9e71" : "#27c08a"
                        Text { anchors.centerIn: parent; color: "#06130d"; font.pixelSize: 42; font.bold: true; text: "Start" }
                        MouseArea { id: startArea; anchors.fill: parent
                                    onClicked: { root.ownerCall("/precond?on=1", "Pre-conditioning"); root.precondOn = true } }
                    }
                    Rectangle {
                        x: 368; y: 126; width: 320; height: 130; radius: 14
                        color: stopArea.pressed ? "#3a2024" : "#20232a"; border.width: 1; border.color: "#50343a"
                        Text { anchors.centerIn: parent; color: "#ff6b6b"; font.pixelSize: 42; font.bold: true; text: "Stop" }
                        MouseArea { id: stopArea; anchors.fill: parent
                                    onClicked: { root.ownerCall("/precond?on=0", "Pre-conditioning stop"); root.precondOn = false } }
                    }
                    Text { x: 32; y: 274; width: 656; wrapMode: Text.WordWrap; font.pixelSize: 21
                           color: root.precondOn ? "#64e3c6" : "#8a9099"
                           text: root.precondOn ? "Requested - the car starts heating in about a minute if the pack is below ~21\u00b0C. Runs until Stop (max 30 min)."
                                                : "Asks the car to heat the battery now, as when navigating to a fast charger." }
                }
                // --- card: connectivity ---
                Rectangle {
                    width: 470; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "CONNECTIVITY" }
                    Text { x: 28; y: 70; width: 414; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 22
                           text: "Root SSH login over Wi-Fi: on the CarPlay network if it is up, else its own." }
                    // sliding switch
                    Rectangle {
                        x: 28; y: 150; width: 414; height: 54; radius: 12
                        color: sshRowArea.pressed ? "#1b1e25" : "#17191f"; border.width: 1; border.color: "#262a33"
                        Text { x: 22; anchors.verticalCenter: parent.verticalCenter
                               color: "#cfd3d8"; font.pixelSize: 24; text: "SSH over Wi-Fi" }
                        Text { anchors.right: sshTrack.left; anchors.rightMargin: 16; anchors.verticalCenter: parent.verticalCenter
                               color: root.sshOn ? "#27c08a" : "#8a9099"; font.pixelSize: 22; font.bold: true
                               text: root.sshOn ? "ON" : "OFF" }
                        Rectangle {
                            id: sshTrack
                            anchors.right: parent.right; anchors.rightMargin: 18; anchors.verticalCenter: parent.verticalCenter
                            width: 72; height: 34; radius: 17
                            color: root.sshOn ? "#27c08a" : "#3a3f4a"
                            Behavior on color { ColorAnimation { duration: 140 } }
                            Rectangle { width: 28; height: 28; radius: 14; color: "#ffffff"; y: 3
                                x: root.sshOn ? sshTrack.width - width - 3 : 3
                                Behavior on x { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } } }
                        }
                        Timer { id: sshRecheck; interval: 6000; onTriggered: root.refreshToggles() }
                        MouseArea { id: sshRowArea; anchors.fill: parent
                            onClicked: {
                                root.sshOn = !root.sshOn
                                root.ownerCall(root.sshOn ? "/ssh?on=1" : "/ssh?on=0", "SSH " + (root.sshOn ? "on" : "off"))
                                sshRecheck.restart()
                            }
                        }
                    }
                    Text { x: 28; y: 224; width: 414; color: "#9fe6d6"; font.pixelSize: 21
                           wrapMode: Text.WordWrap; visible: root.sshOn
                           text: { var p = root.sshNet.split("|")
                                   return (p.length >= 3 && p[1] !== "-") ? ("Wi-Fi " + p[0] + "\\nssh root@" + p[1])
                                                                          : "starting ... (Logs > om_ssh.log)" } }
                }
                // --- card: diagnostics ---
                Rectangle {
                    width: 538; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "DIAGNOSTICS" }
                    // sliding switch: CAN logging (DLT offline trace -> /rw_data/om/can, see om_canlog.sh)
                    Rectangle {
                        x: 28; y: 72; width: 482; height: 80; radius: 12
                        color: clRowArea.pressed ? "#1b1e25" : "#17191f"; border.width: 1; border.color: "#262a33"
                        Text { x: 22; anchors.verticalCenter: parent.verticalCenter
                               color: "#cfd3d8"; font.pixelSize: 28; text: "CAN logging" }
                        Text { anchors.right: clTrack.left; anchors.rightMargin: 16; anchors.verticalCenter: parent.verticalCenter
                               color: root.canlogOn ? "#27c08a" : "#8a9099"; font.pixelSize: 22; font.bold: true
                               text: root.canlogOn ? "ON" : "OFF" }
                        Rectangle {
                            id: clTrack
                            anchors.right: parent.right; anchors.rightMargin: 18; anchors.verticalCenter: parent.verticalCenter
                            width: 72; height: 34; radius: 17
                            color: root.canlogOn ? "#27c08a" : "#3a3f4a"
                            Behavior on color { ColorAnimation { duration: 140 } }
                            Rectangle { width: 28; height: 28; radius: 14; color: "#ffffff"; y: 3
                                x: root.canlogOn ? clTrack.width - width - 3 : 3
                                Behavior on x { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } } }
                        }
                        MouseArea { id: clRowArea; anchors.fill: parent
                            onClicked: {
                                root.canlogOn = !root.canlogOn
                                root.ownerCall(root.canlogOn ? "/canlog?on=1" : "/canlog?on=0", "CAN logging " + (root.canlogOn ? "on" : "off"))
                            }
                        }
                    }
                    Text { x: 28; y: 166; width: 482; wrapMode: Text.WordWrap; color: "#8a9099"; font.pixelSize: 21
                           text: "Every CAN frame sent and received (DLT trace). Full file: Export to USB." }
                    Rectangle {
                        x: 28; y: 256; width: 482; height: 80; radius: 12
                        color: logsBtnArea.pressed ? "#2a6f8f" : "#1f222a"; border.width: 1; border.color: "#2d313a"
                        Text { anchors.centerIn: parent; color: "#9fe6d6"; font.pixelSize: 28; text: "Open Logs \\u2192" }
                        MouseArea { id: logsBtnArea; anchors.fill: parent
                                    onClicked: root.showPage("logs") }
                    }
                }
                // --- card: wireless CarPlay (iAP2-over-Bluetooth bridge, /rw_data/om/iap2) ---
                Rectangle {
                    width: 560; height: 420; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "WIRELESS CARPLAY" }
                    Text { x: 28; y: 66; width: 504; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 22
                           text: "Bluetooth bridge + 5 GHz Wi-Fi. Start, then connect the iPhone (~1 min)." }
                    Rectangle {
                        x: 28; y: 134; width: 504; height: 58; radius: 12
                        color: cpOnArea.pressed ? "#1f9e71" : "#27c08a"
                        Text { anchors.centerIn: parent; color: "#06130d"; font.pixelSize: 28; font.bold: true; text: "Start wireless CarPlay" }
                        MouseArea { id: cpOnArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/carplay?on=1", "Wireless CarPlay") }
                    }
                    Rectangle {
                        x: 28; y: 202; width: 248; height: 54; radius: 12
                        color: cpStArea.pressed ? "#2a6f8f" : "#1f222a"; border.width: 1; border.color: "#2d313a"
                        Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 24; text: "Status \\u2192 Logs" }
                        MouseArea { id: cpStArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/carplay?status=1", "Wireless CarPlay status") }
                    }
                    Rectangle {
                        x: 284; y: 202; width: 248; height: 54; radius: 12
                        color: cpOffArea.pressed ? "#3a2024" : "#20232a"; border.width: 1; border.color: "#50343a"
                        Text { anchors.centerIn: parent; color: "#ff6b6b"; font.pixelSize: 24; font.bold: true; text: "Stop" }
                        MouseArea { id: cpOffArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/carplay?on=0", "Wireless CarPlay off") }
                    }
                    // sliding switch: "Start at boot" (reflects the bridge autostart flag)
                    Rectangle {
                        x: 28; y: 268; width: 504; height: 54; radius: 12
                        color: bootRowArea.pressed ? "#1b1e25" : "#17191f"; border.width: 1; border.color: "#262a33"
                        Text { x: 22; anchors.verticalCenter: parent.verticalCenter
                               color: "#cfd3d8"; font.pixelSize: 24; text: "Start at boot" }
                        Text { anchors.right: track.left; anchors.rightMargin: 16; anchors.verticalCenter: parent.verticalCenter
                               color: root.cpBootOn ? "#27c08a" : "#8a9099"; font.pixelSize: 22; font.bold: true
                               text: root.cpBootOn ? "ON" : "OFF" }
                        Rectangle {
                            id: track
                            anchors.right: parent.right; anchors.rightMargin: 18; anchors.verticalCenter: parent.verticalCenter
                            width: 72; height: 34; radius: 17
                            color: root.cpBootOn ? "#27c08a" : "#3a3f4a"
                            Behavior on color { ColorAnimation { duration: 140 } }
                            Rectangle {
                                id: thumb; width: 28; height: 28; radius: 14; color: "#ffffff"; y: 3
                                x: root.cpBootOn ? track.width - width - 3 : 3
                                Behavior on x { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
                            }
                        }
                        MouseArea { id: bootRowArea; anchors.fill: parent
                            onClicked: {
                                root.cpBootOn = !root.cpBootOn
                                root.ownerCall(root.cpBootOn ? "/carplay?autostart=1" : "/carplay?autostart=0",
                                               "Start at boot " + (root.cpBootOn ? "on" : "off"))
                            }
                        }
                    }
                    Rectangle {
                        x: 28; y: 332; width: 504; height: 54; radius: 12
                        color: cpReArea.pressed ? "#2a6f8f" : "#1f222a"; border.width: 1; border.color: "#2d313a"
                        Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 24; text: "Reconnect (fix: no device)" }
                        MouseArea { id: cpReArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/carplay?reconnect", "Wireless CarPlay reconnect") }
                    }
                }
                // --- card: cameras - find the input + stills (step 1 towards a dashcam; car only) ---
                Rectangle {
                    width: 470; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "CAMERAS" }
                    Text { x: 28; y: 70; width: 414; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 22
                           text: "Which camera feeds the screen, and a still from it. For 3 min: start parked, then drive. Car only." }
                    Rectangle {
                        x: 28; y: 190; width: 200; height: 92; radius: 12
                        color: camFindArea.pressed ? "#2a6f8f" : "#1f222a"; border.width: 1; border.color: "#2d313a"
                        Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 26; text: "Find cameras" }
                        MouseArea { id: camFindArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/camrec", "Find cameras") }
                    }
                    Rectangle {
                        x: 242; y: 190; width: 200; height: 92; radius: 12
                        color: camSeriesArea.pressed ? "#2a6f8f" : "#1f222a"; border.width: 1; border.color: "#2d313a"
                        Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 26; text: "Stills for 3 min" }
                        MouseArea { id: camSeriesArea; anchors.fill: parent
                                    onClicked: root.ownerCall("/camrec?shots=12", "Camera stills for 3 min") }
                    }
                }
                // --- card: startup Confirm screen (instant vs stock 10s wait) ---
                Rectangle {
                    width: 470; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "STARTUP CONFIRM" }
                    Text { x: 28; y: 70; width: 414; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 22
                           text: "Remove the ~10 s wait on the startup safety-caution screen \\u2014 Confirm becomes pressable instantly. Applies at the next startup." }
                                        // sliding switch
                    Rectangle {
                        x: 28; y: 206; width: 414; height: 54; radius: 12
                        color: fcRowArea.pressed ? "#1b1e25" : "#17191f"; border.width: 1; border.color: "#262a33"
                        Text { x: 22; anchors.verticalCenter: parent.verticalCenter
                               color: "#cfd3d8"; font.pixelSize: 24; text: "Instant Confirm" }
                        Text { anchors.right: fcTrack.left; anchors.rightMargin: 16; anchors.verticalCenter: parent.verticalCenter
                               color: root.confirmOn ? "#27c08a" : "#8a9099"; font.pixelSize: 22; font.bold: true
                               text: root.confirmOn ? "ON" : "OFF" }
                        Rectangle {
                            id: fcTrack
                            anchors.right: parent.right; anchors.rightMargin: 18; anchors.verticalCenter: parent.verticalCenter
                            width: 72; height: 34; radius: 17
                            color: root.confirmOn ? "#27c08a" : "#3a3f4a"
                            Behavior on color { ColorAnimation { duration: 140 } }
                            Rectangle { width: 28; height: 28; radius: 14; color: "#ffffff"; y: 3
                                x: root.confirmOn ? fcTrack.width - width - 3 : 3
                                Behavior on x { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } } }
                        }
                        MouseArea { id: fcRowArea; anchors.fill: parent
                            onClicked: {
                                root.confirmOn = !root.confirmOn
                                root.ownerCall(root.confirmOn ? "/fastconfirm?on=1" : "/fastconfirm?on=0", "Startup Confirm " + (root.confirmOn ? "on" : "off"))
                            }
                        }
                    }
                    Text { x: 28; y: 276; width: 414; color: "#8a9099"; font.pixelSize: 20
                           text: "Applies at the next startup." }
                }
                // --- card: the star button - open this page, or pre-conditioning (om_starkey.sh) ---
                Rectangle {
                    width: 470; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "STAR BUTTON \u2606" }
                    Text { x: 28; y: 64; width: 414; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 20
                           text: "The \u2606 button under the screen also does one of these. Set it to Home in Settings > Button > Custom button \u2606." }
                    Repeater {
                        model: [ { m: "owner",   label: "\u2606 opens Owner" },
                                 { m: "precond", label: "\u2606 pre-conditioning" } ]
                        Rectangle {
                            property bool on: modelData.m === "owner" ? root.starOn : root.starPre
                            x: 28; y: 172 + index * 62; width: 414; height: 54; radius: 12
                            color: skRowArea.pressed ? "#1b1e25" : "#17191f"; border.width: 1; border.color: "#262a33"
                            Text { x: 22; anchors.verticalCenter: parent.verticalCenter
                                   color: "#cfd3d8"; font.pixelSize: 24; text: modelData.label }
                            Text { anchors.right: skTrack.left; anchors.rightMargin: 16; anchors.verticalCenter: parent.verticalCenter
                                   color: parent.on ? "#27c08a" : "#8a9099"; font.pixelSize: 22; font.bold: true
                                   text: parent.on ? "ON" : "OFF" }
                            Rectangle {
                                id: skTrack
                                anchors.right: parent.right; anchors.rightMargin: 18; anchors.verticalCenter: parent.verticalCenter
                                width: 72; height: 34; radius: 17
                                color: parent.on ? "#27c08a" : "#3a3f4a"
                                Behavior on color { ColorAnimation { duration: 140 } }
                                Rectangle { width: 28; height: 28; radius: 14; color: "#ffffff"; y: 3
                                    x: parent.parent.on ? skTrack.width - width - 3 : 3
                                    Behavior on x { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } } }
                            }
                            MouseArea { id: skRowArea; anchors.fill: parent
                                        onClicked: root.setStarMode(parent.on ? "off" : modelData.m) }
                        }
                    }
                    Text { x: 28; y: 302; width: 414; wrapMode: Text.WordWrap; color: "#8a9099"; font.pixelSize: 19
                           text: "Pre-conditioning: a press starts it, the next stops it; a pop-up says which." }
                }
                // --- card: run from USB (swipe to reach) ---
                Rectangle {
                    width: 470; height: 360; radius: 18
                    color: "#15171d"; border.width: 1; border.color: "#262a33"
                    Text { x: 28; y: 28; color: "#8a9099"; font.pixelSize: 24; font.letterSpacing: 2; text: "RUN FROM USB" }
                    Text { x: 28; y: 70; width: 414; wrapMode: Text.WordWrap; color: "#cfd3d8"; font.pixelSize: 22
                           text: "Browse the USB stick and run any file \\u2014 script or binary \\u2014 as root. Output \\u2192 Logs." }
                    Rectangle {
                        x: 28; y: 176; width: 414; height: 92; radius: 12
                        color: usbRunArea.pressed ? "#1f9e71" : "#27c08a"
                        Text { anchors.centerIn: parent; color: "#06130d"; font.pixelSize: 30; font.bold: true; text: "Browse USB \\u2192" }
                        MouseArea { id: usbRunArea; anchors.fill: parent; onClicked: root.openRunPanel() }
                    }
                }
            }
        }
        // scroll indicator (shows there is more to the right)
        Rectangle {
            x: 64; y: 584; width: 1792; height: 6; radius: 3; color: "#15181e"
            Rectangle {
                height: 6; radius: 3; color: "#3a4049"
                width: Math.max(60, parent.width * ownerCards.visibleArea.widthRatio)
                x: parent.width * ownerCards.visibleArea.xPosition
            }
        }

        // status line (last service reply)
        Text { id: ownerStatus; x: 64; y: 606; width: 1792; elide: Text.ElideRight
               color: "#64e3c6"; font.pixelSize: 28; text: "" }
    }
    Rectangle {
        id: logsPanel
        visible: false
        z: 1002
        anchors.fill: parent
        color: "#0a0b0e"
        MouseArea { anchors.fill: parent }
        Text { x: 60; y: 100; color: "#64e3c6"; font.pixelSize: 46; font.bold: true; text: "Logs" }
        Text { id: logsTitle; x: 210; y: 114; width: 1080; elide: Text.ElideRight
               color: "#9aa0a6"; font.pixelSize: 30; text: "/rw_data/om" }
@PAGESWITCH_logs@
        // left: every file that can be exported; the box ticks it for Export, the name opens it
        ListModel { id: logFiles }
        Rectangle {
            x: 60; y: 162; width: 600; height: 420; radius: 10; color: "#141619"
            ListView {
                id: logsList
                anchors.fill: parent; anchors.margins: 8; clip: true
                model: logFiles
                delegate: Rectangle {
                    width: logsList.width; height: 56
                    color: logItemArea.pressed ? "#2a6f8f" : (name === root.logOpen ? "#1d2a31" : "transparent")
                    Rectangle {   // the tick box: its own tap target, the full row height
                        id: logTick; width: 64; height: parent.height; color: "transparent"
                        Rectangle { anchors.centerIn: parent; width: 34; height: 34; radius: 6
                                    color: sel ? "#27c08a" : "transparent"; border.width: 2
                                    border.color: sel ? "#27c08a" : "#5a606b"
                                    Item { anchors.fill: parent; visible: sel   // the tick, drawn (no font here has U+2713)
                                           Rectangle { x: 6; y: 18; width: 12; height: 4; radius: 2; rotation: 45; color: "#06130d" }
                                           Rectangle { x: 11; y: 14; width: 20; height: 4; radius: 2; rotation: -50; color: "#06130d" } } }
                        MouseArea { anchors.fill: parent; onClicked: root.toggleLog(index) }
                    }
                    Text { anchors.verticalCenter: parent.verticalCenter; x: 68; width: parent.width - 68 - 112
                           color: "#e6e8ea"; font.pixelSize: 24; font.family: "monospace"
                           elide: Text.ElideMiddle; text: name }
                    Text { anchors.verticalCenter: parent.verticalCenter; anchors.right: parent.right; anchors.rightMargin: 8
                           width: 104; horizontalAlignment: Text.AlignRight
                           color: "#8a9099"; font.pixelSize: 20; text: root.sizeText(size) }
                    MouseArea { id: logItemArea; x: 64; width: parent.width - 64; height: parent.height
                                onClicked: root.showLog(name, size) }
                }
                Text { id: logsEmpty; anchors.centerIn: parent; visible: logsList.count === 0
                       color: "#6b7177"; font.pixelSize: 28; text: "(no logs on the head unit)" }
            }
        }
        // right: the contents of the selected file, scrollable
        Rectangle {
            x: 680; y: 162; width: 1180; height: 420; radius: 10; color: "#141619"
            Flickable {
                id: logsFlick
                anchors.fill: parent; anchors.margins: 12; clip: true
                contentWidth: width; contentHeight: logsText.paintedHeight
                Text { id: logsText; width: parent.width; color: "#cfd3d6"; font.pixelSize: 24
                       font.family: "monospace"; wrapMode: Text.WrapAnywhere; text: "(select a file on the left)" }
            }
            // camera stills (cam/*.jpg) are shown as the picture
            Image { id: logsImage; anchors.fill: parent; anchors.margins: 12; visible: source != ""
                    fillMode: Image.PreserveAspectFit; asynchronous: true; cache: false }
        }
        Rectangle {
            x: 60; y: 606; width: 160; height: 80; radius: 12
            color: logBackArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 32; text: "Back" }
            MouseArea { id: logBackArea; anchors.fill: parent; onClicked: logsPanel.visible = false }
        }
        Rectangle {
            x: 236; y: 606; width: 170; height: 80; radius: 12
            color: logRefreshArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 32; text: "Refresh" }
            MouseArea { id: logRefreshArea; anchors.fill: parent; onClicked: root.refreshLogs() }
        }
        Rectangle {
            x: 422; y: 606; width: 190; height: 80; radius: 12
            property bool all: logFiles.count > 0 && root.logSelCount === logFiles.count
            color: logSelArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 28; text: parent.all ? "Tick none" : "Tick all" }
            MouseArea { id: logSelArea; anchors.fill: parent; onClicked: root.selectAllLogs(!parent.all) }
        }
        Rectangle {
            x: 628; y: 606; width: 300; height: 80; radius: 12
            color: logExportArea.pressed ? "#1f9e71" : "#27c08a"
            Text { anchors.centerIn: parent; color: "#06130d"; font.pixelSize: 30; font.bold: true
                   text: (root.logSelCount > 0 ? "Export " + root.logSelCount : "Export all") + " \\u2192 USB" }
            MouseArea { id: logExportArea; anchors.fill: parent; onClicked: root.exportLogs() }
        }
        // Delete the ticked files, or with none ticked clear all logs + captures; tap twice
        Timer { id: deleteDisarm; interval: 4000
                onTriggered: { if (root.deleteArmed) { root.deleteArmed = false; exportStatus.text = "" } } }
        Rectangle {
            x: 944; y: 606; width: 190; height: 80; radius: 12
            color: clearLogsArea.pressed || root.deleteArmed ? "#8f2a2a" : "#3a2326"; border.width: 1; border.color: "#5a2d31"
            Text { anchors.centerIn: parent; color: "#f3c9cc"; font.pixelSize: 28; font.bold: root.deleteArmed
                   text: root.deleteArmed ? "Tap again" : root.logSelCount > 0 ? ("Delete " + root.logSelCount) : "Clear logs" }
            MouseArea { id: clearLogsArea; anchors.fill: parent; onClicked: root.deleteTapped() }
        }
        Text { id: exportStatus; x: 1150; y: 606; width: 710; height: 80; wrapMode: Text.WordWrap
               maximumLineCount: 2; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
               color: "#64e3c6"; font.pixelSize: 24; text: "" }
    }
    Rectangle {
        id: runPanel
        visible: false
        z: 1004
        anchors.fill: parent
        color: "#0a0b0e"
        MouseArea { anchors.fill: parent }
        Text { x: 60; y: 92; color: "#64e3c6"; font.pixelSize: 46; font.bold: true; text: "Run from USB" }
        Text { id: runFolderLabel; x: 60; y: 156; width: 1300; elide: Text.ElideMiddle
               color: "#9aa0a6"; font.pixelSize: 26; font.family: "monospace"
               text: { var f = "" + runFolder.folder; return f.indexOf("file://") === 0 ? f.substring(7) : f } }

        // the files on the stick: directories first (tap to enter), files tap-to-select
        Rectangle {
            x: 60; y: 200; width: 1100; height: 360; radius: 10; color: "#141619"
            ListView {
                id: runList
                anchors.fill: parent; anchors.margins: 8; clip: true
                model: FolderListModel {
                    id: runFolder
                    folder: "file:///media/usb"
                    showDirs: true; showDirsFirst: true; showDotAndDotDot: false
                    sortField: FolderListModel.Name
                }
                delegate: Rectangle {
                    width: runList.width; height: 56
                    color: ("" + fileURL) === root.runSelectedUrl ? "#27c08a"
                           : (runItemArea.pressed ? "#2a6f8f" : "transparent")
                    Text { anchors.verticalCenter: parent.verticalCenter; x: 10
                           color: ("" + fileURL) === root.runSelectedUrl ? "#06130d" : "#e6e8ea"
                           font.pixelSize: 28; font.family: "monospace"
                           width: parent.width - 20; elide: Text.ElideRight
                           text: fileIsDir ? (fileName + "/") : fileName }
                    MouseArea { id: runItemArea; anchors.fill: parent
                        onClicked: {
                            if (fileIsDir) { runFolder.folder = fileURL; root.runSelectedUrl = ""; root.runSelectedName = "" }
                            else { root.runSelectedUrl = "" + fileURL; root.runSelectedName = fileName }
                        } }
                }
                Text { anchors.centerIn: parent; visible: runList.count === 0
                       color: "#6b7177"; font.pixelSize: 28; text: "(no files \\u2014 is a USB stick inserted?)" }
            }
        }
        // right: the current selection and the Run button
        Rectangle {
            x: 1200; y: 200; width: 640; height: 360; radius: 10; color: "#141619"
            Text { x: 28; y: 24; color: "#8a9099"; font.pixelSize: 22; font.letterSpacing: 2; text: "SELECTED" }
            Text { x: 28; y: 62; width: 584; wrapMode: Text.WrapAnywhere; maximumLineCount: 3; elide: Text.ElideRight
                   color: "#e6e8ea"; font.pixelSize: 28; font.family: "monospace"
                   text: root.runSelectedName === "" ? "(tap a file on the left)" : root.runSelectedName }
            Rectangle {
                x: 28; y: 236; width: 584; height: 96; radius: 12
                opacity: root.runSelectedUrl !== "" ? 1.0 : 0.4
                color: runGoArea.pressed ? "#1f9e71" : "#27c08a"
                Text { anchors.centerIn: parent; color: "#06130d"; font.pixelSize: 34; font.bold: true; text: "Run as root" }
                MouseArea { id: runGoArea; anchors.fill: parent; enabled: root.runSelectedUrl !== ""
                            onClicked: root.runFile(root.runSelectedUrl) }
            }
        }
        // bottom bar: Back / Up / Refresh, and the service reply
        Rectangle {
            x: 60; y: 600; width: 200; height: 80; radius: 12
            color: runBackArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 34; text: "Back" }
            MouseArea { id: runBackArea; anchors.fill: parent; onClicked: runPanel.visible = false }
        }
        Rectangle {
            x: 280; y: 600; width: 200; height: 80; radius: 12
            color: runUpArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 34; text: "Up" }
            MouseArea { id: runUpArea; anchors.fill: parent
                onClicked: { runFolder.folder = runFolder.parentFolder; root.runSelectedUrl = ""; root.runSelectedName = "" } }
        }
        Rectangle {
            x: 500; y: 600; width: 200; height: 80; radius: 12
            color: runRefreshArea.pressed ? "#2a6f8f" : "#24262b"
            Text { anchors.centerIn: parent; color: "#e6e8ea"; font.pixelSize: 34; text: "Refresh" }
            MouseArea { id: runRefreshArea; anchors.fill: parent
                onClicked: { var f = runFolder.folder; runFolder.folder = ""; runFolder.folder = f } }
        }
        Text { id: runStatus; x: 720; y: 622; width: 1120; elide: Text.ElideRight
               color: "#64e3c6"; font.pixelSize: 28; text: "" }
    }
    // ---- end MOD ----------------------------------------------------------------------------
'''.replace("@DIR@", UNIT_DIR)


HOME = HOME.replace("@PAGESWITCH_owner@\n", page_switch("owner", 108)).replace("@PAGESWITCH_logs@\n", page_switch("logs", 94))
assert "@PAGESWITCH" not in HOME

def home(s):
    s = once(s, "import AppHome_Enum 1.0\n", "import AppHome_Enum 1.0\nimport APPENUMS 1.0      // MOD owner-menu\n"
                "import Qt.labs.folderlistmodel 2.1      // MOD owner-menu: Logs page lists /rw_data/om\n")
    tap = "QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_MAIN_LIST_ITEMCLICKED, _itemID)"
    assert s.count(tap) == 3, "expected three menu pages, found %d tap handlers" % s.count(tap)
    s = s.replace(tap, "root.ownerMenuTapped(_itemID)   // MOD owner-menu")
    idx = "pageIndex: allMenuIndex\n"
    assert s.count(idx) == 3, "expected three menu pages, found %d" % s.count(idx)
    s = s.replace(idx, idx + "                    extraEntries: allMenuIndex === totalPagesNormalMode - 1"
                             " ? root.ownerEntries : []   // MOD owner-menu\n")
    i = s.rstrip().rfind("}")
    return s[:i] + HOME + s[i:]


# ---- 4. the icons: 99x99 like the theme's menu icons --------------------------------------------
# Owner from owner.b64, Logs from logs.b64 next to this script (base64 PNGs with a transparent
# background): near-invisible specks dropped, cropped to the figure, fitted into 72x72 in the middle
# (the size of the drawn one). No owner.b64: drawn here. No logs.b64: the Owner icon.
# page=True centres the columns of the top half (Logs: the page) instead of the whole picture, so
# the clock badge on its lower right hangs off to the side.
def icon(path, name, page=False):
    from PIL import Image, ImageDraw
    b64 = os.path.join(os.path.dirname(os.path.abspath(__file__)), name)
    if os.path.exists(b64):
        import base64, io
        im = Image.open(io.BytesIO(base64.b64decode(open(b64, "rb").read()))).convert("RGBA")
        im.putalpha(im.getchannel("A").point(lambda v: 0 if v < 8 else v))
        im = im.crop(im.getchannel("A").getbbox())
        w0 = im.width
        top = im.getchannel("A").crop((0, 0, im.width, im.height // 2)).getbbox()
        im.thumbnail((72, 72), Image.LANCZOS)
        n = 99
        x = (n - im.width) // 2
        if page:
            x = round(n / 2 - (top[0] + top[2]) / 2 * im.width / w0)
            x = max(0, min(n - im.width, x))
        canvas = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        canvas.alpha_composite(im, (x, (n - im.height) // 2))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        canvas.save(path)
        print("  created ", os.path.relpath(path, out), "(from %s)" % name)
        return True
    if name != "owner.b64":
        return False
    k, n = 4, 99                                    # draw at 4x and scale down for smooth edges
    mask = Image.new("L", (n * k, n * k), 0)
    d = ImageDraw.Draw(mask)
    d.ellipse([35 * k, 16 * k, 64 * k, 45 * k], fill=255)                      # head
    d.pieslice([19 * k, 51 * k, 80 * k, 112 * k], 180, 360, fill=255)          # shoulders
    d.rectangle([19 * k, 82 * k, 80 * k, 99 * k], fill=0)
    grad = Image.new("RGBA", (n * k, n * k))
    px = grad.load()
    a, b = (0x1c, 0xa8, 0xff), (0x2c, 0xe8, 0xc4)   # the theme's blue -> green
    for y in range(n * k):
        for x in range(n * k):
            t = (x + y) / (2.0 * n * k)
            px[x, y] = tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3)) + (255,)
    grad.putalpha(mask)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    grad.resize((n, n), Image.LANCZOS).save(path)
    print("  created ", os.path.relpath(path, out))


edit(Q + "component/QMenuPageNoDrag.qml", page)
edit(Q + "component/QMenuItemNoDragComp.qml", item)
edit(Q + "HomeScreen/QHMI_HomeScreenMain_Advanced.qml", home)
icon(os.path.join(out, "assets", "owner_99.png"), "owner.b64")
if not icon(os.path.join(out, "assets", "logs_99.png"), "logs.b64", page=True):
    import shutil
    shutil.copy(os.path.join(out, "assets", "owner_99.png"), os.path.join(out, "assets", "logs_99.png"))
    print("  created ", os.path.join("assets", "logs_99.png"), "(no logs.b64 - the Owner icon)")

