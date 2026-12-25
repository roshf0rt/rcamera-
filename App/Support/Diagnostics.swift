import SwiftUI
import UIKit

enum Diagnostics {
    static let key = "diagnosticsEnabled"
    private static let queue = DispatchQueue(label: "RCamera.diagnostics", qos: .utility)
    private static let file = URL.cachesDirectory.appendingPathComponent("RCamera.log")
    private static let previous = URL.cachesDirectory.appendingPathComponent("RCamera.previous.log")
    private static let limit = 256 * 1024
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // Only pass event names, counters and timing data. Never log media, paths or error descriptions.
    static func log(_ event: String, since start: TimeInterval? = nil) {
        guard UserDefaults.standard.object(forKey: key) as? Bool ?? true else { return }
        let date = Date()
        let duration = start.map { " elapsed_ms=\(Int((now - $0) * 1000))" } ?? ""
        queue.async {
            let line = Data("\(formatter.string(from: date)) \(event)\(duration)\n".utf8)
            do {
                if FileManager.default.fileExists(atPath: file.path) {
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    if try handle.seekToEnd() + UInt64(line.count) <= UInt64(limit) {
                        try handle.write(contentsOf: line)
                        return
                    }
                    try remove(previous)
                    try FileManager.default.moveItem(at: file, to: previous)
                }
                try line.write(to: file, options: .atomic)
            } catch {
                NSLog("RCamera diagnostic write failed (%ld)", (error as NSError).code)
            }
        }
    }

    private static func remove(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    static func clear() throws {
        try queue.sync {
            try remove(previous)
            try remove(file)
        }
    }

    static func export(header: String) throws -> URL {
        try queue.sync {
            var data = Data((header + "\n").utf8)
            for url in [previous, file] where FileManager.default.fileExists(atPath: url.path) {
                data.append(try Data(contentsOf: url))
            }
            let url = URL.temporaryDirectory.appendingPathComponent("RCamera-\(UUID().uuidString.prefix(8)).txt")
            try data.write(to: url, options: .atomic)
            return url
        }
    }
}

struct DiagnosticsSection: View {
    @AppStorage(Diagnostics.key) private var enabled = true
    @State private var exportURL: URL?
    @State private var sharing = false
    @State private var confirmClear = false
    @State private var notice: String?

    var body: some View {
        Section("Diagnostics") {
            Toggle("Collect logs", isOn: $enabled)
            Button {
                do {
                    exportURL = try Diagnostics.export(header: "RCamera \(SettingsView.version) | iOS \(UIDevice.current.systemVersion) | UTC")
                    sharing = true
                } catch { notice = "Could not export logs." }
            } label: { Label("Export logs", systemImage: "square.and.arrow.up") }
            Button("Clear logs", role: .destructive) { confirmClear = true }
                .confirmationDialog("Clear diagnostic logs?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear logs", role: .destructive) {
                        do { try Diagnostics.clear(); notice = "Logs cleared." }
                        catch { notice = "Could not clear logs." }
                    }
                }
            Text("Camera events, errors and timings stay on this device (up to 512 KB). No photos, videos or location. Export shares a text file.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $sharing, onDismiss: {
            if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
            exportURL = nil
        }) {
            if let exportURL { LogShare(url: exportURL) }
        }
        .alert(notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") { notice = nil }
        }
    }
}

private struct LogShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
