import AppKit
import WebKit

@MainActor final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var bridge: Bridge?
    private var webView: WKWebView?
    private var window: NSWindow!
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        func group(_ title: String) -> NSMenu {
            let submenu = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
            return submenu
        }
        let app = group("影简-Stage8B3")
        app.addItem(withTitle: "隐藏影简-Stage8B3", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出影简-Stage8B3", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = group("编辑")
        for (label,selector,key) in [("剪切","cut:","x"),("复制","copy:","c"),
                                     ("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle: label, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let windows = group("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu

        guard let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web"),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { fail(); return }
        let home: URL
        do {
            home = try Stage4Data.resolve(in: support)
        } catch {
            fail("无法使用阶段 8 批次 3 独立数据目录。请检查 YJ_DATA_HOME 与目录权限。" + error.localizedDescription)
            return
        }
        let bridge = Bridge(index: index, directory: home)
        self.bridge = bridge
        let view = bridge.makeView()
        self.webView = view
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 840)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1440,screen.width),
                                              height: min(900,screen.height-40)),
                          styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
        window.delegate = self
        window.title = "影简-Stage8B3 0.8.2（阶段8批次3试用版）"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 900, height: 600)
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        bridge.load(view) { self.fail() }
    }

    func fail(_ message: String = "无法启动本地工作台，请检查应用资源。") {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil) // Close and Quit share one confirmation.
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let bridge, let view = webView, bridge.hasPhotos || bridge.pending > 0 else {
            return .terminateNow
        }
        if terminating { return .terminateLater }
        terminating = true
        bridge.flushPage(view) { [weak self] flushed in
            guard let self else { sender.reply(toApplicationShouldTerminate: true); return }
            let finish: () -> Void = {
                if bridge.pending == 0 {
                    sender.reply(toApplicationShouldTerminate: true)
                } else {
                    bridge.onIdle = { sender.reply(toApplicationShouldTerminate: true) }
                }
            }
            if flushed {
                finish()
                return
            }
            let alert = NSAlert()
            alert.messageText = "工程尚未完全保存"
            alert.informativeText = "自动保存失败或仍有任务正在处理。建议先留在影简，待保存完成或处理结束后再退出。"
            alert.addButton(withTitle: "留在影简").keyEquivalent = "\r"
            alert.addButton(withTitle: "仍要退出")
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                finish()
            } else {
                self.terminating = false
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = Application()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}
