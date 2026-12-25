// WindowModel.js: Parses and normalizes Hyprland state snapshots for omalt-tab

.pragma library
.import "Utils.js" as Utils

var DEFAULT_HOME_ROW_LETTERS = ["a", "s", "d", "f", "g", "h", "j", "k", "l", ";"];

/**
 * Sanitizes arbitrary text strings from Hyprland window snapshots to prevent
 * rich-text injection, Unicode direction override spoofing, and layout disruption.
 * Delegated to centralized js/Utils.js.
 */
function sanitizeText(raw) {
    return Utils.sanitizeText(raw);
}

/**
 * Resolves the currently focused/active monitor from the monitor list,
 * falling back to the first available monitor or sensible defaults.
 * @param {Array<Object>} monitors - List of monitor objects from Hyprland
 * @returns {Object} Active monitor object
 */
function findActiveMonitor(monitors) {
    if (!monitors || monitors.length === 0) {
        return { width: 1920, height: 1200, x: 0, y: 0, name: "", id: 0, focused: true };
    }
    for (var m = 0; m < monitors.length; m++) {
        if (monitors[m].focused) return monitors[m];
    }
    return monitors[0];
}

/**
 * Builds an index map of monitors by both string name and integer ID.
 * @param {Array<Object>} monitors - List of monitor objects from Hyprland
 * @returns {Object} Key-value map of monitors indexed by name and id
 */
function createMonitorMap(monitors) {
    var map = {};
    if (!monitors) return map;
    for (var m = 0; m < monitors.length; m++) {
        var monObj = monitors[m];
        if (monObj.name) map[monObj.name] = monObj;
        if (monObj.id !== undefined) map[monObj.id] = monObj;
    }
    return map;
}

/**
 * Calculates the usable monitor bounding box by subtracting reserved areas
 * (such as the top Omarchy menu bar or any side/bottom docks).
 * Hyprland reserved array format: [left, top, right, bottom]
 * @param {Object} mon - Hyprland monitor object
 * @param {number} fallbackW - Fallback monitor width
 * @param {number} fallbackH - Fallback monitor height
 * @returns {Object} { x, y, width, height, aspect, reserved }
 */
function getUsableMonitorBounds(mon, fallbackW, fallbackH) {
    var m = mon || {};
    var scale = (m.scale && !isNaN(Number(m.scale)) && Number(m.scale) > 0) ? Number(m.scale) : 1.0;

    var reserved = m.reserved || [0, 0, 0, 0];
    var resLeft = (reserved && reserved.length > 0) ? (Number(reserved[0]) || 0) : 0;
    var resTop = (reserved && reserved.length > 1) ? (Number(reserved[1]) || 0) : 0;
    var resRight = (reserved && reserved.length > 2) ? (Number(reserved[2]) || 0) : 0;
    var resBottom = (reserved && reserved.length > 3) ? (Number(reserved[3]) || 0) : 0;

    var fullW = (m.width !== undefined && m.width !== null && Number(m.width) > 0)
        ? (Number(m.width) / scale)
        : (fallbackW || 1920);
    var fullH = (m.height !== undefined && m.height !== null && Number(m.height) > 0)
        ? (Number(m.height) / scale)
        : (fallbackH || 1200);
    var fullX = Number(m.x) || 0;
    var fullY = Number(m.y) || 0;

    var usableX = fullX + resLeft;
    var usableY = fullY + resTop;
    var usableW = Math.max(100, fullW - resLeft - resRight);
    var usableH = Math.max(100, fullH - resTop - resBottom);

    return {
        x: usableX,
        y: usableY,
        width: usableW,
        height: usableH,
        scale: scale,
        aspect: (usableH > 0) ? (usableW / usableH) : (16 / 10),
        reserved: { left: resLeft, top: resTop, right: resRight, bottom: resBottom }
    };
}

/**
 * Normalizes window coordinates and size relative to monitor bounds,
 * clamping within [0, 1] range to prevent layout overflow.
 * @param {Object} win - Client window object { at: [x, y], size: [w, h] }
 * @param {Object} bounds - Usable monitor bounds { x, y, width, height }
 * @returns {Object} { normX, normY, normW, normH }
 */
