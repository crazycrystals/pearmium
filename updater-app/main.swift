// Pearmium Updater - macOS LaunchAgent / UserNotifications front end for pear-updater.sh.
//
// Modes:
//   --scheduled          run pear-updater.sh once (default LaunchAgent mode)
//   --notify --kind K --title T --body B [--version V] [--app PATH]
//   --status             print UNUserNotificationCenter authorization state
//   --setup              request notification authorization
//   --restart-and-update [--app PATH] [--version V]
//   --install-after-exit --pid N [--app PATH] [--version V] -- ARGS...
//   (no args)            launched via notification click
//
// --notify exit codes: 0 = posted, 77 = denied by user, else fallback to osascript.

import AppKit
import Darwin
import UserNotifications

// MARK: - Paths and constants

// PEAR_LOCAL_DIR / PEAR_NOTIFY_LOG_ONLY are test-only hooks; gate them behind
// DEBUG so production builds cannot be redirected via environment variables.
#if DEBUG
let localDir = ProcessInfo.processInfo.environment["PEAR_LOCAL_DIR"]
  ?? NSHomeDirectory() + "/Library/Application Support/PearChromium"
let notifyLogOnly = ProcessInfo.processInfo.environment["PEAR_NOTIFY_LOG_ONLY"] == "1"
#else
let localDir = NSHomeDirectory() + "/Library/Application Support/PearChromium"
let notifyLogOnly = false
#endif
let updaterScript = localDir + "/pear-updater.sh"
let logPath = localDir + "/updater.log"
let deferMark = localDir + "/last-notified-deferred"
let selfExe = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
let defaultApp = "/Applications/Pearmium.app"

// launchd hands us the plist's PATH; LaunchServices, which starts us for a
// click, hands us the bare system one without Homebrew. pear-updater.sh needs
// zstd from /opt/homebrew/bin, so a click-started install would fail at
// extraction. Always set it.
let updaterPATH = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

let categoryUpdate = "PEARMIUM_UPDATE_READY"
let actionRestart = "PEARMIUM_RESTART_UPDATE"
let actionLater = "PEARMIUM_LATER"

// Shared with pear-updater.sh (see its header).
let exitDeferred: Int32 = 75
let exitLocked: Int32 = 73
let exitDenied: Int32 = 77

// MARK: - Logging (into the same updater.log as the script)

let stderrIsTTY = isatty(STDERR_FILENO) != 0

func logLine(_ prefix: String, _ message: String) {
  let line = "\(prefix) [Pearmium Updater] \(message)\n"
  // O_APPEND, so lines from this process and from pear-updater.sh (whose
  // output is also appended here) interleave whole rather than overwrite.
  let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
  if fd >= 0 {
    _ = line.withCString { write(fd, $0, strlen($0)) }
    close(fd)
  }
  // Only echo to an interactive terminal. When pear-updater.sh runs us, our
  // stderr IS the log, and echoing would write every line twice.
  if stderrIsTTY { FileHandle.standardError.write(line.data(using: .utf8)!) }
}
func say(_ message: String) { logLine("\u{1B}[1;32m==>\u{1B}[0m", message) }
func warn(_ message: String) { logLine("\u{1B}[1;33m[!]\u{1B}[0m", message) }

// MARK: - Arguments

struct Options {
  var mode = ""
  var kind = ""
  var title = ""
  var body = ""
  var version: String?
  var app: String?
  var pid: pid_t?
  // Everything after "--": the arguments the browser relaunches itself with.
  var relaunchArgs: [String] = []
}

let usage = """
  usage: Pearmium Updater --scheduled
         Pearmium Updater --notify --kind KIND --title TITLE --body BODY [--version V] [--app PATH]
         Pearmium Updater --status | --setup
         Pearmium Updater --restart-and-update [--app PATH] [--version V]
         Pearmium Updater --install-after-exit --pid N [--app PATH] [--version V] -- ARGS...

  """

