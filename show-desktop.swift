// 윈도우 Win+D처럼: 누르면 마우스 커서가 있는 모니터에 창이 떠 있는 앱을 숨기고, 다시 누르면 그 모니터에서 숨겼던 앱을 되돌린다.
// 다른 모니터에만 창이 있는 앱은 건드리지 않는다. 다만 맥의 hide()는 앱 단위라, 한 앱의 창이 두 모니터에 걸쳐 있으면 반대쪽 창도 함께 숨는다.
// 상태(~/.local/share/show-desktop/): 공유 = refuse.txt, show-desktop.lock, last.log
//   모니터별 = displays/<모니터 UUID>/ 아래의 hidden.txt, hidden-pids.txt, finder-windows.txt, gemini-minichat
//   (예전 판이 루트에 남긴 이 4개는 처음 실행 때 지금 모니터 폴더로 옮겨 되돌릴 수 있게 한다)
//   hidden.txt         이번에 숨긴 앱의 번들 id(첫 줄 = 숨기기 전 맨 앞 앱). Finder는 맨 앞일 때만 적는다(Finder는 숨기지 않고 창만 최소화).
//   hidden-pids.txt    이번에 숨긴 프로세스 pid(첫 줄 = 맨 앞 앱의 pid). 같은 번들 id가 여럿(예: 크롬 두 개)일 때 숨긴 것만 되돌린다.
//   finder-windows.txt 최소화한 Finder 창 id
//   gemini-minichat    숨길 때 Gemini가 미니 채팅이었음
//   refuse.txt         숨기기를 거절한 앱(바탕화면 상태 판단에서 뺌). 다음에 숨기기에 성공하면 빠진다.
//   show-desktop.lock  연타로 두 실행이 겹치지 않게 거는 잠금
//   last.log           마지막 실행 한 줄(되돌릴 때 맨 앞 앱을 어떻게 올렸는지, 손쉬운 사용 권한 여부)
// 시험: show-desktop --selftest (창을 건드리지 않는 순수 논리와 잠금만 확인)
import AppKit

let finderID = "com.apple.finder"
let geminiID = "com.google.GeminiMacOS"

// ---- 창을 건드리지 않는 순수 논리 ----

/// 숨길 목록: Finder를 뺀 보이는 앱 전부(맨 앞 앱이 먼저). Finder는 맨 앞일 때만 첫 줄에 적는다(되돌릴 때 Finder를 앞으로).
/// 같은 번들 id는 한 줄만, pid는 모두. 맨 앞 앱의 pid가 pids의 첫 값.
func plan(front: (String, pid_t)?, visible: [(String, pid_t)]) -> (ids: [String], pids: [pid_t], hide: [pid_t]) {
  var ids: [String] = [], pids: [pid_t] = [], hide: [pid_t] = []
  if let (f, p) = front, visible.contains(where: { $0.1 == p }) { ids.append(f); pids.append(p); if f != finderID { hide.append(p) } }
  for (b, p) in visible where b != finderID && !pids.contains(p) {
    if !ids.contains(b) { ids.append(b) }
    pids.append(p); hide.append(p)
  }
  return (ids, pids, hide)
}

/// 되돌릴 pid: 저장한 pid 가운데 아직 같은 번들 id로 떠 있는 것. 그 번들 id의 pid가 하나도 남지 않았으면(재시작 등) 첫 프로세스.
func restoreTargets(ids: [String], pids: [pid_t], running: [(String, pid_t)]) -> [pid_t] {
  var out: [pid_t] = []
  for id in ids.reversed() {
    let same = running.filter { $0.0 == id }
    let mine = same.filter { pids.contains($0.1) }
    for (_, p) in (mine.isEmpty ? Array(same.prefix(1)) : mine) where !out.contains(p) { out.append(p) }
  }
  return out
}

/// 거절 목록 갱신: 이번에 숨기기에 성공한 앱은 빼고, hide() 뒤에도 숨겨지지 않았고 창이 남은 앱만 넣는다(늦게 숨겨진 앱은 넣지 않음).
func updateRefuse(_ refuse: Set<String>, hidden: Set<String>, refusedWithWindows: Set<String>) -> Set<String> {
  refuse.subtracting(hidden).union(refusedWithWindows.subtracting([finderID, ""]))
}

/// 상태 파일 읽기: 링크·FIFO 등 일반 파일이 아니거나 64KiB를 넘으면 읽지 않는다(nil).
func readSmall(_ url: URL) -> String? {
  let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
  if fd < 0 { return nil }
  defer { close(fd) }
  var st = stat()
  guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= 65536 else { return nil }
  let cap = Int(st.st_size) + 1
  var buf = [UInt8](repeating: 0, count: cap)
  var total = 0
  while total < cap {
    let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, cap - total) }
    if n <= 0 { break }
    total += n
  }
  if total > 65536 { return nil }
  return String(decoding: buf[0..<total], as: UTF8.self)
}