function normalizeWindowCoordinates(win, bounds) {
    var b = bounds || { x: 0, y: 0, width: 1920, height: 1200 };
    var at = win.at || [0, 0];
    var size = win.size || [100, 100];
    var normX = Math.max(0, Math.min(1, (at[0] - b.x) / b.width));
    var normY = Math.max(0, Math.min(1, (at[1] - b.y) / b.height));
    var normW = Math.max(0.05, Math.min(1 - normX, size[0] / b.width));
    var normH = Math.max(0.05, Math.min(1 - normY, size[1] / b.height));
    return {
        normX: normX,
        normY: normY,
        normW: normW,
        normH: normH
    };
}

// Smallest strip tile, as a fraction of the card, that still fits an icon and badge
var MIN_TILE_W = 0.18;
var MIN_TILE_H = 0.23;

// Below this a tile hits Dimensions.windowTile.minWidth/minHeight and covers its neighbours
var CRAMPED_W = 0.125;
var CRAMPED_H = 0.17;

/**
 * Splits items into count consecutive rows whose lengths differ by at most one.
 */
function splitRows(items, count) {
    var rows = [];
    for (var r = 0, start = 0; r < count; r++) {
        var len = Math.ceil((items.length - start) / (count - r));
        rows.push(items.slice(start, start + len));
        start += len;
    }
    return rows;
}

/**
 * Folds a scrolling strip that runs past the screen into stacked rows, like wrapped text,
 * so every column is visible in order. Vertical strips fold into side-by-side columns.
 * @param {Array<Object>} rects - Tiled window rects { x, y, w, h }, modified in place
 * @param {boolean} vertical - True when the strip scrolls vertically
 * @param {number} room - Fraction of the card available along the strip
 */
function foldStrip(rects, vertical, room) {
    var pos = vertical ? "y" : "x", len = vertical ? "h" : "w";
    var crossPos = vertical ? "x" : "y", crossLen = vertical ? "w" : "h";

    // Windows starting at the same strip position share a column
    var columns = [];
    rects.slice().sort(function(a, b) { return a[pos] - b[pos]; }).forEach(function(rect) {
        var last = columns[columns.length - 1];
        if (last && rect[pos] - last.start < 0.02) {
            last.rects.push(rect);
            last.size = Math.max(last.size, rect[len]);
        } else {
            columns.push({ start: rect[pos], size: rect[len], rects: [rect] });
        }
    });

    function total(row) {
        return row.reduce(function(sum, col) { return sum + col.size; }, 0);
    }
    function readable(rows) {
        return rows.every(function(row) {
            return row.every(function(col) { return col.size / total(row) * room >= (vertical ? MIN_TILE_H : MIN_TILE_W); });
        });
    }

    // Fewest rows that keep columns readable, but never rows shorter than columns are wide
    var maxRows = Math.max(1, Math.ceil(Math.sqrt(columns.length)));
    var count = 1;
    while (count < maxRows && !readable(splitRows(columns, count))) count++;

    splitRows(columns, count).forEach(function(row, r) {
        var rowTotal = total(row), at = 0;
        row.forEach(function(col) {
            col.rects.forEach(function(rect) {
                rect[pos] = at;
                rect[len] = rect[len] / rowTotal;
                rect[crossPos] = (r + Math.max(0, rect[crossPos])) / count;
                rect[crossLen] = rect[crossLen] / count;
            });
            at += col.size / rowTotal;
        });
    });
}

/**
 * Tiles floating windows by where they really are, as a tiling layout would: halves the area
 * across its longer side, windows split by position, until each has its own part.
 * @param {Array<Array<Object>>} units - Rects per window; tabs of one group share a unit
 * @param {Object} area - Card area to fill { x, y, w, h }
 * @param {number} aspect - Card width / height
 */
