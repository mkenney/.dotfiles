// tmux-select-pane-under-mouse -- make the first click into an unfocused terminal
// select the tmux pane you clicked, instead of needing a second click.
//
// THE PROBLEM
// macOS withholds the mouse report for the click that activates an unfocused
// window. iTerm2 rejects it in -[PTYSession textViewOrComposerIsFirstResponder]
// because [NSApp isActive] is still NO at mouse-down time, and that check runs
// BEFORE the reportOnFirstMouse advanced setting is consulted -- so no iTerm2
// preference can change it. Ghostty behaves the same way (it removed the pty
// event in 1.2.0) and has no option for it either. tmux never learns where the
// click landed, so the pane under the pointer does not become active until a
// second click.
//
// THE APPROACH
// Recover the one missing datum -- the cell coordinate -- from the window server
// and call select-pane directly. The swallowed event is NOT replayed; we only
// work out which pane it landed in. So this restores pane *selection* only: a
// drag started from an unfocused window still cannot work, because the
// mouse-down that would begin it is the event macOS discarded.
//
// One compiled binary, because it runs on every terminal focus event and the
// time is felt: it replaces a bash script plus a separate probe binary plus awk,
// saving their process start-ups. Measured under tmux run-shell (2026-12-11):
// the old path took ~78ms after the focus event (probe ~40ms, bash/awk/tmux
// ~38ms); this binary takes ~37ms to measure plus one tmux call to decide.
//
// CoreGraphics only for the window server, deliberately: CGEvent's pointer
// location is already in top-left display coordinates -- the same space as
// CGWindowList bounds -- so no coordinate flip and no NSScreen lookup are needed.
//
// INSTALL (conf/.tmux.conf)
//   set-hook -g client-focus-in 'run-shell -b "~/.dotfiles/bin/tmux-select-pane-under-mouse-darwin-arm64 #{window_id} #{client_width} #{client_height} #{client_cell_width} #{client_cell_height} --apply"'
// Build: init.sh (swiftc -O). The window id, grid and cell size are passed in
// because tmux expands those formats for free; all fall back to a query.
//
// TERMINALS
//   iTerm2   the window rect is split evenly into the client grid (measured to
//            work with this iTerm profile).
//   Ghostty  the grid starts below the title bar (none in full screen) and the
//            top/left padding; leftover space goes to the bottom and right
//            (window-padding-balance = false). Rows and columns are measured
//            from that origin using tmux's cell size, converted from pixels to
//            points with the display's backing scale. If the window's height
//            fits no known layout (a tab bar, other padding), the click is
//            skipped rather than guessed.
//
// A click on a pane's title line (pane-border-status top or bottom) selects
// that pane. Other divider cells and the status line select nothing.
//
// Dry run unless --apply (or TSPUM_APPLY=1) is given.
//
// Tunables (environment):
//   TSPUM_MAX_CLICK_AGE  seconds; a focus event arriving more than this long
//                        after the last click is treated as a Cmd-Tab /
//                        keyboard app switch and ignored (default 0.8).
//                        Measured real clicks land at 0.12-0.38s.
//   TSPUM_LOG            path to a decision log; unset means no logging.
//   TSPUM_GHOSTTY_TOPS   candidate distances in points from Ghostty's window
//                        top to the first row (default "34 2": a normal
//                        window's 32-point title bar plus window-padding-y = 2,
//                        and a full-screen window's padding alone). The one that
//                        leaves less than a row spare under the grid is used.
//   TSPUM_GHOSTTY_LEFT   points from the left edge to the first column (2).
//   TSPUM_GHOSTTY_BOTTOM bottom padding in points (2).
//   TSPUM_PROBE_LINE     testing only: use this tab-separated measurement
//                        (found secsDown secsMoved topOwner pointerX pointerY
//                        winX winY winW winH scale) instead of the window server.

import CoreGraphics
import Foundation

let env = ProcessInfo.processInfo.environment
let logPath = env["TSPUM_LOG"] ?? ""

func log(_ message: @autoclosure () -> String) {
    guard !logPath.isEmpty else { return }
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    let line = "\(formatter.string(from: Date()))  \(message())\n"
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8))
    }
}

// MARK: - tmux

