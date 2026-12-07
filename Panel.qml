import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "eduard.sony-wh-ch720n"
  ipcTarget: "eduard.sony-wh-ch720n"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property color accent: Commons.Color.accent
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  // Panel (unlike BarWidget) doesn't lift these off the bar on its own; the
  // popup's size below picks between them so it sits well on left/right bars
  // too, not just top/bottom.
  readonly property bool vertical: bar ? bar.vertical : false
  readonly property int barSize: bar ? bar.barSize : Style.bar.sizeHorizontal

  property var status: ({
    detected: false,
    bt_connected: false,
    connected: false,
    name: "Sony WH-CH720N",
    battery: null,
    volume: null,
    nc: { mode: "off", voice_focus: false },
    eq: { preset: "off", bands: [0, 0, 0, 0, 0, 0] },
    error: null
  })

  property string activeTab: "volume" // "volume" | "noise" | "eq"
  property bool isDetecting: false
  property bool isFixingMic: false
  property string lastActionNote: ""
  property bool lastActionIsError: false
  property string pendingNcMode: ""

  onStatusChanged: {
    // Keep the spinner up until the readback actually confirms the new
    // mode, not just until the set-nc call returns -- the RFCOMM round
    // trip means "success" and "status reflects it" land at different times.
    if (root.pendingNcMode && root.status.nc && root.status.nc.mode === root.pendingNcMode) {
      root.pendingNcMode = ""
    }

    // The shared Ui Dropdown's own onClicked handler does `root.value = v`
    // internally the instant an option is picked -- a plain imperative
    // assignment, which permanently breaks its `value: root.status.eq...`
    // binding below (assigning to a property that had a QML binding always
    // replaces that binding, regardless of which side the assignment comes
    // from). Without this, the dropdown keeps showing whatever was last
    // CLICKED forever, even after a status refresh confirms the actual
    // device preset never changed -- most visible right after clicking an
    // unsupported named preset (Rock, Jazz, ...), which this headset
    // reliably refuses: the error note clears after 2s, but the dropdown
    // would otherwise be stuck showing the failed preset as if it had
    // applied, with no visual sign it didn't. Re-pushing the real value on
    // every status update (not just after a failure) re-establishes
    // "display reflects ground truth" as an invariant that holds
    // regardless of the severed binding.
    if (eqPresetDropdown) {
      eqPresetDropdown.value = root.status.eq ? root.status.eq.preset : "off"
    }
  }

  Timer {
    id: pendingNcTimeoutTimer
    interval: 6000
    onTriggered: root.pendingNcMode = ""
  }

  function scriptPath() {
    return Qt.resolvedUrl("sony_wh_ctl.py").toString().replace(/^file:\/\//, "")
  }

  function fetchStatus() {
    if (!statusProc.running) statusProc.running = true
  }

  function updateVolumeOptimistic(patch) {
    // PanelSlider snaps its knob back to the bound `value` the instant you
    // release it (see its onReleased), before our async pactl call resolves
    // -- update local state immediately so that binding already matches
    // the target, instead of visibly snapping back then forward once the
    // real status refresh lands (which is also slow here since it re-queries
    // NC/EQ over Bluetooth even though volume/mute never touch RFCOMM).
    var current = root.status.volume || {percent: 0, muted: false}
    var next = Object.assign({}, root.status)
    next.volume = Object.assign({}, current, patch)
    root.status = next
  }

  // --- Action serialization -------------------------------------------
  //
  // Every mutating control below (volume, mute, NC mode, voice focus, EQ
  // preset, EQ bands) follows the same shape: if its Process is already
  // running a previous request, this one is QUEUED rather than dropped --
  // only the newest request is kept (an older queued one, if any, is
  // discarded outright, never run), and it's chained in automatically the
  // moment the in-flight run's own onStreamFinished fires. That handler
  // also checks whether a newer request is already queued before treating
  // its own result as authoritative: if one is, the completion it just saw
  // belongs to a superseded request, so it must not touch the "pending"
  // UI state a newer request already set -- only the truly-latest
  // request's own completion is allowed to do that. This is what actually
  // prevents "the UI claims a value that was never applied": without it, a
  // stale completion for request N could clear the pending/spinner state
  // that request N+1 (already queued) set, making the UI look settled on
  // N+1's value one full round trip before N+1 has even started running.
  property var volumePendingRequest: null
  property var mutePendingRequest: null
  property var ncPendingRequest: null
  property var eqPendingRequest: null
  property bool volumeBusy: false
  property bool muteBusy: false
  property bool eqBusy: false

  function setVolume(percent) {
    var rounded = Math.round(percent)
    updateVolumeOptimistic({percent: rounded})
    var args = ["python3", root.scriptPath(), "set-volume", "--percent", String(rounded)]
    root.volumeBusy = true
    if (volumeProc.running) {
      root.volumePendingRequest = args
      return
    }
    root.volumePendingRequest = null
    volumeProc.command = args
    volumeProc.running = true
  }

  function toggleMute() {
    var nextMuted = !(root.status.volume && root.status.volume.muted)
    updateVolumeOptimistic({muted: nextMuted})
    root.muteBusy = true
    if (muteProc.running) {
      root.mutePendingRequest = true
      return
    }
    root.mutePendingRequest = null
    muteProc.running = true
  }

  function runNc(mode, voiceFocus) {
    var args = [Quickshell.env("PYTHON") || "python3", root.scriptPath(), "set-nc", "--mode", mode]
    if (voiceFocus) args.push("--voice-focus")
    root.pendingNcMode = mode
    pendingNcTimeoutTimer.restart()
    if (ncProc.running) {
      root.ncPendingRequest = {mode: mode, args: args}
      return
    }
    root.ncPendingRequest = null
    ncProc.command = args
    ncProc.running = true
  }

  function setNcMode(mode) {
    root.runNc(mode, root.status.nc ? root.status.nc.voice_focus : false)
  }

  function toggleVoiceFocus() {
    var mode = root.status.nc ? root.status.nc.mode : "off"
    root.runNc(mode, !(root.status.nc && root.status.nc.voice_focus))
  }

  function runEq(args) {
    root.eqBusy = true
    if (eqProc.running) {
      root.eqPendingRequest = args
      return
    }
    root.eqPendingRequest = null
    eqProc.command = args
    eqProc.running = true
  }

  function setEqPreset(preset) {
    root.runEq(["python3", root.scriptPath(), "set-eq", "--preset", preset])
  }

  function setEqBands(bands) {
    root.runEq(["python3", root.scriptPath(), "set-eq", "--preset", "custom", "--bands", bands.join(",")])
  }

  function detectDevice() {
    if (root.isDetecting) return
    root.isDetecting = true
    detectProc.running = true
  }

  function forgetDevice() {
    if (!forgetProc.running) forgetProc.running = true
  }

  function fixMicProfile() {
    if (root.isFixingMic) return
    root.isFixingMic = true
    fixMicProc.running = true
  }

  Timer {
    interval: 6000
    running: true
    repeat: true
    onTriggered: root.fetchStatus()
  }


  Process {
    id: statusProc
    running: true
    command: ["python3", root.scriptPath(), "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          root.status = JSON.parse(text || "{}")
        } catch (e) {
          // transient parse error; keep last known status
        }
      }
    }
  }

  Process {
    id: volumeProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var next = root.volumePendingRequest
        if (next) {
          root.volumePendingRequest = null
          volumeProc.command = next
          volumeProc.running = true
          return
        }
        root.volumeBusy = false
        root.fetchStatus()
      }
    }
  }

  Process {
    id: muteProc
    command: ["python3", root.scriptPath(), "toggle-mute"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.mutePendingRequest) {
          root.mutePendingRequest = null
          muteProc.running = true
          return
        }
        root.muteBusy = false
        root.fetchStatus()
      }
    }
  }

  Process {
    id: ncProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var result = {}
        try { result = JSON.parse(text || "{}") } catch (e) {}

        var next = root.ncPendingRequest
        if (next) {
          // A newer request already superseded this one -- root.pendingNcMode
          // already reflects `next.mode`, not this run's, so leave it alone
          // and chain straight into the queued request instead.
          root.ncPendingRequest = null
          ncProc.command = next.args
          ncProc.running = true
          return
        }

        root.showActionNote(result.success ? "Saved" : (result.error || "Error"), !result.success)
        if (!result.success) { root.pendingNcMode = ""; pendingNcTimeoutTimer.stop() }
        root.fetchStatus()
      }
    }
  }

  Process {
    id: eqProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var result = {}
        try { result = JSON.parse(text || "{}") } catch (e) {}

        var next = root.eqPendingRequest
        if (next) {
          root.eqPendingRequest = null
          eqProc.command = next
          eqProc.running = true
          return
        }

        root.eqBusy = false
        root.showActionNote(result.success ? "Saved" : (result.error || "Error"), !result.success)
        root.fetchStatus()
      }
    }
  }

  Process {
    id: detectProc
    command: ["python3", root.scriptPath(), "detect"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.isDetecting = false
        var result = {}
        try { result = JSON.parse(text || "{}") } catch (e) {}
        // Keep this note short even on failure -- a detect failure's real
        // reason is often a long paragraph (see detect()'s docstring in
        // sony_wh_ctl.py) that's better suited to the wrapping error banner
        // at the top of the panel, which the fetchStatus() call below
        // populates from the same persisted last_detect_error.
        root.showActionNote(result.success ? "Detected" : "Not found", !result.success)
        root.fetchStatus()
      }
    }
  }

  Process {
    id: forgetProc
    command: ["python3", root.scriptPath(), "forget"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.fetchStatus()
    }
  }

  Process {
    id: fixMicProc
    command: ["python3", root.scriptPath(), "fix-mic-profile"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.isFixingMic = false
        var result = {}
        try { result = JSON.parse(text || "{}") } catch (e) {}
        if (!result.success) root.showActionNote(result.error || "Error", true)
        else if (result.action === "fixed") root.showActionNote("Mic profile fixed", false)
        else root.showActionNote("No fix needed", false)
      }
    }
  }

  Timer {
    id: clearNoteTimer
    interval: 2000
    onTriggered: { root.lastActionNote = ""; root.lastActionIsError = false }
  }

  // Errors carry an actual reason (e.g. "This headset did not accept the
  // 'rock' preset...") that's worth reading, not just a generic "Error" --
  // shown for longer than a plain "Saved" confirmation.
  function showActionNote(text, isError) {
    root.lastActionNote = text
    root.lastActionIsError = isError
    clearNoteTimer.interval = isError ? 6000 : 2000
    clearNoteTimer.restart()
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰋍"
    tooltipText: Model.getTooltipText(root.status)
    active: !!(root.status && root.status.nc && root.status.nc.mode !== "off")
    onPressed: function(buttonCode) { root.toggle() }
  }

  PopupCard {
    id: popup
    anchorItem: button
    bar: root.bar
    owner: root
    open: root.opened
    // A vertical bar eats into screen width on whichever side it sits, so
    // the popup trades some of that width back for extra height instead.
    contentWidth: root.vertical ? Style.space(320) : Style.space(380)
    contentHeight: root.vertical ? Style.space(620) : Style.space(560)

    ColumnLayout {
      anchors.fill: parent
      spacing: Style.space(12)

      // Header
      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(14)

        Text {
          text: "󰋍"
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.space(32)
          Layout.alignment: Qt.AlignVCenter
        }

        ColumnLayout {
          Layout.fillWidth: true
          Layout.alignment: Qt.AlignVCenter
          spacing: Style.space(2)

          Text {
            text: root.status.name || "Sony WH-CH720N"
            textFormat: Text.PlainText
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.title
            font.bold: true
          }

          Text {
            text: {
              if (!root.status.bt_connected) return "Not connected"
              if (root.status.connected) return "Control active" + Model.formatBattery(root.status.battery)
              return "Bluetooth connected" + Model.formatBattery(root.status.battery)
            }
            textFormat: Text.PlainText
            color: root.status.bt_connected ? Commons.Color.accent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            Layout.fillWidth: true
          }
        }
      }

      // Error / hint banner
      Text {
        visible: !!root.status.error
        Layout.fillWidth: true
        text: root.status.error || ""
        textFormat: Text.PlainText
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
      }

      PanelSeparator { Layout.fillWidth: true }

      // Tabs
      BorderSurface {
        Layout.fillWidth: true
        implicitHeight: Style.space(36)
        radius: Style.space(14)
        color: Style.normalFillFor(root.foreground, root.accent)

        RowLayout {
          anchors.fill: parent
          spacing: Style.space(2)

          Repeater {
            model: [
              { key: "volume", label: "Volume" },
              { key: "noise", label: "Noise Control" },
              { key: "eq", label: "Equalizer" }
            ]

            delegate: BorderSurface {
              required property var modelData
              Layout.fillWidth: true
              Layout.fillHeight: true
              radius: Style.space(14)
              color: root.activeTab === modelData.key ? Style.selectedFillFor(root.foreground, root.accent) : "transparent"

              Text {
                anchors.centerIn: parent
                text: modelData.label
                color: root.activeTab === modelData.key ? root.foreground : root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: root.activeTab === modelData.key
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: root.activeTab = modelData.key
              }
            }
          }
        }
      }

      PanelSeparator { Layout.fillWidth: true }

      // Tab content
      Item {
        Layout.fillWidth: true
        Layout.fillHeight: true

        // TAB: Volume
        ColumnLayout {
          anchors.fill: parent
          visible: root.activeTab === "volume"
          spacing: Style.space(14)

          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)

            RowLayout {
              Layout.fillWidth: true
              Text {
                text: "Volume"
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.bold: true
              }
              Item { Layout.fillWidth: true }
              Text {
                text: root.status.volume ? Math.round(root.status.volume.percent) + "%" : "--"
                color: Commons.Color.accent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
              }
            }

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)

              Text { text: "🔈"; font.pixelSize: Style.font.body; Layout.alignment: Qt.AlignVCenter }

              PanelSlider {
                Layout.fillWidth: true
                bar: root.bar
                minimum: 0
                maximum: 100
                step: 1
                integer: true
                enabled: !root.volumeBusy
                opacity: enabled ? 1.0 : 0.6
                value: root.status.volume ? root.status.volume.percent : 0
                onReleased: function(v) { root.setVolume(v) }
              }

              Text { text: "🔊"; font.pixelSize: Style.font.body; Layout.alignment: Qt.AlignVCenter }
            }
          }

          Toggle {
            Layout.fillWidth: true
            label: "Mute"
            description: "Silence the headphones without changing volume level"
            enabled: !root.muteBusy
            opacity: enabled ? 1.0 : 0.6
            checked: !!(root.status.volume && root.status.volume.muted)
            onClicked: root.toggleMute()
          }

          Text {
            visible: !root.status.volume
            Layout.fillWidth: true
            text: "No active audio sink for this headset yet -- play something or check it's the selected output device."
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }

          Item { Layout.fillHeight: true }
        }

        // TAB: Noise Control
        ColumnLayout {
          anchors.fill: parent
          visible: root.activeTab === "noise"
          spacing: Style.space(10)

          Repeater {
            model: Model.ncModeOptions()

            delegate: BorderSurface {
              Layout.fillWidth: true
              implicitHeight: Style.space(56)
              radius: Style.space(14)
              readonly property bool pending: modelData.value === root.pendingNcMode
              readonly property bool selected: !!(root.status.nc && root.status.nc.mode === modelData.value) || pending
              color: selected ? Style.selectedFillFor(root.foreground, root.accent) : Style.normalFillFor(root.foreground, root.accent)
              borderSpec: Border.controlSpec(selected ? "selected" : "normal", root.foreground, root.accent)

              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(12)
                anchors.rightMargin: Style.space(12)
                spacing: Style.space(10)

                Text {
                  id: ncTileIcon
                  text: pending ? "󰑐" : modelData.icon
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.heading
                  horizontalAlignment: Text.AlignHCenter
                  Layout.preferredWidth: Style.space(28)

                  RotationAnimation {
                    target: ncTileIcon
                    property: "rotation"
                    from: 0
                    to: 360
                    duration: 900
                    loops: Animation.Infinite
                    running: pending
                    onRunningChanged: if (!running) ncTileIcon.rotation = 0
                  }
                }

                ColumnLayout {
                  Layout.fillWidth: true
                  spacing: 2
                  Text {
                    text: modelData.label
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                  }
                  Text {
                    text: modelData.hint
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.space(9)
                  }
                }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: root.setNcMode(modelData.value)
              }
            }
          }

          Toggle {
            Layout.fillWidth: true
            label: "Voice Focus"
            description: "Prioritize voices while noise control is active"
            checked: root.status.nc ? root.status.nc.voice_focus : false
            onClicked: root.toggleVoiceFocus()
          }

          Item { Layout.fillHeight: true }
        }

        // TAB: Equalizer
        ColumnLayout {
          anchors.fill: parent
          visible: root.activeTab === "eq"
          spacing: Style.space(10)

          Dropdown {
            id: eqPresetDropdown
            Layout.fillWidth: true
            label: "Preset"
            enabled: !root.eqBusy
            opacity: enabled ? 1.0 : 0.6
            value: root.status.eq ? root.status.eq.preset : "off"
            options: Model.eqPresetOptions()
            onChanged: function(val) { root.setEqPreset(val) }
          }

          ColumnLayout {
            Layout.fillWidth: true
            visible: !!(root.status.eq && root.status.eq.preset === "custom")
            spacing: Style.space(8)

            Text {
              text: "Custom Bands (dB)"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.subtitle
              font.bold: true
            }

            Repeater {
              model: Model.bandLabels()

              delegate: RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(8)
                required property int index
                required property string modelData

                Text {
                  text: modelData
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  Layout.preferredWidth: Style.space(70)
                }

                PanelSlider {
                  Layout.fillWidth: true
                  bar: root.bar
                  minimum: -10
                  maximum: 10
                  step: 1
                  integer: true
                  enabled: !root.eqBusy
                  opacity: enabled ? 1.0 : 0.6
                  value: (root.status.eq && root.status.eq.bands && root.status.eq.bands[index] !== undefined) ? root.status.eq.bands[index] : 0
                  onReleased: function(v) {
                    var bands = (root.status.eq && root.status.eq.bands) ? root.status.eq.bands.slice() : [0, 0, 0, 0, 0, 0]
                    bands[index] = Math.round(v)
                    root.setEqBands(bands)
                  }
                }

                Text {
                  text: Math.round((root.status.eq && root.status.eq.bands && root.status.eq.bands[index] !== undefined) ? root.status.eq.bands[index] : 0)
                  color: Commons.Color.accent
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  Layout.preferredWidth: Style.space(24)
                }
              }
            }
          }

          Item { Layout.fillHeight: true }
        }
      }

      PanelSeparator { Layout.fillWidth: true }

      // Footer
      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(8)

        BorderSurface {
          implicitHeight: Style.space(28)
          implicitWidth: Style.space(140)
          radius: Style.space(14)
          color: detectHover.hovered ? Style.selectedFillFor(root.foreground, root.accent) : "transparent"
          borderSpec: Border.controlSpec("normal", root.foreground, root.accent)
          Layout.alignment: Qt.AlignVCenter

          RowLayout {
            anchors.centerIn: parent
            spacing: 4
            Text {
              id: detectIcon
              text: root.isDetecting ? "󰑐" : "󰂯"
              color: root.foreground
              font.family: root.fontFamily
              horizontalAlignment: Text.AlignHCenter
              width: Style.space(16)

              RotationAnimation {
                target: detectIcon
                property: "rotation"
                from: 0
                to: 360
                duration: 900
                loops: Animation.Infinite
                running: root.isDetecting
                onRunningChanged: if (!running) detectIcon.rotation = 0
              }
            }
            Text {
              text: root.isDetecting ? "Detecting…" : "Detect Device"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          MouseArea {
            id: detectHover
            anchors.fill: parent
            enabled: !root.isDetecting
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.detectDevice()
          }
        }

        BorderSurface {
          implicitHeight: Style.space(28)
          implicitWidth: Style.space(160)
          radius: Style.space(14)
          color: fixMicHover.hovered ? Style.selectedFillFor(root.foreground, root.accent) : "transparent"
          borderSpec: Border.controlSpec("normal", root.foreground, root.accent)
          Layout.alignment: Qt.AlignVCenter

          RowLayout {
            anchors.centerIn: parent
            spacing: 4
            Text {
              id: fixMicIcon
              text: root.isFixingMic ? "󰑐" : "🎤"
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              horizontalAlignment: Text.AlignHCenter
              width: Style.space(16)

              RotationAnimation {
                target: fixMicIcon
                property: "rotation"
                from: 0
                to: 360
                duration: 900
                loops: Animation.Infinite
                running: root.isFixingMic
                onRunningChanged: if (!running) fixMicIcon.rotation = 0
              }
            }
            Text {
              text: root.isFixingMic ? "Fixing…" : "Fix Call/Mic Audio"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          MouseArea {
            id: fixMicHover
            anchors.fill: parent
            enabled: !root.isFixingMic
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.fixMicProfile()
          }
        }

        Item { Layout.fillWidth: true }
      }

      // On its own row (not sharing space with the fixed-width footer
      // buttons above) so it never overflows and never changes their
      // layout when it appears/disappears -- Text reserves its line
      // height even when empty, so this row's height is stable too.
      Text {
        Layout.fillWidth: true
        text: root.lastActionNote ? (root.lastActionIsError ? "✗ " : "✓ ") + root.lastActionNote : ""
        textFormat: Text.PlainText
        color: root.lastActionIsError ? "#e6392b" : root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        horizontalAlignment: Text.AlignRight
        elide: Text.ElideRight
      }

      Text {
        Layout.fillWidth: true
        text: "\"Fix Call/Mic Audio\" repairs a WirePlumber config that lets sound play but blocks the headset's mic in calls (Meet, Zoom, ...)."
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.space(9)
        wrapMode: Text.WordWrap
      }
    }
  }
}