func lines(_ url: URL) -> [String] {
  (readSmall(url) ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

/// finder-windows.txt의 창 id: 쉼표·줄바꿈으로 나눠 정수만 통과(AppleScript에 문자열을 끼워 넣지 않기 위해).
func parseFinderWindowIDs(_ text: String) -> [Int] {
  text.split(whereSeparator: { $0 == "," || $0 == "\n" }).compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

/// 되돌리기 분기인가: 화면에 일반 창이 없고, Gemini 미니 채팅도 떠 있지 않고, 되돌릴 기록(앱 목록 또는 최소화한 Finder 창)이 있을 때.
/// 바탕화면에서 Gemini 미니 채팅(레이어 3)만 열고 누르면 숨기기여야 한다(일반 창 판정은 레이어 0만 본다).
func shouldRestore(hasLayer0Windows: Bool, miniChatShowing: Bool, hasSaved: Bool) -> Bool {
  !hasLayer0Windows && !miniChatShowing && hasSaved
}

/// 외부 명령을 timeout초까지만 기다린다. 넘으면 SIGTERM, 0.2초 뒤에도 살아 있으면 SIGKILL. 실행 실패면 nil.
func runProc(_ exe: String, _ args: [String], timeout: TimeInterval) -> (out: String, status: Int32, killed: Bool)? {
  let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
  let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
  do { try p.run() } catch { return nil }
  var killed = false
  let end = Date().addingTimeInterval(timeout)
  while p.isRunning && Date() < end { usleep(20_000) }
  if p.isRunning {
    killed = true
    p.terminate()
    let grace = Date().addingTimeInterval(0.2)
    while p.isRunning && Date() < grace { usleep(20_000) }
    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
  }
  p.waitUntilExit()
  let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  return (out, p.terminationStatus, killed)
}

/// AppleScript 실행. 값은 문자열로 끼워 넣지 말고 args(스크립트의 on run argv)로 넘긴다. 시간 제한은 늘 있다.
/// "--"(옵션 끝 표시)는 osascript가 먹고 argv로 넘기지 않는다(2026-11-30 확인) → "-e" 같은 값도 옵션이 아니라 값으로 간다.
@discardableResult func osa(_ src: String, args: [String] = [], timeout: TimeInterval = 3) -> String {
  runProc("/usr/bin/osascript", ["-e", src] + (args.isEmpty ? [] : ["--"] + args), timeout: timeout)?.out ?? ""
}

/// 앱이 스스로 앞으로 나오게 하는 AppleScript activate(번들 id는 argv로).
let activateScript = "on run argv\ntell application id (item 1 of argv) to activate\nend run"

/// state 폴더의 잠금. 링크·남의 파일은 거절, 0600. 다른 실행이 쥐고 있으면 wait초까지 기다리다 nil.
func takeLock(_ path: String, wait: TimeInterval) -> Int32? {
  let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
  if fd < 0 { return nil }
  var st = stat()
  if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() { close(fd); return nil }
  if st.st_mode & 0o777 != 0o600 { fchmod(fd, 0o600) }
  let end = Date().addingTimeInterval(wait)
  while flock(fd, LOCK_EX | LOCK_NB) != 0 {
    if Date() >= end { close(fd); return nil }
    usleep(50_000)
  }
  return fd
}

// ---- 모니터 판별(CoreGraphics 전역 좌표: 주 모니터 왼쪽 위가 원점, 아래로 갈수록 Y 증가. 창 목록 kCGWindowBounds와 같은 좌표) ----

typealias Disp = (id: String, bounds: CGRect)

/// 모니터 키를 폴더 이름으로 쓸 수 있게: 영문·숫자·'-'만 남기고(최대 64자), 비면 "default".
func sanitizeDisplayKey(_ s: String) -> String {
  let k = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }).prefix(64))
  return k.isEmpty ? "default" : k
}

/// 점이 속한 모니터. 어느 모니터에도 안 들어가면(경계선 픽셀·반올림) 가장 가까운 모니터. 목록이 비면 nil.
func displayFor(point: CGPoint, displays: [Disp]) -> String? {
  if let d = displays.first(where: { $0.bounds.contains(point) }) { return d.id }
  func dist2(_ r: CGRect) -> CGFloat {
    let x = min(max(point.x, r.minX), r.maxX), y = min(max(point.y, r.minY), r.maxY)
    return (x - point.x) * (x - point.x) + (y - point.y) * (y - point.y)
  }
  return displays.min(by: { dist2($0.bounds) < dist2($1.bounds) })?.id
}

/// 창이 속한 모니터: 겹친 넓이가 가장 큰 모니터. 어느 모니터와도 안 겹치면 창 중심점으로.
func displayForWindow(_ rect: CGRect, displays: [Disp]) -> String? {
  var best: (String, CGFloat)? = nil
  for d in displays {
    let i = rect.intersection(d.bounds)
    guard !i.isNull, i.width > 0, i.height > 0 else { continue }
    let a = i.width * i.height
    if best == nil || a > best!.1 { best = (d.id, a) }
  }
  return best?.0 ?? displayFor(point: CGPoint(x: rect.midX, y: rect.midY), displays: displays)
}