// Resolved once from PATH: run-shell's environment is the tmux server's.
let tmuxPath: String = {
    for directory in (env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin").split(separator: ":") {
        let candidate = "\(directory)/tmux"
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return "/opt/homebrew/bin/tmux"
}()

// posix_spawn directly: with Foundation's Process, the same run measured ~103ms
// under tmux run-shell against ~39ms with posix_spawn -- slower than the bash
// it replaces.
@discardableResult
func tmux(_ arguments: [String]) -> String? {
    var pipeEnds: [Int32] = [0, 0]
    guard pipe(&pipeEnds) == 0 else { return nil }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_adddup2(&actions, pipeEnds[1], STDOUT_FILENO)
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
    defer { posix_spawn_file_actions_destroy(&actions) }

    let argv: [UnsafeMutablePointer<CChar>?] = ([tmuxPath] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var child: pid_t = 0
    let spawned = posix_spawn(&child, tmuxPath, &actions, nil, argv, environ)
    close(pipeEnds[1])
    guard spawned == 0 else { close(pipeEnds[0]); return nil }

    var data = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(pipeEnds[0], &chunk, chunk.count)
        if count <= 0 { break }
        data.append(contentsOf: chunk[0..<count])
    }
    close(pipeEnds[0])
    var status: Int32 = 0
    waitpid(child, &status, 0)
    guard status == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Arguments

var positional: [String] = []
var apply = env["TSPUM_APPLY"] == "1"
for argument in CommandLine.arguments.dropFirst() {
    if argument == "--apply" { apply = true } else { positional.append(argument) }
}

/// A tmux format that tmux could not expand arrives as literal "#{...}".
func usable(_ index: Int) -> String? {
    guard index < positional.count else { return nil }
    let value = positional[index]
    return (value.isEmpty || value.contains("#{")) ? nil : value
}

let maxClickAge = Double(env["TSPUM_MAX_CLICK_AGE"] ?? "") ?? 0.8

// MARK: - Window-server measurement

struct Measurement {
    var found = false
    var secsDown = -1.0
    var secsMoved = -1.0
    var topOwner = "?"
    var pointer = CGPoint.zero
    var window = CGRect.zero
    var scale = 1.0
}

// Identify the terminal by BUNDLE ID, not by kCGWindowOwnerName. That name is a
// LaunchServices display name resolved when the process registers with the
// window server; it was observed as "iTerm2" and later as "iTerm" for the same
// untouched bundle after a crash, which silently broke a name match.
let wantedBundleIDs: Set<String> = ["com.googlecode.iterm2", "com.mitchellh.ghostty"]
// Consulted ONLY when the bundle id cannot be resolved (see isTerminal).
let fallbackOwnerNames: Set<String> = ["iTerm", "iTerm2", "Ghostty"]

var bundleIDs: [pid_t: String] = [:]

func bundleID(of pid: pid_t) -> String {
    if let hit = bundleIDs[pid] { return hit }
    var id = ""
    var buffer = [CChar](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
        // Walk up from the executable to the nearest .app wrapper.
        var url = URL(fileURLWithPath: String(cString: buffer))
        while url.pathComponents.count > 1 {
            if url.pathExtension == "app" {
                if let bundle = CFBundleCreate(nil, url as CFURL), let cf = CFBundleGetIdentifier(bundle) {
                    id = cf as String
                }
                break
            }
            url = url.deletingLastPathComponent()
        }
    }
    bundleIDs[pid] = id
    return id
}

// The bundle id is authoritative WHEN WE HAVE IT; the name fallback covers only
// the case where identity is unavailable (proc_pidpath denied, no .app wrapper).
func isTerminal(bundleID id: String, ownerName name: String) -> Bool {
    id.isEmpty ? fallbackOwnerNames.contains(name) : wantedBundleIDs.contains(id)
}

func measureWindowServer() -> Measurement {
    var result = Measurement()
    guard let location = CGEvent(source: nil)?.location else { return result }
    result.pointer = location
    result.secsDown = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    result.secsMoved = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)

    var displayID = CGDirectDisplayID(0)
    var displayCount = UInt32(0)
    if CGGetDisplaysWithPoint(location, 1, &displayID, &displayCount) == .success, displayCount > 0,
       let mode = CGDisplayCopyDisplayMode(displayID), mode.height > 0 {
        result.scale = Double(mode.pixelHeight) / Double(mode.height)
    }

    // One front-to-back pass. topOwner is an OCCLUSION test -- who owns the
    // topmost window under the pointer -- which stays right when another app's
    // window overlaps the terminal. The window used is the LARGEST one of that
    // same app under the pointer: iTerm2 also owns a short strip window stacked
    // above the real one, and full-screen Ghostty a 32-point title strip.
    var topBundleID = ""
    var topIsTerminal = false
    var best: CGRect? = nil
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] {
        for window in list {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let owner = window[kCGWindowOwnerName as String] as? String,
                  let ownerPID = window[kCGWindowOwnerPID as String] as? Int,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.contains(location)
            else { continue }
            let id = bundleID(of: pid_t(ownerPID))
            let isTerm = isTerminal(bundleID: id, ownerName: owner)
            if result.topOwner == "?" {
                result.topOwner = id.isEmpty ? owner : "\(owner)/\(id)"
                topBundleID = id
                topIsTerminal = isTerm
            }
            guard isTerm, id == topBundleID else { continue }
            if best == nil || rect.width * rect.height > best!.width * best!.height { best = rect }
        }
    }
    result.found = best != nil && topIsTerminal
    result.window = best ?? .zero
    return result
}