func parseOptions(_ raw: [String]) -> Options? {
  // LaunchServices may add -psn_0_NNN; it is not ours.
  let args = raw.filter { !$0.hasPrefix("-psn_") }
  var o = Options()
  var i = 0
  func value() -> String? {
    i += 1
    return i < args.count ? args[i] : nil
  }
  while i < args.count {
    switch args[i] {
    case "--scheduled", "--notify", "--status", "--setup", "--restart-and-update", "--install-after-exit", "--help":
      if !o.mode.isEmpty { return nil }
      o.mode = args[i]
    case "--pid":
      guard let v = value(), let pid = pid_t(v), pid > 1 else { return nil }
      o.pid = pid
    case "--":
      o.relaunchArgs = Array(args[(i + 1)...])
      i = args.count
      continue
    case "--kind":
      guard let v = value() else { return nil }
      o.kind = v
    case "--title":
      guard let v = value() else { return nil }
      o.title = v
    case "--body":
      guard let v = value() else { return nil }
      o.body = v
    case "--version":
      guard let v = value() else { return nil }
      o.version = v.isEmpty ? nil : v
    case "--app":
      guard let v = value() else { return nil }
      o.app = v.isEmpty ? nil : v
    default:
      return nil
    }
    i += 1
  }
  return o
}

// MARK: - Notifications

// The update-* family share one identifier, so each replaces the last in
// Notification Center instead of stacking: ready -> updating -> installed.
func notificationIdentifier(_ kind: String) -> String {
  switch kind {
  case "update-ready", "updating", "installed", "rollback": return "pearmium.update"
  default: return "pearmium." + kind
  }
}

func registerCategories(_ center: UNUserNotificationCenter) {
  // No .foreground option: the action is handled without bringing anything to
  // the front, which is right for an app with no windows.
  let restart = UNNotificationAction(identifier: actionRestart, title: "Restart & Update", options: [])
  let later = UNNotificationAction(identifier: actionLater, title: "Later", options: [])
  // .customDismissAction: closing the alert reports back, so it counts as Later.
  let category = UNNotificationCategory(identifier: categoryUpdate, actions: [restart, later],
                                        intentIdentifiers: [], options: [.customDismissAction])
  center.setNotificationCategories([category])
}

enum PostResult {
  case posted
  case denied
  case failed(String)
}

// Synchronous on purpose: --notify must not exit before the post completes, and
// the restart flow runs off the main thread. Completion handlers arrive on a
// private queue, so blocking the calling thread on a semaphore is safe.
func post(kind: String, title: String, body: String, version: String?, app: String?,
          timeout: TimeInterval = 15) -> PostResult {
  if notifyLogOnly {
    say("notification (log only) [\(kind)] \(title) - \(body)")
    return .posted
  }
  let center = UNUserNotificationCenter.current()
  registerCategories(center)
  let done = DispatchSemaphore(value: 0)

  var status = UNAuthorizationStatus.notDetermined
  center.getNotificationSettings { settings in
    status = settings.authorizationStatus
    done.signal()
  }
  guard done.wait(timeout: .now() + 5) == .success else { return .failed("reading notification settings timed out") }
  if status == .denied { return .denied }
  if status == .notDetermined {
    // Normally answered once, at setup (09-setup-autoupdate.sh --setup). If
    // nobody answers in time this one falls back to osascript; the prompt stays.
    var granted = false
    center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
      granted = ok
      done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success else { return .failed("the permission prompt was not answered") }
    if !granted { return .denied }
  }

  let content = UNMutableNotificationContent()
  content.title = title
  content.body = body
  var info: [String: String] = ["kind": kind]
  if let version = version { info["version"] = version }
  if let app = app { info["app"] = app }
  content.userInfo = info
  switch kind {
  case "update-ready":
    content.categoryIdentifier = categoryUpdate
    content.sound = .default
  case "updating", "installed", "setup":
    break  // progress and good news: silent
  default:
    content.sound = .default
  }

  var failure: Error?
  let request = UNNotificationRequest(identifier: notificationIdentifier(kind), content: content, trigger: nil)
  center.add(request) { error in
    failure = error
    done.signal()
  }
  guard done.wait(timeout: .now() + timeout) == .success else { return .failed("posting timed out") }
  if let failure = failure { return .failed(failure.localizedDescription) }
  return .posted
}