/// 대상 모니터에 일반 창(레이어 0, 50px 이상, 일반 앱)이 있는 pid를 창 순서(앞→뒤) 그대로, 중복 없이. target이 nil이면 모든 모니터.
func pidsOnDisplay(windows: [(pid: pid_t, layer: Int, rect: CGRect)], target: String?, displays: [Disp], regular: Set<pid_t>) -> [pid_t] {
  var out: [pid_t] = []
  for w in windows where w.layer == 0 && regular.contains(w.pid) && w.rect.width >= 50 && w.rect.height >= 50 && !out.contains(w.pid) {
    if let t = target, displayForWindow(w.rect, displays: displays) != t { continue }
    out.append(w.pid)
  }
  return out
}

/// 숨길 후보: 대상 모니터 창 순서대로 숨겨지지 않은 앱, 그리고 extra(미니 채팅인 Gemini). 다른 모니터에만 창이 있거나 창이 없는 앱은 빠진다.
func targetVisible(order: [pid_t], running: [(id: String, pid: pid_t, hidden: Bool)], extra: [pid_t]) -> [(String, pid_t)] {
  var out: [(String, pid_t)] = []
  for p in order + extra where !out.contains(where: { $0.1 == p }) {
    if let a = running.first(where: { $0.pid == p }), !a.hidden { out.append((a.id, p)) }
  }
  return out
}

