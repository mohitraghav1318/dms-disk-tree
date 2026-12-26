import QtQuick
import QtQuick.Shapes
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services
import qs.DCommon.Widgets
import qs.Modules.Plugins

DesktopPluginComponent {
    id: root

    property real defaultWidth: 600
    property real defaultHeight: 824
    minWidth: 340
    minHeight: 240

    // ---- settings
    readonly property int windowDays: parseInt(pluginData.window ?? "7") || 7
    readonly property int scanHours: parseInt(pluginData.scanHours ?? "24")
    readonly property int warnGb: pluginData.warnGb ?? 2
    readonly property int minMb: pluginData.minMb ?? 200
    readonly property string ignore: pluginData.ignore ?? ""
    readonly property real bgOpacity: (pluginData.opacity ?? 92) / 100

    // ---- state
    property var report: null
    property bool failed: false
    property string lastText: ""
    property string tab: "tips"
    property string kind: "del"
    property string openTip: ""
    property var openFolders: ({
            "home": true
        })
    readonly property bool scanning: scanProc.running
    readonly property bool ready: !!report?.groups
    // Folder names stay private on the lock screen, and small widgets show the summary only.
    readonly property bool showDetails: !lockScreen && height >= 520
    readonly property bool narrow: width < 500

    readonly property string script: decodeURIComponent(Qt.resolvedUrl("disktree.py").toString().replace(/^file:\/\//, ""))

    readonly property var kinds: [
        {
            "id": "del",
            "name": "Delete",
            "icon": "delete",
            "color": Theme.error
        },
        {
            "id": "rem",
            "name": "Remove app",
            "icon": "remove_circle",
            "color": Theme.tertiary
        },
        {
            "id": "mov",
            "name": "Move to SSD",
            "icon": "drive_file_move",
            "color": Theme.primary
        }
    ]
    readonly property var tips: (report?.tips ?? []).filter(t => t.kind === kind)

    function gb(bytes) {
        const g = bytes / 1073741824;
        if (g >= 100)
            return Math.round(g) + " GB";
        if (g >= 0.95)
            return g.toFixed(1) + " GB";
        return Math.round(bytes / 1048576) + " MB";
    }

    function growthText(bytes) {
        if (bytes === null || bytes === undefined || Math.abs(bytes) < 10485760)
            return "";
        return (bytes > 0 ? "+" : "−") + gb(Math.abs(bytes));
    }

    function fast(bytes) {
        return (bytes ?? 0) >= 300 * 1048576;
    }

    function sumOf(k) {
        return (report?.tips ?? []).filter(t => t.kind === k).reduce((s, t) => s + t.size, 0);
    }

    function kindOf(id) {
        return kinds.find(k => k.id === id);
    }

    function inkOn(c) {
        return (0.299 * c.r + 0.587 * c.g + 0.114 * c.b) > 0.55 ? "#1a1b20" : "#ffffff";
    }

    function soft(c) {
        return Theme.withAlpha(c, 0.22);
    }

    function groupColor(id) {
        switch (id) {
        case "apps":
            return Theme.primary;
        case "home":
            return Theme.warning;
        case "swap":
            return Theme.outline;
        case "snap":
            return Theme.blend(Theme.primary, Theme.surfaceContainer, 0.45);
        }
        return Theme.surfaceText;
    }

    function forecast() {
        if (!ready)
            return "";
        const days = report.fullDays;
        if (days) {
            if (days > 365 * 5)
                return "Plenty of space for years";
            if (days >= 720)
                return "Disk full in about " + Math.round(days / 365) + " years";
            if (days >= 60)
                return "Disk full in about " + Math.round(days / 30) + " months";
            return "Disk full in about " + Math.max(1, days) + (days <= 1 ? " day" : " days");
        }
        if (report.span < 3)
            return "Learning how your disk grows";
        return "Your disk isn't growing";
    }

    function growthNote() {
        if (!ready)
            return "";
        if (report.span === 0)
            return "Compares from tomorrow";
        const g = growthText(report.grow);
        return (g || "No change") + (report.span === 1 ? " since yesterday" : " in " + report.span + " days");
    }

    function openPath(path, isFile) {
        if (!path)
            return;
        Quickshell.execDetached(["xdg-open", isFile ? path.replace(/\/[^\/]*$/, "") || "/" : path]);
    }

    function act(tip) {
        if (tip.action === "copy") {
            Quickshell.execDetached(["dms", "cl", "copy", tip.command]);
            ToastService.showInfo("Command copied. Paste it in your terminal to run it.", tip.command);
            return;
        }
        openPath(tip.path, tip.icon === "draft");
    }

    function toggleFolder(id) {
        const next = Object.assign({}, openFolders);
        next[id] = !next[id];
        openFolders = next;
    }

    // The visible rows of the tree, top to bottom.
    readonly property var rows: {
        const out = [];
        const byPath = {};
        const appTips = [];
        for (const t of report?.tips ?? []) {
            if (t.kind === "rem")
                appTips.push(t);
            else if (t.path)
                byPath[t.path] = t.kind;
        }
        const walk = (list, depth, parent) => {
            for (const n of list) {
                const id = depth === 0 ? n.id : (n.path || parent + "/" + n.name);
                const kids = n.kids ?? [];
                const tagKind = depth === 0 ? (n.id === "apps" && appTips.length ? "rem" : "") : (byPath[n.path] ?? "");
                out.push({
                    "id": id,
                    "depth": depth,
                    "name": n.name,
                    "path": n.path,
                    "file": n.file ?? false,
                    "size": n.size,
                    "grow": n.grow,
                    "icon": n.icon || (n.file ? "draft" : "folder"),
                    "tag": tagKind,
                    "tagText": tagKind === "rem" ? (appTips.length === 1 ? "1 to remove" : appTips.length + " to remove") : (kindOf(tagKind)?.name ?? ""),
                    "hasKids": kids.length > 0,
                    "open": !!openFolders[id]
                });
                if (kids.length && openFolders[id])
                    walk(kids, depth + 1, id);
            }
        };
        walk(report?.groups ?? [], 0, "");
        return out;
    }

    // ---- scanning
    function scan() {
        if (scanProc.running)
            return;
        failed = false;
        scanProc.command = ["python3", script, "scan", "--window", String(windowDays), "--min-mb", String(minMb), "--warn-gb", String(warnGb), "--ignore=" + ignore];
        scanProc.running = true;
    }

    function show() {
        if (showProc.running)
            return;
        showProc.command = ["python3", script, "show", "--window", String(windowDays)];
        showProc.running = true;
    }

    function take(text) {
        try {
            const r = JSON.parse(text);
            if (!r.groups)
                return false;
            if (text === lastText)
                return true;
            lastText = text;
            tree.keepY = tree.contentY;
            report = r;
            if (!tips.length) {
                const best = kinds.find(k => sumOf(k.id) > 0);
                if (best)
                    kind = best.id;
            }
            return true;
        } catch (e) {
            return false;
        }
    }

    function scanIfDue() {
        if (scanHours <= 0 && ready)
            return;
        const age = Date.now() / 1000 - (report?.time ?? 0);
        if (!ready || age >= scanHours * 3600)
            scan();
    }

    onWindowDaysChanged: if (ready)
        show()

    Component.onCompleted: show()

    Process {
        id: showProc
        stdout: StdioCollector {
            onStreamFinished: {
                root.take(text);
                root.scanIfDue();
            }
        }
    }

    Process {
        id: scanProc
        stdout: StdioCollector {
            onStreamFinished: root.failed = !root.take(text)
        }
    }

    Timer {
        // Checks the clock, so a scan missed while the laptop slept still happens.
        interval: 15 * 60 * 1000
        running: true
        repeat: true
        onTriggered: root.show()
    }

    // ---- pieces
    component Txt: StyledText {
        color: Theme.surfaceText
        font.pixelSize: Theme.fontSizeMedium
        elide: Text.ElideRight
        wrapMode: Text.NoWrap
    }

    component Tap: MouseArea {
        id: tap
        property color tint: Theme.surfaceText
        property real tapRadius: 0
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor

        Rectangle {
            anchors.fill: parent
            radius: tap.tapRadius
            color: tap.tint
            opacity: tap.pressed ? 0.14 : tap.containsMouse ? 0.07 : 0
        }
    }

    component Spark: Shape {
        id: spark
        property var values: []
        property color stroke: Theme.outline
        visible: values.length > 1
        width: 84
        height: 28
        preferredRendererType: Shape.CurveRenderer

        ShapePath {
            strokeColor: spark.stroke
            strokeWidth: 2.5
            fillColor: "transparent"
            capStyle: ShapePath.RoundCap
            joinStyle: ShapePath.RoundJoin
            PathPolyline {
                path: {
                    const v = spark.values;
                    if (v.length < 2)
                        return [];
                    const lo = Math.min(...v);
                    // Small wobbles stay flat instead of filling the whole height.
                    const range = Math.max(Math.max(...v) - lo, 100 * 1048576);
                    return v.map((x, i) => Qt.point(2 + i * (spark.width - 4) / (v.length - 1), spark.height - 3 - (x - lo) / range * (spark.height - 6)));
                }
            }
        }
    }

    component Pill: Rectangle {
        id: pill
        property string icon: ""
        property string label: ""
        property color fill: Theme.surfaceContainerHigh
        property color ink: Theme.surfaceText
        signal activated
        implicitWidth: pillRow.implicitWidth + 28
        implicitHeight: 38
        radius: height / 2
        color: fill

        Row {
            id: pillRow
            anchors.centerIn: parent
            spacing: 7
            DIcon {
                anchors.verticalCenter: parent.verticalCenter
                name: pill.icon
                size: 18
                color: pill.ink
            }
            Txt {
                anchors.verticalCenter: parent.verticalCenter
                text: pill.label
                color: pill.ink
                font.weight: Font.DemiBold
            }
        }
        Tap {
            tint: pill.ink
            tapRadius: pill.radius
            onClicked: pill.activated()
        }
    }

    component IconTile: Rectangle {
        property alias icon: tileIcon.name
        property color accent: Theme.primary
        width: 42
        height: 42
        radius: 13
        color: root.soft(accent)
        DIcon {
            id: tileIcon
            anchors.centerIn: parent
            size: 22
            color: parent.accent
        }
    }

    // ---- layout
    Rectangle {
        anchors.fill: parent
        radius: Theme.cornerRadiusXL
        color: Theme.withAlpha(Theme.surfaceContainerLow, root.bgOpacity)
    }

    Item {
        id: page
        anchors.fill: parent
        anchors.margins: root.narrow ? 16 : 24

        // First run, or something went wrong.
        Column {
            anchors.centerIn: parent
            width: parent.width
            spacing: Theme.spacingM
            visible: !root.ready

            DIcon {
                anchors.horizontalCenter: parent.horizontalCenter
                name: root.failed ? "error" : "hard_drive"
                size: 48
                color: root.failed ? Theme.error : Theme.primary
            }
            Txt {
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                text: root.failed ? "The scan didn't finish. Check that python3 is installed, then try again." : "Measuring your disk. The first scan can take a minute."
            }
            Pill {
                anchors.horizontalCenter: parent.horizontalCenter
                visible: root.failed
                icon: "refresh"
                label: "Try again"
                onActivated: root.scan()
            }
        }

        Row {
            id: summary
            visible: root.ready
            width: parent.width
            spacing: root.narrow ? 16 : 28

            Item {
                id: ring
                readonly property real side: root.narrow ? 124 : 190
                readonly property real used: Math.max(1, root.report?.used ?? 1)
                width: side
                height: side

                Repeater {
                    model: {
                        let at = 0;
                        return (root.report?.groups ?? []).map(g => {
                            const sweep = g.size / ring.used * 360;
                            const part = {
                                "start": at,
                                "sweep": Math.max(0.5, sweep - 3),
                                "tint": root.groupColor(g.id)
                            };
                            at += sweep;
                            return part;
                        });
                    }
                    Shape {
                        id: arc
                        required property var modelData
                        anchors.fill: parent
                        preferredRendererType: Shape.CurveRenderer
                        ShapePath {
                            strokeColor: arc.modelData.tint
                            strokeWidth: ring.side * 0.115
                            fillColor: "transparent"
                            capStyle: ShapePath.FlatCap
                            PathAngleArc {
                                centerX: ring.side / 2
                                centerY: ring.side / 2
                                radiusX: ring.side * 0.435
                                radiusY: ring.side * 0.435
                                startAngle: arc.modelData.start - 90
                                sweepAngle: arc.modelData.sweep
                            }
                        }
                    }
                }

                Column {
                    anchors.centerIn: parent
                    Txt {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: root.gb(root.report?.used ?? 0)
                        font.pixelSize: root.narrow ? 21 : 32
                        font.weight: Font.DemiBold
                    }
                    Txt {
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: "of " + root.gb(root.report?.total ?? 0)
                        color: Theme.surfaceVariantText
                        font.pixelSize: root.narrow ? Theme.fontSizeSmall : Theme.fontSizeMedium
                    }
                }
            }

            Column {
                width: parent.width - ring.width - parent.spacing
                anchors.verticalCenter: parent.verticalCenter
                spacing: root.narrow ? 5 : 10

                Repeater {
                    model: root.report?.groups ?? []
                    Item {
                        id: legend
                        required property var modelData
                        width: parent.width
                        height: legendName.implicitHeight
                        Rectangle {
                            id: dot
                            width: 12
                            height: 12
                            radius: 4
                            anchors.verticalCenter: parent.verticalCenter
                            color: root.groupColor(legend.modelData.id)
                        }
                        Txt {
                            id: legendName
                            anchors.left: dot.right
                            anchors.leftMargin: 10
                            anchors.right: legendSize.left
                            anchors.rightMargin: 8
                            text: legend.modelData.name
                            font.pixelSize: root.narrow ? Theme.fontSizeSmall : Theme.fontSizeMedium + 1
                        }
                        Txt {
                            id: legendSize
                            anchors.right: parent.right
                            text: root.gb(legend.modelData.size)
                            font.weight: Font.DemiBold
                            font.pixelSize: legendName.font.pixelSize
                        }
                    }
                }
            }
        }

        Rectangle {
            id: banner
            visible: root.ready
            anchors.top: summary.bottom
            anchors.topMargin: 16
            width: parent.width
            height: root.narrow ? 60 : 48
            radius: 16
            color: Theme.surfaceContainerHigh

            DIcon {
                id: bannerIcon
                anchors.left: parent.left
                anchors.leftMargin: 16
                anchors.verticalCenter: parent.verticalCenter
                name: "event_upcoming"
                size: 22
                color: Theme.primary
            }
            Txt {
                id: bannerText
                anchors.left: bannerIcon.right
                anchors.leftMargin: 12
                anchors.right: root.narrow ? rescan.left : bannerGrow.left
                anchors.rightMargin: 8
                y: root.narrow ? 11 : (parent.height - height) / 2
                text: root.forecast()
                font.weight: Font.DemiBold
            }
            Txt {
                id: bannerGrow
                x: root.narrow ? bannerText.x : rescan.x - width - 8
                y: root.narrow ? bannerText.y + bannerText.height + 1 : (parent.height - height) / 2
                text: root.failed ? "Last scan failed" : root.scanning ? "Scanning…" : root.growthNote()
                font.pixelSize: Theme.fontSizeSmall + 1
                font.weight: Font.DemiBold
                color: root.failed ? Theme.error : !root.scanning && root.fast(root.report?.grow) ? Theme.warning : Theme.surfaceVariantText
            }
            Item {
                id: rescan
                anchors.right: parent.right
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                width: 38
                height: 38
                DIcon {
                    id: rescanIcon
                    anchors.centerIn: parent
                    name: "refresh"
                    size: 20
                    color: Theme.surfaceVariantText
                    RotationAnimation on rotation {
                        running: root.scanning
                        from: 0
                        to: 360
                        duration: 1200
                        loops: Animation.Infinite
                        onStopped: rescanIcon.rotation = 0
                    }
                }
                Tap {
                    tapRadius: 19
                    enabled: !root.scanning
                    Accessible.role: Accessible.Button
                    Accessible.name: "Scan now"
                    onClicked: root.scan()
                }
            }
        }

        Item {
            id: details
            visible: root.ready && root.showDetails
            anchors.top: banner.bottom
            anchors.topMargin: 14
            anchors.bottom: parent.bottom
            width: parent.width

            Txt {
                anchors.left: parent.left
                anchors.right: tabs.left
                anchors.rightMargin: 8
                anchors.verticalCenter: tabs.verticalCenter
                text: root.tab === "tree" ? "All folders" : root.report?.tips?.length ? "Free up " + root.gb(root.sumOf("del") + root.sumOf("rem") + root.sumOf("mov")) : "Suggestions"
                font.pixelSize: Theme.fontSizeLarge + 1
                font.weight: Font.DemiBold
            }

            Rectangle {
                id: tabs
                anchors.right: parent.right
                width: tabRow.width + 6
                height: 44
                radius: 22
                color: Theme.surfaceContainerHigh
                Row {
                    id: tabRow
                    x: 3
                    y: 3
                    spacing: 3
                    Pill {
                        icon: "lightbulb"
                        label: root.narrow ? "Tips" : "Suggestions"
                        fill: root.tab === "tips" ? Theme.selectedContainer : "transparent"
                        ink: root.tab === "tips" ? Theme.onSelectedContainer : Theme.surfaceText
                        onActivated: root.tab = "tips"
                    }
                    Pill {
                        icon: "account_tree"
                        label: "Folders"
                        fill: root.tab === "tree" ? Theme.selectedContainer : "transparent"
                        ink: root.tab === "tree" ? Theme.onSelectedContainer : Theme.surfaceText
                        onActivated: root.tab = "tree"
                    }
                }
            }

            // ---- Suggestions
            Item {
                visible: root.tab === "tips"
                anchors.top: tabs.bottom
                anchors.topMargin: 14
                anchors.bottom: parent.bottom
                width: parent.width

                Row {
                    id: tiles
                    width: parent.width
                    spacing: 10
                    Repeater {
                        model: root.kinds
                        Rectangle {
                            id: tile
                            required property var modelData
                            readonly property bool on: root.kind === modelData.id
                            readonly property color ink: on ? root.inkOn(modelData.color) : Theme.surfaceText
                            width: (tiles.width - 20) / 3
                            height: 74
                            radius: 20
                            color: on ? modelData.color : root.soft(modelData.color)

                            DIcon {
                                id: tileIcon
                                visible: !root.narrow
                                anchors.left: parent.left
                                anchors.leftMargin: 14
                                anchors.verticalCenter: parent.verticalCenter
                                name: tile.modelData.icon
                                size: 28
                                color: tile.on ? tile.ink : tile.modelData.color
                            }
                            Column {
                                anchors.left: root.narrow ? parent.left : tileIcon.right
                                anchors.leftMargin: 11
                                anchors.right: parent.right
                                anchors.rightMargin: 6
                                anchors.verticalCenter: parent.verticalCenter
                                Txt {
                                    width: parent.width
                                    text: tile.modelData.name
                                    color: tile.ink
                                    font.pixelSize: root.narrow ? Theme.fontSizeSmall : Theme.fontSizeMedium
                                }
                                Txt {
                                    width: parent.width
                                    readonly property real amount: root.sumOf(tile.modelData.id)
                                    text: amount > 0 ? root.gb(amount) : "None"
                                    color: tile.ink
                                    font.pixelSize: root.narrow ? 16 : 20
                                    font.weight: Font.DemiBold
                                }
                            }
                            Tap {
                                tint: tile.ink
                                tapRadius: tile.radius
                                onClicked: root.kind = tile.modelData.id
                            }
                        }
                    }
                }

                ListView {
                    id: tipList
                    anchors.top: tiles.bottom
                    anchors.topMargin: 12
                    anchors.bottom: watchBox.visible ? watchBox.top : parent.bottom
                    anchors.bottomMargin: watchBox.visible ? 12 : 0
                    width: parent.width
                    clip: true
                    spacing: 8
                    boundsBehavior: Flickable.StopAtBounds
                    model: root.tips

                    delegate: Rectangle {
                        id: tip
                        required property var modelData
                        required property int index
                        readonly property string key: modelData.kind + modelData.name + modelData.path
                        readonly property bool open: root.openTip === "" ? index === 0 : root.openTip === key
                        width: tipList.width
                        height: open ? 60 + tipMore.height + 12 : 60
                        radius: 16
                        color: open ? Theme.surfaceContainerHigh : Theme.surfaceContainer

                        Item {
                            width: parent.width
                            height: 60
                            IconTile {
                                id: tipTile
                                x: 10
                                anchors.verticalCenter: parent.verticalCenter
                                icon: tip.modelData.icon
                                accent: root.kindOf(tip.modelData.kind).color
                            }
                            Column {
                                anchors.left: tipTile.right
                                anchors.leftMargin: 14
                                anchors.right: tipSpark.visible ? tipSpark.left : tipSize.left
                                anchors.rightMargin: 10
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 1
                                Txt {
                                    width: parent.width
                                    text: tip.modelData.name
                                    font.pixelSize: Theme.fontSizeMedium + 1
                                    font.weight: Font.DemiBold
                                }
                                Txt {
                                    width: parent.width
                                    text: tip.modelData.note
                                    color: Theme.surfaceVariantText
                                    font.pixelSize: Theme.fontSizeSmall + 1
                                }
                            }
                            Spark {
                                id: tipSpark
                                visible: !root.narrow && values.length > 1
                                anchors.right: tipSize.left
                                anchors.rightMargin: 12
                                anchors.verticalCenter: parent.verticalCenter
                                values: tip.modelData.spark ?? []
                                stroke: root.fast(tip.modelData.grow) ? Theme.warning : Theme.outline
                            }
                            Txt {
                                id: tipSize
                                anchors.right: parent.right
                                anchors.rightMargin: 16
                                anchors.verticalCenter: parent.verticalCenter
                                width: 62
                                horizontalAlignment: Text.AlignRight
                                text: root.gb(tip.modelData.size)
                                font.pixelSize: Theme.fontSizeMedium + 1
                                font.weight: Font.DemiBold
                            }
                        }
                        Tap {
                            tapRadius: tip.radius
                            onClicked: root.openTip = tip.open ? "-" : tip.key
                        }
                        Item {
                            id: tipMore
                            visible: tip.open
                            y: 60
                            x: root.narrow ? 16 : 66
                            width: parent.width - x - 16
                            height: Math.max(tipWhy.implicitHeight, tipGo.height)
                            Txt {
                                id: tipWhy
                                anchors.left: parent.left
                                anchors.right: tipGo.left
                                anchors.rightMargin: 14
                                anchors.verticalCenter: parent.verticalCenter
                                elide: Text.ElideNone
                                wrapMode: Text.WordWrap
                                text: tip.modelData.why
                            }
                            Pill {
                                id: tipGo
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                icon: tip.modelData.action === "copy" ? "content_copy" : "folder_open"
                                label: tip.modelData.action === "copy" ? "Copy command" : "Open folder"
                                fill: Theme.primary
                                ink: Theme.primaryText
                                onActivated: root.act(tip.modelData)
                            }
                        }
                    }

                    Txt {
                        visible: root.tips.length === 0
                        anchors.fill: parent
                        horizontalAlignment: Text.AlignHCenter
                        verticalAlignment: Text.AlignVCenter
                        wrapMode: Text.WordWrap
                        color: Theme.surfaceVariantText
                        text: "Nothing to suggest here right now."
                    }
                }

                Item {
                    id: watchBox
                    visible: !!root.report?.watch && parent.height >= 330
                    anchors.bottom: parent.bottom
                    width: parent.width
                    height: 85
                    Txt {
                        text: "Keep an eye on"
                        color: Theme.surfaceVariantText
                        font.weight: Font.DemiBold
                    }
                    Rectangle {
                        anchors.bottom: parent.bottom
                        width: parent.width
                        height: 60
                        radius: 16
                        color: Theme.surfaceContainer
                        IconTile {
                            id: watchTile
                            x: 10
                            anchors.verticalCenter: parent.verticalCenter
                            icon: "trending_up"
                            accent: Theme.warning
                        }
                        Column {
                            anchors.left: watchTile.right
                            anchors.leftMargin: 14
                            anchors.right: watchSpark.visible ? watchSpark.left : watchGrow.left
                            anchors.rightMargin: 10
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 1
                            Txt {
                                width: parent.width
                                text: root.report?.watch?.name ?? ""
                                font.pixelSize: Theme.fontSizeMedium + 1
                                font.weight: Font.DemiBold
                            }
                            Txt {
                                width: parent.width
                                text: "Growing fastest, now " + root.gb(root.report?.watch?.size ?? 0)
                                color: Theme.surfaceVariantText
                                font.pixelSize: Theme.fontSizeSmall + 1
                            }
                        }
                        Spark {
                            id: watchSpark
                            visible: !root.narrow && values.length > 1
                            anchors.right: watchGrow.left
                            anchors.rightMargin: 12
                            anchors.verticalCenter: parent.verticalCenter
                            values: root.report?.watch?.spark ?? []
                            stroke: Theme.warning
                        }
                        Txt {
                            id: watchGrow
                            anchors.right: parent.right
                            anchors.rightMargin: 16
                            anchors.verticalCenter: parent.verticalCenter
                            text: root.growthText(root.report?.watch?.grow)
                            color: Theme.warning
                            font.pixelSize: Theme.fontSizeMedium + 1
                            font.weight: Font.DemiBold
                        }
                        Tap {
                            tapRadius: 16
                            onClicked: {
                                const path = root.report?.watch?.path ?? "";
                                const next = Object.assign({}, root.openFolders);
                                next[path ? "home" : "snap"] = true;
                                if (path)
                                    next[path] = true;
                                root.openFolders = next;
                                root.tab = "tree";
                            }
                        }
                    }
                }
            }

            // ---- Folders
            ListView {
                id: tree
                visible: root.tab === "tree"
                anchors.top: tabs.bottom
                anchors.topMargin: 14
                anchors.bottom: parent.bottom
                width: parent.width
                clip: true
                spacing: 3
                boundsBehavior: Flickable.StopAtBounds
                model: root.rows

                // Opening a folder rebuilds the rows, so put the view back where it was.
                property real keepY: 0
                onModelChanged: Qt.callLater(() => contentY = Math.min(keepY, Math.max(0, contentHeight - height)))

                delegate: Rectangle {
                    id: row
                    required property var modelData
                    readonly property bool hot: modelData.depth > 0 && root.fast(modelData.grow)
                    readonly property var tag: root.kindOf(modelData.tag) ?? null
                    width: tree.width - (tree.contentHeight > tree.height ? 10 : 0)
                    height: 44
                    radius: 12
                    color: modelData.depth === 0 ? Theme.surfaceContainerHigh : Theme.surfaceContainer

                    Tap {
                        id: rowTap
                        tapRadius: row.radius
                        onClicked: {
                            if (!row.modelData.hasKids) {
                                root.openPath(row.modelData.path, row.modelData.file);
                                return;
                            }
                            tree.keepY = tree.contentY;
                            root.toggleFolder(row.modelData.id);
                        }
                    }
                    DIcon {
                        id: chevron
                        x: 10 + row.modelData.depth * 22
                        anchors.verticalCenter: parent.verticalCenter
                        name: row.modelData.open ? "expand_more" : "chevron_right"
                        size: 18
                        opacity: row.modelData.hasKids ? 1 : 0
                        color: Theme.surfaceVariantText
                    }
                    DIcon {
                        id: rowIcon
                        anchors.left: chevron.right
                        anchors.leftMargin: 8
                        anchors.verticalCenter: parent.verticalCenter
                        name: row.modelData.icon
                        size: 20
                        color: row.hot ? Theme.warning : Theme.primary
                    }
                    Txt {
                        id: rowName
                        anchors.left: rowIcon.right
                        anchors.leftMargin: 10
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.min(implicitWidth, (rowOpen.visible ? rowOpen.x : rowGrow.x) - x - (rowTag.visible ? rowTag.width + 10 : 0) - 8)
                        text: row.modelData.name
                        font.pixelSize: Theme.fontSizeMedium + 1
                        font.weight: row.modelData.depth === 0 ? Font.DemiBold : Font.Medium
                    }
                    Rectangle {
                        id: rowTag
                        visible: row.tag !== null && !root.narrow
                        anchors.left: rowName.right
                        anchors.leftMargin: 10
                        anchors.verticalCenter: parent.verticalCenter
                        width: rowTagRow.width + 16
                        height: 23
                        radius: 9
                        color: root.soft(row.tag?.color ?? Theme.primary)
                        Row {
                            id: rowTagRow
                            anchors.centerIn: parent
                            spacing: 4
                            DIcon {
                                anchors.verticalCenter: parent.verticalCenter
                                name: row.tag?.icon ?? ""
                                size: 14
                                color: row.tag?.color ?? Theme.primary
                            }
                            Txt {
                                anchors.verticalCenter: parent.verticalCenter
                                text: row.modelData.tagText
                                font.pixelSize: Theme.fontSizeSmall
                                font.weight: Font.DemiBold
                            }
                        }
                    }
                    Item {
                        id: rowOpen
                        visible: row.modelData.hasKids && row.modelData.path !== "" && (rowTap.containsMouse || rowOpenTap.containsMouse)
                        x: rowGrow.x - width - 2
                        anchors.verticalCenter: parent.verticalCenter
                        width: 34
                        height: 34
                        DIcon {
                            anchors.centerIn: parent
                            name: "folder_open"
                            size: 18
                            color: Theme.surfaceText
                        }
                        Tap {
                            id: rowOpenTap
                            tapRadius: 17
                            Accessible.role: Accessible.Button
                            Accessible.name: "Open folder"
                            onClicked: root.openPath(row.modelData.path, false)
                        }
                    }
                    Txt {
                        id: rowGrow
                        anchors.right: rowSize.left
                        width: root.narrow ? 0 : 68
                        visible: !root.narrow
                        horizontalAlignment: Text.AlignRight
                        anchors.verticalCenter: parent.verticalCenter
                        text: root.growthText(row.modelData.grow)
                        color: row.hot ? Theme.warning : Theme.surfaceVariantText
                        font.pixelSize: Theme.fontSizeSmall + 1
                        font.weight: Font.DemiBold
                    }
                    Txt {
                        id: rowSize
                        anchors.right: parent.right
                        anchors.rightMargin: 14
                        anchors.verticalCenter: parent.verticalCenter
                        width: 68
                        horizontalAlignment: Text.AlignRight
                        text: root.gb(row.modelData.size)
                        font.pixelSize: Theme.fontSizeMedium + 1
                        font.weight: Font.DemiBold
                    }
                }

                Rectangle {
                    parent: tree
                    visible: tree.contentHeight > tree.height
                    anchors.right: parent.right
                    width: 4
                    radius: 2
                    color: Theme.outlineVariant
                    y: tree.visibleArea.yPosition * tree.height
                    height: Math.max(24, tree.visibleArea.heightRatio * tree.height)
                }
            }
        }
    }
}