func clearProgress() {
  if notifyLogOnly { return }
  UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["pearmium.update"])
}

func statusLine() -> String {
  let done = DispatchSemaphore(value: 0)
  var line = "authorization=unknown"
  UNUserNotificationCenter.current().getNotificationSettings { s in
    let auth: String
    switch s.authorizationStatus {
    case .notDetermined: auth = "not-determined"
    case .denied: auth = "denied"
    case .authorized: auth = "authorized"
    case .provisional: auth = "provisional"
    default: auth = "other(\(s.authorizationStatus.rawValue))"
    }
    let style: String
    switch s.alertStyle {
    case .alert: style = "alerts"
    case .banner: style = "banners"
    case .none: style = "none"
    @unknown default: style = "other"
    }
    line = "authorization=\(auth) style=\(style) sound=\(s.soundSetting == .enabled ? "on" : "off")"
    done.signal()
  }
  _ = done.wait(timeout: .now() + 5)
  return line
}

// MARK: - Running pear-updater.sh

func isSafeOwnedDir(_ path: String) -> Bool {
  var st = stat()
  guard lstat(path, &st) == 0,
        (st.st_mode & S_IFMT) == S_IFDIR,
        st.st_uid == getuid() || st.st_uid == 0,
        (st.st_mode & 0o022) == 0 else {
    return false
  }
  return true
}

func runUpdater(_ extra: [String: String]) -> Int32 {
  // Verify localDir and every parent up to HOME is a real, non-group/world-writable dir.
  var curDir = localDir
  let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
  while true {
    guard isSafeOwnedDir(curDir) else {
      warn("refusing unsafe updater directory or parent (symlink, wrong owner, or group/world-writable): \(curDir)")
      return 1
    }
    if curDir == homeDir || curDir == "/" || curDir.isEmpty { break }
    let parent = (curDir as NSString).deletingLastPathComponent
    if parent == curDir { break }
    curDir = parent
  }
  var st = stat()
  guard lstat(updaterScript, &st) == 0,
        (st.st_mode & S_IFMT) == S_IFREG,
        st.st_uid == getuid() || st.st_uid == 0,
        (st.st_mode & 0o022) == 0 else {
    warn("refusing unsafe pear-updater.sh (symlink, wrong owner, or group/world-writable)")
    return 1
  }
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/bash")
  p.arguments = [updaterScript]
  let inherited = ProcessInfo.processInfo.environment
  var env: [String: String] = [:]
  for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE"] {
    if let val = inherited[key] { env[key] = val }
  }
  if let td = inherited["TMPDIR"], isSafeOwnedDir(td) {
    env["TMPDIR"] = td
  }
  env["PATH"] = updaterPATH
  env["PEAR_NOTIFIER"] = selfExe
  for (key, value) in extra { env[key] = value }
  p.environment = env
  p.standardInput = FileHandle.nullDevice
  do {
    try p.run()
  } catch {
    warn("cannot start pear-updater.sh: \(error.localizedDescription)")
    return 1
  }
  p.waitUntilExit()
  if p.terminationReason == .uncaughtSignal {
    warn("pear-updater.sh was killed by signal \(p.terminationStatus)")
    return 128 + p.terminationStatus
  }
  return p.terminationStatus
}

// MARK: - The browser: find it, quit it, wait for it, reopen it