func selftest() -> Int32 {
  var fails = 0
  func check(_ ok: Bool, _ name: String) { print((ok ? "ok   " : "FAIL ") + name); if !ok { fails += 1 } }
  // 기본 흐름: 맨 앞 cmux, 크롬 두 개(둘 다 보임), Finder, Gemini
  let v: [(String, pid_t)] = [("com.google.Chrome", 10), (finderID, 2), ("com.cmuxterm.app", 30), ("com.google.Chrome", 11), (geminiID, 40)]
  let p = plan(front: ("com.cmuxterm.app", 30), visible: v)
  check(p.ids == ["com.cmuxterm.app", "com.google.Chrome", geminiID], "plan: front first, Finder left out, one line per bundle id")
  check(p.pids == [30, 10, 11, 40] && p.hide == [30, 10, 11, 40], "plan: every pid of a bundle id is hidden and recorded, front pid first")
  let pf = plan(front: (finderID, 2), visible: v)
  check(pf.ids.first == finderID && pf.pids.first == 2 && !pf.hide.contains(2), "plan: Finder in front is recorded first but never hidden")
  let hiddenFront = plan(front: ("com.apple.Notes", 50), visible: v)
  check(hiddenFront.ids == ["com.google.Chrome", "com.cmuxterm.app", geminiID] && !hiddenFront.pids.contains(50), "plan: a front app that is not visible is not recorded")
  // 새 앱 흐름: 바탕화면에서 TextEdit 하나만 켜고 숨기기 → 목록은 TextEdit만
  let n = plan(front: ("com.apple.TextEdit", 60), visible: [(finderID, 2), ("com.apple.TextEdit", 60)])
  check(n.ids == ["com.apple.TextEdit"] && n.hide == [60], "plan: new-app flow records only the new app")
  // 되돌리기: 숨긴 크롬(10)만, 숨기지 않았던 크롬(12)은 그대로
  let running: [(String, pid_t)] = [("com.google.Chrome", 10), ("com.google.Chrome", 12), ("com.cmuxterm.app", 30), (geminiID, 41)]
  let r = restoreTargets(ids: ["com.cmuxterm.app", "com.google.Chrome", geminiID], pids: [30, 10, 40], running: running)
  check(r.contains(10) && !r.contains(12), "restore: only the hidden Chrome pid comes back")
  check(r.contains(41), "restore: a restarted app (pid changed) falls back to its first process")
  check(restoreTargets(ids: ["com.google.Chrome"], pids: [], running: running) == [10], "restore: no pid file keeps the old behaviour (first process)")
  // 거절 목록
  check(updateRefuse(["a", "b"], hidden: ["a"], refusedWithWindows: []) == ["b"], "refuse: an app that hid this time is removed")
  check(updateRefuse([], hidden: [], refusedWithWindows: ["c", finderID]) == ["c"], "refuse: only an app that stayed shown with windows is added, never Finder")
  check(updateRefuse(["c"], hidden: ["c"], refusedWithWindows: ["c"]) == ["c"], "refuse: still refusing stays")
  // 잠금
  let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("show-desktop-selftest-\(getpid())")
  try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
  let lp = tmp.appendingPathComponent("show-desktop.lock").path
  if let a = takeLock(lp, wait: 0) {
    check(takeLock(lp, wait: 0.2) == nil, "lock: a second run waits and then gives up while the first holds it")
    var st = stat(); stat(lp, &st)
    check(st.st_mode & 0o777 == 0o600, "lock: mode 0600")
    close(a)
    if let b = takeLock(lp, wait: 0) { check(true, "lock: free again after the first run ends"); close(b) } else { check(false, "lock: free again") }
  } else { check(false, "lock: first take") }
  let target = tmp.appendingPathComponent("target").path
  FileManager.default.createFile(atPath: target, contents: Data("keep".utf8))
  let link = tmp.appendingPathComponent("linked.lock").path
  try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
  check(takeLock(link, wait: 0) == nil, "lock: a symbolic link is refused")
  check((try? String(contentsOfFile: target, encoding: .utf8)) == "keep", "lock: the link target is untouched")
  // 분기 판정
  check(shouldRestore(hasLayer0Windows: false, miniChatShowing: false, hasSaved: true), "branch: desktop with a record restores")
  check(!shouldRestore(hasLayer0Windows: false, miniChatShowing: true, hasSaved: true), "branch: Gemini mini chat alone on the desktop hides instead of restoring")
  check(!shouldRestore(hasLayer0Windows: true, miniChatShowing: false, hasSaved: true), "branch: a normal window hides")
  check(!shouldRestore(hasLayer0Windows: false, miniChatShowing: false, hasSaved: false), "branch: nothing saved hides")
  check(parseFinderWindowIDs("12, 34 ,\n56") == [12, 34, 56], "finder ids: numbers kept")
  check(parseFinderWindowIDs("abc,\"5\",7x, ,end tell\" & quit") == [], "finder ids: anything but a number is dropped")
  // 상태 파일 읽기
  let reg = tmp.appendingPathComponent("hidden.txt")
  try? "a\n\n b \n".write(to: reg, atomically: true, encoding: .utf8)
  check(lines(reg) == ["a", "b"], "lines: a regular file is read")
  let lnk = tmp.appendingPathComponent("linked.txt")
  try? FileManager.default.createSymbolicLink(atPath: lnk.path, withDestinationPath: reg.path)
  check(lines(lnk) == [], "lines: a symbolic link is refused")
  let fifo = tmp.appendingPathComponent("fifo.txt")
  mkfifo(fifo.path, 0o600)
  let t0 = Date()
  check(lines(fifo) == [] && Date().timeIntervalSince(t0) < 1, "lines: a FIFO is refused without blocking")
  let big = tmp.appendingPathComponent("big.txt")
  try? String(repeating: "x", count: 70000).write(to: big, atomically: true, encoding: .utf8)
  check(lines(big) == [], "lines: a file over 64 KiB is refused")
  // 외부 명령(창을 건드리지 않는 AppleScript와 sh만)
  check(osa("on run argv\nreturn item 1 of argv\nend run", args: ["com.example.\" & quit"]) == "com.example.\" & quit", "osa: argv is passed as data, not code")
  let t1 = Date()
  _ = osa("delay 5", timeout: 0.5)
  check(Date().timeIntervalSince(t1) < 2, "osa: a slow script is stopped at its time limit")
  let t2 = Date()
  let r2 = runProc("/bin/sh", ["-c", "trap '' TERM; exec sleep 5"], timeout: 0.3)
  check(r2?.killed == true && Date().timeIntervalSince(t2) < 2, "runProc: a process ignoring SIGTERM is killed (SIGKILL)")
  check(runProc("/nonexistent/tool", [], timeout: 1) == nil, "runProc: a missing program returns nil instead of crashing")
  check(osa("on run argv\nreturn item 1 of argv\nend run", args: ["-e"]) == "-e", "osa: a value that looks like an option (-e) is passed as argv")
  check(osa("on run argv\nreturn (count of argv) as text\nend run", args: ["a", "b"]) == "2", "osa: the -- marker is not passed as an argument")
  // 모니터 판별: 내장(주 모니터) 1512x982, 외장은 왼쪽 1920x1080(위로 98 올라감)
  let ds: [Disp] = [(id: "INT", bounds: CGRect(x: 0, y: 0, width: 1512, height: 982)), (id: "EXT", bounds: CGRect(x: -1920, y: -98, width: 1920, height: 1080))]
  check(displayFor(point: CGPoint(x: 700, y: 500), displays: ds) == "INT", "display: a point inside the built-in display")
  check(displayFor(point: CGPoint(x: -700, y: 500), displays: ds) == "EXT", "display: a point inside the external display")
  check(displayFor(point: CGPoint(x: 0, y: 500), displays: ds) == "INT", "display: the shared edge x=0 belongs to the display that starts there")
  check(displayFor(point: CGPoint(x: 1512, y: 982), displays: ds) == "INT", "display: the far edge (maxX, maxY) falls back to the nearest display")
  check(displayFor(point: CGPoint(x: -3000, y: 500), displays: ds) == "EXT" && displayFor(point: CGPoint(x: 5000, y: 5000), displays: ds) == "INT", "display: points outside every display go to the nearest one")
  check(displayFor(point: .zero, displays: []) == nil, "display: no displays gives nil")
  check(displayForWindow(CGRect(x: -1800, y: 0, width: 800, height: 600), displays: ds) == "EXT", "window: a window only on the external display")
  check(displayForWindow(CGRect(x: 100, y: 100, width: 800, height: 600), displays: ds) == "INT", "window: a window only on the built-in display")
  check(displayForWindow(CGRect(x: -300, y: 100, width: 1000, height: 500), displays: ds) == "INT" && displayForWindow(CGRect(x: -700, y: 100, width: 1000, height: 500), displays: ds) == "EXT", "window: a window across both goes to the larger overlap")
  check(displayForWindow(CGRect(x: 3000, y: 100, width: 200, height: 200), displays: ds) == "INT", "window: a window outside every display uses its center point")
  check(sanitizeDisplayKey("37D8832A-2D66-02CA-B9F7-8F30A301B230") == "37D8832A-2D66-02CA-B9F7-8F30A301B230", "key: a normal UUID is kept")
  check(sanitizeDisplayKey("../foo/bar") == "foobar" && sanitizeDisplayKey("a b\n/c.d") == "abcd", "key: path characters are removed")
  check(sanitizeDisplayKey("") == "default" && sanitizeDisplayKey("/../") == "default", "key: an empty key becomes default")
  // 모니터별 숨기기: 창 순서 = cmux(외장, 맨 앞) → 크롬(내장) → Finder(내장) → 메모(외장) → 크롬 두 번째 창(외장)
  let ws: [(pid: pid_t, layer: Int, rect: CGRect)] = [(30, 0, CGRect(x: -1800, y: 0, width: 900, height: 700)), (10, 0, CGRect(x: 100, y: 50, width: 900, height: 700)),
    (2, 0, CGRect(x: 200, y: 200, width: 600, height: 400)), (50, 0, CGRect(x: -900, y: 100, width: 600, height: 400)), (10, 0, CGRect(x: -1500, y: 300, width: 600, height: 400)),
    (40, 3, CGRect(x: 500, y: 300, width: 400, height: 154)), (70, 0, CGRect(x: 300, y: 300, width: 20, height: 20))]
  let regPids: Set<pid_t> = [2, 10, 30, 40, 50, 70]
  check(pidsOnDisplay(windows: ws, target: "INT", displays: ds, regular: regPids) == [10, 2], "windows: only built-in normal windows, front to back, tiny and floating ones left out")
  check(pidsOnDisplay(windows: ws, target: "EXT", displays: ds, regular: regPids) == [30, 50, 10], "windows: external windows in order (Chrome counts on both)")
  check(pidsOnDisplay(windows: ws, target: nil, displays: ds, regular: regPids) == [30, 10, 2, 50], "windows: no target display means every display")
  let run: [(id: String, pid: pid_t, hidden: Bool)] = [("com.cmuxterm.app", 30, false), ("com.google.Chrome", 10, false), (finderID, 2, false), ("com.apple.Notes", 50, false), (geminiID, 40, false), ("com.apple.TextEdit", 60, false)]
  let tvInt = targetVisible(order: [10, 2], running: run, extra: [])
  let pInt = plan(front: ("com.cmuxterm.app", 30), visible: tvInt)
  check(pInt.ids == ["com.google.Chrome"] && pInt.hide == [10] && !pInt.pids.contains(30), "per-display: front app on the other display is left alone, only this display's apps hide")
  let pExt = plan(front: ("com.cmuxterm.app", 30), visible: targetVisible(order: [30, 50, 10], running: run, extra: []))
  check(pExt.ids == ["com.cmuxterm.app", "com.apple.Notes", "com.google.Chrome"] && pExt.pids.first == 30, "per-display: the front app on this display is recorded first")
  let tvMini = targetVisible(order: [], running: run, extra: [40])
  check(tvMini.map { $0.1 } == [40] && !tvMini.contains { $0.1 == 60 }, "per-display: Gemini mini chat is added, an app with no window is not")
  check(targetVisible(order: [10], running: [("com.google.Chrome", 10, true)], extra: []).isEmpty, "per-display: an already hidden app is not a target")
  for f in [reg, lnk, fifo, big] { try? FileManager.default.trashItem(at: f, resultingItemURL: nil) }
  for f in [lp, link, target] { try? FileManager.default.trashItem(at: URL(fileURLWithPath: f), resultingItemURL: nil) }
  try? FileManager.default.trashItem(at: tmp, resultingItemURL: nil)
  print(fails == 0 ? "selftest OK" : "selftest FAILED \(fails)")
  return fails == 0 ? 0 : 1
}

