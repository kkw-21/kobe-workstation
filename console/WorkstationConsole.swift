import AppKit
import SwiftUI

private let accent = Color(red:0.03,green:0.48,blue:0.45)

@main
struct WorkstationConsole: App {
    @StateObject private var model = ConsoleModel(service:Services(helper:Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/WorkstationTasks")))
    var body: some Scene {
        Window("菜板",id:"main") { ConsoleWindow(model:model) }
            .defaultSize(width:1020,height:690)
            .commands {
                CommandMenu("Device") {
                    Button("Run selected task") { model.submit() }.keyboardShortcut(.return,modifiers:.command).disabled(!model.taskPageActive || !model.canRun || model.submitting)
                    Button("Refresh task history") { model.show(model.device) }.keyboardShortcut("r").disabled(!model.taskPageActive)
                }
            }
    }
}

private enum Destination: Hashable {
    case board(BoardSection)
    case device(Device)
}
struct ConsoleWindow: View {
    @ObservedObject var model: ConsoleModel
    @StateObject private var liveDesktop = LiveDesktop()
    @State private var preview = false
    // The workstation opens on the desktop layout. Anywhere else it can open is a tool, and then the tools are shown.
    @State private var destination: Destination = CommandLine.arguments.contains("--input-settings") ? .board(.inputs) : (Device.current == .max ? .board(.layout) : .device(Device.current))
    @State private var tools = CommandLine.arguments.contains("--input-settings") || Device.current != .max
    @State private var desktop = false
    private var devices: [Device] { Device.allCases.filter { $0 != .other || Device.current == .other } }
    var body: some View {
        NavigationSplitView {
            List(selection: Binding<Destination?>(get:{destination},set:{if let next=$0 {destination=next}})) {
                if Device.current == .max {
                    Section("工作台") {
                        ForEach(BoardSection.home) { section in
                            Label(section.title,systemImage:section.icon).tag(Destination.board(section))
                        }
                    }
                }
                // Input devices, the e-ink screen and each Mac's own page: there when needed, folded away otherwise.
                Section(isExpanded:$tools) {
                    ForEach(BoardSection.tools.filter { Device.current == .max || $0 == .inputs }) { section in
                        Label(section.title,systemImage:section.icon).tag(Destination.board(section))
                    }
                    ForEach(devices) { device in
                        HStack(spacing:10) {
                            Image(systemName:device.symbol).frame(width:23)
                            VStack(alignment:.leading,spacing:2) {
                                Text(device.rawValue).fontWeight(.medium)
                                Text(device == Device.current ? "This Mac · 诊断" : device.role).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical,4).tag(Destination.device(device))
                    }
                } header: { Text("工具") }
            }
            .navigationSplitViewColumnWidth(min:160,ideal:186,max:220)
            .safeAreaInset(edge:.bottom) {
                HStack { Image(systemName:"network"); Text("菜板").font(.callout.weight(.medium)); Spacer() }
                    .foregroundStyle(.secondary).padding(15)
            }
        } detail: {
            switch destination {
            case .board(let section):
                VStack(alignment:.leading,spacing:0) {
                    if !section.ownsHeader {
                        Text(section.title).font(.title.bold()).padding(.horizontal,18).padding(.vertical,12)
                        Divider()
                    }
                    if section == .inputs { InputsView() }
                    else { BoardPanel(panel:section.rawValue,navigate:{ destination = .board($0) }).id(section) }
                }
                .toolbar {
                    // The empty band at the top of the workstation's two pages: who is calling, which agent is live.
                    if BoardSection.home.contains(section) {
                        ToolbarItem(placement:.principal) { LiveStripBar(open:openLetterRooms) }
                    }
                }
            case .device:
                devicePage
            }
        }
        .frame(minWidth:760,minHeight:450)
        .sheet(isPresented:$preview) { LocalPreview() }
        .onChange(of:destination,initial:true) { _,value in
            if case .device(let target)=value {
                model.show(target)
                liveDesktop.select(target)
                desktop = Device.current == .max && !model.canRun
                model.taskPageActive = !desktop
            } else {
                liveDesktop.leave()
                model.leaveDevice()
            }
        }
        .onChange(of:desktop) { _,value in
            if case .device = destination { model.taskPageActive = !value }
        }
    }
    /// From the live strip: the Letter Rooms page, at a room or the public room when a hash is given.
    private func openLetterRooms(_ hash: String?) {
        if destination == .board(.letterRooms) {
            NotificationCenter.default.post(name:LiveStripRoute.notification, object:hash ?? "")
        } else {
            LiveStripRoute.pendingHash = hash
            destination = .board(.letterRooms)
        }
    }
    private var devicePage: some View {
            VStack(alignment:.leading,spacing:0) {
                VStack(alignment:.leading,spacing:6) {
                    Text(model.device.rawValue).font(.system(size:30,weight:.semibold))
                    Text(model.device == Device.current ? model.device.role+" · This Mac" : model.device.role)
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(.horizontal,23).padding(.top,19).padding(.bottom,17)
                if LiveDesktop.supports(model.device) { LiveDesktopBar(live:liveDesktop) }
                if Device.current == .max {
                    Picker("设备视图",selection:$desktop) {
                        if model.canRun { Text("任务与日志").tag(false) }
                        Text("桌面").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth:240).padding(.horizontal,23).padding(.bottom,10)
                }
                if desktop && Device.current == .max {
                    BoardPanel(panel:"desktop",device:model.device).id(model.device)
                } else if model.canRun {
                    HStack(spacing:12) {
                        Picker("Task",selection:$model.action) { ForEach(Job.allCases) { item in Text(item.title).tag(item) } }
                            .frame(maxWidth:240)
                        Button { model.submit() } label: { Label("Run",systemImage:"play.fill") }
                            .buttonStyle(.borderedProminent).tint(accent).disabled(model.submitting)
                            .accessibilityIdentifier("run-task")
                        if model.state?.active == true {
                            Button("Cancel task") { model.cancel() }
                        }
                        Spacer()
                    }.padding(.horizontal,23).padding(.bottom,18)
                    Divider()
                    HStack(spacing:0) {
                        VStack(alignment:.leading,spacing:7) {
                            HStack {
                                Text("Recent runs").font(.headline)
                                Spacer()
                                Button { model.show(model.device) } label: { Image(systemName:"arrow.clockwise") }
                                    .buttonStyle(.borderless).help("Refresh history").accessibilityLabel("Refresh history")
                            }.padding(.horizontal,13).padding(.top,13)
                            if model.records.isEmpty { Text("No runs yet").font(.caption).foregroundStyle(.secondary).padding(.horizontal,13) }
                            ScrollView {
                                VStack(spacing:2) {
                                    ForEach(model.records) { run in
                                        Button { model.inspect(run) } label: {
                                            VStack(alignment:.leading,spacing:3) {
                                                Text(Job(rawValue:run.action)?.title ?? run.action).fontWeight(.medium)
                                                Text(run.date.formatted(date:.abbreviated,time:.standard)).font(.caption2).foregroundStyle(.secondary)
                                            }
                                            .frame(maxWidth:.infinity,alignment:.leading).padding(8)
                                            .background(model.selected?.id == run.id ? accent.opacity(0.14) : .clear,in:RoundedRectangle(cornerRadius:6))
                                        }.buttonStyle(.plain)
                                    }
                                }.padding(.horizontal,6)
                            }
                        }.frame(width:158)
                        Divider()
                        VStack(alignment:.leading,spacing:10) {
                            HStack {
                                Text("Output").font(.headline)
                                Spacer()
                                if model.submitting { ProgressView().controlSize(.small) }
                                Button { WorkstationClipboard.write(model.text, for: .userCopy) } label: {
                                    Image(systemName:"doc.on.doc")
                                }.buttonStyle(.borderless).disabled(model.text.isEmpty).help("Copy output").accessibilityLabel("Copy output")
                            }
                            if let result=model.state {
                                HStack {
                                    Circle().fill(result.active ? .orange : result.status == "succeeded" ? accent : .secondary).frame(width:7,height:7)
                                    Text(result.status.capitalized).fontWeight(.medium)
                                    if let code=result.exitCode { Text("Exit \(code)").foregroundStyle(.secondary) }
                                    Spacer()
                                }.font(.caption)
                                Text(result.host).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if let detail=result.detail { Text(detail).font(.caption).textSelection(.enabled) }
                            }
                            if let error=model.error {
                                Text(error).font(.callout).foregroundStyle(.primary).textSelection(.enabled)
                                if let record=model.selected {
                                    Button(model.retryStart ? "Retry same task" : "Reconnect") {
                                        if model.retryStart { model.submit(retry:true) } else { model.inspect(record) }
                                    }
                                }
                            }
                            if model.submitting { Text("Contacting \(model.device.rawValue)…").font(.callout).foregroundStyle(.secondary) }
                            if model.text.isEmpty && model.selected == nil && model.error == nil {
                                Spacer()
                                VStack(spacing:9) {
                                    Image(systemName:"terminal").font(.system(size:26)).foregroundStyle(.secondary)
                                    Text("Run a task to see its output.").font(.callout).foregroundStyle(.secondary)
                                }.frame(maxWidth:.infinity)
                            } else if !model.text.isEmpty {
                                ScrollView(.vertical) {
                                    Text(verbatim:model.text).font(.system(size:12,design:.monospaced)).textSelection(.enabled)
                                        .frame(maxWidth:.infinity,alignment:.topLeading).padding(10)
                                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                                    .defaultScrollAnchor(.topLeading)
                                    .background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:7))
                            }
                            Spacer(minLength:0)
                        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).padding(14)
                    }
                } else {
                    Divider()
                    ContentUnavailableView("Screen Sharing",systemImage:"rectangle.on.rectangle",description:Text("Open this Mac’s desktop to work in its graphical session."))
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }.navigationTitle("菜板")
        .toolbar {
            if model.device == Device.current {
                Button { preview=true } label:{Label("Preview window",systemImage:"macwindow")}.help("Capture a local window")
                Button { model.chooseWrap() } label:{Label("Wrap folder",systemImage:"folder")}.help("Set the local Wrap project directory")
            } else {
                if model.canRun, let script=Bundle.main.url(forResource:"Connect Workstation",withExtension:"command") {
                    Button { NSWorkspace.shared.open(script) } label:{Label("SSH login",systemImage:"key")}.help("Open the macOS SSH login in Terminal")
                }
                if !LiveDesktop.supports(model.device), let host=model.device.hostname, let url=URL(string:"vnc://"+host) {
                    Button { NSWorkspace.shared.open(url) } label:{Label("Screen Sharing",systemImage:"rectangle.on.rectangle")}.help("Open macOS Screen Sharing")
                }
            }
        }
    }
}