function tileByPosition(units, area, aspect) {
    var GAP = 0.02; // in card heights; the gap is what tells floating windows from tiled ones
    if (units.length === 1) {
        units[0].forEach(function(rect) {
            rect.x = area.x + GAP / 2 / aspect;
            rect.y = area.y + GAP / 2;
            rect.w = area.w - GAP / aspect;
            rect.h = area.h - GAP;
        });
        return;
    }

    // Larger windows get more room, but never enough to squeeze the others
    function weight(part) {
        return part.reduce(function(sum, unit) {
            return sum + Math.max(0.6, Math.min(1, Math.sqrt(unit[0].w * unit[0].h)));
        }, 0);
    }

    var wide = area.w * aspect >= area.h;
    var pos = wide ? "x" : "y", len = wide ? "w" : "h";
    var sorted = units.slice().sort(function(a, b) {
        return (a[0][pos] + a[0][len] / 2) - (b[0][pos] + b[0][len] / 2);
    });
    // An odd window out goes to the side that leaves the halves most even
    var low = Math.floor(units.length / 2), high = Math.ceil(units.length / 2);
    var half = weight(units) / 2;
    var cut = Math.abs(weight(sorted.slice(0, low)) - half) <= Math.abs(weight(sorted.slice(0, high)) - half) ? low : high;

    var first = { x: area.x, y: area.y, w: area.w, h: area.h };
    var second = { x: area.x, y: area.y, w: area.w, h: area.h };
    first[len] = area[len] * weight(sorted.slice(0, cut)) / (half * 2);
    second[pos] = area[pos] + first[len];
    second[len] = area[len] - first[len];
    tileByPosition(sorted.slice(0, cut), first, aspect);
    tileByPosition(sorted.slice(cut), second, aspect);
}

/**
 * Arranges a workspace so every window is visible at once. Plain tiled workspaces keep their
 * true geometry; scrolling strips are folded; windows above the tiles are tiled beside them;
 * tiles too small to read are laid out as an even grid instead.
 * Reorders wsWindows to match (tiles first) so numbers follow the picture.
 * @returns {Object} { rects: address -> { normX, normY, normW, normH, onScreen }, folded }
 */
function arrangeWorkspace(wsWindows, bounds) {
    function isAbove(win) { return Boolean(win.floating || win.fullscreen); }

    var above = wsWindows.length > 1 ? wsWindows.filter(isAbove) : [];
    var tiled = above.length > 0 ? wsWindows.filter(function(win) { return !isAbove(win); }) : wsWindows.slice();
    var rects = {};
    var i;

    function rawRect(win) {
        var at = win.at || [0, 0], size = win.size || [100, 100];
        return {
            x: (at[0] - bounds.x) / bounds.width,
            y: (at[1] - bounds.y) / bounds.height,
            w: size[0] / bounds.width,
            h: size[1] / bounds.height
        };
    }

    // Strip detection by geometry: only a scrolling layout puts tiles outside the screen
    var raw = tiled.map(rawRect);
    function overflows(pos, len) {
        return tiled.length > 1 && raw.some(function(q) { return q[pos] < -0.01 || q[pos] + q[len] > 1.01; });
    }
    var vertical = overflows("y", "h");
    var folded = vertical || overflows("x", "w");
    if (vertical) {
        tiled.sort(function(a, b) { return (a.at[1] - b.at[1]) || (a.at[0] - b.at[0]); });
        raw = tiled.map(rawRect);
    }

    var shelf = 0;
    if (above.length > 0) {
        shelf = tiled.length > 0 ? Math.max(0.3, Math.min(0.6, above.length / wsWindows.length)) : 1;
    }

    if (folded) {
        raw.forEach(function(q) {
            var cx = q.x + q.w / 2, cy = q.y + q.h / 2;
            q.onScreen = cx > 0 && cx < 1 && cy > 0 && cy < 1;
        });
        foldStrip(raw, vertical, vertical ? 1 : 1 - shelf);
    }
    var cramped = raw.some(function(q) { return q.w * (1 - shelf) < CRAMPED_W || q.h < CRAMPED_H; });
    if (cramped && wsWindows.length > 1) {
        // Equal strip columns, one per distinct rect so tabs keep sharing a tile
        var slots = {}, slotCount = 0;
        raw.forEach(function(q) {
            var slotKey = [q.x, q.y, q.w, q.h].join();
            if (slots[slotKey] === undefined) slots[slotKey] = slotCount++;
            q.x = slots[slotKey];
            q.y = 0;
            q.w = q.h = 1;
        });
        foldStrip(raw, false, 1 - shelf);
        folded = true;
    }
    for (i = 0; i < tiled.length; i++) {
        var q = raw[i];
        var rect = folded
            ? { normX: q.x, normY: q.y, normW: q.w, normH: q.h, onScreen: q.onScreen }
            : normalizeWindowCoordinates(tiled[i], bounds);
        rect.normX *= 1 - shelf;
        rect.normW *= 1 - shelf;
        rects[tiled[i].address] = rect;
    }

    if (above.length > 0) {
        var units = [], unitByKey = {};
        var aboveRects = above.map(rawRect);
        for (i = 0; i < above.length; i++) {
            var win = above[i];
            var key = (win.grouped && win.grouped.length > 1) ? win.grouped.slice().sort().join() : win.address;
            if (!unitByKey[key]) units.push(unitByKey[key] = []);
            unitByKey[key].push(aboveRects[i]);
        }
        tileByPosition(units, { x: 1 - shelf, y: 0, w: shelf, h: 1 }, bounds.aspect || bounds.width / bounds.height);
        for (i = 0; i < above.length; i++) {
            rects[above[i].address] = {
                normX: aboveRects[i].x, normY: aboveRects[i].y, normW: aboveRects[i].w, normH: aboveRects[i].h
            };
        }
    }

    above.sort(function(a, b) {
        var ra = rects[a.address], rb = rects[b.address];
        return Math.abs(ra.normX - rb.normX) > 0.01 ? ra.normX - rb.normX : ra.normY - rb.normY;
    });
    var ordered = tiled.concat(above);
    for (i = 0; i < ordered.length; i++) wsWindows[i] = ordered[i];

    return { rects: rects, folded: folded };
}