if CommandLine.arguments.contains("--selftest") { exit(selftest()) }

// ---- 실제 실행 ----

let fm = FileManager.default
let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/show-desktop")
try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
// 빠르게 연타하면 두 실행이 겹쳐 상태 파일이 섞이므로 하나씩만 돈다(앞 실행이 끝나기를 최대 3초 기다림)
guard let lockFd = takeLock(dir.appendingPathComponent("show-desktop.lock").path, wait: 3) else { print("busy"); exit(0) }

// 모니터 목록(CoreGraphics 전역 좌표)과 마우스 커서가 있는 모니터
func activeDisplays() -> [Disp] {
  var n: UInt32 = 0
  guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return [] }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
  guard CGGetActiveDisplayList(n, &ids, &n) == .success else { return [] }
  return ids.prefix(Int(n)).map { id in
    var key = "display-\(id)"
    if let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(), let s = CFUUIDCreateString(nil, u) { key = s as String }
    return (id: sanitizeDisplayKey(key), bounds: CGDisplayBounds(id))
  }
}
let displays = activeDisplays()
let mouse = CGEvent(source: nil)?.location ?? .zero
// 모니터 목록을 못 구하면 nil = 예전처럼 모든 모니터를 대상으로(상태는 displays/default/)
let targetDisplay: String? = displays.isEmpty ? nil : displayFor(point: mouse, displays: displays)
let displayKey = targetDisplay ?? "default"
let displayBounds = displays.first { $0.id == targetDisplay }?.bounds

