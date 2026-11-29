import SwiftUI
import Foundation

struct OverviewStrip: View {
    let choose: (Device) -> Void
    @State private var latest: [String:Date] = [:]
    @State private var reports: [String:Date] = [:]
    private struct Board: Decodable {
        struct Report: Decodable { let reportedAt:String }
        let machines:[String:Report]
    }
    private func fetch() async {
        let base=Services.dashboard
        do {
            async let list=URLSession.shared.data(from:base.appendingPathComponent("api/workstation/runs"))
            async let board=URLSession.shared.data(from:base.appendingPathComponent("api/board"))
            let records=try JSONDecoder().decode([Record].self,from:await list.0)
            let machines=try JSONDecoder().decode(Board.self,from:await board.0).machines
            var dates:[String:Date]=[:]
            for r in records { dates[r.target]=max(dates[r.target] ?? .distantPast,r.date) }
            latest=dates
            let iso=ISO8601DateFormatter(); iso.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            reports=machines.reduce(into:[:]) { out,entry in
                let key=entry.key.replacingOccurrences(of:"’",with:"'") == "Echo's MacBook Pro" ? "Echo" : entry.key
                out[key]=iso.date(from:entry.value.reportedAt)
            }
        } catch { latest=[:]; reports=[:] }
    }
    var body: some View {
        HStack(spacing:8) {
            ForEach([Device.max,.echo,.starbase,.marina]) { device in
                Button { choose(device) } label:{
                    VStack(alignment:.leading,spacing:6) {
                        HStack(spacing:5) { Image(systemName:device.symbol); Text(device.rawValue).fontWeight(.semibold) }
                        let report=reports[device.rawValue]
                        let run=latest[device.rawValue]
                        if let report,Date().timeIntervalSince(report)<600 { Text("桌面已上报").foregroundStyle(.secondary) }
                        else if let run { Text("任务 " + run.formatted(date:.omitted,time:.shortened)).foregroundStyle(.secondary) }
                        else { Text("等待上报").foregroundStyle(.secondary) }
                    }.font(.callout).padding(9).frame(maxWidth:.infinity,alignment:.leading)
                    .background(.quaternary,in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain)
            }
        }.padding(.horizontal,16).padding(.vertical,8).task {
            while !Task.isCancelled { await fetch(); try? await Task.sleep(for:.seconds(8)) }
        }
    }
}