/// Testing only: the same fields the old probe printed, tab-separated.
func measurementFromLine(_ line: String) -> Measurement {
    let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
    func number(_ index: Int) -> Double { index < fields.count ? Double(fields[index]) ?? 0 : 0 }
    var result = Measurement()
    result.found = fields.first == "1"
    result.secsDown = number(1)
    result.secsMoved = number(2)
    result.topOwner = fields.count > 3 ? fields[3] : "?"
    result.pointer = CGPoint(x: number(4), y: number(5))
    result.window = CGRect(x: number(6), y: number(7), width: number(8), height: number(9))
    result.scale = fields.count > 10 ? number(10) : 1
    return result
}

// MARK: - Decision

let measurement = env["TSPUM_PROBE_LINE"].map(measurementFromLine) ?? measureWindowServer()
let pointerText = "pointer=(\(Int(measurement.pointer.x)),\(Int(measurement.pointer.y)))"

// Guard 1: a supported terminal owns the topmost window under the pointer.
guard measurement.found else {
    log("SKIP not-over-terminal  top='\(measurement.topOwner)' secsDown=\(String(format: "%.2f", measurement.secsDown)) \(pointerText)")
    exit(0)
}
let isGhostty = measurement.topOwner.hasSuffix("/com.mitchellh.ghostty") || measurement.topOwner == "Ghostty"

// Guard 2: the focus event follows a recent click, not a Cmd-Tab.
// NSEvent.pressedMouseButtons cannot serve as the click test: by the time this
// runs (~120ms+ after mouse-down) the button is long released.
guard measurement.secsDown < maxClickAge else {
    log("SKIP stale-click (\(String(format: "%.2f", measurement.secsDown))s >= \(maxClickAge)s, likely Cmd-Tab)  \(pointerText)")
    exit(0)
}

let windowID = usable(0) ?? tmux(["display", "-p", "#{window_id}"]) ?? ""

// The pixel->cell conversion uses the CLIENT grid, which includes the tmux
// status line: pane_top/pane_bottom are measured in that same space.
var columns = Int(usable(1) ?? "") ?? 0
var rows = Int(usable(2) ?? "") ?? 0
var cellWidth = Int(usable(3) ?? "") ?? 0
var cellHeight = Int(usable(4) ?? "") ?? 0
if rows == 0 || columns == 0 || (isGhostty && cellHeight == 0) {
    let parts = (tmux(["display", "-p",
                       "#{client_width} #{client_height} #{client_cell_width} #{client_cell_height}"]) ?? "")
        .split(separator: " ").compactMap { Int($0) }
    if parts.count == 4 { (columns, rows, cellWidth, cellHeight) = (parts[0], parts[1], parts[2], parts[3]) }
}
guard rows > 0, columns > 0 else { log("ABORT could not read client grid"); exit(0) }