let sdir = dir.appendingPathComponent("displays").appendingPathComponent(displayKey)
try? fm.createDirectory(at: sdir, withIntermediateDirectories: true)
let stateNames = ["hidden.txt", "hidden-pids.txt", "finder-windows.txt", "gemini-minichat"]
// 예전 판(모든 모니터를 한꺼번에 숨김)이 루트에 남긴 상태: 이 모니터 폴더에 아무것도 없으면 옮겨 와서 이번에 되돌릴 수 있게 한다
if stateNames.allSatisfy({ !fm.fileExists(atPath: sdir.appendingPathComponent($0).path) }) {
  for n in stateNames where fm.fileExists(atPath: dir.appendingPathComponent(n).path) {
    try? fm.moveItem(at: dir.appendingPathComponent(n), to: sdir.appendingPathComponent(n))
  }
}
let state = sdir.appendingPathComponent("hidden.txt")
let pidFile = sdir.appendingPathComponent("hidden-pids.txt")
let finderFile = sdir.appendingPathComponent("finder-windows.txt")
let miniFile = sdir.appendingPathComponent("gemini-minichat")
let refuseFile = dir.appendingPathComponent("refuse.txt")
let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
let saved = lines(state)
var refuse = Set(lines(refuseFile))

/// NSRunningApplication의 isHidden·frontmost 값은 실행 루프가 돌아야 새로 바뀐다. 그래서 기다릴 때 Thread.sleep 대신 실행 루프를 돌린다.
func pump(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

// 화면에 뜬 창 전체(앞→뒤 순서): pid, 층, 위치·크기
func onScreenWindows() -> [(pid: pid_t, layer: Int, rect: CGRect)] {
  let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
  return info.compactMap { w in
    guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
          let bd = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd) else { return nil }
    return (pid, layer, r)
  }
}
let regularPids = Set(apps.map { $0.processIdentifier })
// 대상 모니터에 일반 창(레이어 0, 50px 이상)이 있는 앱의 pid(앞→뒤)
func windowPids() -> [pid_t] { pidsOnDisplay(windows: onScreenWindows(), target: targetDisplay, displays: displays, regular: regularPids) }
func note(_ s: String) {
  let line = "\(ISO8601DateFormatter().string(from: Date())) \(s) display=\(displayKey) ax=\(AXIsProcessTrusted())\n"
  try? line.write(to: dir.appendingPathComponent("last.log"), atomically: true, encoding: .utf8)
}
// Gemini 미니 채팅: Gemini가 맨 앞이고, 대상 모니터에 뜬 Gemini 창이 떠 있는 층(레이어 1 이상)의 작은 창(폭 700 미만·높이 500 미만)뿐이면
// 미니 채팅으로 본다(2026-11-30 확인: "Gemini 미니 채팅" 창은 레이어 3, 400x154). 대상 모니터에 일반 큰 창(레이어 0)이 함께 보이면 아니다.
// 다른 모니터에 뜬 미니 채팅에는 이 모니터에서 반응하지 않는다.
// 미니 채팅은 포커스를 잃으면(숨기기 포함) Gemini가 스스로 닫고, 다음에 앞으로 올 때 큰 창(풀뷰)으로 연다(2026-11-30 Gemini 기록
// "MinichatWindow resignKey → VisualState(숨김)" → "applicationDidBecomeActive → setFullState"). 그래서 되돌릴 때 다시 열어 준다.
func geminiMinichatShowing() -> Bool {
  guard let g = apps.first(where: { $0.bundleIdentifier == geminiID }), NSWorkspace.shared.frontmostApplication == g else { return false }
  let wins = onScreenWindows().filter { w in
    w.pid == g.processIdentifier && w.rect.width >= 50 && w.rect.height >= 50 &&
      (targetDisplay == nil || displayForWindow(w.rect, displays: displays) == targetDisplay)
  }
  let small = wins.filter { $0.layer > 0 && $0.rect.width < 700 && $0.rect.height < 500 }
  return !small.isEmpty && !wins.contains { $0.layer == 0 }
}
func frontIs(_ id: String) -> Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == id }
func waitFront(_ id: String, _ seconds: TimeInterval = 0.8) -> Bool {
  let end = Date().addingTimeInterval(seconds)
  while !frontIs(id) && Date() < end { pump(0.05) }
  return frontIs(id)
}
func bundle(_ pid: pid_t) -> String { apps.first { $0.processIdentifier == pid }?.bundleIdentifier ?? "" }
let allTargetWindowPids = windowPids()
let withWindows = allTargetWindowPids.filter { !refuse.contains(bundle($0)) }
let miniNow = geminiMinichatShowing()
let savedFinder = parseFinderWindowIDs(readSmall(finderFile) ?? "")

