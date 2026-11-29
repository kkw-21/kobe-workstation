import AppKit
import ScreenCaptureKit
import SwiftUI

struct LocalPreview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var windows: [SCWindow] = []
    @State private var selection: CGWindowID?
    @State private var image: NSImage?
    @State private var error: String?
    @State private var busy = false
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text("Window preview").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("Window",selection:$selection) {
                    if windows.isEmpty { Text("No window selected").tag(CGWindowID?.none) }
                    ForEach(windows,id:\.windowID) { w in
                        Text([w.owningApplication?.applicationName,w.title].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:" — ")).tag(Optional(w.windowID))
                    }
                }
                Button("Capture") { Task { await capture() } }.disabled(selection == nil || busy)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            ZStack {
                RoundedRectangle(cornerRadius:10).fill(.quaternary)
                if let image { Image(nsImage:image).resizable().scaledToFit().padding(8) }
                else if busy { ProgressView() }
                else { Text("Choose a window to capture its current contents.").foregroundStyle(.secondary) }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .padding(22).frame(width:680,height:460)
        .onChange(of:selection) { _,_ in image=nil }
        .task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                windows = content.windows.filter { $0.windowLayer == 0 && $0.frame.width > 50 && $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier }
                selection = windows.first?.windowID
                if windows.isEmpty { error = "No other visible windows are available in this login session." }
            } catch { self.error = "Window access unavailable. Check Workstation Console in Privacy & Security → Screen & System Audio Recording. " + error.localizedDescription }
        }
    }
    private func capture() async {
        guard let window=windows.first(where:{$0.windowID == selection}) else { return }
        busy=true; error=nil
        defer { busy=false }
        do {
            let config=SCStreamConfiguration()
            let scale=min(1,1280 / max(1,window.frame.width))
            config.width=max(1,Int(window.frame.width*scale)); config.height=max(1,Int(window.frame.height*scale))
            config.showsCursor=false
            let result=try await SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:config)
            if selection == window.windowID { image=NSImage(cgImage:result,size:.zero) }
        } catch { self.error=error.localizedDescription }
    }
}