func resolved(_ path: String) -> String {
  URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

// For comparing with proc_pidpath(), which reports the kernel's path. NOT
// resolved(): resolvingSymlinksInPath strips a leading /private, so under /var
// or /tmp it gives /var/... while the kernel says /private/var/... and nothing
// ever matches (measured). Harmless for /Applications, fatal for any sandbox.
func kernelPath(_ path: String) -> String {
  guard let real = realpath(path, nil) else { return resolved(path) }
  defer { free(real) }
  return String(cString: real)
}

// Verify the target is a real app bundle on disk AND satisfies our pinned
// designated requirement before quitting or relaunching it.
func sanitizedAppPath(_ raw: String) -> String? {
  guard raw.hasPrefix("/"), raw.hasSuffix(".app"), !raw.contains("/../"), !raw.contains("\n") else { return nil }
  let realRaw = kernelPath(raw)
  guard !realRaw.isEmpty, raw == realRaw,
        realRaw.hasPrefix("/"), realRaw.hasSuffix(".app"),
        !realRaw.contains("/../"), !realRaw.contains("\n") else { return nil }
  var st = stat()
  guard lstat(realRaw, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
  // Pin the designated requirement directly in the signed binary rather than
  // trusting the user-writable csreq file on disk, and verify deeply.
  let pinnedReq = "=identifier \"org.chromium.Chromium\" and certificate leaf = H\"26f714531624b1b35f859bfc19188c2ece6608c8\""
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
  p.arguments = ["--verify", "--deep", "--strict", "-R", pinnedReq, raw]
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  do {
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
  } catch {
    return nil
  }
  return raw
}

func installedVersion(_ appPath: String) -> String? {
  // Not Bundle(path:): it caches, and would report the old version after a swap.
  NSDictionary(contentsOfFile: appPath + "/Contents/Info.plist")?["CFBundleShortVersionString"] as? String
}

// Match by bundle path rather than bundle ID (shared with org.chromium.Chromium).
func runningInstances(_ appPath: String) -> [NSRunningApplication] {
  let want = resolved(appPath)
  return NSWorkspace.shared.runningApplications.filter { app in
    guard let url = app.bundleURL else { return false }
    return url.resolvingSymlinksInPath().path == want
  }
}

// Every process executing from inside the bundle: the browser AND its helpers
// (renderers, GPU, crashpad), which are not NSRunningApplications.
func processes(under appPath: String) -> [pid_t] {
  let prefix = kernelPath(appPath) + "/"
  let count = proc_listallpids(nil, 0)
  guard count > 0 else { return [] }
  var pids = [pid_t](repeating: 0, count: Int(count) * 2)
  let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
  guard got > 0 else { return [] }
  var found: [pid_t] = []
  var buffer = [CChar](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
  for pid in pids.prefix(Int(got)) where pid > 0 {
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0, String(cString: buffer).hasPrefix(prefix) {
      found.append(pid)
    }
  }
  return found
}

func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  repeat {
    if condition() { return true }
    Thread.sleep(forTimeInterval: 0.5)
  } while Date() < deadline
  return condition()
}

enum QuitResult {
  case notRunning
  case quit
  case refused
  case stillRunning
}

// Graceful Cmd-Q-equivalent Apple Event quit (avoid SIGTERM on active profile).
func quit(_ appPath: String, timeout: TimeInterval) -> QuitResult {
  let apps = runningInstances(appPath)
  if apps.isEmpty { return .notRunning }
  for app in apps {
    say("asking \(app.localizedName ?? appPath) (pid \(app.processIdentifier)) to quit")
    if !app.terminate() {
      warn("the quit request was not delivered (pid \(app.processIdentifier)) - Automation permission denied?")
      return .refused
    }
  }
  return waitUntil(timeout, { runningInstances(appPath).isEmpty }) ? .quit : .stillRunning
}

// --restore-last-session is what Chromium's own restart-after-upgrade path
// uses: windows and tabs come back even when "Continue where you left off" is
// not the startup setting. A browser-initiated relaunch passes its own
// arguments instead (they carry --restart, which does the same job).
func relaunch(_ appPath: String, arguments: [String] = ["--restore-last-session"]) {
  // MAC-11: re-verify the bundle signature and pinned designated requirement
  // immediately before launch (closes the TOCTOU window after swap/check).
  guard let verifiedApp = sanitizedAppPath(appPath) else {
    warn("refusing to relaunch '\(appPath)': bundle failed pre-launch signature verification")
    return
  }
  let config = NSWorkspace.OpenConfiguration()
  config.arguments = arguments
  config.activates = true
  config.addsToRecentItems = false
  let shown = arguments.isEmpty ? "no arguments" : arguments.joined(separator: " ")
  let done = DispatchSemaphore(value: 0)
  var failure: String?
  NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: verifiedApp), configuration: config) { app, error in
    if let error = error {
      failure = error.localizedDescription
    } else {
      say("reopened \(verifiedApp) (pid \(app?.processIdentifier ?? -1)) with \(shown)")
    }
    done.signal()
  }
  if done.wait(timeout: .now() + 60) == .timedOut { failure = "timed out" }
  if let failure = failure {
    warn("could not reopen \(verifiedApp) through LaunchServices (\(failure)) - trying open(1)")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", verifiedApp] + (arguments.isEmpty ? [] : ["--args"] + arguments)
    try? p.run()
    p.waitUntilExit()
  }
}

