import Foundation
import Darwin

// A user-session task runner. A start command launches exactly one detached worker;
// subsequent reads and cancellations address the same private run directory.
let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let environment = ProcessInfo.processInfo.environment
let base = environment["WORKSTATION_TASK_ROOT"].map { URL(fileURLWithPath:$0) } ?? home.appendingPathComponent("Library/Application Support/KobeWorkstation/Tasks")
let decoder = JSONDecoder()
let encoder = JSONEncoder()
let actions = ["machine", "storage", "wrap-test", "wrap-build"]
struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
struct State: Codable {
    let id: String
    let action: String
    let host: String
    let started: Double
    var status: String
    var exitCode: Int32?
    var ended: Double?
    var detail: String?
}
func save(_ state: State, _ dir: URL) throws {
    try encoder.encode(state).write(to: dir.appendingPathComponent("state.json"), options: .atomic)
}
func read(_ dir: URL) throws -> State {
    try decoder.decode(State.self, from: Data(contentsOf: dir.appendingPathComponent("state.json")))
}
func output(_ data: Data) {
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
}
func openLock(_ dir: URL, _ name: String) throws -> Int32 {
    let fd = open(dir.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure("无法打开任务锁") }
    return fd
}
func wrapDirectory() throws -> URL {
    let preference = home.appendingPathComponent(".config/kobe-workstation/wrap-directory")
    let path = environment["WORKSTATION_WRAP_DIR"] ?? (try? String(contentsOf: preference, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
    if let path, !path.hasPrefix("/") { throw Failure("Wrap 项目目录必须是绝对路径") }
    let dir = path.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent("Projects/Wrap")
    guard fm.fileExists(atPath: dir.appendingPathComponent("package.json").path) else {
        throw Failure("未找到 Wrap 的 package.json；请在本机设置 ~/.config/kobe-workstation/wrap-directory 为项目绝对路径。")
    }
    return dir
}
struct Step { let path: String; let args: [String]; let dir: URL? }
func steps(_ action: String, _ env: [String:String]) throws -> [Step] {
    if action == "machine" {
        return [Step(path:"/usr/sbin/scutil",args:["--get","ComputerName"],dir:nil),
                Step(path:"/usr/bin/sw_vers",args:[],dir:nil),
                Step(path:"/usr/bin/uname",args:["-m"],dir:nil)]
    }
    if action == "storage" { return [Step(path:"/bin/df",args:["-h",home.path],dir:nil)] }
    let dir = try wrapDirectory()
    let verb = action == "wrap-test" ? "test" : "build"
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("package.json"))) as? [String:Any]
    guard (manifest?["scripts"] as? [String:Any])?[verb] is String else { throw Failure("项目未定义 " + verb + " 脚本") }
    let manager: String
    if let declared = manifest?["packageManager"] as? String {
        manager = String(declared.split(separator:"@").first ?? "")
    } else if fm.fileExists(atPath: dir.appendingPathComponent("pnpm-lock.yaml").path) { manager = "pnpm" }
    else if fm.fileExists(atPath: dir.appendingPathComponent("yarn.lock").path) { manager = "yarn" }
    else { manager = "npm" }
    guard ["npm","pnpm","yarn","bun"].contains(manager) else { throw Failure("尚未支持该包管理器") }
    let paths = (env["PATH"] ?? "").split(separator:":").map { String($0) + "/" + manager }
    guard let tool = paths.first(where: { fm.isExecutableFile(atPath: $0) }) else { throw Failure("目标机 PATH 缺少 " + manager) }
    return [Step(path:tool,args:["run",verb],dir:dir)]
}
func work(_ dir: URL, _ state: inout State) throws {
    let cancel = dir.appendingPathComponent("cancel")
    let log = dir.appendingPathComponent("output.log")
    guard fm.createFile(atPath: log.path, contents: nil) else { throw Failure("无法建立任务日志") }
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
    env["CI"] = "1"
    for step in try steps(state.action, env) {
        if fm.fileExists(atPath:cancel.path) { state.status = "cancelled"; return }
        try writer.write(contentsOf: Data(("$ " + ([step.path]+step.args).joined(separator:" ") + "\n").utf8))
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: step.path)
        proc.arguments = step.args
        proc.currentDirectoryURL = step.dir
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = writer
        proc.standardError = writer
        try proc.run()
        var reason: String?
        while proc.isRunning {
            if fm.fileExists(atPath:cancel.path) { reason = "cancelled" }
            if Date().timeIntervalSince1970 - state.started > 1800 { reason = "timeout" }
            if (try? writer.offset()) ?? 0 > 8 * 1024 * 1024 { reason = "log limit" }
            if reason != nil {
                let pid = proc.processIdentifier
                // Foundation normally creates a process group. Only signal a
                // group when it is the child's own group, never the login shell's.
                let ownGroup = getpgid(pid) == pid
                kill(ownGroup ? -pid : pid, SIGTERM)
                Thread.sleep(forTimeInterval: 0.4)
                if ownGroup || proc.isRunning { kill(ownGroup ? -pid : pid, SIGKILL) }
                break
            }
            Thread.sleep(forTimeInterval:0.1)
        }
        proc.waitUntilExit()
        state.exitCode = proc.terminationStatus
        if let reason { state.status = reason == "cancelled" ? "cancelled" : "failed"; state.detail = reason; return }
        if proc.terminationStatus != 0 { state.status = "failed"; return }
    }
    state.status = "succeeded"
}

