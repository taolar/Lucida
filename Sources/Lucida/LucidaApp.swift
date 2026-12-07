import Foundation
import AppKit
import SwiftUI
import Combine
import LucidaCore

@main
@MainActor
enum LucidaEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())

        // CLI 基准测试子命令：Lucida --benchmark-encode <srcTiff> <outHeic> [quality] [display_p3|srgb]
        if args.first == "--benchmark-encode", args.count >= 3 {
            let src = URL(fileURLWithPath: args[1])
            let out = URL(fileURLWithPath: args[2])
            let q = args.count >= 4 ? (Int(args[3]) ?? 85) : 85
            let cs = (args.count >= 5 && args[4].lowercased() == "srgb") ? OutputColorSpace.sRGB : OutputColorSpace.displayP3
            do {
                let stats = try MetalFusionEngine.shared.encodeDirect(sourceTiff: src, outputHeic: out, quality: q, colorSpace: cs)
                print(String(format: "OK\tW=%d\tH=%d\tdecode=%.3fs\tencode=%.3fs\ttotal=%.3fs",
                             stats.width, stats.height, stats.decodeSeconds, stats.encodeSeconds, stats.totalSeconds))
                exit(0)
            } catch {
                fputs("ERR\t\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        // CLI 截图快照子命令（配置页 / 进度页）
        if (args.first == "--snapshot-ui" || args.first == "--snapshot-progress-ui"), args.count >= 2 {
            let progressMode = (args.first == "--snapshot-progress-ui")
            let outURL = URL(fileURLWithPath: args[1])
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let vm = AppViewModel()
            if args.count >= 3 {
                let dir = URL(fileURLWithPath: args[2])
                if FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.json").path) {
                    vm.attachLightroomSession(dir: dir)
                } else {
                    vm.selectStandaloneFolder(dir)
                }
            }
            if progressMode {
                vm.populateDemoProgressForSnapshot()
            }
            let view = LucidaMainView(vm: vm)
            let hosting = NSHostingView(rootView: view)
            hosting.appearance = NSAppearance(named: .aqua)
            let fitting = hosting.fittingSize
            hosting.frame = CGRect(origin: .zero, size: CGSize(width: 736, height: max(420, fitting.height)))
            hosting.layoutSubtreeIfNeeded()
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: outURL)
                    print("SNAPSHOT_OK\t\(Int(hosting.bounds.width))x\(Int(hosting.bounds.height))")
                    vm.shutdown()
                    exit(0)
                }
            }
            vm.shutdown()
            exit(1)
        }

        let app = NSApplication.shared
        let delegate = LucidaAppDelegate(arguments: args)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class LucidaAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let initialArgs: [String]
    private let vm = AppViewModel()
    private var window: NSWindow?
    private var titleCancellable: AnyCancellable?

    init(arguments: [String]) {
        self.initialArgs = arguments
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let idx = initialArgs.firstIndex(of: "--session"), idx + 1 < initialArgs.count {
            vm.attachLightroomSession(dir: URL(fileURLWithPath: initialArgs[idx + 1]))
        } else if let first = initialArgs.first, first.hasPrefix("/") {
            vm.selectStandaloneFolder(URL(fileURLWithPath: first))
        } else {
            vm.tryAutoConnectLightroomDaemon()
        }
        vm.startActiveSessionWatcher()

        let rootView = LucidaMainView(vm: vm)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = vm.windowTitle
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.titlebarAppearsTransparent = false
        win.titleVisibility = .visible
        win.isOpaque = true
        win.backgroundColor = .windowBackgroundColor
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win

        titleCancellable = Publishers.CombineLatest(vm.$isRunning, vm.$isFinished)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self, let w = self.window else { return }
                w.title = self.vm.windowTitle
            }

        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let first = urls.first {
            vm.selectStandaloneFolder(first)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        vm.shutdown()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