// MARK: - Restart & Update

func restartAndUpdate(appPath raw: String, version: String?) {
  guard let appPath = sanitizedAppPath(raw) else {
    warn("refusing to restart '\(raw)': not an app bundle on disk")
    return
  }
  let name = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
  let target = version ?? "the update"
  say("Restart & Update requested: \(appPath) -> \(target)")

  let before = installedVersion(appPath)
  if let version = version, before == version {
    say("\(version) is already installed - nothing to do")
    clearProgress()
    return
  }

  // 1. PREPARE WHILE THE BROWSER IS STILL OPEN. pear-updater.sh fetches (if the
  //    manifest moved on since the notification) and re-verifies everything,
  //    then stops right before the swap (exit 75), so a bad or missing update
  //    never costs the user their open browser.
  _ = post(kind: "updating", title: "Preparing \(name)\(version.map { " " + $0 } ?? "")",
           body: "Checking the update first. \(name) stays open until it is ready.",
           version: version, app: appPath)
  var rc = runUpdater(["PEAR_TRIGGER": "notification", "PEAR_DEFER_EXIT": "\(exitDeferred)",
                       "PEAR_QUIET_DEFER": "1", "PEAR_LOCK_WAIT": "900"])
  switch rc {
  case exitDeferred:
    break  // verified and waiting only for the browser to quit: the normal case
  case 0:
    // Nothing waited on the browser: it was already closed and the update went
    // straight in, or there was nothing to install, or the server was out of
    // reach. Look rather than guess.
    let now = installedVersion(appPath)
    if now != before {
      say("installed \(now ?? "?") while \(name) was not running")
      if runningInstances(appPath).isEmpty { relaunch(appPath) }
    } else {
      warn("nothing was installed (still \(before ?? "none")) - see the pear-updater lines above")
      clearProgress()
      _ = post(kind: "error", title: "\(name) was not updated",
               body: "The update could not be prepared. Click to see the log.", version: version, app: appPath)
    }
    return
  case exitLocked:
    clearProgress()
    _ = post(kind: "error", title: "\(name) was not updated",
             body: "Another update check is still running. Try again in a few minutes.", version: version, app: appPath)
    return
  default:
    // pear-updater.sh has logged why, and posted its own notice if it matters.
    warn("preparing the update failed (rc=\(rc)) - \(name) left running")
    clearProgress()
    return
  }

  // 2. QUIT IT, as Cmd-Q would.
  _ = post(kind: "updating", title: "Restarting \(name)",
           body: "It will reopen in a moment with your windows and tabs.", version: version, app: appPath)
  switch quit(appPath, timeout: 60) {
  case .quit, .notRunning:
    break
  case .refused, .stillRunning:
    // Either we may not send it Apple events, or the quit was cancelled (a
    // download in progress, a page asking to stay). Hand it to the user and
    // finish the job the moment they quit.
    _ = post(kind: "update-ready", title: "Quit \(name) to finish updating",
             body: "\(name) did not quit, so the update is still waiting. Quit it (Cmd-Q) and it will be installed and reopened.",
             version: version, app: appPath)
    say("waiting up to 10 min for \(name) to be quit by hand")
    guard waitUntil(600, { runningInstances(appPath).isEmpty }) else {
      say("\(name) is still running - leaving the update staged for the next reminder")
      return
    }
  }
  // The helpers outlive the main process briefly. The swap would survive them
  // (they hold their inodes), but there is no reason to race them.
  if !waitUntil(20, { processes(under: appPath).isEmpty }) {
    warn("some \(name) helper processes are still exiting - installing anyway")
  }

  // 3. INSTALL. Re-verifies, swaps, smoke-tests, and rolls back on its own.
  rc = runUpdater(["PEAR_TRIGGER": "notification", "PEAR_DEFER_EXIT": "\(exitDeferred)", "PEAR_LOCK_WAIT": "900"])
  let after = installedVersion(appPath)
  if rc == exitDeferred {
    // It looked running again between the quit and the install. Do NOT return
    // here: if that was a false positive the browser would simply stay closed.
    // Fall through to the reopen step, which only acts if nothing is running.
    warn("\(name) looked running again before the install - the update stays staged")
    clearProgress()
  } else if rc == 0 {
    // The prepare run said an install was waiting, so a clean exit means it
    // went in. (Same version before and after is a PEAR_FORCE=1 reinstall.)
    say("installed \(after ?? "?")\(after == before ? " (same version, reinstalled)" : "")")
  } else {
    warn("install run exited \(rc); installed version is \(after ?? "none")")
    clearProgress()
  }

  // 4. REOPEN IT, WHATEVER HAPPENED. We closed it, so we open it again - on the
  //    previous build if the install failed or rolled back.
  if runningInstances(appPath).isEmpty { relaunch(appPath) }
}

