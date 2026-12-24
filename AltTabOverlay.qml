import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Wayland
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "components"
import "js/Config.js" as Config
import "js/Dimensions.js" as Dimensions
import "js/WindowModel.js" as WindowModel
import "js/Navigation.js" as Navigation
import "js/Icons.js" as Icons

Item {
    id: root

    // Dev Mode flag: check for gitignored .dev flag file, Config.devMode, or OMALT_TAB_DEV env var
    FileView {
        id: devFlagFile
        path: decodeURIComponent(String(Qt.resolvedUrl(".dev")).replace(/^file:\/\//, ""))
        blockLoading: true
        preload: true
        watchChanges: true
        printErrors: false
    }

    readonly property bool hasDevFile: {
        var txt = devFlagFile.text().trim();
        return txt !== "" && txt !== "0" && txt !== "false";
    }
    readonly property bool devMode: hasDevFile || Config.devMode || Quickshell.env("OMALT_TAB_DEV") === "1"

    function logDebug(msg) {
        if (root.devMode) {
            console.log("[omalt-tab:dev] " + msg);
        }
    }

    // Omarchy shell-injected properties
    property string omarchyPath: Quickshell.env("OMARCHY_PATH")
    property var shell: null
    property var manifest: null
    readonly property var appLibrary: root.shell ? root.shell.appLibrary : null
    // Note: Omarchy only injects shell.appLibrary into "menu" plugins (shell.qml),
    // so overlay plugins receive null. localIconLibrary mirrors AppLibrary's XDG
    // icon index so omalt-tab always resolves the active icon pack (papercraft,
    // arcade, or original) identically to Omarchy's menu and dock.
    readonly property var effectiveAppLibrary: root.appLibrary || localIconLibrary

    readonly property string homeDir: Quickshell.env("HOME") || ""
    readonly property string userIconsPath: (Quickshell.env("XDG_DATA_HOME") || (root.homeDir + "/.local/share")) + "/icons/"

    // Reactive counter bumped when icon packs/themes or app entries change
    // so all Image.source bindings re-evaluate and pick up updated icon URLs.
    property int iconRevision: 0
    property var pendingLocalIconIndex: ({})
    property bool localIconRescanQueued: false
    property string lastDrawRevision: ""
    property string lastLinksRevision: ""
    property bool iconsRevisionInitialized: false

    function invalidateIcons() {
        Icons.clearIconCache();
        root.iconRevision++;
    }

    function syncIconRevision() {
        var raw = String(iconsRevisionFile.text() || "").trim();
        var parts = raw ? raw.split(/\s+/) : [];
        var drawRev = parts.length >= 1 ? parts[0] : "";
        var linksRev = parts.length >= 2 ? parts[1] : "";

        // Ignore empty reads caused by truncation during in-place '>' writes
        if (!drawRev && root.iconsRevisionInitialized) return;

        if (!root.iconsRevisionInitialized) {
            root.iconsRevisionInitialized = true;
            root.lastDrawRevision = drawRev;
            root.lastLinksRevision = linksRev;
            root.refreshLocalIcons();
            return;
        }

        var drawChanged = drawRev !== "" && drawRev !== root.lastDrawRevision;
        var linksChanged = linksRev !== "" && linksRev !== root.lastLinksRevision;
        if (!drawChanged && !linksChanged) return;

        if (drawChanged) root.lastDrawRevision = drawRev;
        root.invalidateIcons();

        if (root.appLibrary) {
            // AppLibrary rescans iconIndex asynchronously on icons.revision changes;
            // re-invalidate briefly after so newly linked/unlinked pack icons are picked up.
            iconRefreshTimer.restart();
        } else if (linksRev === "" || linksChanged || Object.keys(localIconLibrary.iconIndex).length === 0) {
            root.lastLinksRevision = linksRev;
            root.refreshLocalIcons();
        }
    }

    function iconIndexScanCommand() {
        // Mirrors AppLibrary.qml's scan order so user icon packs (linked into
        // ~/.local/share/icons/hicolor/scalable/apps) take precedence over
        // packaged system icons, preferring SVGs and larger PNGs.
        return [
            'dirs=("$HOME/.icons" "${XDG_DATA_HOME:-$HOME/.local/share}/icons");',
            'IFS=":" read -ra xdg_dirs <<< "${XDG_DATA_DIRS:-/usr/local/share:/usr/share}";',
            'for d in "${xdg_dirs[@]}"; do [[ -n $d ]] && dirs+=("$d/icons"); done;',
            '{',
            '  for base in "${dirs[@]}"; do',
            '    [[ -d $base ]] && find "$base" \\( \\( -path "*/apps/*" -o -path "*/devices/*" \\) \\( -name "*.svg" -o -name "*.png" \\) -o \\( -path "*/mimetypes/*" -name "application-x-executable.png" \\) \\) 2>/dev/null;',
            '    echo;',
            '  done;',
            '  find /usr/share/pixmaps -maxdepth 1 \\( -name "*.svg" -o -name "*.png" \\) 2>/dev/null;',
            '} | awk \'',
            '!length { dir++; next }',
            '{',
            '  name = $0; sub(/^.*\\//, "", name); sub(/\\.[^.]+$/, "", name);',
            '  if (!length(name)) next;',
            '  is_png = !/\\.svg$/;',
            '  tier = ($0 ~ /\\/(Adwaita|AdwaitaLegacy|hicolor)\\//) ? 0 : ($0 ~ /\\/HighContrast\\//) ? 2 : 1;',
            '  sz = is_png && match($0, /\\/[0-9]+x[0-9]+[@\\/]/) ? substr($0, RSTART + 1) + 0 : 0;',
            '  if (!(name in best)) {',
            '    order[++count] = name;',
            '    best[name] = $0; best_png[name] = is_png; best_dir[name] = dir; best_tier[name] = tier; best_sz[name] = sz;',
            '  } else if (!is_png) {',
            '    if (best_png[name] || (dir == best_dir[name] && tier < best_tier[name])) { best[name] = $0; best_png[name] = 0; best_dir[name] = dir; best_tier[name] = tier; best_sz[name] = 0 }',
            '  } else if (best_png[name] && (dir < best_dir[name] || (dir == best_dir[name] && (tier < best_tier[name] || (tier == best_tier[name] && sz > best_sz[name]))))) {',
            '    best[name] = $0; best_dir[name] = dir; best_tier[name] = tier; best_sz[name] = sz;',
            '  }',
            '}',
            'END {',
            '  for (i = 1; i <= count; i++) if (!best_png[order[i]]) print best[order[i]];',
            '  for (i = 1; i <= count; i++) if (best_png[order[i]]) print best[order[i]];',
            '}\''
        ].join(' ');
    }

    function indexLocalIconLine(path) {
        var value = String(path || "").trim();
        if (value.length === 0) return;
        var slash = value.lastIndexOf("/");
        var file = slash >= 0 ? value.slice(slash + 1) : value;
        var dot = file.lastIndexOf(".");
        var name = dot > 0 ? file.slice(0, dot) : file;
        if (name.length > 0 && root.pendingLocalIconIndex[name] === undefined) {
            root.pendingLocalIconIndex[name] = value;
        }
    }

    function refreshLocalIcons() {
        if (root.appLibrary) return;
        if (localIconScan.running) root.localIconRescanQueued = true;
        else localIconScan.running = true;
    }

    QtObject {
        id: localIconLibrary
        property var iconIndex: ({})

        function iconSource(icon) {
            var name = String(icon || "");
            if (!name) return "";
            var path = iconIndex && Object.prototype.hasOwnProperty.call(iconIndex, name) ? iconIndex[name] : "";
            if (!path) return "";
            var url = (typeof Util !== "undefined" && typeof Util.fileUrl === "function") ? Util.fileUrl(path) : ("file://" + path);
            if (path.indexOf(root.userIconsPath) === 0) {
                var rev = root.lastDrawRevision || String(root.iconRevision);
                return url + "?theme=" + rev;
            }
            return url;
        }
    }

    Process {
        id: localIconScan
        command: ["bash", "-c", root.iconIndexScanCommand()]
        stdout: SplitParser {
            onRead: function(line) {
                root.indexLocalIconLine(line);
            }
        }
        onStarted: root.pendingLocalIconIndex = ({})
        onExited: {
            localIconLibrary.iconIndex = root.pendingLocalIconIndex;
            root.invalidateIcons();
            if (root.localIconRescanQueued) {
                root.localIconRescanQueued = false;
                running = true;
            }
        }
    }

    Timer {
        id: localIconDebounce
        interval: 750
        repeat: false
        onTriggered: root.refreshLocalIcons()
    }

    // Omarchy Theme Integration
    property color background: Commons.Color.menu.background
    property color scrim: Commons.Color.menu.scrim
    readonly property var borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(2)))
    readonly property int cornerRadius: Style.cornerRadius

    // Watch Omarchy's active icon revision file (updated by omarchy-theme-set-icons
    // whenever switching between original, arcade, papercraft, or themes).
    FileView {
        id: iconsRevisionFile
        path: root.homeDir + "/.local/state/omarchy/current/icons.revision"
        watchChanges: true
        blockLoading: true
        preload: true
        printErrors: false
        onFileChanged: {
            reload();
            root.syncIconRevision();
        }
        onLoadFailed: {
            root.iconsRevisionInitialized = true;
            root.refreshLocalIcons();
        }
        onLoaded: root.syncIconRevision()
    }

    Timer {
        id: iconRefreshTimer
        interval: 600
        repeat: false
        onTriggered: root.invalidateIcons()
    }

    // Sync icon cache with system desktop entries and app library
    Connections {
        target: DesktopEntries.applications
        function onValuesChanged() {
            root.invalidateIcons();
            if (!root.appLibrary) localIconDebounce.restart();
        }
    }
    Connections {
        target: root.appLibrary
        ignoreUnknownSignals: true
        function onAppsChanged() {
            root.invalidateIcons();
        }
        function onIconIndexChanged() {
            root.invalidateIcons();
        }
    }

    // Switcher state
    property bool opened: false
    property string activeMonitorName: ""
    property var workspacesData: []
    property var mruList: []
    property int selectedIndex: 0
    property string selectedAddress: ""
    property int selectedWorkspaceId: -1
    property var selectedClientData: null
    property real monitorAspect: 16 / 10

    /**
     * Resolves the Quickshell screen corresponding to the active monitor name,
     * allowing the switcher overlay to attach to the monitor the user is currently working on.
     */
    function resolveActiveScreen(monitorName) {
        if (!monitorName || !Quickshell.screens || Quickshell.screens.length === 0) return null;
        for (var i = 0; i < Quickshell.screens.length; i++) {
            var s = Quickshell.screens[i];
            if (s && s.name === monitorName) {
                return s;
            }
        }
        return null;
    }

    // Pending navigation offset while snapshot is loading
    property int pendingOffset: 1
    property bool pendingCommit: false
    property bool isOpening: false

    readonly property string socketPath: (Quickshell.env("XDG_RUNTIME_DIR") || "/run/user/1000") + "/omalt-tab.sock"
    readonly property var wsLetters: ["a", "s", "d", "f", "g", "h", "j", "k", "l", ";"]

    // In-memory check for Hyprland bindings hook to avoid unnecessary process spawns
    FileView {
        id: hyprBindingsFile
        path: (Quickshell.env("HOME") || "") + "/.config/hypr/bindings.lua"
        blockLoading: true
        preload: true
        printErrors: false
    }

    readonly property bool hasBindingsHook: {
        var txt = hyprBindingsFile.text();
        return txt.indexOf("io.github.codesmith28.omalt-tab") !== -1 ||
               txt.indexOf("omalt-tab") !== -1 ||
               (txt.indexOf("find") !== -1 && txt.indexOf("bindings.lua") !== -1);
    }

    Component.onCompleted: {
        snapshotFetcher.running = true;
        if (!root.appLibrary) {
            root.refreshLocalIcons();
        }
        if (!root.hasBindingsHook) {
            setupNotifier.running = true;
        }
    }

    // -------------------------------------------------------------------------
    // Shell Lifecycle Contract (omarchy-shell summon / hide / toggle / call)
    // -------------------------------------------------------------------------

    function open(payloadJson) {
        var offset = 1;
        if (payloadJson) {
            try {
                var parsed = JSON.parse(payloadJson);
                if (parsed && typeof parsed.offset === "number") offset = parsed.offset;
            } catch(e) {}
        }
        root.openWithOffset(offset);
    }

    property bool isDismissing: false

    function close() {
        if (!root.opened && !root.isOpening) return;
        if (root.isDismissing) return;
        root.cancel();
    }

    function dismiss() {
        if (root.isDismissing) return;
        root.isDismissing = true;
        root.opened = false;
        if (root.shell && typeof root.shell.hide === "function") {
            root.shell.hide((root.manifest && root.manifest.id) || "io.github.codesmith28.omalt-tab");
        }
        root.isDismissing = false;
    }

    function toggle(payloadJson) {
        if (root.opened) {
            root.commit();
        } else {
            root.open(payloadJson);
        }
    }

    // -------------------------------------------------------------------------
    // Action Handlers
    // -------------------------------------------------------------------------

    function next() {
        if (!root.opened) root.openWithOffset(1);
        else root.cycle(1);
    }

    function prev() {
        if (!root.opened) root.openWithOffset(-1);
        else root.cycle(-1);
    }

    function left()  { root.navigateDirection("left"); }
    function right() { root.navigateDirection("right"); }
    function up()    { root.navigateDirection("up"); }
    function down()  { root.navigateDirection("down"); }
    function screenshot() { root.takeScreenshot(); }

    function takeScreenshot() {
        root.logDebug("Taking screenshot");
        var binPath = (root.omarchyPath && root.omarchyPath.length > 0) ? (root.omarchyPath + "/bin/omarchy-capture-screenshot") : "omarchy-capture-screenshot";
        var cmd = binPath + " 2>/dev/null || omarchy-capture-screenshot 2>/dev/null || grimblast copysave area 2>/dev/null || hyprshot -m region 2>/dev/null || grim";
        Quickshell.execDetached(["sh", "-c", cmd]);
    }

    function handleCommand(cmd) {
        root.logDebug("Socket command received: " + cmd);
        var parts = cmd.trim().split(" ");
        var action = parts[0].toLowerCase();
        var arg = parts.length > 1 ? parts[1].toLowerCase() : "";

        if (action === "next") {
            root.next();
        } else if (action === "prev") {
            root.prev();
        } else if (action === "left" || action === "right" || action === "up" || action === "down") {
            root.navigateDirection(action);
        } else if (action === "commit") {
            root.commit();
        } else if (action === "cancel") {
            root.cancel();
        } else if (action === "toggle") {
            root.toggle("");
        } else if (action === "screenshot") {
            root.takeScreenshot();
        } else if (action === "workspace") {
            if (arg) root.jumpWorkspace(arg);
        } else if (action === "window") {
            if (arg) root.jumpWindow(parseInt(arg));
        }
    }

    // Fast UNIX Domain Socket Server for instant sub-millisecond IPC
    SocketServer {
        id: sockServer
        path: root.socketPath
        active: true
        handler: Component {
            Socket {
                parser: SplitParser {
                    splitMarker: "\n"
                    onRead: rawData => {
                        let line = rawData.trim();
                        if (line.length > 0) {
                            root.handleCommand(line);
                        }
                    }
                }
            }
        }
    }

    // Hyprland State Snapshot Process
    Process {
        id: snapshotFetcher
        command: ["sh", "-c", "echo -n '{\"clients\":'; hyprctl clients -j; echo -n ',\"workspaces\":'; hyprctl workspaces -j; echo -n ',\"monitors\":'; hyprctl monitors -j; echo -n '}'"]
        stdout: StdioCollector {
            waitForEnd: true
            onStreamFinished: {
                try {
                    var data = JSON.parse(text);
                    root.populateSnapshot(data);
                } catch(e) {
                    console.log("[omalt-tab] snapshot JSON parse error:", e);
                }
            }
        }
    }

    readonly property string pluginDir: decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "")).replace(/\/$/, "")

    // Setup Guidance Notifier: When installed/enabled without keybindings configured,
    // notify the user with instructions on how to complete setup via make prod or README.
    Process {
        id: setupNotifier
        command: [
            "sh", "-c",
            "state_dir=\"${XDG_STATE_HOME:-$HOME/.local/state}/omalt-tab\"; " +
            "flag=\"$state_dir/setup-notified\"; " +
            "if [ ! -f \"$flag\" ]; then " +
            "  mkdir -p \"$state_dir\" 2>/dev/null || true; " +
            "  touch \"$flag\" 2>/dev/null || true; " +
            "  plugin_dir=\"$1\"; " +
            "  if command -v notify-send >/dev/null 2>&1; then " +
            "    notify-send -u normal -a 'omalt-tab' -i preferences-desktop-keyboard " +
            "      'omalt-tab: Setup Required' " +
            "      \"To enable Alt+Tab keybindings, run:\\ncd \\\"$plugin_dir\\\" && make prod\\n\\n(Run make uninstall to remove. See README.md)\"; " +
            "  fi; " +
            "fi",
            "_",
            root.pluginDir
        ]
    }

    function refreshSnapshot() {
        if (!root.opened && !snapshotFetcher.running) {
            snapshotFetcher.running = true;
        }
    }

    // Keep snapshot cache fresh in background whenever active window or toplevel list changes
    Connections {
        target: ToplevelManager
        function onActiveToplevelChanged() { root.refreshSnapshot(); }
    }

    Connections {
        target: ToplevelManager.toplevels
        function onValuesChanged() { root.refreshSnapshot(); }
    }

    // Hyprland Atomic Focus Dispatcher
    QtObject {
        id: focusDispatcher

        function dispatch(expr) {
            root.logDebug("FocusDispatcher dispatch: " + expr);
            Quickshell.execDetached(["hyprctl", "dispatch", expr]);
        }

        // Lua expression to raise window to top of z-order (handles floating, fullscreen, and maximized tiled windows)
        function bringToTopExpr(address) {
            return "pcall(function() " +
                "local w = (hl.get_window and hl.get_window(\"address:" + address + "\")); " +
                "if not w then return end; " +
                "if w.floating then " +
                    "pcall(function() hl.dispatch(hl.dsp.window.alter_zorder({ mode = \"top\", window = \"address:" + address + "\" })) end); " +
                    "pcall(function() hl.dispatch(hl.dsp.window.bring_to_top()) end); " +
                "else " +
                    "local wsId = w.workspace and w.workspace.id; " +
                    "if wsId and hl.get_windows then " +
                        "local tiledCount = 0; " +
                        "local hasFloating = false; " +
                        "for _, other in ipairs(hl.get_windows()) do " +
                            "if other.workspace and other.workspace.id == wsId then " +
                                "if other.floating then " +
                                    "if not other.pinned then hasFloating = true end " +
                                "else " +
                                    "tiledCount = tiledCount + 1; " +
                                "end " +
                            "end " +
                        "end; " +
                        "local isMaximized = (w.fullscreen and w.fullscreen > 0) " +
                            "or (w.fullscreen_client and w.fullscreen_client > 0) " +
                            "or (tiledCount <= 1); " +
                        "if isMaximized and hasFloating then " +
                            "if not (w.fullscreen and w.fullscreen > 0) then " +
                                "pcall(function() hl.dispatch(hl.dsp.window.fullscreen({ mode = \"maximized\", action = \"set\", window = \"address:" + address + "\" })) end); " +
                            "end; " +
                            "for _, other in ipairs(hl.get_windows()) do " +
                                "if other.address ~= w.address and other.workspace and other.workspace.id == wsId and other.floating and not other.pinned then " +
                                    "pcall(function() hl.dispatch(hl.dsp.window.alter_zorder({ mode = \"bottom\", window = \"address:\" .. other.address })) end); " +
                                "end " +
                            "end " +
                        "else " +
                            "pcall(function() hl.dispatch(hl.dsp.window.alter_zorder({ mode = \"top\", window = \"address:" + address + "\" })) end); " +
                            "pcall(function() hl.dispatch(hl.dsp.window.bring_to_top()) end); " +
                        "end " +
                    "else " +
                        "pcall(function() hl.dispatch(hl.dsp.window.alter_zorder({ mode = \"top\", window = \"address:" + address + "\" })) end); " +
                        "pcall(function() hl.dispatch(hl.dsp.window.bring_to_top()) end); " +
                    "end " +
                "end " +
            "end)";
        }

        function bringToTop(address) {
            if (!address || !/^0x[0-9a-fA-F]+$/.test(address)) return;
            dispatch("(function() " + bringToTopExpr(address) + "; return hl.dsp.submap(\"reset\") end)()");
        }

        function focusWindow(address) {
            if (!address || !/^0x[0-9a-fA-F]+$/.test(address)) return;
            dispatch("(function() " +
                "hl.dispatch(hl.dsp.focus({ window = \"address:" + address + "\" })); " +
                bringToTopExpr(address) + "; " +
                "return hl.dsp.submap(\"reset\") " +
            "end)()");
        }

        function focus(address) {
            focusWindow(address);
        }

        function switchWorkspace(id) {
            var safeId = parseInt(id, 10);
            var safeArg = isNaN(safeId) ? String(id).replace(/[^a-zA-Z0-9_-]/g, "") : String(safeId);
            dispatch("(function() hl.dispatch(hl.dsp.focus({ workspace = \"" + safeArg + "\" })); return hl.dsp.submap(\"reset\") end)()");
        }

        function resetSubmap() {
            dispatch("hl.dsp.submap(\"reset\")");
        }
    }

    function initialIndexForOffset(len, offset) {
        if (len <= 1) return 0;
        return (offset > 0) ? 1 : (len - 1);
    }

    function selectInitialWorkspaceForOffset(offset) {
        if (!root.workspacesData || root.workspacesData.length === 0) return;

        var activeIdx = -1;
        for (var i = 0; i < root.workspacesData.length; i++) {
            if (root.workspacesData[i].isActive) {
                activeIdx = i;
                break;
            }
        }
        if (activeIdx === -1) activeIdx = 0;

        if (root.workspacesData.length === 1) {
            root.selectWorkspace(root.workspacesData[0].id);
            return;
        }

        var nextIdx = Navigation.cycleIndex(activeIdx, offset, root.workspacesData.length);
        root.selectWorkspace(root.workspacesData[nextIdx].id);
    }

    function openWithOffset(offset) {
        root.logDebug("Opening switcher with offset: " + offset);
        iconsRevisionFile.reload();
        root.syncIconRevision();
        root.pendingCommit = false;
        root.pendingOffset = offset;
        root.selectedWorkspaceId = -1;

        var hasMru = root.mruList && root.mruList.length > 0;
        if (hasMru) {
            root.isOpening = false;
            root.selectedIndex = initialIndexForOffset(root.mruList.length, offset);
            root.updateSelectionFromIndex();
            root.opened = true;
        } else if (root.workspacesData && root.workspacesData.length > 0) {
            // No windows open, but workspaces are cached: open immediately and cycle workspace
            root.isOpening = false;
            root.selectedIndex = -1;
            root.selectedAddress = "";
            root.selectInitialWorkspaceForOffset(offset);
            root.opened = true;
        } else {
            // Cold cache, wait for snapshot before showing
            root.opened = false;
            root.isOpening = true;
        }

        snapshotFetcher.running = false;
        snapshotFetcher.running = true;
    }

    function populateSnapshot(data) {
        var res = WindowModel.parseSnapshot(data, root.wsLetters);
        var flatMru = res.mruList;
        root.workspacesData = res.workspaces;
        root.mruList = flatMru;
        if (res.activeMonitorName) {
            root.activeMonitorName = res.activeMonitorName;
        }
        if (res.monitorAspect) {
            root.monitorAspect = res.monitorAspect;
        }

        if (flatMru.length === 0) {
            // Quick-tap: Alt was released while snapshot was fetching
            if (root.pendingCommit) {
                root.pendingCommit = false;
                root.opened = false;
                root.isOpening = false;
                if (root.selectedWorkspaceId > 0) {
                    focusDispatcher.switchWorkspace(root.selectedWorkspaceId);
                } else {
                    focusDispatcher.resetSubmap();
                }
                root.dismiss();
                return;
            }

            // User requested to open switcher while no windows exist (holding Alt)
            if (root.isOpening) {
                root.isOpening = false;
                root.selectedIndex = -1;
                root.selectedAddress = "";
                root.selectInitialWorkspaceForOffset(root.pendingOffset);
                root.opened = true;
                return;
            }

            // If already opened, keep current selected workspace
            if (root.opened) {
                if (root.selectedWorkspaceId > 0) {
                    root.selectWorkspace(root.selectedWorkspaceId);
                }
                return;
            }

            // Background refresh (startup, window closed): DO NOT AUTO-START
            root.selectedIndex = -1;
            root.selectedAddress = "";
            root.selectedClientData = null;
            root.selectedWorkspaceId = -1;
            root.opened = false;
            return;
        }

        if (root.pendingCommit) {
            root.pendingCommit = false;
            var targetAddr = flatMru[root.initialIndexForOffset(flatMru.length, root.pendingOffset)].address;
            root.opened = false;
            focusDispatcher.focusWindow(targetAddr);
            root.dismiss();
            return;
        }

        if (root.isOpening) {
            root.isOpening = false;
            root.selectedIndex = root.initialIndexForOffset(flatMru.length, root.pendingOffset);
            root.updateSelectionFromIndex();
            root.opened = true;
        } else if (root.opened) {
            // Already opened: preserve current selected address if still valid
            if (root.selectedAddress) {
                var foundIdx = -1;
                for (var i = 0; i < flatMru.length; i++) {
                    if (flatMru[i].address === root.selectedAddress) {
                        foundIdx = i;
                        break;
                    }
                }
                if (foundIdx !== -1) {
                    root.selectedIndex = foundIdx;
                } else if (root.selectedIndex >= flatMru.length) {
                    root.selectedIndex = flatMru.length - 1;
                }
            }
            root.updateSelectionFromIndex();
        }
    }

    function updateSelectionFromIndex() {
        if (!root.mruList || root.mruList.length === 0 || root.selectedIndex < 0) {
            root.selectedAddress = "";
            root.selectedClientData = null;
            return;
        }

        var client = root.mruList[root.selectedIndex];
        root.selectedAddress = client.address;
        root.selectedClientData = WindowModel.findClientData(root.workspacesData, client.address, client);
        if (root.selectedClientData && root.selectedClientData.workspaceId) {
            root.selectedWorkspaceId = root.selectedClientData.workspaceId;
        }
    }

    function cycle(delta) {
        if (root.mruList && root.mruList.length > 0) {
            root.selectedIndex = Navigation.cycleIndex(root.selectedIndex, delta, root.mruList.length);
            root.updateSelectionFromIndex();
            return;
        }

        // When no windows are open in any workspace, cycle through workspaces
        if (root.workspacesData && root.workspacesData.length > 0) {
            var currentIdx = 0;
            for (var i = 0; i < root.workspacesData.length; i++) {
                if (root.workspacesData[i].id === root.selectedWorkspaceId) {
                    currentIdx = i;
                    break;
                }
            }
            var nextIdx = Navigation.cycleIndex(currentIdx, delta, root.workspacesData.length);
            root.selectWorkspace(root.workspacesData[nextIdx].id);
        }
    }

    function jumpWorkspace(letter) {
        var jump = Navigation.findWorkspaceJump(root.workspacesData, letter);
        if (!jump) return;
        if (jump.empty || !jump.address) {
            root.selectWorkspace(jump.wsId);
        } else {
            root.selectAddress(jump.address);
        }
    }

    function jumpWindow(number) {
        var currentWsId = root.selectedWorkspaceId;
        if (!currentWsId && root.selectedClientData) currentWsId = root.selectedClientData.workspaceId;
        if (!currentWsId) return;
        var addr = Navigation.findWindowJump(root.workspacesData, currentWsId, number);
        if (addr) root.selectAddress(addr);
    }

    function selectWorkspace(wsId) {
        root.selectedWorkspaceId = wsId;
        root.selectedAddress = "";
        root.selectedIndex = -1;

        var wsData = null;
        var wsIdx = -1;
        for (var i = 0; i < root.workspacesData.length; i++) {
            if (root.workspacesData[i].id === wsId) {
                wsData = root.workspacesData[i];
                wsIdx = i;
                break;
            }
        }

        var isEmpty = !wsData || (!wsData.windows || wsData.windows.length === 0);
        var wsName = wsData ? wsData.name : wsId;
        root.selectedClientData = {
            isWorkspace: true,
            isEmpty: isEmpty,
            workspaceId: wsId,
            wsLetter: wsData ? wsData.letter : "",
            title: "Workspace " + wsName + (isEmpty ? " (Empty)" : ""),
            clientClass: "workspace"
        };
        if (wsIdx >= 0) root.ensureWorkspaceVisible(wsIdx);
    }

    function selectAddress(address) {
        for (var i = 0; i < root.mruList.length; i++) {
            if (root.mruList[i].address === address) {
                root.selectedIndex = i;
                root.selectedAddress = address;
                root.updateSelectionFromIndex();
                for (var w = 0; w < root.workspacesData.length; w++) {
                    var ws = root.workspacesData[w];
                    for (var k = 0; k < ws.windows.length; k++) {
                        if (ws.windows[k].address === address) {
                            root.selectedWorkspaceId = ws.id;
                            root.ensureWorkspaceVisible(w);
                            return;
                        }
                    }
                }
                return;
            }
        }
    }

    function navigateDirection(dir) {
        if (!root.opened) root.openWithOffset(1);
        var target = Navigation.findSpatialTarget(root.workspacesData, root.selectedAddress, root.selectedWorkspaceId, dir);
        if (target) {
            if (target.isWorkspace || !target.address) {
                root.selectWorkspace(target.wsId);
            } else {
                root.selectAddress(target.address);
            }
        }
    }

    function ensureWorkspaceVisible(wsIdx) {
        if (wsIdx < 0 || !wsFlickable || wsFlickable.width <= 0) return;
        var cardW = container.dynamicCardWidth;
        var cardSpacing = Dimensions.overlay.cardSpacing;
        var cardX = wsIdx * (cardW + cardSpacing);
        if (cardX < wsFlickable.contentX) {
            wsFlickable.contentX = Math.max(0, cardX - cardSpacing);
        } else if (cardX + cardW > wsFlickable.contentX + wsFlickable.width) {
            wsFlickable.contentX = Math.min(wsFlickable.contentWidth - wsFlickable.width, cardX + cardW - wsFlickable.width + cardSpacing);
        }
    }

    Timer {
        id: refreshTimer
        interval: 120
        repeat: false
        onTriggered: {
            if (!snapshotFetcher.running) {
                snapshotFetcher.running = true;
            }
        }
    }

    function commit() {
        root.logDebug("Commit requested (selectedAddress=" + root.selectedAddress + ", wsId=" + root.selectedWorkspaceId + ")");
        if (root.opened) {
            var targetAddr = (root.selectedAddress && root.selectedAddress.length > 0) ? root.selectedAddress : "";
            var targetWsId = root.selectedWorkspaceId;

            root.opened = false;
            root.isOpening = false;
            root.pendingCommit = false;

            if (targetAddr) {
                focusDispatcher.focusWindow(targetAddr);
                // Optimistically move focused window to top of MRU cache
                if (root.mruList && root.mruList.length > 0) {
                    var idx = -1;
                    for (var i = 0; i < root.mruList.length; i++) {
                        if (root.mruList[i].address === targetAddr) {
                            idx = i;
                            break;
                        }
                    }
                    if (idx > 0) {
                        var item = root.mruList.splice(idx, 1)[0];
                        root.mruList.unshift(item);
                    }
                }
                refreshTimer.restart();
            } else if (targetWsId > 0) {
                focusDispatcher.switchWorkspace(targetWsId);
                refreshTimer.restart();
            } else {
                focusDispatcher.resetSubmap();
            }

            root.dismiss();
        } else if (root.isOpening) {
            root.isOpening = false;
            root.pendingCommit = true;
        } else {
            root.pendingCommit = false;
            focusDispatcher.resetSubmap();
            root.dismiss();
        }
    }

    function cancel() {
        root.logDebug("Cancel requested");
        root.isOpening = false;
        root.pendingCommit = false;
        root.opened = false;
        focusDispatcher.resetSubmap();
        refreshTimer.restart();
        root.dismiss();
    }

    // -------------------------------------------------------------------------
    // Visual Layer-Shell Surface
    // -------------------------------------------------------------------------

    PanelWindow {
        id: win
        screen: root.resolveActiveScreen(root.activeMonitorName)
        color: "transparent"
        visible: root.opened
        exclusionMode: ExclusionMode.Ignore

        WlrLayershell.layer: WlrLayer.Overlay
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
        WlrLayershell.namespace: "omalt-tab"

        anchors {
            top: true
            bottom: true
            left: true
            right: true
        }

        // Dark dim scrim background
        Rectangle {
            id: scrim
            anchors.fill: parent
            color: root.scrim
            opacity: root.opened ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: 120 } }

            MouseArea {
                anchors.fill: parent
                onClicked: root.cancel()
            }
        }

        // Active keyboard event listener (fallback when window has focus)
        Item {
            id: keyCatcher
            focus: root.opened
            anchors.fill: parent

            Keys.onPressed: event => {
                if (event.key === Qt.Key_Escape || event.nativeScanCode === 9) {
                    root.cancel();
                } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Space || event.nativeScanCode === 36 || event.nativeScanCode === 104) {
                    root.commit();
                } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
                    root.cycle((event.key === Qt.Key_Backtab || (event.modifiers & Qt.ShiftModifier)) ? -1 : 1);
                } else if (event.key === Qt.Key_Left) {
                    root.navigateDirection("left");
                } else if (event.key === Qt.Key_Right) {
                    root.navigateDirection("right");
                } else if (event.key === Qt.Key_Up) {
                    root.navigateDirection("up");
                } else if (event.key === Qt.Key_Down) {
                    root.navigateDirection("down");
                } else if (event.key === Qt.Key_Home) {
                    if (root.mruList.length > 0) {
                        root.selectedIndex = 0;
                        root.updateSelectionFromIndex();
                    }
                } else if (event.key === Qt.Key_End) {
                    if (root.mruList.length > 0) {
                        root.selectedIndex = root.mruList.length - 1;
                        root.updateSelectionFromIndex();
                    }
                } else if (event.key >= Qt.Key_1 && event.key <= Qt.Key_9) {
                    root.jumpWindow(event.key - Qt.Key_0);
                } else if (event.key === Qt.Key_Print || event.key === Qt.Key_SysReq || ((event.key === Qt.Key_S || event.key === Qt.Key_Print) && (event.modifiers & Qt.MetaModifier))) {
                    root.takeScreenshot();
                } else if (event.text && event.text.length === 1) {
                    var ch = event.text.toLowerCase();
                    if ("asdfghjkl;".indexOf(ch) !== -1) {
                        root.jumpWorkspace(ch);
                    }
                }
                event.accepted = true;
            }

            Keys.onReleased: event => {
                if (!root.devMode && (event.key === Qt.Key_Alt || event.key === Qt.Key_AltGr)) {
                    root.commit();
                    event.accepted = true;
                }
            }
        }

        // Central Switcher Card Container
        BorderSurface {
            id: container
            anchors.centerIn: parent

            // Dynamic Sizing: adapts to number of workspace cards and screen bounds
            readonly property int count: Math.max(1, root.workspacesData.length)
            readonly property int maxAllowedWidth: Math.max(win.width - Dimensions.overlay.screenMargin, Dimensions.overlay.minAllowedWidth)
            readonly property int maxAllowedHeight: Math.max(win.height - Dimensions.overlay.screenMargin, Dimensions.overlay.minAllowedHeight)

            // Dynamic multi-row overflow: threshold from 6 workspaces
            readonly property bool isMultiRow: count > 6
            readonly property int row1Count: isMultiRow ? Math.ceil(count / 2) : count
            readonly property int row2Count: isMultiRow ? (count - row1Count) : 0
            readonly property int maxRowCards: Math.max(row1Count, row2Count)

            // Row data slices
            readonly property var row1Data: root.workspacesData ? root.workspacesData.slice(0, row1Count) : []
            readonly property var row2Data: (isMultiRow && root.workspacesData) ? root.workspacesData.slice(row1Count) : []

            // Dynamic card width: scales based on maxRowCards so workspaces stay at the sweet spot
            readonly property int dynamicCardWidth: {
                var spacing = Dimensions.overlay.cardSpacing;
                var maxAvail = Math.max(Dimensions.card.maxAvailBase, win.width - 100);
                var fitWidth = Math.floor((maxAvail - (maxRowCards - 1) * spacing) / maxRowCards);
                var maxW = (maxRowCards === 1) ? Dimensions.card.maxWidthSingle : ((maxRowCards === 2) ? Dimensions.card.maxWidthDouble : Dimensions.card.maxWidthMulti);
                var minW = Dimensions.card.minWidth;
                return Math.max(minW, Math.min(maxW, fitWidth));
            }

            // Viewport and Card height derived from monitor aspect ratio
            readonly property real monitorAspect: root.monitorAspect > 0.5 ? root.monitorAspect : (16 / 10)
            readonly property int dynamicVpWidth: dynamicCardWidth - Dimensions.card.viewportInset
            readonly property int dynamicVpHeight: Math.round(dynamicVpWidth / monitorAspect)
            readonly property int dynamicCardHeight: dynamicVpHeight + Dimensions.card.headerHeight + Dimensions.card.margins * 2

            // Row dimensions and organic stagger offsets
            readonly property int stepSize: dynamicCardWidth + Dimensions.overlay.cardSpacing
            readonly property int row1Width: row1Count * dynamicCardWidth + (row1Count - 1) * Dimensions.overlay.cardSpacing
            readonly property int row2Width: row2Count > 0 ? (row2Count * dynamicCardWidth + (row2Count - 1) * Dimensions.overlay.cardSpacing) : 0

            // When rows have equal counts (e.g. 8 or 10), apply a half-step stagger shift
            // When row counts differ (e.g. 7 or 9), natural centering already creates a 50% staggered honeycomb!
            readonly property bool needsManualStagger: isMultiRow && (row1Count === row2Count)
            readonly property int staggerShift: needsManualStagger ? Math.round(stepSize * 0.25) : 0
            readonly property int cardsAreaWidth: Math.round(Math.max(row1Width, row2Width) + (needsManualStagger ? (stepSize * 0.5) : 0))
            readonly property int cardsAreaHeight: isMultiRow
                ? (dynamicCardHeight * 2 + Dimensions.overlay.rowSpacing)
                : dynamicCardHeight

            // Row and content width
            readonly property int minWidth: Math.max(headerBar.implicitWidth, footerBar.implicitWidth, dynamicCardWidth)
            readonly property int naturalContentWidth: Math.max(cardsAreaWidth, minWidth)
            readonly property int contentWidth: Math.min(naturalContentWidth, maxAllowedWidth)

            width: contentWidth + Dimensions.overlay.containerPadding
            height: Math.min(contentCol.implicitHeight + Dimensions.overlay.containerPaddingVertical, maxAllowedHeight)
            radius: Dimensions.overlay.cornerRadius
            color: root.background
            borderSpec: root.borderSpec

            opacity: root.opened ? 1 : 0
            scale: root.opened ? 1 : 0.96
            Behavior on opacity { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
            Behavior on scale { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
            Behavior on width { NumberAnimation { duration: 150; easing.type: Easing.OutCubic } }
            Behavior on height { NumberAnimation { duration: 150; easing.type: Easing.OutCubic } }

            Column {
                id: contentCol
                anchors.centerIn: parent
                width: container.contentWidth
                spacing: Dimensions.overlay.panelGap

                HeaderBar {
                    id: headerBar
                    width: parent.width
                    title: "OMALT-TAB"
                    devMode: root.devMode
                    onScreenshotRequested: root.takeScreenshot()
                }

                Flickable {
                    id: wsFlickable
                    width: parent.width
                    height: container.cardsAreaHeight + Dimensions.overlay.flickableExtraHeight
                    contentWidth: Math.max(width, container.cardsAreaWidth)
                    contentHeight: height
                    boundsBehavior: Flickable.StopAtBounds
                    clip: true

                    Item {
                        width: Math.max(wsFlickable.width, container.cardsAreaWidth)
                        height: parent.height

                        Column {
                            anchors.centerIn: parent
                            spacing: container.isMultiRow ? Dimensions.overlay.rowSpacing : 0

                            // Row 1
                            Item {
                                width: container.row1Width
                                height: container.dynamicCardHeight
                                anchors.horizontalCenter: parent.horizontalCenter
                                anchors.horizontalCenterOffset: -container.staggerShift

                                Row {
                                    anchors.fill: parent
                                    spacing: Dimensions.overlay.cardSpacing

                                    Repeater {
                                        model: container.row1Data
                                        WorkspaceCard {
                                            wsData: modelData
                                            selectedAddress: root.selectedAddress
                                            selectedWorkspaceId: root.selectedWorkspaceId
                                            cardWidth: container.dynamicCardWidth
                                            cardHeight: container.dynamicCardHeight
                                            appLibrary: root.effectiveAppLibrary
                                            iconRevision: root.iconRevision
                                            devMode: root.devMode
                                            onWindowClicked: addr => {
                                                root.selectAddress(addr);
                                                root.commit();
                                            }
                                            onWorkspaceClicked: id => {
                                                focusDispatcher.switchWorkspace(id);
                                                root.cancel();
                                            }
                                        }
                                    }
                                }
                            }

                            // Row 2 (Visible when total workspaces > 6)
                            Item {
                                visible: container.isMultiRow && container.row2Count > 0
                                width: container.row2Width
                                height: container.isMultiRow ? container.dynamicCardHeight : 0
                                anchors.horizontalCenter: parent.horizontalCenter
                                anchors.horizontalCenterOffset: container.staggerShift

                                Row {
                                    anchors.fill: parent
                                    spacing: Dimensions.overlay.cardSpacing

                                    Repeater {
                                        model: container.row2Data
                                        WorkspaceCard {
                                            wsData: modelData
                                            selectedAddress: root.selectedAddress
                                            selectedWorkspaceId: root.selectedWorkspaceId
                                            cardWidth: container.dynamicCardWidth
                                            cardHeight: container.dynamicCardHeight
                                            appLibrary: root.effectiveAppLibrary
                                            iconRevision: root.iconRevision
                                            devMode: root.devMode
                                            onWindowClicked: addr => {
                                                root.selectAddress(addr);
                                                root.commit();
                                            }
                                            onWorkspaceClicked: id => {
                                                focusDispatcher.switchWorkspace(id);
                                                root.cancel();
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                FooterBar {
                    id: footerBar
                    width: parent.width
                    selectedClientData: root.selectedClientData
                    appLibrary: root.effectiveAppLibrary
                    iconRevision: root.iconRevision
                    devMode: root.devMode
                }
            }
        }
    }
}
