import AppKit
import Foundation
import SystemConfiguration

enum Device: String, CaseIterable, Identifiable, Codable {
    case other = "This Mac", max = "Max", starbase = "Starbase", marina = "Marina", echo = "Echo"
    var id: Self { self }
    var symbol: String { self == .max || self == .echo ? "laptopcomputer" : "macmini" }
    var role: String {
        switch self {
        case .other: return "Local workstation"
        case .max: return "Control workstation"
        case .starbase: return "Development Mac"
        case .marina: return "Storage Mac"
        case .echo: return "Companion Mac"
        }
    }
    var hostname: String? {
        switch self {
        case .other: return nil
        case .max: return "Max-Echo-4.local"
        case .starbase: return "Starbase.local"
        case .marina: return "Marina.local"
        case .echo: return "Echos-MacBook-Pro.local"
        }
    }
    static let current: Device = {
        let name = (SCDynamicStoreCopyComputerName(nil,nil) as String? ?? "").lowercased()
        if name.hasPrefix("max") { return .max }
        if name.contains("starbase") { return .starbase }
        if name.contains("marina") { return .marina }
        if name.contains("echo") { return .echo }
        return .other
    }()
}

enum Job: String, CaseIterable, Identifiable, Codable {
    case machine, storage, test = "wrap-test", build = "wrap-build"
    var id: Self { self }
    var title: String {
        switch self {
        case .machine: return "Device check"
        case .storage: return "Disk capacity"
        case .test: return "Test Wrap"
        case .build: return "Build Wrap"
        }
    }
}

struct Run: Decodable {
    let id: String
    let action: String
    let host: String
    let started: Double
    let status: String
    let exitCode: Int?
    let detail: String?
    var active: Bool { status == "running" || status == "queued" }
}
struct Snapshot: Decodable { let run: Run; let chunk: Data; let nextOffset: Int }
struct Record: Identifiable, Equatable, Decodable {
    let id: String
    let target: String
    let action: String
    let created: Double // Dashboard uses milliseconds since 1970.
    var date: Date { Date(timeIntervalSince1970: created / 1000) }
}
struct ConsoleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
enum Transport: Equatable {
    case local, board
}
struct Services {
    static let dashboard = URL(string:"http://127.0.0.1:4317")!
    let helper: URL
    let session: URLSession
    init(helper: URL, session: URLSession = .shared) { self.helper = helper; self.session = session }

    private func local<T: Decodable>(_ args: [String], as type: T.Type) async throws -> T {
        let binary = helper
        let data = try await Task.detached(priority:.userInitiated) {
            let process = Process(), result = Pipe()
            process.executableURL = binary
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = result
            process.standardError = result
            try process.run()
            let data = result.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ConsoleError(String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines))
            }
            return data
        }.value
        return try JSONDecoder().decode(type,from:data)
    }
    private func board<T: Decodable>(_ path: String, method: String = "GET", body: [String:String]? = nil, as type: T.Type) async throws -> T {
        guard let url = URL(string:"/api/workstation/" + path,relativeTo:Self.dashboard) else { throw ConsoleError("Invalid dashboard request.") }
        var request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:50)
        request.httpMethod = method
        if let body {
            request.setValue("http://127.0.0.1:4317",forHTTPHeaderField:"Origin")
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data,response) = try await session.data(for:request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let error = try? JSONDecoder().decode([String:String].self,from:data)
            throw ConsoleError(error?["error"] ?? "Dashboard request failed.")
        }
        return try JSONDecoder().decode(type,from:data)
    }
    func history(_ device: Device, _ transport: Transport) async throws -> [Record] {
        if transport == .local {
            let runs = try await local(["list"],as:[Run].self)
            return runs.map { Record(id:$0.id,target:device.rawValue,action:$0.action,created:$0.started * 1000) }
        }
        return try await board("runs",as:[Record].self).filter { $0.target == device.rawValue }
    }
    func start(_ record: Record, _ transport: Transport) async throws -> Run {
        if transport == .local {
            // When the M3 dashboard is up, register the same run in both interfaces.
            // Probe before submitting; an ambiguous submission is never retried on a different path.
            let registerWithBoard = record.target == Device.max.rawValue && Device.current == .max
            if !registerWithBoard { return try await local(["start",record.id,record.action],as:Run.self) }
            do { _ = try await board("runs",as:[Record].self) }
            catch { return try await local(["start",record.id,record.action],as:Run.self) }
        }
        return try await board("start",method:"POST",body:["id":record.id,"action":record.action,"target":record.target],as:Run.self)
    }
    func read(_ id: String, offset: Int, _ transport: Transport) async throws -> Snapshot {
        guard UUID(uuidString:id) != nil else { throw ConsoleError("Invalid run ID.") }
        if transport == .local { return try await local(["read",id,String(offset)],as:Snapshot.self) }
        return try await board("read?id=\(id)&offset=\(offset)",as:Snapshot.self)
    }
    func cancel(_ id: String, _ transport: Transport) async throws {
        guard UUID(uuidString:id) != nil else { throw ConsoleError("Invalid run ID.") }
        if transport == .local { _ = try await local(["cancel",id],as:Run.self) }
        else { _ = try await board("cancel?id="+id,method:"POST",body:[:],as:Run.self) }
    }
}