// MARK: - Install after the browser relaunches itself

// True once `pid` is no longer a process running from inside the bundle. The
// path check matters: the stock relauncher does a pipe handshake because a pid
// can be reused, and a reused pid is never running our browser's executable.
func browserGone(_ pid: pid_t, appPath: String) -> Bool {
  var buffer = [CChar](repeating: 0, count: 4096)  // PROC_PIDPATHINFO_MAXSIZE
  guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return true }
  return !String(cString: buffer).hasPrefix(kernelPath(appPath) + "/")
}

// Relaunch hand-off from pearmium-staged-update-relaunch-mac.patch.
func installAfterExit(appPath raw: String, pid: pid_t, version: String?, relaunchArgs: [String]) {
  guard let appPath = sanitizedAppPath(raw) else {
    warn("refusing to install for '\(raw)': not an app bundle on disk")
    return
  }
  let name = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
  say("\(name) (pid \(pid)) is relaunching and handed over the install of \(version ?? "the staged update")")

  // 1. WAIT FOR IT TO EXIT. Normally a second or two. If it is still there after
  //    two minutes something else is going on, and installing under a running
  //    browser is exactly what the deferral exists to prevent.
  guard waitUntil(120, { browserGone(pid, appPath: appPath) }) else {
    warn("\(name) (pid \(pid)) did not exit within 2 min - not installing; the update stays staged")
    return
  }
  if !waitUntil(20, { processes(under: appPath).isEmpty }) {
    warn("some \(name) helper processes are still exiting - installing anyway")
  }

  // 2. INSTALL. Re-verifies, swaps, smoke-tests and rolls back on its own, and
  //    posts "updated" or the reason it did not.
  _ = post(kind: "updating", title: "Updating \(name)\(version.map { " to " + $0 } ?? "")",
           body: "It will reopen in a moment with your windows and tabs.", version: version, app: appPath)
  let before = installedVersion(appPath)
  let rc = runUpdater(["PEAR_TRIGGER": "browser-relaunch", "PEAR_DEFER_EXIT": "\(exitDeferred)",
                       "PEAR_LOCK_WAIT": "900"])
  let after = installedVersion(appPath)
  switch rc {
  case exitDeferred:
    // Running again already: it was reopened by hand in the meantime.
    warn("\(name) was running again before the install - the update stays staged")
    clearProgress()
  case 0 where after != before:
    say("installed \(after ?? "?") (was \(before ?? "none"))")
  case 0:
    // Restarted, but nothing went in: the marker was stale, or the server was out
    // of reach. pear-updater.sh logged which. Say so rather than look updated.
    warn("nothing was installed (still \(before ?? "none")) - see the pear-updater lines above")
    clearProgress()
    _ = post(kind: "error", title: "\(name) restarted without updating",
             body: "The update could not be installed this time. Click to see the log.", version: version, app: appPath)
  default:
    warn("install run exited \(rc); installed version is \(after ?? "none")")
    clearProgress()
  }

  // 3. REOPEN IT, WHATEVER HAPPENED - on the previous build if the install
  //    failed or rolled back. The user asked for a relaunch, so they get one.
  if runningInstances(appPath).isEmpty {
    let safeArgs = relaunchArgs.filter { arg in
      if arg == "--restore-last-session" || arg == "--restart" ||
         arg == "--guest" || arg == "--incognito" {
        return true
      }
      if arg.hasPrefix("--profile-directory=") {
        let val = String(arg.dropFirst("--profile-directory=".count))
        return !val.isEmpty && val.count <= 64 && !val.contains("..") &&
          val.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39) ||
            (sc.value >= 0x41 && sc.value <= 0x5A) ||
            (sc.value >= 0x61 && sc.value <= 0x7A) ||
            sc == "." || sc == "_" || sc == "-" || sc == " "
          }
      }
      return false
    }
    relaunch(appPath, arguments: safeArgs.isEmpty ? ["--restore-last-session"] : safeArgs)
  }
}

