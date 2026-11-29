import AppKit
import Foundation
import SwiftUI

@MainActor
final class ConsoleModel: ObservableObject {
    @Published var device = Device.current
    @Published var action: Job = .machine
    @Published var records: [Record] = []
    @Published var selected: Record?
    @Published var state: Run?
    @Published var text = ""
    @Published var error: String?
    @Published var submitting = false
    @Published var taskPageActive = false
    @Published var reading = false
    @Published var retryStart = false

    let service: Services
    private var request: Task<Void,Never>?
    private var epoch = UUID()
    init(service: Services) { self.service = service }
    var transport: Transport { device == Device.current ? .local : .board }
    var canRun: Bool {
        device == Device.current || (Device.current == .max && (device == .starbase || device == .marina))
    }

    private func reset() -> UUID {
        request?.cancel()
        epoch = UUID()
        selected = nil; state = nil; text = ""; error = nil
        submitting = false; reading = false; retryStart = false
        return epoch
    }
    func leaveDevice() {
        _ = reset()
        taskPageActive=false
    }
    func show(_ target: Device) {
        let marker = reset()
        device = target
        records = []
        guard canRun else { return }
        let channel = transport
        request = Task {
            do {
                let result = try await service.history(target,channel)
                guard epoch == marker else { return }
                records = result
                if let first = result.first { inspect(first) }
            } catch { if epoch == marker { self.error = error.localizedDescription } }
        }
    }
    func submit(retry: Bool = false) {
        guard canRun, !submitting else { return }
        let record = (retry ? selected : nil) ?? Record(id:UUID().uuidString.lowercased(),target:device.rawValue,action:action.rawValue,created:Date().timeIntervalSince1970 * 1000)
        let marker = reset()
        selected = record; submitting = true
        let channel = transport
        request = Task {
            do {
                let accepted = try await service.start(record,channel)
                guard epoch == marker else { return }
                state = accepted; submitting = false
                records.removeAll { $0.id == record.id }; records.insert(record,at:0)
                await watch(record,channel,marker)
            } catch {
                guard epoch == marker else { return }
                self.error = error.localizedDescription; retryStart = true; submitting = false
            }
        }
    }
    func inspect(_ record: Record) {
        let marker = reset()
        selected = record
        let channel = transport
        request = Task { await watch(record,channel,marker) }
    }
    private func watch(_ record: Record, _ channel: Transport, _ marker: UUID) async {
        var bytes = Data()
        var offset = 0
        reading = true
        defer { if epoch == marker { reading = false } }
        do {
            while !Task.isCancelled {
                let page = try await service.read(record.id,offset:offset,channel)
                guard epoch == marker else { return }
                state = page.run
                if !page.chunk.isEmpty {
                    bytes.append(page.chunk)
                    if bytes.count > 65536 { bytes.removeFirst(bytes.count-65536) }
                    text = String(decoding:bytes,as:UTF8.self)
                }
                offset = page.nextOffset
                if page.chunk.count == 32768 { continue }
                guard page.run.active else { return }
                try await Task.sleep(nanoseconds:650_000_000)
            }
        } catch { if epoch == marker { self.error = error.localizedDescription } }
    }
    func cancel() {
        guard let id = selected?.id else { return }
        let marker = epoch, channel = transport
        Task {
            do { try await service.cancel(id,channel) }
            catch { if epoch == marker { self.error = error.localizedDescription } }
        }
    }
    func chooseWrap() {
        let panel = NSOpenPanel()
        panel.title = "Select the local Wrap project"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        do {
            guard FileManager.default.fileExists(atPath:dir.appendingPathComponent("package.json").path) else {
                throw ConsoleError("Select the Wrap directory containing package.json.")
            }
            let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/kobe-workstation")
            try FileManager.default.createDirectory(at:config,withIntermediateDirectories:true)
            try (dir.path+"\n").write(to:config.appendingPathComponent("wrap-directory"),atomically:true,encoding:.utf8)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
