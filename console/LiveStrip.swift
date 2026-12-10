import AppKit
import SwiftUI

// The strip across the top of the 菜板 window: is Kobe in, who is talking to Echo right now and on which door (a phone
// line, a Letter Room, the public /talk page), and what waits for Kobe's yes (a paper plane asking for a video call, a
// meeting about to start). It reads the board's GET /api/live-strip every few seconds while it is on screen.

struct StripRoom: Decodable { let slug: String; let name: String }
struct StripCall: Decodable, Identifiable {
    let id: String; let kind: String; let state: String; let who: String
    let caller: String?; let calls: Int?; let line: String?; let room: StripRoom?; let startedAt: String?; let hash: String
}
struct StripWait: Decodable, Identifiable {
    let id: String; let kind: String; let who: String; let text: String
    let at: String?; let until: String?; let slug: String; let planeId: String?
}
struct StripLine: Decodable, Identifiable { var id: String { number }; let number: String; let label: String; let test: Bool; let busy: Bool }
struct StripKobe: Decodable { let online: Bool; let since: String? }
struct Strip: Decodable { let kobe: StripKobe; let live: [StripCall]; let waiting: [StripWait]; let lines: [StripLine]; let meetLink: String }

/// Where the Letter Rooms page should open next ('public' or a room's slug). The panel reads it when it loads, or is
/// told through `LiveStripRoute.notification` when it is already open.
enum LiveStripRoute {
    static var pendingHash: String?
    static let notification = Notification.Name("LiveStripRoute.letterRooms")
}

private func stripDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let full = ISO8601DateFormatter(); full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return full.date(from:value) ?? ISO8601DateFormatter().date(from:value)
}
private func clock(_ seconds: Int) -> String {
    let s = max(0, seconds)
    return s >= 3600 ? String(format:"%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format:"%d:%02d", s / 60, s % 60)
}

@MainActor
final class LiveStripModel: ObservableObject {
    @Published private(set) var strip: Strip?
    @Published private(set) var reachable = true
    @Published var notice: String?
    @Published var answering: String?
    private var loop: Task<Void, Never>?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        return URLSession(configuration:config)
    }()

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds:3_000_000_000)
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil }

    func refresh() async {
        guard let url = URL(string:"/api/live-strip", relativeTo:Services.dashboard) else { return }
        do {
            let (data, response) = try await session.data(from:url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { reachable = false; return }
            strip = try JSONDecoder().decode(Strip.self, from:data)
            reachable = true
        } catch {
            reachable = false
        }
    }

    /// Yes to a paper plane: the visitor is sent to Kobe's Meet room, and the room opens here for Kobe too.
    func accept(_ wait: StripWait) async {
        guard let id = wait.planeId, let url = URL(string:"/api/letter-rooms/plane", relativeTo:Services.dashboard) else { return }
        answering = wait.id
        defer { answering = nil }
        var request = URLRequest(url:url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        // The board takes changes only from its own pages.
        request.setValue("http://127.0.0.1:4317", forHTTPHeaderField:"Origin")
        request.httpBody = try? JSONSerialization.data(withJSONObject:["slug":wait.slug, "id":id, "accept":true])
        do {
            let (data, response) = try await session.data(for:request)
            let body = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                if let meet = body?["meet"] as? String, let link = URL(string:meet) { NSWorkspace.shared.open(link) }
                notice = nil
            } else {
                notice = body?["error"] as? String ?? "没有接通，请重试"
            }
        } catch {
            notice = "看板没有回应，请重试"
        }
        await refresh()
    }

    func join(_ wait: StripWait) {
        let meet = strip?.meetLink ?? ""
        let fallback = "https://calendar.google.com/calendar/u/0/r/day"
        if let url = URL(string:meet.isEmpty ? fallback : meet) { NSWorkspace.shared.open(url) }
    }
}

struct LiveStripBar: View {
    @StateObject private var model = LiveStripModel()
    /// Opens the Letter Rooms page, at a room or the public room when a hash is given.
    let open: (String?) -> Void