func snooze(_ version: String?) {
  guard let version = version,
        !version.contains("\t"), !version.contains("\n"), !version.contains("\r") else { return }
  // Same marker pear-updater.sh writes when it reminds: "<version>\t<epoch>".
  let line = "\(version)\t\(Int(Date().timeIntervalSince1970))"
  do {
    try line.write(toFile: deferMark, atomically: true, encoding: .utf8)
    say("Later: the next reminder about \(version) is postponed")
  } catch {
    warn("could not record Later: \(error.localizedDescription)")
  }
}

func handle(kind: String, action: String, version: String?, app: String?) {
  switch kind {
  case "update-ready":
    switch action {
    case actionRestart, UNNotificationDefaultActionIdentifier:
      restartAndUpdate(appPath: app ?? defaultApp, version: version)
    case actionLater, UNNotificationDismissActionIdentifier:
      snooze(version)
    default:
      break
    }
  case "updating", "installed", "setup":
    break  // informational
  default:
    // Problems: a click shows the log, which says what happened.
    if action == UNNotificationDefaultActionIdentifier {
      NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }
  }
}

// MARK: - AppKit side

let work = DispatchQueue(label: "pearmium.updater.work")

final class Controller: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  enum Job {
    case click
    case setup
    case restart(app: String, version: String?)
    case installAfterExit(app: String, pid: pid_t, version: String?, args: [String])
  }

  let job: Job
  var busy = false
  var idle: DispatchWorkItem?

  init(job: Job) { self.job = job }

  func applicationDidFinishLaunching(_ notification: Notification) {
    switch job {
    case .click:
      // macOS started us for a click; the response arrives through the
      // delegate. If none does (say, a double-click in Finder), leave.
      let item = DispatchWorkItem { [weak self] in
        if self?.busy == false { NSApp.terminate(nil) }
      }
      idle = item
      DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: item)
    case .setup:
      busy = true
      work.async {
        runSetup()
        self.finish()
      }
    case let .restart(app, version):
      busy = true
      work.async {
        restartAndUpdate(appPath: app, version: version)
        self.finish()
      }
    case let .installAfterExit(app, pid, version, args):
      busy = true
      work.async {
        installAfterExit(appPath: app, pid: pid, version: version, relaunchArgs: args)
        self.finish()
      }
    }
  }

  func finish() {
    DispatchQueue.main.async { NSApp.terminate(nil) }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler completionHandler: @escaping () -> Void) {
    let info = response.notification.request.content.userInfo
    let kind = info["kind"] as? String ?? ""
    let version = info["version"] as? String
    let app = info["app"] as? String
    let action = response.actionIdentifier
    completionHandler()
    DispatchQueue.main.async {
      self.idle?.cancel()
      guard !self.busy else {
        say("already busy - ignoring another click (\(kind), \(action))")
        return
      }
      self.busy = true
      work.async {
        handle(kind: kind, action: action, version: version, app: app)
        self.finish()
      }
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    completionHandler([.banner, .list, .sound])
  }
}