/**
 * Parses raw JSON snapshot from Hyprland into structured workspaces and MRU windows.
 * Dynamically includes populated workspaces and any empty workspaces in between them,
 * allowing users to switch directly to empty workspaces.
 * @param {Object} data - Raw JSON with { clients, workspaces, monitors }
 * @param {Array<string>} wsLetters - Home row workspace letters array
 * @returns {Object} { workspaces: Array, mruList: Array, activeMonitor: Object, activeMonitorName: string, monitorAspect: number }
 */
function parseSnapshot(data, wsLetters) {
    if (!data) {
        return {
            workspaces: [],
            mruList: [],
            activeMonitor: null,
            activeMonitorName: "",
            monitorAspect: 16 / 10
        };
    }

    var clients = data.clients || [];
    var workspaces = data.workspaces || [];
    var monitors = data.monitors || [];
    var letters = (wsLetters && wsLetters.length > 0) ? wsLetters : DEFAULT_HOME_ROW_LETTERS;

    var activeMonitor = findActiveMonitor(monitors);
    var monitorMap = createMonitorMap(monitors);

    var activeBounds = getUsableMonitorBounds(activeMonitor, 1920, 1200);
    var monWidth = activeBounds.width;
    var monHeight = activeBounds.height;
    var monitorAspect = activeBounds.aspect;

    // Filter valid interactive windows
    var validClients = clients.filter(function(c) {
        return c.mapped === true &&
               !c.hidden &&
               c.workspace &&
               c.workspace.id > 0 &&
               c.class !== "org.quickshell" &&
               !c.class.startsWith("org.omarchy.screensaver");
    });

    // Group clients by workspace id
    var wsClientsMap = {};
    for (var i = 0; i < validClients.length; i++) {
        var c = validClients[i];
        var wsId = c.workspace.id;
        if (!wsClientsMap[wsId]) wsClientsMap[wsId] = [];
        wsClientsMap[wsId].push(c);
    }

    // Existing workspace objects indexed by ID
    var wsObjectMap = {};
    for (var w = 0; w < workspaces.length; w++) {
        wsObjectMap[workspaces[w].id] = workspaces[w];
    }

    // Identify active workspace ID from active (focused) monitor
    var activeWsId = (activeMonitor.activeWorkspace && activeMonitor.activeWorkspace.id > 0)
        ? activeMonitor.activeWorkspace.id
        : -1;

    // Collect all workspace IDs that have windows, are active, or exist in Hyprland
    var populatedIds = [];
    for (var cWsId in wsClientsMap) {
        var idNum = parseInt(cWsId);
        if (idNum > 0 && populatedIds.indexOf(idNum) === -1) {
            populatedIds.push(idNum);
        }
    }
    for (var w = 0; w < workspaces.length; w++) {
        var wid = workspaces[w].id;
        if (wid > 0 && populatedIds.indexOf(wid) === -1) {
            populatedIds.push(wid);
        }
    }
    if (activeWsId > 0 && populatedIds.indexOf(activeWsId) === -1) {
        populatedIds.push(activeWsId);
    }

    if (populatedIds.length === 0) {
        populatedIds.push(activeWsId > 0 ? activeWsId : 1);
    }

    var minId = 1;
    for (var p = 0; p < populatedIds.length; p++) {
        if (populatedIds[p] > 0 && populatedIds[p] < minId) {
            minId = populatedIds[p];
        }
    }
    var maxId = Math.max(1, Math.max.apply(null, populatedIds));

    // Build the complete list of workspaces from minId to maxId,
    // including any empty workspaces in between
    var visibleWorkspaces = [];
    for (var id = minId; id <= maxId; id++) {
        var existing = wsObjectMap[id];
        if (existing) {
            visibleWorkspaces.push(existing);
        } else {
            visibleWorkspaces.push({
                id: id,
                name: "" + id,
                monitor: activeMonitor.name || "",
                monitorID: (activeMonitor.id !== undefined) ? activeMonitor.id : 0,
                windows: 0
            });
        }
    }

    // Sort ascending by ID
    visibleWorkspaces.sort(function(a, b) { return a.id - b.id; });

    var processedWorkspaces = [];

    for (var wIdx = 0; wIdx < visibleWorkspaces.length; wIdx++) {
        var curWs = visibleWorkspaces[wIdx];
        var curWid = curWs.id;

        var wsMon = monitorMap[curWs.monitor] || monitorMap[curWs.monitorID] || activeMonitor;
        var monBounds = getUsableMonitorBounds(wsMon, monWidth, monHeight);

        // Letter assignment from home row keys: "asdfghjkl;" (1 -> a, 2 -> s...)
        var letter = (curWid >= 1 && curWid <= letters.length)
            ? letters[curWid - 1]
            : letters[wIdx % letters.length];

        var wsWindows = wsClientsMap[curWid] || [];

        // Sort windows within workspace spatially: left-to-right, top-to-bottom
        wsWindows.sort(function(a, b) {
            if (Math.abs(a.at[0] - b.at[0]) > 25) {
                return a.at[0] - b.at[0];
            }
            if (Math.abs(a.at[1] - b.at[1]) > 25) {
                return a.at[1] - b.at[1];
            }
            // If at the exact same position (e.g. grouped windows), preserve group order or focusHistoryID
            if (a.grouped && b.grouped && a.grouped.length > 0 && b.grouped.length > 0) {
                var idxA = a.grouped.indexOf(a.address);
                var idxB = b.grouped.indexOf(b.address);
                if (idxA !== -1 && idxB !== -1 && idxA !== idxB) {
                    return idxA - idxB;
                }
            }
            return a.focusHistoryID - b.focusHistoryID;
        });

        var arranged = arrangeWorkspace(wsWindows, monBounds);

        // Pre-build address lookup for workspace windows to cross-reference group members
        var wsAddrMap = {};
        for (var mIdx = 0; mIdx < wsWindows.length; mIdx++) {
            wsAddrMap[wsWindows[mIdx].address] = {
                win: wsWindows[mIdx],
                wsIndex: mIdx + 1
            };
        }

        var processedWindows = [];
        for (var k = 0; k < wsWindows.length; k++) {
            var win = wsWindows[k];
            var num = k + 1; // 1-based index
            var coords = arranged.rects[win.address];

            // Tiled windows stacked on one rect (monocle) are shown as a group
            var members = Array.isArray(win.grouped) ? win.grouped : [];
            if (!win.floating && !win.fullscreen) {
                var stack = wsWindows.filter(function(o) {
                    return !o.floating && !o.fullscreen && String(o.at) === String(win.at) && String(o.size) === String(win.size);
                });
                if (stack.length > members.length) members = stack.map(function(o) { return o.address; });
            }

            var isGrouped = members.length > 1;
            var groupIndex = isGrouped ? members.indexOf(win.address) : 0;
            var groupLength = isGrouped ? members.length : 1;
            var groupMembers = [];

            if (isGrouped) {
                for (var g = 0; g < members.length; g++) {
                    var gAddr = members[g];
                    var memberInfo = wsAddrMap[gAddr];
                    if (memberInfo) {
                        var mWin = memberInfo.win;
                        groupMembers.push({
                            address: mWin.address,
                            title: sanitizeText(mWin.title || mWin.initialTitle || mWin.class || "Window"),
                            clientClass: mWin.class || mWin.initialClass || "window",
                            initialClass: mWin.initialClass || "",
                            initialTitle: sanitizeText(mWin.initialTitle || ""),
                            wsIndex: memberInfo.wsIndex,
                            groupIndex: g,
                            visible: Boolean(mWin.visible)
                        });
                    }
                }
            }

            processedWindows.push({
                address: win.address,
                title: sanitizeText(win.title || win.initialTitle || win.class || "Window"),
                clientClass: win.class || win.initialClass || "window",
                initialClass: win.initialClass || "",
                initialTitle: sanitizeText(win.initialTitle || ""),
                workspaceId: curWid,
                wsLetter: letter.toUpperCase(),
                wsIndex: num,
                focusHistoryID: win.focusHistoryID,
                floating: win.floating,
                visible: Boolean(win.visible),
                isGrouped: isGrouped,
                groupIndex: (groupIndex >= 0) ? groupIndex : 0,
                groupLength: groupLength,
                groupMembers: groupMembers,
                normX: coords.normX,
                normY: coords.normY,
                normW: coords.normW,
                normH: coords.normH,
                onScreen: Boolean(coords.onScreen)
            });
        }

        processedWorkspaces.push({
            id: curWid,
            name: curWs.name || ("" + curWid),
            letter: letter.toUpperCase(),
            letterLower: letter.toLowerCase(),
            isActive: (curWid === activeWsId),
            isEmpty: (processedWindows.length === 0),
            windows: processedWindows,
            monitorName: wsMon.name || "",
            monitorId: (wsMon.id !== undefined) ? wsMon.id : 0,
            aspect: monBounds.aspect,
            wraps: arranged.folded
        });
    }

    // Flat MRU list sorted by focusHistoryID (most recently focused first)
    var flatMru = validClients.slice();
    flatMru.sort(function(a, b) { return a.focusHistoryID - b.focusHistoryID; });

    return {
        workspaces: processedWorkspaces,
        mruList: flatMru,
        activeMonitor: activeMonitor,
        activeMonitorName: activeMonitor.name || "",
        monitorAspect: monitorAspect
    };
}