func main() throws {
    umask(0o077)
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["list"] {
        guard fm.fileExists(atPath: base.path) else { output(try encoder.encode([State]())); return }
        let entries = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        let states = entries.filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { try? read($0) }
            .sorted { $0.started > $1.started }
        output(try encoder.encode(Array(states.prefix(50))))
        return
    }
    guard args.count >= 2, let uuid = UUID(uuidString: args[1]) else { throw Failure("无效任务 ID") }
    let id = uuid.uuidString.lowercased()
    let dir = base.appendingPathComponent(id)
    if args[0] == "start" {
        guard args.count == 3, actions.contains(args[2]) else { throw Failure("未知任务") }
        try fm.createDirectory(at:base,withIntermediateDirectories:true)
        let lock = try openLock(base,"start.lock")
        defer { close(lock) }
        guard flock(lock,LOCK_EX)==0 else { throw Failure("无法取得启动锁") }
        if fm.fileExists(atPath:dir.path) {
            let state = try read(dir)
            guard state.action == args[2] else { throw Failure("任务 ID 已用于其他操作") }
            output(try encoder.encode(state)); return
        }
        let staging = base.appendingPathComponent(".new-" + UUID().uuidString)
        try fm.createDirectory(at:staging,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:staging) }
        var state = State(id:id,action:args[2],host:ProcessInfo.processInfo.hostName,started:Date().timeIntervalSince1970,status:"queued")
        try save(state,staging)
        try fm.moveItem(at:staging,to:dir)
        let child = Process()
        child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["run", id]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch {
            state.status = "failed"; state.detail = error.localizedDescription
            try save(state,dir)
        }
        output(try encoder.encode(state)); return
    }
    var state = try read(dir)
    if args[0] == "run" {
        let lock = try openLock(dir,"active.lock")
        defer { close(lock) }
        guard flock(lock,LOCK_EX | LOCK_NB)==0 else { return }
        state = try read(dir)
        guard state.status == "queued" else { return }
        state.status = "running"; try save(state,dir)
        do { try work(dir,&state) } catch { state.status = "failed"; state.detail = error.localizedDescription }
        state.ended = Date().timeIntervalSince1970
        try save(state,dir); return
    }
    if args[0] == "cancel" {
        if ["queued","running"].contains(state.status) { try Data().write(to:dir.appendingPathComponent("cancel"),options:.atomic) }
        output(try encoder.encode(state)); return
    }
    guard args[0] == "read", args.count == 3, let offset = UInt64(args[2]) else { throw Failure("无效日志偏移") }
    if ["queued","running"].contains(state.status), Date().timeIntervalSince1970-state.started > 10 {
        let lock = try openLock(dir,"active.lock")
        defer { close(lock) }
        if flock(lock,LOCK_EX | LOCK_NB)==0 {
            state = try read(dir)
            if ["queued","running"].contains(state.status) { state.status = "interrupted"; state.ended = Date().timeIntervalSince1970; try save(state,dir) }
        }
    }
    var bytes = Data()
    if let reader = try? FileHandle(forReadingFrom:dir.appendingPathComponent("output.log")) {
        defer { try? reader.close() }
        try reader.seek(toOffset:offset)
        bytes = try reader.read(upToCount:32768) ?? Data()
    }
    let object: [String:Any] = ["run":try JSONSerialization.jsonObject(with:encoder.encode(state)),"chunk":bytes.base64EncodedString(),"nextOffset":offset+UInt64(bytes.count)]
    output(try JSONSerialization.data(withJSONObject:object))
}
do { try main() } catch { fputs(error.localizedDescription + "\n",stderr); exit(1) }
