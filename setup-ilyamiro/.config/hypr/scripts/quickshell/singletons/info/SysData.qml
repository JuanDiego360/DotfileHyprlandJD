pragma Singleton
import QtQuick
import QtQml
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import "../../"

RefCountedService {
    id: root

    property int cpu: 0
    property int ramPercent: 0
    property real ramGb: 0.0
    property int temp: 0
    property real netRx: 0
    property real netTx: 0
    property int gpu: 0
    property int gpuTemp: 0
    property int diskPercent: 0
    property real diskGb: 0.0
    property real diskTotalGb: 0.0

    readonly property int historySize: 64
    property var historyUsers: ({})

    readonly property bool isDesktop: UPower.displayDevice.ready ? !UPower.displayDevice.isLaptopBattery : SystemInfo.isDesktop
    readonly property int batteryCapacity: UPower.displayDevice.ready ? Math.round(UPower.displayDevice.percentage * 100) : 0
    readonly property bool isCharging: UPower.displayDevice.ready && (UPower.displayDevice.state === UPowerDeviceState.Charging || UPower.displayDevice.state === UPowerDeviceState.FullyCharged)
    readonly property string batteryStatus: {
        if (!UPower.displayDevice.ready) return "Unknown";
        switch (UPower.displayDevice.state) {
            case UPowerDeviceState.FullyCharged: return "Fully Charged";
            case UPowerDeviceState.Charging: return "Charging";
            case UPowerDeviceState.Discharging: return "Discharging";
            default: return "Unknown";
        }
    }
    readonly property string batteryIcon: isCharging ? "󰂄" : (batteryCapacity > 20 ? "󰁹" : "󰂃")
    readonly property bool onBattery: UPower.displayDevice.ready && UPower.displayDevice.state === UPowerDeviceState.Discharging

    property bool _restartingStream: false

    onActivated: {
        root.resetNet();
        netTimer.restart();
    }

    onDeactivated: {
        netTimer.stop();
    }

    function formatGb(gb) {
        const units = "GTPEZY";
        let i = 0;
        while (gb >= 1023.95 && i < units.length - 1) {
            gb /= 1024;
            i++;
        }
        return gb.toFixed(1) + units[i];
    }

    function pushHistory(list, value) {
        let next = list.length >= root.historySize ? list.slice(1) : list.slice();
        next.push(isNaN(value) ? 0 : Number(value));
        return next;
    }

    function historyFor(interval) {
        for (let i = 0; i < historyTracks.count; i++) {
            let track = historyTracks.objectAt(i);
            if (track && track.interval === interval) return track;
        }
        return null;
    }

    function acquireHistory(interval) {
        let users = root.historyUsers[interval] || 0;
        if (users === 0) {
            let exists = false;
            for (let i = 0; i < historyModel.count; i++) {
                if (historyModel.get(i).interval === interval) exists = true;
            }
            if (!exists) historyModel.append({ interval: interval });
        }
        root.historyUsers[interval] = users + 1;
    }

    function releaseHistory(interval) {
        root.historyUsers[interval] = Math.max(0, (root.historyUsers[interval] || 0) - 1);
        if (root.historyUsers[interval] === 0) historyPruneTimer.restart();
    }

    ListModel {
        id: historyModel
    }

    Timer {
        id: historyPruneTimer
        interval: 3000
        onTriggered: {
            for (let i = historyModel.count - 1; i >= 0; i--) {
                let interval = historyModel.get(i).interval;
                if (!root.historyUsers[interval]) {
                    delete root.historyUsers[interval];
                    historyModel.remove(i);
                }
            }
        }
    }

    Instantiator {
        id: historyTracks
        model: historyModel

        delegate: QtObject {
            id: track
            required property int interval
            property var cpu: []
            property var ramPercent: []
            property var ramGb: []
            property var temp: []

            function pushLine(line) {
                let text = line ? line.trim() : "";
                if (!text) return;
                let p = text.split("|");
                if (p.length >= 4) {
                    track.cpu = root.pushHistory(track.cpu, parseInt(p[0]) || 0);
                    track.ramPercent = root.pushHistory(track.ramPercent, parseInt(p[1]) || 0);
                    track.ramGb = root.pushHistory(track.ramGb, parseFloat(p[2]) || 0.0);
                    track.temp = root.pushHistory(track.temp, parseInt(p[3]) || 0);
                }
            }

            property Process proc: Process {
                running: true
                command: ["bash", root.qsWatchersDir + "/sys_fetcher.sh", "--stream", String(Math.max(1, track.interval))]
                environment: ({ QS_RUN_SYSDATA: root.stateDir })
                stdout: SplitParser {
                    onRead: data => track.pushLine(data)
                }
            }
        }
    }

    function applyUsage(text) {
        text = text ? text.trim() : "";
        if (!text) return;

        let p = text.split("|");
        if (p.length >= 4) {
            root.cpu = parseInt(p[0]) || 0;
            root.ramPercent = parseInt(p[1]) || 0;
            root.ramGb = parseFloat(p[2]) || 0.0;
            root.temp = parseInt(p[3]) || 0;
        }
        if (p.length >= 8) {
            root.gpu = parseInt(p[6]) || 0;
            root.gpuTemp = parseInt(p[7]) || 0;
        }
        if (p.length >= 11) {
            root.diskPercent = parseInt(p[8]) || 0;
            root.diskGb = parseFloat(p[9]) || 0.0;
            root.diskTotalGb = parseFloat(p[10]) || 0.0;
        } else if (p.length === 9) {
            root.diskPercent = parseInt(p[6]) || 0;
            root.diskGb = parseFloat(p[7]) || 0.0;
            root.diskTotalGb = parseFloat(p[8]) || 0.0;
        }
    }

    function prewarm() {
        if (!fetchProc.running) {
            fetchProc.running = true;
        }
    }

    property real lastNetRxBytes: -1
    property real lastNetTxBytes: -1
    property real lastNetSampleMs: 0
    property int netInterval: root.onBattery ? 6000 : 3000

    function resetNet() {
        lastNetRxBytes = -1;
        lastNetTxBytes = -1;
        lastNetSampleMs = 0;
    }

    function sampleNet() {
        netDev.reload();
        let text = netDev.text();
        if (!text) return;

        let rx = 0, tx = 0;
        let lines = text.split("\n");
        for (let i = 2; i < lines.length; i++) {
            let line = lines[i];
            let colon = line.indexOf(":");
            if (colon < 0) continue;
            let iface = line.substring(0, colon).trim();
            if (!/^(e|w)/.test(iface)) continue;
            let f = line.substring(colon + 1).trim().split(/\s+/);
            rx += parseFloat(f[0]) || 0;
            tx += parseFloat(f[8]) || 0;
        }

        let now = Date.now();
        if (root.lastNetRxBytes >= 0 && now > root.lastNetSampleMs) {
            let dt = (now - root.lastNetSampleMs) / 1000;
            root.netRx = rx >= root.lastNetRxBytes ? (rx - root.lastNetRxBytes) / dt : 0;
            root.netTx = tx >= root.lastNetTxBytes ? (tx - root.lastNetTxBytes) / dt : 0;
        }
        root.lastNetRxBytes = rx;
        root.lastNetTxBytes = tx;
        root.lastNetSampleMs = now;
    }

    FileView {
        id: netDev
        path: "/proc/net/dev"
        blockLoading: true
    }

    Timer {
        id: netTimer
        interval: root.netInterval
        repeat: true
        running: false
        triggeredOnStart: true
        onTriggered: root.sampleNet()
    }

    readonly property string stateDir: Caching.getRunDir("sysdata")
    readonly property string qsWatchersDir: (Caching.qsDir ? Caching.qsDir : (Caching.home + "/.config/hypr/scripts/quickshell")) + "/watchers"

    property int streamInterval: root.onBattery ? 4 : 2
    onStreamIntervalChanged: {
        if (root.active) {
            root._restartingStream = true;
            Qt.callLater(function() {
                root._restartingStream = false;
            });
        }
    }

    Process {
        id: streamProc
        running: root.active && !root._restartingStream
        command: ["bash", root.qsWatchersDir + "/sys_fetcher.sh", "--stream", String(root.streamInterval)]
        environment: ({ QS_RUN_SYSDATA: root.stateDir })
        stdout: SplitParser {
            onRead: data => root.applyUsage(data)
        }
    }

    Process {
        id: fetchProc
        running: false
        command: ["bash", root.qsWatchersDir + "/sys_fetcher.sh"]
        environment: ({ QS_RUN_SYSDATA: root.stateDir })
        stdout: StdioCollector {
            onStreamFinished: root.applyUsage(this.text)
        }
    }
}
