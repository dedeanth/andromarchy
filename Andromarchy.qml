import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

Panel {
  id: root
  moduleName: "io.github.dedeanth.andromarchy"
  ipcTarget: "andromarchy"
  manageIpc: false

  readonly property string home: Quickshell.env("HOME")
  readonly property string backend: localPath("andromarchy.sh")
  readonly property string rootBackend: localPath("andromarchy-root.sh")
  readonly property string macroBackend: localPath("andromarchy-macro.py")
  readonly property string scriptDir: expandHome(String(setting("waydroidScriptDir", "~/.local/share/waydroid_script")))
  readonly property string readmePath: expandHome(String(setting("readmePath", "")))

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property string androidGlyph: "󰀲"

  // Last answer of `andromarchy.sh status`; see that script for the fields.
  property var st: ({})
  property var apps: []
  // Last answer of `andromarchy.sh props`: short key (no persist.waydroid.) → value, "" when unset.
  property var props: ({})
  // null until checked: reading Android's settings needs pkexec, like the network test.
  property var kbd: null
  property bool showDebug: false
  property real cpuPercent: 0
  property var lastCpuSample: null
  // null until checked: the network test needs pkexec, so it only runs on request.
  property var net: null
  property string actionStatus: ""
  property bool busy: false
  property bool needsRestart: false

  // Last answer of `andromarchy-macro.py status`; see that script for the fields.
  property var macro: ({ mode: "idle", macros: [], adb: "offline", capture: "off", pipes: false })
  property int macroLoops: 1
  property real macroSpeed: 1
  property bool macroKeys: false
  property string macroRenaming: ""
  property string macroDeleting: ""
  // Set while the root helper opens the input pipes for this macro.
  property string macroToPlay: ""
  readonly property bool macroActive: root.macro.mode === "recording" || root.macro.mode === "playing"
  readonly property string macroHint: {
    if (root.macro.adb === "missing") return "Macros need adb: install android-tools"
    if (root.macro.adb === "unauthorized") return "Tick Always allow and press Allow in the Android window, then press Set up"
    if (root.macro.adb !== "ok") return "Android is not answering on adb yet"
    if (root.macro.capture === "off") return "Recording needs one setting in Android and one restart"
    if (root.macro.capture === "pending") return "Restart Android to finish setting up recording"
    return ""
  }

  readonly property bool running: root.st.session === "RUNNING"
  // Waydroid reports the container as STOPPED when its systemd service is down.
  readonly property bool containerUp: root.st.container !== undefined && root.st.container !== "STOPPED"
  readonly property bool booted: running && root.st.booted === true
  readonly property bool healthy: root.st.binder !== false && root.st.ufwRules !== false && root.st.houdini !== false
    && !(net && net.reachable && !(net.network && net.dns))
  readonly property string stateText: !running ? "Stopped"
    : !booted ? "Starting…"
    : "Running" + (root.st.ip ? " · " + root.st.ip : "")
  readonly property var runningApps: {
    var names = {}
    for (var i = 0; i < apps.length; i++) names[apps[i].pkg] = apps[i].name
    var out = []
    var list = root.st.apps || []
    for (var j = 0; j < list.length; j++)
      if (names[list[j].pkg] !== undefined && list[j].pkg !== "com.android.vending")
        out.push({ name: names[list[j].pkg], pkg: list[j].pkg, rssKb: list[j].rssKb })
    return out
  }

  function localPath(name) {
    return decodeURIComponent(String(Qt.resolvedUrl(name)).replace(/^file:\/\//, ""))
  }

  function expandHome(path) {
    return path.indexOf("~/") === 0 ? home + path.substring(1) : path
  }

  function formatBytes(bytes) {
    var gib = bytes / 1073741824
    return gib >= 1 ? gib.toFixed(1) + " GB" : Math.round(bytes / 1048576) + " MB"
  }

  function say(text) {
    actionStatus = text
    statusClear.restart()
  }

  function refresh() {
    if (!statusProc.running) statusProc.running = true
  }

  function refreshAll() {
    refresh()
    if (!appsProc.running) appsProc.running = true
    if (booted && !propsProc.running) propsProc.running = true
    if (booted) macroRefresh()
  }

  // Session commands run one at a time; the status poll picks up the result.
  function run(args, message) {
    if (actionProc.running) return
    busy = true
    if (message) say(message)
    actionProc.command = [backend].concat(args)
    actionProc.running = true
  }

  // A built-in binder leaves Waydroid's nodes closed to Android until the root helper opens them.
  readonly property bool binderNeedsRoot: root.st.binderNode === "absent" || root.st.binderNode === "closed"
  readonly property string binderDetail: {
    var node = String(root.st.binderNode || "")
    if (root.st.binder !== true) return "missing — check `dkms status`" + (root.st.dkms ? " (" + root.st.dkms + ")" : "")
    if (node === "module") return "loaded (binder_linux)"
    if (node === "ready") return "built into the kernel, open to Android"
    if (node === "absent") return "built into the kernel; Open prepares it"
    if (node === "closed") return "closed to Android; Open opens it"
    if (node.indexOf("mismatch:") === 0) return "waydroid.cfg wants /dev/" + node.substring(9) + ", which is missing"
    return "built into the kernel"
  }

  // Opening Android needs the container and, with a built-in binder, open nodes;
  // the root helper (pkexec) sees to both first when either is missing.
  function openAndroid() {
    if (root.st.container === "STOPPED" || root.binderNeedsRoot) runRoot(["container", "start"], "Starting the Waydroid container…")
    else run(["show"], running ? "" : "Starting Android…")
  }

  function runRoot(args, message) {
    if (rootProc.running) return
    busy = true
    if (message) say(message)
    rootProc.mode = args[0] === "container" ? "container-" + args[1] : args[0]
    rootProc.command = ["pkexec", rootBackend].concat(args)
    rootProc.running = true
  }

  function macroRefresh() {
    if (!macroStatusProc.running) macroStatusProc.running = true
  }

  function macroRun(args, message) {
    if (macroProc.running) return
    if (message) say(message)
    macroProc.mode = args[0]
    macroProc.command = [macroBackend].concat(args)
    macroProc.running = true
  }

  function macroRecord() {
    if (root.macro.mode === "recording") macroRun(["stop"])
    else if (root.macro.mode === "idle") macroRun(root.macroKeys ? ["record", "--keys"] : ["record"])
  }

  // The pipes close again with every Android session, so the first playback of a
  // session goes through the root helper, then carries on by itself.
  function macroPlay(name) {
    if (root.macro.mode !== "idle") return
    if (root.macro.pipes) {
      macroRun(["play", name, String(macroLoops), String(macroSpeed)])
    } else {
      macroToPlay = name
      runRoot(["input"], "Opening Android's input for playback…")
    }
  }

  function macroDuration(ms) {
    var seconds = Math.round(ms / 1000)
    return seconds < 60 ? seconds + " s" : Math.floor(seconds / 60) + " min " + (seconds % 60) + " s"
  }

  function prop(key) {
    return String(root.props[key] === undefined ? "" : root.props[key])
  }

  // setprop calls run one after another through actionProc: pendingProps holds the rest.
  // A click while another command runs is queued, never dropped, and a props read
  // that started before the write is ignored so the panel does not flip back.
  function setProps(pairs) {
    if (!booted || pairs.length === 0) return
    var p = Object.assign({}, props)
    for (var i = 0; i < pairs.length; i++) p[pairs[i][0]] = pairs[i][1]
    props = p
    if (propsProc.running) propsStale = true
    var full = pairs.map(function (kv) { return ["persist.waydroid." + kv[0], kv[1]] })
    needsRestart = true
    if (actionProc.running) {
      pendingProps = pendingProps.concat(full)
      return
    }
    pendingProps = full.slice(1)
    run(["setprop", full[0][0], full[0][1]], "")
  }

  function setProp(key, value) {
    setProps([[key, value]])
  }

  function setResolution(width, height) {
    setProps([["width", width], ["height", height]])
  }

  // Booleans have three states: unset (Waydroid's default), on, off.
  function cycleBool(key) {
    var v = prop(key)
    setProp(key, v === "" ? "true" : v === "true" ? "false" : "")
  }

  function listProp(key) {
    return prop(key).split(",").filter(function (p) { return p.length > 0 })
  }

  function inList(key, pkg) {
    return listProp(key).indexOf(pkg) >= 0
  }

  // fake_touch and fake_wifi take comma-separated packages, or * for every app.
  // Waydroid hands the mouse to Android as a mouse; games that only read touch
  // ignore some clicks (Saint Seiya's target picking). fake_touch turns clicks
  // into taps for the packages it lists. fake_wifi makes apps that insist on
  // Wi-Fi see one.
  function toggleInList(key, pkg) {
    var list = listProp(key).filter(function (p) { return p !== pkg })
    if (!inList(key, pkg)) list.push(pkg)
    var value = list.join(",")
    if (value.length > 91) {
      say("Android caps " + key + " at 91 characters — turn it off for another app, or use All apps")
      return
    }
    setProp(key, value)
  }

  function checkKeyboard(action) {
    runRoot(["keyboard", action], action === "get" ? "Reading Android's keyboard settings…"
      : action === "on" ? "Showing the on-screen keyboard…" : "Hiding the on-screen keyboard…")
  }

  readonly property string kbdDetail: {
    if (kbd === null) return "not checked"
    if (!kbd.reachable) return "Android not ready"
    if (kbd.ime === "") return "no keyboard app active in Android"
    var name = kbd.ime.split("/")[0]
    return kbd.show ? "shown next to the physical keyboard · " + name
      : "hidden — game text fields may ignore typing"
  }

  property var pendingProps: []
  property bool propsStale: false

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    refreshAll()
    if (panelFlick) panelFlick.contentY = 0
    Qt.callLater(function () { keyCatcher.forceActiveFocus() })
  }

  Component.onCompleted: refreshAll()

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function start(): void { root.openAndroid() }
    function stop(): void { root.run(["stop"], "Stopping Android…") }
    function status(): string { return root.stateText }
    function macroRecord(): void { root.macroRecord() }
    function macroPlay(name: string): void { root.macroPlay(name) }
    function macroStop(): void { root.macroRun(["stop"]) }
  }

  Timer {
    // Fast while the popup is open, lazy otherwise: the bar icon only needs the running state.
    interval: root.opened || root.macroActive ? 3000 : 15000
    running: true
    repeat: true
    onTriggered: {
      root.refresh()
      if (root.booted && (root.opened || root.macroActive)) root.macroRefresh()
    }
  }

  Timer {
    id: statusClear
    interval: 8000
    onTriggered: root.actionStatus = ""
  }

  Process {
    id: statusProc
    command: [root.backend, "status"]
    stdout: StdioCollector {
      onStreamFinished: {
        try {
          var s = JSON.parse(text)
          var prev = root.lastCpuSample
          if (prev && s.cpuUsec >= prev.cpuUsec && s.now > prev.now)
            root.cpuPercent = (s.cpuUsec - prev.cpuUsec) / ((s.now - prev.now) * 1000) * 100
          else if (s.session !== "RUNNING")
            root.cpuPercent = 0
          root.lastCpuSample = { cpuUsec: s.cpuUsec, now: s.now }
          var wasBooted = root.booted
          root.st = s
          if (!wasBooted && root.booted) {
            if (!appsProc.running) appsProc.running = true
            if (!propsProc.running) propsProc.running = true
          }
          if (s.session !== "RUNNING") { root.net = null; root.kbd = null }
        } catch (e) {}
      }
    }
  }

  Process {
    id: macroStatusProc
    command: [root.macroBackend, "status"]
    stdout: StdioCollector {
      onStreamFinished: {
        try {
          var m = JSON.parse(text)
          // A macro ending on its own says so; one the panel just started has nothing to add.
          if (root.macroActive && m.mode === "idle" && m.message) root.say(m.message)
          root.macro = m
        } catch (e) {}
      }
    }
  }

  Process {
    id: macroProc
    property string mode: ""
    command: []
    stdout: StdioCollector { id: macroOut }
    onExited: function (code) {
      var answer = {}
      try { answer = JSON.parse(macroOut.text) } catch (e) {}
      if (answer.ok === false) root.say(answer.error || "The macro command failed")
      else if (mode === "stop" && answer.message) root.say(answer.message)
      else if (mode === "setup") root.needsRestart = true
      root.macroRefresh()
    }
  }

  Process {
    id: appsProc
    command: [root.backend, "apps"]
    stdout: StdioCollector {
      onStreamFinished: {
        try { var a = JSON.parse(text); if (a.length > 0) root.apps = a } catch (e) {}
      }
    }
  }

  Process {
    id: propsProc
    command: [root.backend, "props"]
    stdout: StdioCollector {
      onStreamFinished: {
        if (root.propsStale) { root.propsStale = false; return }
        try { root.props = JSON.parse(text) } catch (e) {}
      }
    }
  }

  Process {
    id: actionProc
    command: []
    stderr: StdioCollector { id: actionErr }
    onExited: function (code) {
      if (root.pendingProps.length > 0) {
        var next = root.pendingProps[0]
        root.pendingProps = root.pendingProps.slice(1)
        actionProc.command = [root.backend, "setprop", next[0], next[1]]
        actionProc.running = true
        return
      }
      root.busy = rootProc.running
      if (code !== 0) root.say(actionErr.text.trim() || "Waydroid refused the command")
      root.refresh()
    }
  }

  Process {
    id: rootProc
    property string mode: ""
    command: []
    stdout: StdioCollector { id: rootOut }
    stderr: StdioCollector { id: rootErr }
    onExited: function (code) {
      root.busy = actionProc.running
      if (mode === "netcheck") {
        try {
          root.net = JSON.parse(rootOut.text)
          if (!root.net.reachable) root.say("Android is not answering yet")
          else if (root.net.network && root.net.dns) root.say("Android is online")
          else if (root.net.network) root.say("Android has a network but no DNS")
          else root.say("Android lost its network — restart the session to fix it")
        } catch (e) {
          // pkexec exits 126 when the password window is dismissed.
          root.say(code === 126 ? "Network check cancelled" : (rootErr.text.trim() || "Network check failed"))
        }
      } else if (mode === "container-start") {
        if (code === 0) root.run(["show"], "Starting Android…")
        else root.say(code === 126 ? "Container start cancelled" : (rootErr.text.trim() || "The container did not start"))
      } else if (mode === "container-stop") {
        if (code === 0) root.say("Waydroid container stopped")
        else root.say(code === 126 ? "Cancelled" : (rootErr.text.trim() || "The container did not stop"))
      } else if (mode === "input") {
        var name = root.macroToPlay
        root.macroToPlay = ""
        if (code === 0) root.macroRun(["play", name, String(root.macroLoops), String(root.macroSpeed)])
        else root.say(code === 126 ? "Playback cancelled" : (rootErr.text.trim() || "Android's input could not be opened"))
      } else if (mode === "keyboard") {
        try {
          root.kbd = JSON.parse(rootOut.text)
          if (!root.kbd.reachable) root.say("Android is not answering yet")
        } catch (e) {
          root.say(code === 126 ? "Cancelled" : (rootErr.text.trim() || "Could not read the keyboard settings"))
        }
      } else if (mode === "houdini") {
        if (code === 0) {
          root.say("libhoudini reinstalled — restart the session to load it")
          root.needsRestart = true
        } else {
          root.say(code === 126 ? "Reinstall cancelled" : (rootErr.text.trim().split("\n").pop() || "Reinstall failed"))
        }
      }
      root.refresh()
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.androidGlyph
    foreground: !root.healthy || root.macro.mode === "recording" ? root.urgent
      : root.running ? root.barForeground
      : Qt.darker(root.barForeground, 1.55)
    onPressed: function (buttonCode) {
      if (buttonCode === Qt.RightButton) root.openAndroid()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(900))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.macroRenaming !== ""
      onCloseRequested: root.close()
      onTabRequested: function (direction) { root.switchPanel(direction) }
      onTextKey: function (t) {
        var key = String(t).toLowerCase()
        if (key === "r") root.refreshAll()
        else if (key === "o") root.openAndroid()
        else if (key === "s" && root.running) root.run(["stop"], "Stopping Android…")
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          PanelHero {
            width: parent.width
            title: "Android"
            meta: root.stateText
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconOpacity: root.running ? 1.0 : 0.5
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: root.androidGlyph
                color: root.running ? root.foreground : root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Flow {
            width: parent.width
            spacing: Style.space(6)

            Button {
              text: "Open"
              iconText: "󰏌"
              bordered: true
              foreground: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              tooltipText: root.st.container === "STOPPED" || root.binderNeedsRoot ? "Start the Waydroid container, then Android" : ""
              onClicked: root.openAndroid()
            }
            Button {
              text: "Stop"
              iconText: "󰓛"
              bordered: true
              visible: root.running
              foreground: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              tooltipText: "Shut Android down and free its memory"
              onClicked: root.run(["stop"], "Stopping Android…")
            }
            Button {
              text: "Restart"
              iconText: "󰜉"
              bordered: true
              visible: root.running
              foreground: root.needsRestart ? root.urgent : root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              onClicked: {
                root.needsRestart = false
                root.net = null
                root.run(["restart"], "Restarting Android…")
              }
            }
            Button {
              text: "Container off"
              iconText: "󰐥"
              bordered: true
              visible: !root.running && root.containerUp
              foreground: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              tooltipText: "Stop the Waydroid container; Open starts it again"
              onClicked: root.runRoot(["container", "stop"], "Stopping the Waydroid container…")
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: root.actionStatus !== "" || root.needsRestart
            width: parent.width
            text: root.actionStatus !== "" ? root.actionStatus : "Restart Android to apply the change"
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          // ── Usage ─────────────────────────────────────────────
          Column {
            visible: root.running
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "USAGE"; foreground: root.foreground; fontFamily: root.fontFamily }

            InfoRow { label: "Memory"; value: root.formatBytes(root.st.anonBytes || 0) }
            InfoRow { label: "CPU"; value: Math.round(root.cpuPercent) + "% of a core" }
            Repeater {
              model: root.runningApps
              InfoRow {
                required property var modelData
                label: "  " + modelData.name
                value: root.formatBytes(modelData.rssKb * 1024)
                dimmed: true
              }
            }
          }

          PanelSeparator { visible: root.running; foreground: root.foreground }

          // ── Health ────────────────────────────────────────────
          Column {
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "HEALTH"; foreground: root.foreground; fontFamily: root.fontFamily }

            CheckRow {
              label: "Binder"
              ok: root.st.binder === true && root.st.binderNode !== "closed" && String(root.st.binderNode || "").indexOf("mismatch:") !== 0
              detail: root.binderDetail
            }
            CheckRow {
              label: "Firewall rules"
              ok: root.st.ufwRules === true || root.st.ufwActive === false
              detail: root.st.ufwActive === false ? "ufw off" : root.st.ufwRules === true ? "waydroid0 allowed" : "waydroid0 rules missing"
            }
            CheckRow {
              label: "ARM apps (libhoudini)"
              ok: root.st.houdini === true
              detail: root.st.houdini === true ? "installed" : "missing"
              actionText: "Reinstall"
              actionEnabled: root.booted
              onAction: root.runRoot(["houdini", root.scriptDir, String(root.props.androidVersion || "")], "Reinstalling libhoudini…")
            }
            CheckRow {
              label: "Network in Android"
              ok: root.net === null ? true : (root.net.reachable && root.net.network && root.net.dns)
              unknown: root.net === null
              detail: root.net === null ? "not checked"
                : !root.net.reachable ? "Android not ready"
                : root.net.network && root.net.dns ? "online"
                : root.net.network ? "no DNS" : "no network"
              actionText: "Check"
              actionEnabled: root.booted
              onAction: root.runRoot(["netcheck"], "Checking Android's network…")
            }
            CheckRow {
              label: "On-screen keyboard"
              ok: root.kbd === null ? true : (root.kbd.reachable && root.kbd.show && root.kbd.ime !== "")
              unknown: root.kbd === null
              detail: root.kbdDetail
              actionText: root.kbd === null || !root.kbd.reachable ? "Check" : root.kbd.show ? "Hide" : "Show"
              actionEnabled: root.booted
              onAction: root.checkKeyboard(root.kbd === null || !root.kbd.reachable ? "get" : root.kbd.show ? "off" : "on")
            }
          }

          PanelSeparator { foreground: root.foreground }

          // ── Display ───────────────────────────────────────────
          Column {
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "DISPLAY"; foreground: root.foreground; fontFamily: root.fontFamily }

            Flow {
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: [
                  { label: "Auto", w: "", h: "" },
                  { label: "1920×1080", w: "1920", h: "1080" },
                  { label: "1280×720", w: "1280", h: "720" }
                ]
                Button {
                  required property var modelData
                  text: modelData.label
                  bordered: true
                  selected: root.prop("width") === modelData.w && root.prop("height") === modelData.h
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  enabled: root.booted && !root.busy
                  onClicked: root.setResolution(modelData.w, modelData.h)
                }
              }
            }

            NumberRow { label: "Width"; key: "width"; hint: "Overrides the resolution width" }
            NumberRow { label: "Height"; key: "height"; hint: "Overrides the resolution height" }
            NumberRow { label: "Width padding"; key: "width_padding"; hint: "Pixels kept free on the sides" }
            NumberRow { label: "Height padding"; key: "height_padding"; hint: "Pixels kept free at top and bottom" }

            BoolRow {
              label: "Multi-window"; key: "multi_windows"
              hint: "Each Android app gets its own window, so it tiles like any other"
            }

            Text {
              textFormat: Text.PlainText
              visible: !root.booted
              width: parent.width
              text: "Start Android to change these settings"
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }
          }

          PanelSeparator { foreground: root.foreground }

          // ── Behaviour ─────────────────────────────────────────
          Column {
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "BEHAVIOUR"; foreground: root.foreground; fontFamily: root.fontFamily }

            BoolRow {
              label: "Suspend when idle"; key: "suspend"
              hint: "Let Android sleep after the display timeout when no app is active (default on with kernel 4.9+)"
            }
            BoolRow {
              label: "Hotplugged devices"; key: "uevent"
              hint: "Give Android direct access to devices plugged in later (default off)"
            }
            BoolRow {
              label: "Reverse scrolling"; key: "reverse_scrolling"
              hint: "Invert the scroll direction (default off)"
            }
            ListAllRow {
              label: "Touch for all apps"; key: "fake_touch"
              hint: "Every app gets mouse clicks as finger taps (fake_touch = *)"
            }
            ListAllRow {
              label: "Wi-Fi for all apps"; key: "fake_wifi"
              hint: "Every app sees a Wi-Fi connection (fake_wifi = *)"
            }
          }

          PanelSeparator { foreground: root.foreground }

          // ── Debug ─────────────────────────────────────────────
          Column {
            width: parent.width
            spacing: Style.space(6)

            LinkRow {
              label: (root.showDebug ? "󰅀 " : "󰅂 ") + "Debug settings"
              onActivated: root.showDebug = !root.showDebug
            }

            Column {
              visible: root.showDebug
              width: parent.width
              spacing: Style.space(6)

              BoolRow { label: "No presentation"; key: "no_presentation"; hint: "Disable the wp_presentation protocol" }
              BoolRow { label: "Invert colours"; key: "invert_colors"; hint: "Swap the colour space from RGBA to BGRA" }
              BoolRow { label: "Cursor on subsurface"; key: "cursor_on_subsurface"; hint: "Draw the cursor on a subsurface instead of the cursor surface" }
              BoolRow { label: "Cursor forces SHM"; key: "cursor_force_shm"; hint: "Always submit wl_shm buffers for the cursor surface" }
              BoolRow { label: "No background subsurface"; key: "no_background_subsurface"; hint: "Stop submitting a black background subsurface" }
              BoolRow { label: "Use subsurfaces"; key: "use_subsurface"; hint: "Submit overlaid subsurfaces instead of letting Android compose the stack" }
            }
          }

          PanelSeparator { visible: root.booted; foreground: root.foreground }

          // ── Macros ────────────────────────────────────────────
          Column {
            visible: root.booted
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "MACROS"; foreground: root.foreground; fontFamily: root.fontFamily }

            Text {
              textFormat: Text.PlainText
              visible: root.macroHint !== ""
              width: parent.width
              text: root.macroHint
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Flow {
              width: parent.width
              spacing: Style.space(6)

              Button {
                text: "Set up"
                iconText: "󰒓"
                bordered: true
                visible: root.macro.adb !== "ok" && root.macro.adb !== "missing" || root.macro.capture === "off"
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.macroRun(["setup"], "Setting up macros…")
              }
              Button {
                text: root.macro.mode === "recording" ? "Stop recording" : "Record"
                iconText: root.macro.mode === "recording" ? "󰓛" : "󰑊"
                bordered: true
                visible: root.macro.capture === "on" && root.macro.adb === "ok"
                foreground: root.macro.mode === "recording" ? root.urgent : root.foreground
                fontFamily: root.fontFamily
                enabled: root.macro.mode !== "playing"
                tooltipText: "Clicks and drags in Android, from now until you stop"
                onClicked: root.macroRecord()
              }
              Button {
                text: "Keyboard"
                iconText: "󰌌"
                bordered: true
                selected: root.macroKeys
                visible: root.macro.capture === "on" && root.macro.adb === "ok" && root.macro.mode === "idle"
                foreground: root.macroKeys ? root.foreground : root.dim
                fontFamily: root.fontFamily
                tooltipText: "Also record typing. The macro file keeps every key, passwords included"
                onClicked: root.macroKeys = !root.macroKeys
              }
              Button {
                text: "Stop"
                iconText: "󰓛"
                bordered: true
                visible: root.macro.mode === "playing"
                foreground: root.urgent
                fontFamily: root.fontFamily
                onClicked: root.macroRun(["stop"])
              }
            }

            Text {
              textFormat: Text.PlainText
              visible: root.macroActive
              width: parent.width
              text: root.macro.mode === "recording" ? "Recording: use Android, then come back here to stop"
                : "Playing " + root.macro.name + " · round " + root.macro.loop + (root.macro.loops ? " of " + root.macro.loops : "")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Flow {
              visible: (root.macro.macros || []).length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: [{ label: "Once", value: 1 }, { label: "5×", value: 5 }, { label: "20×", value: 20 }, { label: "Forever", value: 0 }]
                Button {
                  required property var modelData
                  text: modelData.label
                  bordered: true
                  selected: root.macroLoops === modelData.value
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  verticalPadding: Style.space(2)
                  onClicked: root.macroLoops = modelData.value
                }
              }
              Repeater {
                model: [{ label: "½ speed", value: 0.5 }, { label: "1×", value: 1 }, { label: "2×", value: 2 }]
                Button {
                  required property var modelData
                  text: modelData.label
                  bordered: true
                  selected: root.macroSpeed === modelData.value
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  verticalPadding: Style.space(2)
                  onClicked: root.macroSpeed = modelData.value
                }
              }
            }

            Repeater {
              model: root.macro.macros || []
              MacroRow {
                required property var modelData
                macro: modelData
              }
            }
          }

          PanelSeparator { visible: root.apps.length > 0; foreground: root.foreground }

          // ── Apps ──────────────────────────────────────────────
          Column {
            visible: root.apps.length > 0
            width: parent.width
            spacing: Style.space(2)

            PanelSectionHeader { text: "APPS"; foreground: root.foreground; fontFamily: root.fontFamily }

            Repeater {
              model: root.apps
              AppRow {
                required property var modelData
                label: modelData.name
                touch: root.inList("fake_touch", modelData.pkg)
                wifi: root.inList("fake_wifi", modelData.pkg)
                onToggleTouch: root.toggleInList("fake_touch", modelData.pkg)
                onToggleWifi: root.toggleInList("fake_wifi", modelData.pkg)
                onActivated: {
                  root.run(["launch", modelData.pkg], "Opening " + modelData.name + "…")
                  root.close()
                }
              }
            }
          }

          PanelSeparator { visible: root.readmePath !== ""; foreground: root.foreground }

          LinkRow {
            visible: root.readmePath !== ""
            label: "Open your notes"
            onActivated: {
              Quickshell.execDetached(["xdg-open", root.readmePath])
              root.close()
            }
          }
        }
      }
    }
  }

  component InfoRow: Item {
    id: infoRow
    property string label: ""
    property string value: ""
    property bool dimmed: false
    width: parent ? parent.width : 0
    implicitHeight: labelText.implicitHeight

    Text {
      textFormat: Text.PlainText
      id: labelText
      anchors.left: parent.left
      anchors.right: valueText.left
      anchors.rightMargin: Style.space(8)
      text: infoRow.label
      elide: Text.ElideRight
      color: infoRow.dimmed ? root.dim : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      textFormat: Text.PlainText
      id: valueText
      anchors.right: parent.right
      text: infoRow.value
      color: infoRow.dimmed ? root.dim : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
  }

  component MacroRow: Item {
    id: macroRow
    property var macro: ({})
    readonly property bool renaming: root.macroRenaming === macro.name
    readonly property bool deleting: root.macroDeleting === macro.name
    width: parent ? parent.width : 0
    implicitHeight: Math.max(macroText.implicitHeight + macroDetail.implicitHeight, macroButtons.implicitHeight) + Style.space(4)

    Column {
      id: macroLabels
      visible: !macroRow.renaming
      anchors.left: parent.left
      anchors.right: macroButtons.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter

      Text {
        textFormat: Text.PlainText
        id: macroText
        width: parent.width
        text: macroRow.macro.name
        elide: Text.ElideRight
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }
      Text {
        textFormat: Text.PlainText
        id: macroDetail
        width: parent.width
        text: root.macroDuration(macroRow.macro.durationMs) + " · " + macroRow.macro.events + " events"
          + (macroRow.macro.keys ? " · keyboard" : "") + (macroRow.macro.app ? " · " + macroRow.macro.app : "")
        elide: Text.ElideRight
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
    }

    Loader {
      active: macroRow.renaming
      anchors.left: parent.left
      anchors.right: macroButtons.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      sourceComponent: TextField {
        text: macroRow.macro.name
        foreground: root.foreground
        verticalPadding: Style.space(2)
        font.pixelSize: Style.font.bodySmall
        Component.onCompleted: { forceActiveFocus(); selectAll() }
        onAccepted: {
          var name = text.trim()
          if (name !== "" && name !== macroRow.macro.name) root.macroRun(["rename", macroRow.macro.name, name])
          root.macroRenaming = ""
          keyCatcher.forceActiveFocus()
        }
        Keys.onEscapePressed: {
          root.macroRenaming = ""
          keyCatcher.forceActiveFocus()
        }
      }
    }

    Row {
      id: macroButtons
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(4)

      Button {
        iconText: "󰐊"
        bordered: true
        foreground: root.foreground
        fontFamily: root.fontFamily
        verticalPadding: Style.space(2)
        enabled: root.macro.mode === "idle" && root.macro.adb === "ok" && !root.busy
        tooltipText: "Play"
        onClicked: root.macroPlay(macroRow.macro.name)
      }
      Button {
        iconText: "󰏫"
        foreground: root.dim
        fontFamily: root.fontFamily
        verticalPadding: Style.space(2)
        tooltipText: "Rename: type, then Enter"
        onClicked: root.macroRenaming = macroRow.renaming ? "" : macroRow.macro.name
      }
      Button {
        text: macroRow.deleting ? "Delete?" : ""
        iconText: "󰆴"
        foreground: macroRow.deleting ? root.urgent : root.dim
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        verticalPadding: Style.space(2)
        tooltipText: macroRow.deleting ? "" : "Delete"
        onClicked: {
          if (macroRow.deleting) {
            root.macroDeleting = ""
            root.macroRun(["delete", macroRow.macro.name])
          } else {
            root.macroDeleting = macroRow.macro.name
          }
        }
      }
    }
  }

  component AppRow: Item {
    id: appRow
    property string label: ""
    property bool touch: false
    property bool wifi: false
    signal activated()
    signal toggleTouch()
    signal toggleWifi()
    width: parent ? parent.width : 0
    implicitHeight: Math.max(appText.implicitHeight + Style.space(6), touchButton.implicitHeight)

    Text {
      textFormat: Text.PlainText
      id: appText
      anchors.left: parent.left
      anchors.right: wifiButton.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: appRow.label
      elide: Text.ElideRight
      color: root.foreground
      opacity: appMouse.containsMouse ? 1.0 : 0.75
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
    }
    MouseArea {
      id: appMouse
      anchors.fill: appText
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: appRow.activated()
    }
    Button {
      id: wifiButton
      anchors.right: touchButton.left
      anchors.rightMargin: Style.space(4)
      anchors.verticalCenter: parent.verticalCenter
      text: "Wi-Fi"
      iconText: "󰖩"
      bordered: appRow.wifi
      selected: appRow.wifi
      foreground: appRow.wifi ? root.foreground : root.dim
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      verticalPadding: Style.space(2)
      enabled: root.booted && !root.busy
      tooltipText: appRow.wifi ? "This app always sees a Wi-Fi connection" : "Make this app see a Wi-Fi connection (for apps that refuse to run without one)"
      onClicked: appRow.toggleWifi()
    }
    Button {
      id: touchButton
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: "Touch"
      iconText: "󰆽"
      bordered: appRow.touch
      selected: appRow.touch
      foreground: appRow.touch ? root.foreground : root.dim
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      verticalPadding: Style.space(2)
      enabled: root.booted && !root.busy
      tooltipText: appRow.touch ? "Clicks reach this app as finger taps" : "Send clicks to this app as finger taps (for games that ignore the mouse)"
      onClicked: appRow.toggleTouch()
    }
  }

  component LinkRow: Item {
    id: linkRow
    property string label: ""
    signal activated()
    width: parent ? parent.width : 0
    implicitHeight: linkText.implicitHeight + Style.space(6)

    Text {
      textFormat: Text.PlainText
      id: linkText
      anchors.verticalCenter: parent.verticalCenter
      width: parent.width
      text: linkRow.label
      elide: Text.ElideRight
      color: root.foreground
      opacity: linkMouse.containsMouse ? 1.0 : 0.75
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
    }
    MouseArea {
      id: linkMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: linkRow.activated()
    }
  }

  // A boolean property: unset (Waydroid's default) → on → off → unset.
  component BoolRow: Item {
    id: boolRow
    property string label: ""
    property string key: ""
    property string hint: ""
    readonly property string value: root.prop(key)
    width: parent ? parent.width : 0
    implicitHeight: Math.max(boolText.implicitHeight, boolButton.implicitHeight)

    Text {
      textFormat: Text.PlainText
      id: boolText
      anchors.left: parent.left
      anchors.right: boolButton.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: boolRow.label
      elide: Text.ElideRight
      color: boolRow.value === "" ? root.dim : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Button {
      id: boolButton
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: boolRow.value === "" ? "default" : boolRow.value === "true" ? "on" : boolRow.value === "false" ? "off" : boolRow.value
      bordered: true
      selected: boolRow.value === "true"
      foreground: boolRow.value === "" ? root.dim : root.foreground
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      verticalPadding: Style.space(2)
      enabled: root.booted && !root.busy
      tooltipText: boolRow.hint + " — click: default → on → off"
      onClicked: root.cycleBool(boolRow.key)
    }
  }

  // A number property (0-9999); empty means unset. Enter applies it.
  component NumberRow: Item {
    id: numberRow
    property string label: ""
    property string key: ""
    property string hint: ""
    readonly property string value: root.prop(key)
    width: parent ? parent.width : 0
    implicitHeight: Math.max(numberText.implicitHeight, field.implicitHeight + Style.space(6))

    function apply() {
      var v = field.text.trim()
      if (v !== numberRow.value) root.setProp(numberRow.key, v)
      keyCatcher.forceActiveFocus()
    }

    Text {
      textFormat: Text.PlainText
      id: numberText
      anchors.left: parent.left
      anchors.right: fieldBox.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: numberRow.label
      elide: Text.ElideRight
      color: numberRow.value === "" ? root.dim : root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Rectangle {
      id: fieldBox
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(72)
      height: field.implicitHeight + Style.space(6)
      color: "transparent"
      radius: Style.space(4)
      border.width: 1
      border.color: field.activeFocus ? root.foreground : root.dim
      opacity: field.enabled ? 1.0 : 0.5

      TextInput {
        id: field
        anchors.fill: parent
        anchors.leftMargin: Style.space(6)
        anchors.rightMargin: Style.space(6)
        verticalAlignment: TextInput.AlignVCenter
        horizontalAlignment: TextInput.AlignRight
        enabled: root.booted && !root.busy
        text: numberRow.value
        color: root.foreground
        selectionColor: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        maximumLength: 4
        inputMethodHints: Qt.ImhDigitsOnly
        validator: RegularExpressionValidator { regularExpression: /[0-9]{0,4}/ }
        onAccepted: numberRow.apply()
        Keys.onEscapePressed: { text = numberRow.value; keyCatcher.forceActiveFocus() }
        // Refreshes from Waydroid replace the text only while it is not being edited.
        Connections {
          target: numberRow
          function onValueChanged() { if (!field.activeFocus) field.text = numberRow.value }
        }
      }
      Text {
        anchors.right: parent.right
        anchors.rightMargin: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        visible: field.text === "" && !field.activeFocus
        text: "auto"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
      ToolTip.visible: hintMouse.containsMouse && numberRow.hint !== ""
      ToolTip.text: numberRow.hint + " — Enter applies, empty resets"
      MouseArea {
        id: hintMouse
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.NoButton
        cursorShape: Qt.IBeamCursor
      }
    }
  }

  // fake_touch / fake_wifi set to * covers every app; the per-app buttons in APPS add single ones.
  component ListAllRow: Item {
    id: listAllRow
    property string label: ""
    property string key: ""
    property string hint: ""
    readonly property bool all: root.inList(key, "*")
    width: parent ? parent.width : 0
    implicitHeight: Math.max(listAllText.implicitHeight, listAllButton.implicitHeight)

    Text {
      textFormat: Text.PlainText
      id: listAllText
      anchors.left: parent.left
      anchors.right: listAllButton.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: listAllRow.label
      elide: Text.ElideRight
      color: listAllRow.all ? root.foreground : root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Button {
      id: listAllButton
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: listAllRow.all ? "on" : "off"
      bordered: true
      selected: listAllRow.all
      foreground: listAllRow.all ? root.foreground : root.dim
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      verticalPadding: Style.space(2)
      enabled: root.booted && !root.busy
      tooltipText: listAllRow.hint
      onClicked: root.toggleInList(listAllRow.key, "*")
    }
  }

  component CheckRow: Item {
    id: checkRow
    property string label: ""
    property string detail: ""
    property bool ok: true
    property bool unknown: false
    property string actionText: ""
    property bool actionEnabled: true
    signal action()
    width: parent ? parent.width : 0
    implicitHeight: Math.max(checkText.implicitHeight + detailText.implicitHeight, actionButton.visible ? actionButton.implicitHeight : 0)

    Text {
      textFormat: Text.PlainText
      id: mark
      anchors.left: parent.left
      anchors.top: parent.top
      width: Style.space(18)
      text: checkRow.unknown ? "󰄰" : checkRow.ok ? "󰄬" : "󰅖"
      color: checkRow.unknown ? root.dim : checkRow.ok ? root.foreground : root.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
    }
    Text {
      textFormat: Text.PlainText
      id: checkText
      anchors.left: mark.right
      anchors.right: actionButton.visible ? actionButton.left : parent.right
      anchors.top: parent.top
      text: checkRow.label
      elide: Text.ElideRight
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      textFormat: Text.PlainText
      id: detailText
      anchors.left: checkText.left
      anchors.right: checkText.right
      anchors.top: checkText.bottom
      text: checkRow.detail
      elide: Text.ElideRight
      color: checkRow.ok || checkRow.unknown ? root.dim : root.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Button {
      id: actionButton
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      visible: checkRow.actionText !== ""
      text: checkRow.actionText
      bordered: true
      foreground: root.foreground
      fontFamily: root.fontFamily
      fontSize: Style.font.caption
      enabled: checkRow.actionEnabled && !root.busy
      onClicked: checkRow.action()
    }
  }
}