// Run by 09-setup-autoupdate.sh through `open -W`, so that it is THIS app asking.
func runSetup() {
  let center = UNUserNotificationCenter.current()
  registerCategories(center)
  let done = DispatchSemaphore(value: 0)
  var granted = false
  var detail = ""
  center.requestAuthorization(options: [.alert, .sound]) { ok, error in
    granted = ok
    detail = error?.localizedDescription ?? ""
    done.signal()
  }
  guard done.wait(timeout: .now() + 180) == .success else {
    warn("setup: the notification permission prompt was not answered within 3 minutes")
    return
  }
  if granted {
    say("setup: notifications allowed (\(statusLine()))")
    _ = post(kind: "setup", title: "Pearmium Updater is set up",
             body: "When a Pearmium update is ready you will be told here, and can install it with one click.",
             version: nil, app: nil)
  } else {
    warn("setup: notifications were not allowed \(detail) - updates will fall back to plain notices")
  }
}

// MARK: - Entry point

guard let opts = parseOptions(Array(CommandLine.arguments.dropFirst())) else {
  FileHandle.standardError.write(usage.data(using: .utf8)!)
  exit(64)
}

switch opts.mode {
case "--help":
  print(usage, terminator: "")
  exit(0)
case "--scheduled":
  let rc = runUpdater(["PEAR_TRIGGER": "scheduled"])
  exit(rc == exitDeferred || rc == exitLocked ? 0 : rc)
case "--notify":
  guard !opts.kind.isEmpty, !opts.title.isEmpty else {
    FileHandle.standardError.write(usage.data(using: .utf8)!)
    exit(64)
  }
  switch post(kind: opts.kind, title: opts.title, body: opts.body, version: opts.version, app: opts.app) {
  case .posted:
    exit(0)
  case .denied:
    exit(exitDenied)
  case let .failed(why):
    warn("could not post a notification: \(why)")
    exit(70)
  }
case "--status":
  print(statusLine())
  exit(0)
default:
  break  // the AppKit modes below
}

let job: Controller.Job
switch opts.mode {
case "--setup": job = .setup
case "--restart-and-update": job = .restart(app: opts.app ?? defaultApp, version: opts.version)
case "--install-after-exit":
  guard let pid = opts.pid else {
    FileHandle.standardError.write(usage.data(using: .utf8)!)
    exit(64)
  }
  job = .installAfterExit(app: opts.app ?? defaultApp, pid: pid, version: opts.version, args: opts.relaunchArgs)
default: job = .click
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let controller = Controller(job: job)
application.delegate = controller
// Before run(): when a click is what launched us, its response is delivered
// during launch, and a delegate set any later misses it.
UNUserNotificationCenter.current().delegate = controller
application.run()