    var body: some View {
        TimelineView(.periodic(from:.now, by:1)) { context in
            HStack(spacing:8) {
                kobe(now:context.date)
                Divider().frame(height:16)
                if let strip = model.strip {
                    if strip.live.isEmpty && strip.waiting.isEmpty {
                        idle(strip)
                    } else {
                        ForEach(strip.live.prefix(3)) { call in callChip(call, now:context.date) }
                        if strip.live.count > 3 { Text("+\(strip.live.count - 3)").font(.caption).foregroundStyle(.secondary) }
                        ForEach(strip.waiting.prefix(2)) { wait in waitChip(wait, now:context.date) }
                    }
                } else {
                    Text(model.reachable ? "正在读取…" : "看板没有连上").font(.callout).foregroundStyle(.secondary)
                }
                if let notice = model.notice {
                    Text(notice).font(.caption).foregroundStyle(.red).lineLimit(1)
                        .onTapGesture { model.notice = nil }
                }
                Divider().frame(height:16)
                Button { open(nil) } label: { Label("Letter Rooms", systemImage:"square.and.pencil") }
                    .labelStyle(.titleAndIcon).buttonStyle(.borderless).help("打开 Letter Rooms，修改房间")
            }
            .padding(.horizontal, 6)
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private func kobe(now: Date) -> some View {
        let online = model.strip?.kobe.online == true
        let since = stripDate(model.strip?.kobe.since)
        return Button { open(nil) } label: {
            HStack(spacing:6) {
                Circle().fill(online ? Color.green : Color.secondary.opacity(0.5)).frame(width:8, height:8)
                Text(online ? "Kobe 在线" : "Kobe 离线").fontWeight(.medium)
                if online, let since { Text(clock(Int(now.timeIntervalSince(since)))).monospacedDigit().foregroundStyle(.secondary) }
            }.font(.callout)
        }
        .buttonStyle(.borderless)
        .help(online ? "摄像头开着，访客能看到你在" : "去 Letter Rooms 打开摄像头，访客才会看到你在")
    }

    private func idle(_ strip: Strip) -> some View {
        let free = strip.lines.filter { !$0.busy }.count
        return HStack(spacing:6) {
            Image(systemName:"phone").foregroundStyle(.secondary)
            Text("Echo 待命 · \(free) 条电话线路和网页都空闲").font(.callout).foregroundStyle(.secondary)
        }
        .help(strip.lines.map { $0.label + ($0.test ? "（测试）" : "") }.joined(separator:"  ·  "))
    }

    private func callChip(_ call: StripCall, now: Date) -> some View {
        let ringing = call.state == "ringing", here = call.state == "here"
        let tint: Color = ringing ? .orange : here ? .blue : .green
        let icon = call.kind == "phone" ? "phone.fill" : call.kind == "talk" ? "globe" : "envelope.fill"
        let door = call.line ?? call.room.map { $0.name + " 的房间" } ?? ""
        let tag: String? = call.kind == "room" ? nil : call.caller == "stranger" ? "陌生人" : (call.calls ?? 0) > 0 ? "来过 \(call.calls ?? 0) 次" : nil
        let started = stripDate(call.startedAt)
        return Button { open(call.hash) } label: {
            HStack(spacing:6) {
                Image(systemName:icon).foregroundStyle(tint)
                    .symbolEffect(.pulse, isActive:ringing)
                Text(ringing ? "来电" : here ? "在房间" : "通话中").font(.caption.weight(.semibold)).foregroundStyle(tint)
                Text(call.who).fontWeight(.medium).lineLimit(1)
                if let tag { Text(tag).font(.caption).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in:Capsule()) }
                if !door.isEmpty { Text("→ " + door).foregroundStyle(.secondary).lineLimit(1) }
                if let started, !here { Text(clock(Int(now.timeIntervalSince(started)))).monospacedDigit().foregroundStyle(.secondary) }
            }
            .font(.callout)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(tint.opacity(0.12), in:Capsule())
        }
        .buttonStyle(.plain)
        .help(call.kind == "phone" ? "Echo 正在接这通电话 · 点开看通话记录" : "点开这间房")
    }

    private func waitChip(_ wait: StripWait, now: Date) -> some View {
        let plane = wait.kind == "plane"
        let left = stripDate(wait.until).map { Int($0.timeIntervalSince(now)) }
        let start = stripDate(wait.at)
        return HStack(spacing:6) {
            Image(systemName:plane ? "paperplane.fill" : "video.fill").foregroundStyle(.purple)
            Text(wait.who).fontWeight(.medium).lineLimit(1)
            Text(plane ? "想和你视频" : "会议").foregroundStyle(.secondary)
            if plane, let left { Text(clock(left)).monospacedDigit().foregroundStyle(.secondary) }
            if !plane, let start { Text(start.formatted(date:.omitted, time:.shortened)).foregroundStyle(.secondary) }
            Button(plane ? (model.answering == wait.id ? "接通中…" : "接通") : "加入") {
                if plane { Task { await model.accept(wait) } } else { model.join(wait) }
            }
            .buttonStyle(.borderedProminent).tint(.purple).controlSize(.small)
            .disabled(model.answering == wait.id)
        }
        .font(.callout)
        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 2)
        .background(Color.purple.opacity(0.1), in:Capsule())
        .help(plane ? "“\(wait.text)” · 接通后对方进你的 Google Meet" : "打开 Google Meet")
    }
}