let window = measurement.window
let relX = Double(measurement.pointer.x - window.origin.x)
let relY = Double(measurement.pointer.y - window.origin.y)
let width = Double(window.width), height = Double(window.height)
let boundsText = "bounds=(\(Int(window.origin.x)),\(Int(window.origin.y)),\(Int(width))x\(Int(height)))"
guard relX >= 0, relX < width, relY >= 0, relY < height else {
    log("SKIP pointer-outside-grid  \(pointerText) \(boundsText)")
    exit(0)
}

var row = 0, column = 0
if isGhostty {
    guard cellHeight > 0, cellWidth > 0 else { log("ABORT could not read client cell size"); exit(0) }
    let scale = measurement.scale > 0 ? measurement.scale : 1
    let cellW = Double(cellWidth) / scale, cellH = Double(cellHeight) / scale
    let left = Double(env["TSPUM_GHOSTTY_LEFT"] ?? "") ?? 2
    let bottom = Double(env["TSPUM_GHOSTTY_BOTTOM"] ?? "") ?? 2
    let tops = (env["TSPUM_GHOSTTY_TOPS"] ?? "34 2").split(separator: " ").compactMap { Double($0) }
    // The right top offset leaves less than one row spare under the last row.
    // Exactly one must fit; otherwise skip rather than guess.
    let fitting = tops.filter { top in
        let spare = height - top - bottom - Double(rows) * cellH
        return spare >= 0 && spare < cellH
    }
    guard fitting.count == 1 else {
        log("SKIP layout-mismatch (\(fitting.count)-fits of TSPUM_GHOSTTY_TOPS)  \(boundsText) grid=\(columns)x\(rows) cell=\(cellWidth)x\(cellHeight)px scale=\(scale)")
        exit(0)
    }
    let rowPosition = (relY - fitting[0]) / cellH
    let columnPosition = (relX - left) / cellW
    guard rowPosition >= 0, rowPosition < Double(rows), columnPosition >= 0, columnPosition < Double(columns) else {
        log("SKIP pointer-outside-grid  \(pointerText) \(boundsText) terminal=ghostty")
        exit(0)
    }
    row = Int(rowPosition)
    column = Int(columnPosition)
} else {
    row = Int(relY / (height / Double(rows)))
    column = Int(relX / (width / Double(columns)))
}

// One call for the pane list, the active pane, and where titles are drawn.
let paneList = tmux(["list-panes", "-t", windowID, "-F",
                     "#{pane_active} #{pane_id} #{pane_top} #{pane_bottom} #{pane_left} #{pane_right} #{pane-border-status}"]) ?? ""
var active = "", target = "", labeled = ""
for line in paneList.split(separator: "\n") {
    let fields = line.split(separator: " ").map(String.init)
    guard fields.count >= 7, let top = Int(fields[2]), let bottomRow = Int(fields[3]),
          let leftColumn = Int(fields[4]), let rightColumn = Int(fields[5]) else { continue }
    if fields[0] == "1" { active = fields[1] }
    guard column >= leftColumn, column <= rightColumn else { continue }
    if row >= top, row <= bottomRow {
        target = fields[1]
    } else if (fields[6] == "bottom" && row == bottomRow + 1) || (fields[6] == "top" && row == top - 1) {
        labeled = fields[1]  // the border line that shows this pane's title
    }
}
if target.isEmpty { target = labeled }

// Act first, log after.
var acted = false
if !target.isEmpty, target != active, apply {
    tmux(["select-pane", "-t", target])
    acted = true
}

let context = "row=\(row) col=\(column) top='\(measurement.topOwner)' secsDown=\(String(format: "%.2f", measurement.secsDown)) secsMoved=\(String(format: "%.2f", measurement.secsMoved)) grid=\(columns)x\(rows) active=\(active) \(pointerText) win=\(windowID)"
if target.isEmpty {
    log("SKIP no-pane-at-row (divider or status line)  \(context)")
} else if target == active {
    log("NOOP already-active \(target)  \(context)")
} else if acted {
    log("APPLIED select-pane \(active) -> \(target)  \(context)")
} else {
    log("DRY-RUN would select \(active) -> \(target)  \(context)")
}