if shouldRestore(hasLayer0Windows: !withWindows.isEmpty, miniChatShowing: miniNow, hasSaved: !saved.isEmpty || !savedFinder.isEmpty) {
  // 이 모니터는 이미 바탕화면 상태 → 이 모니터에서 숨긴 것만 되돌리기
  let pids = lines(pidFile).compactMap { pid_t($0) }
  let running = apps.compactMap { a in a.bundleIdentifier.map { ($0, a.processIdentifier) } }
  for p in restoreTargets(ids: saved, pids: pids, running: running) { apps.first { $0.processIdentifier == p }?.unhide() }
  try? fm.removeItem(at: pidFile)
  if !savedFinder.isEmpty {  // 정수 id만 넣는다
    osa("tell application \"Finder\"\n" + savedFinder.map { "try\nset collapsed of Finder window id \($0) to false\nend try" }.joined(separator: "\n") + "\nend tell", timeout: 3)
  }
  try? fm.removeItem(at: finderFile)
  // 원래 맨 앞 앱을 다시 앞으로. 예전의 open -b는 앱에 '다시 열기(reopen)'를 보내 새 창을 열거나 창 상태를 바꿀 수 있어
  // 맨 마지막 대안으로만 쓴다. 순서: (Gemini 미니 채팅이면 메뉴로 다시 열기) → AppleScript activate → NSRunningApplication.activate → open -b
  var how = "none"
  let mini = fm.fileExists(atPath: miniFile.path)
  try? fm.removeItem(at: miniFile)
  if let f = saved.first, !apps.contains(where: { $0.bundleIdentifier == f }) {
    how = "front-quit"  // 바탕화면 상태에서 이미 종료한 앱은 다시 켜지 않는다
  } else if let f = saved.first {
    let frontPid = pids.first { p in apps.contains { $0.processIdentifier == p && $0.bundleIdentifier == f } }
    if f == geminiID && mini {
      // 숨기기 전 미니 채팅이었다: Gemini 메뉴 '파일 > 미니 채팅 열기'(손쉬운 사용 권한이 없으면 실패하고 아래로 넘어가 예전처럼 큰 창)
      let r = osa("tell application \"System Events\" to tell process \"Gemini\" to click menu item \"미니 채팅 열기\" of menu 1 of menu bar item \"파일\" of menu bar 1", timeout: 3)
      if r.hasPrefix("menu item") {
        osa(activateScript, args: [f], timeout: 2)
        if waitFront(f, 1.5) { how = "gemini-minichat" }
      }
    }
    if how == "none" {
      // AppleScript activate: 앱이 스스로 앞으로 나온다(다시 열기 이벤트가 아님 → 새 창·창 크기 변화 없음, 2026-11-30 Gemini 기록으로 확인).
      // 카라비너 아래에서 NSRunningApplication.activate()는 macOS 14의 협조적 활성화 때문에 거절될 수 있다.
      osa(activateScript, args: [f], timeout: 2)
      if waitFront(f) { how = "ae-activate" }
    }
    if how == "none", let a = (frontPid.flatMap { p in apps.first { $0.processIdentifier == p } } ?? apps.first { $0.bundleIdentifier == f }) {
      a.activate()
      if waitFront(f) { how = "activate" }
    }
    if how == "none" {
      _ = runProc("/usr/bin/open", ["-b", f], timeout: 3)
      how = waitFront(f) ? "open-b" : "open-b-unconfirmed"
    }
  }
  try? fm.removeItem(at: state)
  note("restored \(saved.count) front=\(saved.first ?? "-") how=\(how) minichat=\(mini)")
  print("restored \(saved.count) \(how)")
} else {
  let frontApp = NSWorkspace.shared.frontmostApplication
  let front = frontApp.flatMap { a in a.bundleIdentifier.map { ($0, a.processIdentifier) } }
  let mini = miniNow
  let finder = apps.first { $0.bundleIdentifier == finderID }
  let finderOnTarget = finder.map { allTargetWindowPids.contains($0.processIdentifier) } ?? false
  // 숨길 후보: 대상 모니터에 일반 창이 있는 앱(창 순서대로) + 미니 채팅이면 Gemini. 다른 모니터에만 창이 있는 앱은 건드리지 않는다
  let gem = mini ? apps.first { $0.bundleIdentifier == geminiID }.map { [$0.processIdentifier] } ?? [] : []
  let running = apps.compactMap { a in a.bundleIdentifier.map { (id: $0, pid: a.processIdentifier, hidden: a.isHidden) } }
  let visOnTarget = targetVisible(order: allTargetWindowPids, running: running, extra: gem)
  let p = plan(front: front, visible: visOnTarget)
  if p.hide.isEmpty && !finderOnTarget {
    // 이 모니터에 숨길 것이 없다: Finder를 앞으로 가져오거나 상태 파일을 바꾸지 않는다
    note("noop front=\(front?.0 ?? "-")")
    print("noop")
  } else {
    if mini { try? "1".write(to: miniFile, atomically: true, encoding: .utf8) } else { try? fm.removeItem(at: miniFile) }
    // 목록은 이번에 숨긴 것으로 바꾼다: 바탕화면에서 새로 켠 앱만 숨겼다가 다시 누르면 그 앱만 돌아온다
    try? p.ids.joined(separator: "\n").write(to: state, atomically: true, encoding: .utf8)
    try? p.pids.map(String.init).joined(separator: "\n").write(to: pidFile, atomically: true, encoding: .utf8)
    // 맨 앞 앱은 바로 숨겨지지 않으므로, 지금 맨 앞 앱을 숨길 때만 Finder를 앞으로 가져온 뒤 숨긴다.
    // 다른 모니터의 앱이 맨 앞이면 포커스를 뺏지 않고 이 모니터 앱만 뒤에서 숨긴다.
    // AppleScript activate가 먼저(NSRunningApplication.activate()는 협조적 활성화 때문에 거절될 때가 있음), 안 되면 activate()
    if let fa = frontApp, p.hide.contains(fa.processIdentifier) {
      osa(activateScript, args: [finderID], timeout: 2)
      if !waitFront(finderID, 0.5) { finder?.activate(); pump(0.2) }
    }
    let targets = apps.filter { p.hide.contains($0.processIdentifier) }
    for a in targets { a.hide() }
    pump(0.2)
    // 맥은 마지막 남은 앱(Finder)을 숨기지 않으므로, 대상 모니터에 열린 Finder 창(중심점 기준)만 Dock으로 최소화하고 id를 기억한다.
    // Finder 창 bounds는 {왼, 위, 오른, 아래}로 주 모니터 왼쪽 위 원점 좌표(CoreGraphics와 같음). 모니터 범위는 정수로 argv에 넘긴다.
    var ids2 = ""
    if finderOnTarget {
      let b = displayBounds ?? CGRect(x: -100000, y: -100000, width: 200000, height: 200000)
      ids2 = osa("""
      on run argv
        set x1 to (item 1 of argv) as integer
        set y1 to (item 2 of argv) as integer
        set x2 to (item 3 of argv) as integer
        set y2 to (item 4 of argv) as integer
        set out to {}
        tell application "Finder"
          repeat with w in (every Finder window whose collapsed is false)
            try
              set b to bounds of w
              set cx to ((item 1 of b) + (item 3 of b)) / 2
              set cy to ((item 2 of b) + (item 4 of b)) / 2
              if cx ≥ x1 and cx < x2 and cy ≥ y1 and cy < y2 then set end of out to (id of w)
            end try
          end repeat
          repeat with i in out
            try
              set collapsed of Finder window id i to true
            end try
          end repeat
        end tell
        set AppleScript's text item delimiters to ","
        return out as text
      end run
      """, args: [b.minX, b.minY, b.maxX, b.maxY].map { String(Int($0.rounded())) }, timeout: 3)
    }
    try? ids2.write(to: finderFile, atomically: true, encoding: .utf8)
    var left = windowPids()
    // 기다릴 대상: 대상 모니터에 남은 창 가운데 Finder와 이미 거절 목록에 있는 앱을 뺀 것. 비면 바로 끝낸다
    func pending() -> [pid_t] { left.filter { let b = bundle($0); return b != finderID && !refuse.contains(b) } }
    for _ in 0..<20 where !pending().isEmpty { pump(0.15); left = windowPids() }
    // 거절 목록: hide()를 불렀는데도 숨겨지지 않았고 대상 모니터에 창이 남은 앱만 넣고, 이번에 숨겨진 앱은 뺀다
    let hiddenNow = Set(targets.filter { $0.isHidden }.compactMap { $0.bundleIdentifier })
    let refused = Set(targets.filter { !$0.isHidden && left.contains($0.processIdentifier) }.compactMap { $0.bundleIdentifier })
    let newRefuse = updateRefuse(refuse, hidden: hiddenNow.subtracting(refused), refusedWithWindows: refused)
    if newRefuse != refuse { try? newRefuse.sorted().joined(separator: "\n").write(to: refuseFile, atomically: true, encoding: .utf8) }
    refuse = newRefuse
    note("hidden \(p.ids.count) front=\(front?.0 ?? "-") minichat=\(mini) refused=\(refused.sorted())")
    print("hidden \(p.ids.count)")
  }
}
flock(lockFd, LOCK_UN)
close(lockFd)