/**
 * Finds client display details by window address across all workspaces.
 */
function findClientData(workspacesData, address, fallbackClient) {
    if (!workspacesData) return null;

    if (address) {
        for (var i = 0; i < workspacesData.length; i++) {
            var ws = workspacesData[i];
            for (var j = 0; j < ws.windows.length; j++) {
                if (ws.windows[j].address === address) {
                    return ws.windows[j];
                }
            }
        }
    }

    if (fallbackClient) {
        var isGrp = Boolean(fallbackClient.grouped && Array.isArray(fallbackClient.grouped) && fallbackClient.grouped.length > 1);
        return {
            address: fallbackClient.address,
            title: fallbackClient.title || fallbackClient.class || "Window",
            clientClass: fallbackClient.class || "window",
            initialClass: fallbackClient.initialClass || "",
            initialTitle: fallbackClient.initialTitle || "",
            wsLetter: "A",
            wsIndex: 1,
            workspaceId: fallbackClient.workspace ? fallbackClient.workspace.id : 1,
            isGrouped: isGrp,
            groupIndex: isGrp ? fallbackClient.grouped.indexOf(fallbackClient.address) : 0,
            groupLength: isGrp ? fallbackClient.grouped.length : 1,
            groupMembers: []
        };
    }
    return null;
}
