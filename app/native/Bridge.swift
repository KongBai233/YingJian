import AppKit
import WebKit
import UniformTypeIdentifiers

enum Operation: String {
    case localPlan, localPreview, localCancel, localApply, localFinish, localModelList, localModelImport, localModelRemove
    var isLocal:Bool { rawValue.hasPrefix("local") }
    var invalidatesLocal:Bool {
        changesProject || [.saveProject,.open,.relink,.relinkBackground,.importBackground,
            .materialBackground,.materialSticker,.aiApplyImage,.tetherTrigger].contains(self)
    }
    case colorPreview, checkColorState, materialLook, materialBackground, materialSticker, materialFinish
    case materialReference, materialDiscardReference, materialAdd, materialRefresh, materialCancel
    case materialList, materialThumbnail, materialUpdate, materialRelocate, materialRelocateRoot, materialRemove
    var isStudio:Bool { self == .colorPreview || self == .checkColorState || rawValue.hasPrefix("material") }
    var changesProject:Bool { [.openProject,.newProject,.saveProjectAs,.portableProject].contains(self) }
    case aiPreviewMask
    case aiGetConfig, aiSaveProfile, aiDeleteProfile, aiSaveSecret, aiClearSecret, aiSetRouting, aiSetOffline
    case aiGrantCloudConsent, aiTestConnection, aiDetectCLI, aiLocateCLI, aiPlanCommand, aiCancelRequest, aiGetUsage
    case aiSetImageRouting, aiPickImageReference, aiClearImageReference, aiTestImage, aiGenerateImage, aiApplyImage
    var isAI:Bool { rawValue.hasPrefix("ai") }
    case printPreview, exportPDF
    case tetherDiscover, tetherConnect, tetherTrigger, tetherPoll, tetherDisconnect
    case open, reference, export, loadLooks, saveLooks, importLook, exportLook
    case preview, beginExport, exportOne, importCube, makeCube, exportCube
    case analyzePortrait, previewInpaint, importBackground, relinkBackground, loadStyles, saveStyles
    case saveProject, saveProjectAs, portableProject, recentProjects, openProject, newProject,
         projectPhotos, relink, loadMeta, saveMeta

    static let projectOps: Set<String> = ["saveProject","saveProjectAs","portableProject",
                                         "recentProjects","openProject","newProject","projectPhotos","relink","relinkBackground"]

    @MainActor func panel() -> NSSavePanel? {
        switch self {
        case .loadLooks, .saveLooks, .loadMeta, .saveMeta, .preview, .exportOne, .makeCube,
             .analyzePortrait, .previewInpaint, .loadStyles, .saveStyles:
            return nil
        case .localModelImport:
            let panel = NSOpenPanel()
            panel.title = "导入本地模型"
            panel.message = "可选单个模型文件夹或上一级文件夹。将逐个校验并安装所有通过自检的受信模型。仅本机非商业研究验证，商用许可待核查。"
            panel.prompt = "校验并安装"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            return panel
        case .materialAdd, .materialRelocateRoot, .materialRelocate:
            let panel = NSOpenPanel()
            let folder = self != .materialRelocate
            panel.title = folder ? "选择本机素材文件夹" : "重新定位本机素材"
            panel.message = "仅读取选定素材。索引保存在影简的独立数据目录。"
            panel.canChooseDirectories = folder
            panel.canChooseFiles = !folder
            panel.canCreateDirectories = false
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            return panel
        case .exportLook:
            let panel = NSSavePanel()
            panel.title = "导出配方"
            panel.nameFieldStringValue = "影简配方.json"
            panel.allowedContentTypes = [.json]
            panel.message = "重名时自动添加编号，保留原文件。"
            return panel
        case .exportCube:
            let panel = NSSavePanel()
            panel.title = "导出 3D 色表"
            panel.nameFieldStringValue = "影简色表.cube"
            panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
            panel.message = "重名时自动添加编号，保留原文件。"
            return panel
        case .tetherConnect, .exportPDF:
            let panel = NSOpenPanel()
            panel.title = self == .exportPDF ? "选择印刷 PDF 保存目录" : "选择本机收片目录"
            panel.prompt = self == .exportPDF ? "导出 PDF" : "连接相机"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.resolvesAliases = false
            return panel
        case .export, .beginExport:
            let panel = NSOpenPanel()
            panel.title = self == .export ? "选择成片目录" : "选择导出目录"
            panel.prompt = "导出副本"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            return panel
        case .open, .reference, .importBackground:
            let panel = NSOpenPanel()
            panel.title = self == .importBackground ? "选择背景图片" : (self == .open ? "打开照片" : "选择参考图")
            panel.allowedContentTypes = self == .open ? Photos.mainTypes : [.jpeg,.png]
            if self == .importBackground { panel.resolvesAliases = false }
            panel.allowsMultipleSelection = self == .open
            return panel
        case .importLook:
            let panel = NSOpenPanel()
            panel.title = "导入配方"
            panel.allowedContentTypes = [.json]
            return panel
        case .importCube:
            let panel = NSOpenPanel()
            panel.title = "导入 3D 色表"
            panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data, .plainText, .data]
            return panel
        default: return nil
        }
    }
}

final class Service {
    let photos = Photos()
    let looks: Looks
    let styles: StyleProfiles
    let cubes: Cubes
    let meta: MetaStore
    let projects: ProjectStore
    let local: LocalCoordinator
    private let home: URL
    private let materials: MaterialStore
    fileprivate let photoQueue = DispatchQueue(label:"local.yingjian.photos",qos:.userInitiated)
    fileprivate let references = ReferenceSlot()
    private var background: BackgroundReceipt? {
        didSet { if background == nil { backgroundTimer?.cancel(); backgroundTimer = nil } }
    }
    private var backgroundTimer:DispatchSourceTimer?
    private var sticker: StickerReceipt? {
        didSet { if sticker == nil { stickerTimer?.cancel(); stickerTimer = nil } }
    }
    private var stickerTimer:DispatchSourceTimer?
    private let stylesStateLock = NSLock()
    private var stylesRevision: StyleProfiles.Revision?
    // ExportJobs prunes receipts on init. Validate the root before even listing exports.
    private(set) lazy var exports = ExportJobs(directory: home.appendingPathComponent("exports", isDirectory: true),
                                                projects: projects)

    let ai: AITransport
    let tether: TetherCapture
    init(directory: URL, support: URL? = nil, transport: TetherTransport? = nil, aiCLI: AICLIRunner? = nil) {
        let root = support.map { Looks.libraryDirectory(in: $0) } ?? directory
        home = root
        materials = MaterialStore(directory:root)
        ai = AITransport(directory:root,cli:aiCLI)
        looks = Looks(directory: home)
        styles = StyleProfiles(directory: home)
        cubes = Cubes(directory: home)
        meta = MetaStore(file: home.appendingPathComponent("meta.json"))
        projects = ProjectStore(directory: home.appendingPathComponent("projects", isDirectory: true),
                                photos: photos)
        local = LocalCoordinator(home:home,photos:photos,projects:projects)
        tether = TetherCapture(directory:home.appendingPathComponent("tether", isDirectory:true),
                               photos:photos, projects:projects, transport:transport)
    }

    // URLs come only from AppKit. No web-supplied path is used as a file location.
    func perform(_ op: Operation, data: Object, urls: [URL], selection:UUID? = nil,
                 localEpoch:UUID? = nil, removalConfirmed:Bool = false) throws -> Object {
        if op.isLocal {
            if op != .localCancel && (background != nil || sticker != nil) { return LocalFailure.response(LocalFailure.busy,data:data) }
            return local.perform(op,data:data,urls:urls,confirmed:removalConfirmed,expected:localEpoch)
        }
        if op.invalidatesLocal { local.invalidate() }
        if op.isStudio {
            do { return try studio(op,data,urls,selection) }
            catch { return Studio.failure(error) }
        }
        if op.isAI {
            do {
                if op == .aiPlanCommand, let text = data["text"] as? String, AIPlanner.localOnly(text) {
                    throw LocalFailure.error("UNSUPPORTED")
                }
                if op == .aiPreviewMask { return try previewMask(data) }
                return try ai.perform(op.rawValue,data:data,urls:urls)
            }
            catch { return AIError.payload(error) }
        }
        // Cleanup must work even after the data root becomes unavailable.
        if op == .tetherDisconnect { return try tether.perform(op, data:data, urls:urls) }
        if op.changesProject {
            references.clear()
            rollbackBackground()
            rollbackSticker()
            ai.cancelAll()
            try tether.stop()
        }
        if (background != nil || sticker != nil), [.saveProject,.relink,.relinkBackground].contains(op) {
            throw Failure(sticker != nil ? "请先完成或取消本次贴纸添加。" : "请先完成或取消本次换底。")
        }
        try Stage4Data.validate(home, create: true)
        for url in urls {
            try Stage4Data.excludeLegacy(url)
            if op == .importBackground { try materials.checkExternalBackground(url) }
            else { try Stage4Data.excludeLegacy(url.resolvingSymlinksInPath()) }
        }
        let invalid = Failure("请求参数不完整或格式有误。")
        switch op {
        case .printPreview, .exportPDF:
            return try photos.printRequest(data, preview: op == .printPreview, urls:urls)
        case .tetherDiscover,.tetherConnect,.tetherTrigger,.tetherPoll,.tetherDisconnect:
            return try tether.perform(op, data:data, urls:urls)
        case .open, .reference:
            guard !urls.isEmpty, op == .open || urls.count == 1 else { throw invalid }
            return photos.open(urls, reference: op == .reference)
        case .export:
            guard let folder = urls.first, let items = data["items"] as? [Object], !items.isEmpty,
                  let name = data["format"] as? String, let format = Format(rawValue: name)
            else { throw invalid }
            let bg = try Pro.parseHexColor(data["bg"])
            var requireBg = false
            if let raw = data["requireBg"] {
                guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw invalid }
                requireBg = flag.boolValue
            }
            return photos.export(items, format: format, to: folder,
                                 bg: bg, requireBgForTransparent: requireBg, color: try ExportColor(data),
                                 naming: try data["naming"].map(ExportNaming.init), options: try OutputOptions(data))
        case .importBackground:
            guard urls.count == 1, let url = urls.first else { throw invalid }
            return try photos.openBackground(url)
        case .loadStyles:
            let state = try styles.loadState()
            stylesStateLock.lock()
            stylesRevision = state.revision
            stylesStateLock.unlock()
            return ["profiles": state.profiles, "version": state.revision.jsonValue]
        case .saveStyles:
            guard let profiles = data["profiles"] as? [Object] else { throw invalid }
            let expected: StyleProfiles.Revision
            if let raw = data["expectedVersion"] {
                if raw is NSNull {
                    expected = .missing
                } else if let hex = raw as? String, ProjectDisk.isDigest(hex) {
                    expected = .digest(hex)
                } else {
                    throw Failure("风格档案版本参数无效，请刷新后重试。")
                }
            } else {
                stylesStateLock.lock()
                let remembered = stylesRevision
                stylesStateLock.unlock()
                guard let remembered else {
                    throw Failure("请先读取本机风格档案后再保存。")
                }
                expected = remembered
            }
            let next = try styles.save(profiles, expected: expected)
            stylesStateLock.lock()
            stylesRevision = next
            stylesStateLock.unlock()
            return ["version": next.jsonValue]
        case .loadLooks:
            return ["looks": try looks.load()]
        case .saveLooks:
            guard let list = data["looks"] as? [Object] else { throw invalid }
            try looks.save(list)
            return [:]
        case .importLook:
            guard let url = urls.first else { throw invalid }
            return ["text": try looks.importText(url)]
        case .exportLook:
            guard let url = urls.first, let text = data["text"] as? String else { throw invalid }
            return ["path": try looks.exportText(text, to: url)]
        case .preview:
            guard let id = data["id"] as? String, !id.isEmpty else { throw invalid }
            if let raw = data["format"], !(raw is String) { throw invalid }
            return try photos.preview(id:id, v:data["v"], pro:data["pro"], watermark:data["watermark"],
                                      icc:ExportColor(data).icc, format:data["format"] as? String,
                                      bg:Pro.parseHexColor(data["bg"]), flattenPSD:EditInput.flag(data["flattenPSD"]))
        case .analyzePortrait:
            guard let id = data["id"] as? String, !id.isEmpty else { throw invalid }
            guard Set(data.keys).isSubset(of:["id","pro"]) else { throw invalid }
            if let pro = data["pro"] { return try photos.analyzePortrait(id:id,pro:pro) }
            return try photos.analyzePortrait(id:id)
        case .previewInpaint:
            guard let id = data["id"] as? String, !id.isEmpty else { throw invalid }
            return try photos.previewInpaint(id: id, v: data["v"], pro: data["pro"],
                                              target: data["target"],
                                              protect: data["protect"],
                                              protectPoints: data["protectPoints"],
                                              allowFaces: data["allowFaces"],
                                              usePersonMask: data["usePersonMask"])
        case .beginExport:
            guard let folder = urls.first else { throw invalid }
            let project = projects.activeIdentity.uuidString
            let batch = data["batch"] as? String
            let ids = (data["ids"] as? [String])?.map { String($0.prefix(200)) }
            return try exports.begin(folder, project: project, batch: batch, ids: ids)
        case .exportOne:
            return try exports.exportOne(data, photos:photos)
        case .importCube:
            guard let url = urls.first else { throw invalid }
            let text = try cubes.importText(url)
            _ = try ColorRecipe.cube(Data(text.utf8))
            return ["text":text]
        case .makeCube:
            let size = (data["size"] as? NSNumber)?.intValue ?? 33
            guard (2...65).contains(size) else { throw invalid }
            return ["text": try Cubes.makeCube(v: data["v"], pro: data["pro"], size: size)]
        case .exportCube:
            guard let url = urls.first, let text = data["text"] as? String else { throw invalid }
            return ["path": try cubes.exportText(text, to: url)]
        case .loadMeta:
            return ["meta": try meta.load()]
        case .saveMeta:
            guard let obj = data["meta"] as? Object else { throw invalid }
            try meta.save(obj)
            return [:]
        default:
            return try projects.perform(op.rawValue, data: data, urls: urls)
        }
    }
}

@MainActor final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let index: URL
    private var imported = false
    private var browsing = false
    // main.swift uses this guard to decide whether the page needs flushing.
    var hasPhotos: Bool { imported || browsing }
    private(set) var pending = 0
    var onIdle: (() -> Void)?
    private var colorPending: (() -> Void)?
    private var colorRunning = false
    private var colorRevision = UUID()
    private var studioEpoch = UUID()
    private var localSession = UUID()
    private var localPanel = false
    private let localControl = DispatchQueue(label:"local.yingjian.local-control",qos:.userInitiated)
    private let scanControl = DispatchQueue(label:"local.yingjian.scan-control",qos:.userInitiated)
    private var preview:ImagePreview?
    private var maskWork:DispatchWorkItem?
    private var sendingAlert:NSAlert?
    private var sendingTicket:AITransport.Ticket?
    private let service: Service
    private let modelQueue = DispatchQueue(label:"local.yingjian.model", qos:.userInitiated)
    private let configQueue = DispatchQueue(label:"local.yingjian.config", qos:.userInitiated)
    private var queue:DispatchQueue { service.photoQueue }

    init(index: URL, directory: URL, support: URL? = nil) {
        self.index = index.absoluteURL
        self.service = Service(directory: directory, support: support)
    }

    /// Ask the page to pause work, auto-save and finish its in-flight item.
    /// Resolves true only when window.yjFlush() explicitly resolves to boolean true.
    func flushPage(_ view: WKWebView, done: @escaping (Bool) -> Void) {
        service.local.invalidate()
        invalidateImages()
        invalidateStudio()
        view.callAsyncJavaScript(
            "return typeof window.yjFlush === 'function' ? (await window.yjFlush()) === true : true;",
            arguments: [:], in: nil, in: .page
        ) { result in
            let ok = (try? result.get() as? NSNumber).map {
                CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue
            } == true
            self.queue.async(execute: DispatchWorkItem { [service = self.service] in
                try? service.tether.stop()
                DispatchQueue.main.async { done(ok) }
            })
        }
    }

    func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "yj")
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }

    func load(_ view: WKWebView, failure: @escaping () -> Void) {
        let filters = ["^https?://", "^wss?://", "^ftp://"].map { pattern in
            #"{"trigger":{"url-filter":"\#(pattern)"},"action":{"type":"block"}}"#
        }
        let rules = "[" + filters.joined(separator: ",") + "]"
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "YJOffline", encodedContentRuleList: rules) {
            list, _ in
            guard let list else { failure(); return }
            view.configuration.userContentController.add(list)
            view.loadFileURL(self.index, allowingReadAccessTo: self.index.deletingLastPathComponent())
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let ownPage = action.targetFrame?.isMainFrame == true && action.request.url == index
        decisionHandler(ownPage && action.navigationType == .other ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        invalidateLocalSession()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        invalidateLocalSession()
    }
    private func invalidateLocalSession() {
        localSession = UUID()
        service.local.invalidate(endSession:true)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        completionHandler(nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "yj", message.frameInfo.isMainFrame,
              message.frameInfo.request.url == index, let view = message.webView,
              let request = message.body as? Object, let id = request["id"] as? String else { return }

        func reply(_ result: Object?, _ error: String?) {
            let args: Object = ["rid": id, "payload": (result as Any?) ?? NSNull(),
                                "problem": (error as Any?) ?? NSNull()]
            view.callAsyncJavaScript("window.yjReply(rid,payload,problem)", arguments: args, in: nil, in: .page)
        }
        guard let key = request["op"] as? String, let op = Operation(rawValue:key) else { reply(nil,"请求无效。"); return }
        if op.isLocal {
            guard !id.isEmpty, Set(request.keys) == ["id","op","data"], let data = request["data"] as? Object else {
                reply(LocalFailure.response(AIError.invalid,data:request["data"] as? Object ?? [:]),nil); return
            }
            handleLocal(op,data:data,window:view.window) { reply($0,nil) }
            return
        }
        guard let data = request["data"] as? Object else { reply(nil,"请求无效。"); return }
        if op.invalidatesLocal { service.local.invalidate() }
        if op == .preview { service.local.observePreview(data) }
        if op == .aiGenerateImage && (data["pro"] as? Object)?["localResult"] != nil {
            reply(AIError.payload(LocalFailure.error("UNSUPPORTED")),nil); return
        }

        if op.isStudio {
            guard Set(request.keys) == ["id","op","data"] else { reply(Studio.failure(AIError.invalid),nil); return }
            handleStudio(op,data:data,window:view.window) { reply($0,nil) }
            return
        }
        if op.isAI {
            guard Set(request.keys) == ["id","op","data"] else { reply(AIError.payload(AIError.invalid),nil); return }
            if op == .aiPlanCommand,let text = data["text"] as? String,AIPlanner.localOnly(text) {
                reply(AIError.payload(LocalFailure.error("UNSUPPORTED")),nil); return
            }
            handleAI(op,data:data,window:view.window) { reply($0,nil) }
            return
        }
        if op.changesProject { invalidateImages(); invalidateStudio() }
        func start(_ urls: [URL]) {
            pending += 1
            let requested = ProcessInfo.processInfo.systemUptime
            queue.async(execute: DispatchWorkItem { [service] in
                let result = Result { () -> Object in
                    if op == .tetherTrigger, ProcessInfo.processInfo.systemUptime - requested > 2 {
                        throw Failure("快门请求已过期，未触发拍摄。")
                    }
                    return try service.perform(op, data: data, urls: urls)
                }
                DispatchQueue.main.async {
                    self.pending -= 1
                    defer { if self.pending == 0 { self.onIdle?() } }
                    switch result {
                    case .success(let value):
                        if let photos = value["photos"] as? [Object], !photos.isEmpty { self.imported = true }
                        if op == .tetherDiscover { self.browsing = true }
                        if [.tetherDisconnect,.openProject,.newProject,.saveProjectAs,.portableProject].contains(op) {
                            self.browsing = false
                        }
                        reply(value, nil)
                    case .failure(let error): reply(nil, error.localizedDescription)
                    }
                }
            })
        }
        let panel: NSSavePanel?
        if Operation.projectOps.contains(op.rawValue) {
            panel = ProjectStore.panel(op.rawValue, data: data)
        } else {
            panel = op.panel()
        }
        guard let panel else { start([]); return }
        guard let window = view.window, window.attachedSheet == nil else {
            reply(nil, "请先完成当前文件选择。")
            return
        }
        func present() {
            guard window.attachedSheet == nil else { reply(nil, "请先完成当前文件选择。"); return }
            panel.beginSheetModal(for: window) { response in
                guard response == .OK else { reply(["cancelled": true], nil); return }
                if let open = panel as? NSOpenPanel { start(open.urls) }
                else if let url = panel.url { start([url]) }
                else { reply(nil, "未选择文件。") }
            }
        }
        guard op == .tetherConnect else { present(); return }
        queue.async(execute: DispatchWorkItem { [service] in
            let check = Result { try service.tether.checkConnect(data) }
            DispatchQueue.main.async {
                switch check {
                case .failure(let error): reply(nil,error.localizedDescription)
                case .success: present()
                }
            }
        })
    }
}

// AI controls and request reservation must not queue behind a slow transfer or photo render.
extension Bridge {
    private func handleAI(_ op:Operation, data:Object, window:NSWindow?, reply:@escaping(Object)->Void) {
        let name = op.rawValue, ai = service.ai
        pending += 1
        func finish(_ payload:Object) {
            pending -= 1
            reply(payload)
            if pending == 0 { onIdle?() }
        }
        func submit(_ queue:DispatchQueue, _ work:@escaping() throws -> Object) {
            queue.async(execute:DispatchWorkItem {
                let payload:Object
                do { payload = try work() }
                catch { payload = AIError.payload(error) }
                DispatchQueue.main.async { finish(payload) }
            })
        }
        do {
            switch op {
            case .aiPreviewMask:
                startMask(data,finish:finish)
            case .aiPickImageReference:
                try pickReference(data,window:window,finish:finish)
            case .aiClearImageReference:
                guard data.count == 1, let raw = data["referenceId"] as? String,
                      let id = UUID(uuidString:raw) else { throw AIError.invalid }
                service.references.clear(id:id)
                finish(["ok":true])
            case .aiTestImage,.aiGenerateImage:
                try startImage(op,data:data,window:window,finish:finish)
            case .aiApplyImage:
                try applyImage(data,finish:finish)
            case .aiCancelRequest,.aiSetOffline:
                let value = try ai.perform(name,data:data)
                if op == .aiSetOffline || value["cancelled"] as? Bool == true { discardImages() }
                finish(value)
            case .aiTestConnection,.aiPlanCommand:
                let ticket = try ai.reserve(data)
                submit(modelQueue) { try ai.execute(name,data:data,ticket:ticket) }
            case .aiLocateCLI:
                guard data.count == 1, let tool = data["tool"] as? String, ["claude","codex","gemini"].contains(tool)
                else { throw AIError.invalid }
                guard let window, window.attachedSheet == nil else { throw AIError.cancelled }
                let panel = NSOpenPanel()
                panel.title = "定位 \(tool) 可执行文件"
                panel.prompt = "校验"
                panel.canChooseDirectories = false
                panel.canChooseFiles = true
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = false
                panel.resolvesAliases = false
                panel.beginSheetModal(for:window) { [configQueue] response in
                    guard response == .OK, let url = panel.url else { finish(AIError.payload(AIError.cancelled)); return }
                    submit(configQueue) { try ai.perform(name,data:data,urls:[url]) }
                }
            case .aiSaveSecret,.aiGrantCloudConsent:
                if op == .aiGrantCloudConsent, data["granted"] as? Bool != true {
                    invalidateImages()
                    submit(configQueue) { try ai.perform(name,data:data) }; return
                }
                guard let window, window.attachedSheet == nil else { throw AIError.cancelled }
                if op == .aiSaveSecret { invalidateImages() }
                configQueue.async(execute:DispatchWorkItem { [configQueue] in
                    let result = Result { try ai.snapshot(name,data:data) }
                    DispatchQueue.main.async {
                        guard case .success(let snapshot) = result else {
                            if case .failure(let error) = result { finish(AIError.payload(error)) }
                            return
                        }
                        guard window.attachedSheet == nil else { finish(AIError.payload(AIError.cancelled)); return }
                        let p = snapshot.profile
                        let alert = NSAlert()
                        let saving = op == .aiSaveSecret
                        let field = NSSecureTextField(frame:NSRect(x:0,y:0,width:350,height:26))
                        let target = "\(p.name) · \(p.model)\n\(p.baseURL)\n\n"
                        alert.messageText = saving ? "设置或替换此档案的密钥" : "允许本次运行向此云端发送文字？"
                        if saving {
                            alert.informativeText = target + "密钥仅保存在本机钥匙串。保存会撤销该档案的云端授权。"
                            field.placeholderString = "输入 API 密钥"
                            alert.accessoryView = field
                            alert.window.initialFirstResponder = field
                        } else {
                            alert.informativeText = target + "允许连接测试、中文指令解析及自动备用时发送指令文字、人物编号和调色值。不会发送照片、像素、文件名或路径。服务可能收费，超时切换备用可能额外计费。授权仅本次运行有效，可在 AI 接入中心撤回或切回离线模式。"
                        }
                        alert.addButton(withTitle:"取消").keyEquivalent = "\r"
                        alert.addButton(withTitle:saving ? "保存":"同意").keyEquivalent = ""
                        alert.beginSheetModal(for:window) { button in
                            defer { field.stringValue = "" }
                            guard button == .alertSecondButtonReturn else { finish(AIError.payload(AIError.cancelled)); return }
                            let secret = saving ? field.stringValue : nil
                            submit(configQueue) { try ai.confirmed(name,data:data,snapshot:snapshot,secret:secret) }
                        }
                    }
                })
            default:
                if [.aiSaveProfile,.aiDeleteProfile,.aiClearSecret,.aiSetRouting,.aiSetImageRouting].contains(op) {
                    invalidateImages()
                }
                submit(configQueue) { try ai.perform(name,data:data) }
            }
        } catch { finish(AIError.payload(error)) }
    }
}

private struct ImageBinding:Equatable {
    let photo:String
    let index,epoch:Int
    init(_ data:Object) throws {
        guard let photo = data["photoId"] as? String, (1...128).contains(photo.count),
              photo.range(of:#"[/\\\p{C}]"#,options:.regularExpression) == nil,
              let index = try? number(data["baseIdx"],0...2147483647,"步骤"),
              let epoch = try? number(data["projectEpoch"],0...2147483647,"工程") else { throw AIError.invalid }
        self.photo = photo
        self.index = Int(index)
        self.epoch = Int(epoch)
    }
    func response(_ request:String) -> Object {
        ["ok":true,"requestId":request,"photoId":photo,"baseIdx":index,"projectEpoch":epoch]
    }
}

private struct ImageOrigin:Equatable {
    let binding:ImageBinding
    let project:UUID
    let digest:String
    let epoch:UInt64
}

extension Service {
    // Photo queue only. This local draft has no route, upload ticket or generation consent.
    func previewMask(_ data:Object) throws -> Object {
        guard Set(data.keys) == ["photoId","baseIdx","projectEpoch","revision","v","pro","confirmPreview8bit","input"],
              let revision = try? number(data["revision"],0...2147483647,"选区版本"),
              let v = data["v"] as? [NSNumber], v.count == 10, v.allSatisfy(validNumber),
              let pro = data["pro"] as? Object,
              let flag = try? EditInput.flag(data["confirmPreview8bit"]),
              let input = data["input"] as? Object else { throw AIError.invalid }
        let binding = try ImageBinding(data)
        guard pro["localResult"] == nil else { throw LocalFailure.error("UNSUPPORTED") }
        let draft = try AIGenCodec.validateMask(input)
        let old = try origin(binding)
        let base:CGImage
        do {
            base = try photos.generationBase(id:binding.photo,v:v,pro:pro,confirm8bit:flag)
        } catch let e as AIError where e.code == "CONFIRM_8BIT" {
            throw AIError("CONFIRM_8BIT","请先确认仅在本机用 8 位副本预览选区。")
        }
        guard old.epoch == ai.epoch else { throw AIError.stale }
        var result = try AIGenImage.previewMask(base:base,draft:draft)
        try verify(old,pro:pro)
        result["ok"] = true
        result["photoId"] = binding.photo
        result["baseIdx"] = binding.index
        result["projectEpoch"] = binding.epoch
        result["revision"] = Int(revision)
        return result
    }
}
private struct ImageReference {
    let id = UUID()
    let origin:ImageOrigin
    let png:AIGenPNG
    var material:MaterialSelection? = nil
}
private struct ImagePreview {
    let id = UUID()
    let request:String
    let ticket:AITransport.Ticket
    let origin:ImageOrigin
    let pro:Object
    let task:String
    let result:AIGenResult
    let info:Object
    func matches(_ data:Object) throws -> Bool {
        guard Set(data.keys) == ["photoId","requestId","baseIdx","projectEpoch","previewId"],
              let raw = data["previewId"] as? String, let request = data["requestId"] as? String,
              let previewID = UUID(uuidString:raw), let requestID = UUID(uuidString:request) else { throw AIError.invalid }
        let binding = try ImageBinding(data)
        return previewID == id && ticket.uuid == requestID && binding == origin.binding
    }
}

private extension Service {
    static let sourceChanged = AIError("SOURCE_CHANGED","原照片或依赖素材不可用，请重新定位。")
    static let referenceInvalid = AIError("REFERENCE_INVALID","参考图不可用，请重新选择本机 JPEG 或 PNG。")

    // Called on the photo queue, including the rechecks just before send and commit.
    func origin(_ binding:ImageBinding) throws -> ImageOrigin {
        guard let source = photos.projectSource(binding.photo) else { throw Self.sourceChanged }
        return ImageOrigin(binding:binding,project:projects.activeIdentity,digest:source.sha256,epoch:ai.epoch)
    }
    func verify(_ old:ImageOrigin, pro:Object) throws {
        guard try origin(old.binding) == old else { throw AIError.stale }
        do { try photos.validateReuse(id:old.binding.photo,pro:pro,watermark:nil) }
        catch { throw Self.sourceChanged }
    }
    func register(_ image:ImagePreview) throws -> Object {
        try ai.checkImage(image.ticket)
        try verify(image.origin,pro:image.pro)
        let directory = home.appendingPathComponent("generated",isDirectory:true)
        try Stage4Data.validate(home)
        try Stage4Data.validate(directory,create:true)
        var st = stat()
        guard lstat(directory.path,&st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            throw AIError.storage
        }
        try ai.checkImage(image.ticket)
        let asset = try photos.registerGeneration(image.result,directory:directory)
        do {
            try ai.checkImage(image.ticket)
            try verify(image.origin,pro:image.pro)
            var generated:Object = ["asset":asset,"task":image.task]
            generated["source"] = image.info["source"]
            generated["elapsedMs"] = image.info["elapsedMs"]
            guard try AIGenImage.asset(generated) != nil else { throw AIError.storage }
            return generated
        } catch {
            photos.rollbackGeneration(asset)
            throw error
        }
    }

    static func loadReference(_ url:URL, origin:ImageOrigin) throws -> (ImageReference,String) {
        do {
            guard url.isFileURL, ["png","jpg","jpeg"].contains(url.pathExtension.lowercased()) else {
                throw referenceInvalid
            }
            try ProjectDisk.directory(url.deletingLastPathComponent())
            try ProjectDisk.regular(url)
            let values = try url.resourceValues(forKeys:[.isAliasFileKey,.isSymbolicLinkKey,.isRegularFileKey,.isUbiquitousItemKey])
            guard values.isAliasFile == false, values.isSymbolicLink == false, values.isRegularFile == true,
                  values.isUbiquitousItem != true else { throw referenceInvalid }
            let png = try AIGenImage.reference(url)
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceThumbnailMaxPixelSize:192] as CFDictionary
            let bytes = NSMutableData()
            guard let source = CGImageSourceCreateWithData(png.data as CFData,nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source,0,opts),
                  let dst = CGImageDestinationCreateWithData(bytes,UTType.png.identifier as CFString,1,nil) else {
                throw referenceInvalid
            }
            CGImageDestinationAddImage(dst,thumb,nil)
            guard CGImageDestinationFinalize(dst) else { throw referenceInvalid }
            return (ImageReference(origin:origin,png:png),"data:image/png;base64," + bytes.base64EncodedString())
        } catch { throw referenceInvalid }
    }

    func imageWork(_ op:Operation, data:Object, ticket:AITransport.Ticket,
                   reference:ImageReference?, photoQueue:DispatchQueue,
                   confirm:(Object) throws -> Bool) throws -> (Object,ImagePreview?) {
        guard (data["pro"] as? Object)?["localResult"] == nil else { throw LocalFailure.error("UNSUPPORTED") }
        try ai.checkImage(ticket)
        let test = op == .aiTestImage
        guard let request = data["requestId"] as? String else { throw AIError.invalid }
        let spec:AIGenSpec
        if test {
            spec = AIGenSpec(task:"generativeRemove",text:"移除中央色块并补全背景",margins:[0,0,0,0],
                             selection:["rects":[[0.375,0.375,0.25,0.25]],"strokes":[]],protection:[:],referenceId:nil)
        } else {
            guard let input = data["input"] as? Object else { throw AIError.invalid }
            spec = try AIGenCodec.validate(input)
        }
        // Only this one local field may be removed. Transport still checks every other key.
        var transportData = data
        var expectedMask:String?
        if let raw = transportData.removeValue(forKey:"maskKey") {
            guard op == .aiGenerateImage, spec.task != "outpaint",
                  let key = raw as? String, ProjectDisk.isDigest(key) else { throw AIError.invalid }
            expectedMask = key
        }
        let profile = try ai.imageProfile(op.rawValue,data:transportData,ticket:ticket,task:spec.task)
        let frame:AIGenFrame
        var bound:ImageOrigin?
        let pro = data["pro"] as? Object
        if test {
            frame = try AIGenImage.testFrame(kind:profile.kind)
        } else {
            let binding = try ImageBinding(data)
            guard let v = data["v"] as? [NSNumber], v.count == 10, v.allSatisfy(validNumber),
                  let pro, let flag = try? EditInput.flag(data["confirm8bit"]) else { throw AIError.invalid }
            let old = try photoQueue.sync { try origin(binding) }
            var ref:AIGenPNG?
            let material = reference?.material
            if let raw = spec.referenceId {
                guard let reference, reference.id == UUID(uuidString:raw), reference.origin == old
                else { throw Self.referenceInvalid }
                if let material { try photoQueue.sync { _ = try material.resolve(materials) } }
                ref = reference.png
            }
            let base = try photoQueue.sync { () throws -> CGImage in
                try ai.checkImage(ticket)
                guard try origin(binding) == old else { throw AIError.stale }
                do { return try photos.generationBase(id:binding.photo,v:v,pro:pro,confirm8bit:flag) }
                catch let e as AIError { throw e }
                catch { throw Self.sourceChanged }
            }
            try ai.checkImage(ticket)
            frame = try AIGenImage.prepare(base:base,spec:spec,reference:ref,kind:profile.kind)
            if let expectedMask {
                guard frame.featherPx == spec.featherPx,
                      AIGenImage.maskKey(width:frame.width,height:frame.height,featherPx:frame.featherPx,
                                         allowed:frame.allowed) == expectedMask
                else { throw AIError.stale }
            }
            bound = old
            ticket.verifySource = { [weak self] in
                guard let self else { throw AIError.stale }
                try photoQueue.sync {
                    try self.verify(old,pro:pro)
                    if let material {
                        try self.projects.checkColorAccess()
                        _ = try material.resolve(self.materials)
                    }
                }
            }
        }
        let (result,info) = try ai.executeImage(op.rawValue,data:transportData,ticket:ticket,frame:frame,
                                               profile:profile,spec:spec,confirm:confirm)
        var value = info
        value["requestId"] = request
        value["ok"] = true
        guard let bound, let pro else {
            value["capability"] = "imageEdit"
            return (value,nil)
        }
        let preview = ImagePreview(request:request,ticket:ticket,origin:bound,pro:pro,
                                   task:spec.task,result:result,info:info)
        value.merge(bound.binding.response(request)) { _,new in new }
        value["previewId"] = preview.id.uuidString
        value["width"] = result.width
        value["height"] = result.height
        value["before"] = result.before
        value["after"] = result.after
        return (value,preview)
    }
}

// This one-shot answer is private to the sheet, never a field supplied by WebKit.
private final class ImageDecision {
    let ready = DispatchSemaphore(value:0)
    var allowed = false
    func resolve(_ allowed:Bool) {
        self.allowed = allowed
        ready.signal()
    }
}

// NSAlert does not always recognize a localized Cancel title on a different
// system language. Handle Escape within this sheet, never via a global monitor.
private final class ImageConsentDetails:NSScrollView {
    weak var cancelButton:NSButton?
    override func performKeyEquivalent(with event:NSEvent) -> Bool {
        if event.charactersIgnoringModifiers == "\u{1b}", let cancelButton {
            cancelButton.performClick(nil)
            return true
        }
        return super.performKeyEquivalent(with:event)
    }
}

// Written on the photo queue, read only by the item's main-queue completion.
private final class MaskReply {
    var payload = AIError.payload(AIError.stale)
}

private extension Bridge {
    func startMask(_ data:Object,finish:@escaping(Object)->Void) {
        maskWork?.cancel()
        let epoch = service.ai.epoch
        let reply = MaskReply()
        let work = DispatchWorkItem { [service] in
            guard service.ai.epoch == epoch else { return }
            do { reply.payload = try service.previewMask(data) }
            catch { reply.payload = AIError.payload(error) }
        }
        // A cancelled, never-started item still settles its own WebKit request.
        work.notify(queue:.main) { [self,service] in
            let current = maskWork === work
            if current { maskWork = nil }
            guard current, self.service === service, service.ai.epoch == epoch else {
                finish(AIError.payload(AIError.stale))
                return
            }
            finish(reply.payload)
        }
        maskWork = work
        queue.async(execute:work)
    }

    func clearReference() {
        service.references.clear()
    }
    func discardImages() {
        maskWork?.cancel()
        maskWork = nil
        preview = nil
        clearReference()
        if let sheet = sendingAlert?.window, let parent = sheet.sheetParent {
            parent.endSheet(sheet,returnCode:.cancel)
        }
    }
    func invalidateImages() {
        service.ai.cancelAll()
        discardImages()
    }

    func pickReference(_ data:Object,window:NSWindow?,finish:@escaping(Object)->Void) throws {
        guard data.count == 3 else { throw AIError.invalid }
        let binding = try ImageBinding(data)
        guard let window, window.attachedSheet == nil else { throw AIError.cancelled }
        guard !service.ai.imageBusy else { throw AIError("CONFLICT","请先取消当前生成任务。") }
        let revision = service.references.begin(binding)
        let panel = NSOpenPanel()
        panel.title = "选择一张本机参考图"
        panel.message = "整幅参考图将作为可见内容，选择后暂存去除元数据的副本。"
        panel.allowedContentTypes = [.jpeg,.png]
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for:window) { [self] response in
            guard response == .OK, panel.urls.count == 1, let url = panel.url else {
                finish(AIError.payload(AIError.cancelled)); return
            }
            guard service.references.current(revision) else { finish(AIError.payload(AIError.stale)); return }
            modelQueue.async(execute:DispatchWorkItem { [service,queue] in
                let result = Result { () throws -> (ImageReference,String) in
                    let origin = try queue.sync { try service.studioOrigin(binding) }
                    let selected = try Service.loadReference(url,origin:origin)
                    guard try queue.sync(execute:{ try service.studioOrigin(binding) }) == origin else { throw AIError.stale }
                    return selected
                }
                DispatchQueue.main.async {
                    do {
                        let (ref,thumb) = try result.get()
                        guard self.service === service, ref.origin.epoch == service.ai.epoch,
                              service.references.publish(ref,revision) else { throw AIError.stale }
                        finish(["ok":true,"referenceId":ref.id.uuidString,"width":ref.png.width,
                                "height":ref.png.height,"bytes":ref.png.data.count,"thumb":thumb])
                    } catch { finish(AIError.payload(error)) }
                }
            })
        }
    }

    func startImage(_ op:Operation,data:Object,window:NSWindow?,finish:@escaping(Object)->Void) throws {
        // Even failed reservation consumes the submitted selection. No preview retains it.
        let ref = op == .aiGenerateImage ? service.references.take() : nil
        let ticket = try service.ai.reserveImage(data)
        modelQueue.async(execute:DispatchWorkItem { [service,queue] in
            let result = Result {
                try service.imageWork(op,data:data,ticket:ticket,reference:ref,photoQueue:queue) { list in
                    let decision = ImageDecision()
                    DispatchQueue.main.async {
                        self.showImageConsent(list,ticket:ticket,window:window,decision:decision)
                    }
                    while decision.ready.wait(timeout:.now() + .milliseconds(200)) == .timedOut {
                        do { try service.ai.checkImage(ticket) }
                        catch {
                            DispatchQueue.main.async {
                                if self.sendingTicket === ticket, let sheet = self.sendingAlert?.window {
                                    sheet.sheetParent?.endSheet(sheet,returnCode:.cancel)
                                }
                            }
                            throw error
                        }
                    }
                    try service.ai.checkImage(ticket)
                    return decision.allowed
                }
            }
            DispatchQueue.main.async {
                do {
                    let (value,image) = try result.get()
                    if let image {
                        do { try service.ai.checkImage(ticket) }
                        catch {
                            throw (error as? AIError ?? .stale).afterSend(image.request,
                                ms:value["elapsedMs"] as? Int ?? 0,saved:value["usageSaved"] as? Bool == true)
                        }
                        self.preview = image
                    }
                    finish(value)
                } catch {
                    service.ai.finishImage(ticket)
                    finish(AIError.payload(error))
                }
            }
        })
    }

    func showImageConsent(_ list:Object,ticket:AITransport.Ticket,window:NSWindow?,decision:ImageDecision) {
        let tasks = ["imageTest":"图像编辑测试（纯合成图，不含当前照片）","outpaint":"生成式扩图",
                     "changeClothes":"参考图换装","generativeRemove":"选区消除","backgroundGen":"背景生成"]
        let roles = ["synthetic":"合成测试图","photo":"当前画布","alphaMask":"透明编辑蒙版",
                     "guideMask":"黑白引导蒙版","reference":"整幅参考图"]
        guard let window, window.attachedSheet == nil, (try? service.ai.checkImage(ticket)) != nil,
              let target = list["target"] as? String, let url = URLComponents(string:target), let host = url.host,
              url.scheme == "https" || (url.scheme == "http" && Studio.loopback(host)),
              let name = list["name"] as? String, let model = list["model"] as? String,
              let raw = list["task"] as? String, let task = tasks[raw], let text = list["text"] as? String,
              let images = list["images"] as? [Object], let limit = list["maxBodyBytes"] as? Int
        else { decision.resolve(false); return }
        let local = Studio.loopback(host)
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        var root = url
        root.path = String(root.path.split(separator:"/",omittingEmptySubsequences:false).dropLast(2).joined(separator:"/"))
        var lines = ["档案 \(name)  ·  模型 \(model)","服务根 \(root.string ?? "")  ·  端口 \(port)",
                     "请求目标 \(target)","任务 \(task)","画面要求 \(text.isEmpty ? "无" : text)（另含固定任务提示）"]
        for item in images {
            guard let key = item["role"] as? String, let role = roles[key], let w = item["width"] as? Int,
                  let h = item["height"] as? Int, let bytes = item["bytes"] as? Int, let max = item["maxBytes"] as? Int
            else { decision.resolve(false); return }
            lines.append("\(role) PNG  \(w) × \(h)  \(bytes) 字节（上限 \(max)）")
        }
        if images.count == 2 { lines.append("不含参考图") }
        lines.append("请求总上限 \(limit) 字节")
        let alert = NSAlert()
        alert.messageText = local ? "仅本次向本机服务发送图像？" : "仅本次向云端发送图像？"
        alert.informativeText = "已移除 GPS 定位、EXIF、XMP、IPTC、相机时间、文件名与路径。画面本身仍可能识别人或地点。可能产生真实费用，发出后无法撤回，取消或超时仍可能计费。"
        let scroll = ImageConsentDetails(frame:NSRect(x:0,y:0,width:460,height:218))
        scroll.hasVerticalScroller = true
        let details = NSTextView(frame:NSRect(origin:.zero,size:scroll.contentSize))
        details.isEditable = false
        details.isVerticallyResizable = true
        details.textContainer?.widthTracksTextView = true
        details.font = .systemFont(ofSize:13)
        details.string = lines.joined(separator:"\n")
        scroll.documentView = details
        alert.accessoryView = scroll
        let cancel = alert.addButton(withTitle:"取消")
        cancel.keyEquivalent = "\r"
        scroll.cancelButton = cancel
        let send = alert.addButton(withTitle:"仅本次发送")
        send.keyEquivalent = ""
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        sendingAlert = alert
        sendingTicket = ticket
        alert.beginSheetModal(for:window) { [self] response in
            if sendingAlert === alert { sendingAlert = nil; sendingTicket = nil }
            decision.resolve(response == .alertSecondButtonReturn)
        }
    }

    func applyImage(_ data:Object,finish:@escaping(Object)->Void) throws {
        guard let image = preview, try image.matches(data) else { throw AIError.stale }
        // The main actor owns the preview slot. Take it before enqueueing any disk work.
        preview = nil
        queue.async(execute:DispatchWorkItem { [service] in
            let result = Result { try service.register(image) }
            // Finish delivery before allowing another photo/project operation to run.
            let delivered = DispatchQueue.main.sync { () -> Bool in
                let active = service.ai.finishImage(image.ticket)
                do {
                    let generated = try result.get()
                    guard active else { throw AIError.stale }
                    var response = image.origin.binding.response(image.request)
                    response["generated"] = generated
                    finish(response)
                    return true
                } catch { finish(AIError.payload(error)); return false }
            }
            if !delivered, let generated = try? result.get(), let asset = generated["asset"] as? Object {
                service.photos.rollbackGeneration(asset)
            }
        })
    }
}

// The studio shares the photo queue, not AI configuration or upload authorization.
private enum Studio {
    static let busy = AIError("BUSY","请先完成或取消当前操作。")
    static let missing = AIError("MISSING","原照片或依赖素材不可用，请重新定位。")
    static let precision = AIError("PRECISION","高位深原片仅支持基础调色，不能使用专业调色、色表或素材换底。")
    static let limit = AIError("LIMIT","请求或结果过大，请精简后再试。")
    static func failure(_ error:Error) -> Object {
        let e = error as? AIError ?? .invalid
        switch e.code {
        case "INVALID","UNSAFE","LIMIT","MISSING","CHANGED","STALE","PRECISION","READ_ONLY","BUSY","STORAGE","RENDER","COPY_REQUIRED","ASSET_INVALID":
            return AIError.payload(e)
        case "CANCELLED": return ["cancelled":true]
        case "TOO_LARGE": return AIError.payload(limit)
        default: return AIError.payload(AIError.invalid)
        }
    }
    static func budget(_ object:Object) throws {
        guard JSONSerialization.isValidJSONObject(object) else { throw AIError.invalid }
        guard try JSONSerialization.data(withJSONObject:object,options:.withoutEscapingSlashes).count <= 96*1024*1024
        else { throw limit }
    }
    static func loopback(_ host:String) -> Bool { ["127.0.0.1","localhost","[::1]"].contains(host) }
    static let binding:Set<String> = ["photoId","baseIdx","projectEpoch"]
    static func uuid(_ raw:Any?) throws -> String {
        guard let s = raw as? String, s.utf8.count == 36, UUID(uuidString:s) != nil else { throw AIError.invalid }
        return s
    }
}

private struct MaterialSelection {
    let id,version,kind:String
    init(_ d:Object, kinds:Set<String>, bound:Bool) throws {
        let keys:Set<String> = ["id","version","kind"]
        guard Set(d.keys) == (bound ? keys.union(Studio.binding) : keys),
              let kind = d["kind"] as? String, kinds.contains(kind) else { throw AIError.invalid }
        self.kind = kind
        id = try Studio.uuid(d["id"])
        version = try Studio.uuid(d["version"])
    }
    func resolve(_ store:MaterialStore) throws -> Data {
        try store.resolve(id:id,version:version,kind:kind)
    }
}

// UI cancellation must invalidate pending decoding immediately, without waiting on the photo queue.
private final class ReferenceSlot {
    private let lock = NSLock()
    private var revision = UUID()
    private var binding:ImageBinding?
    private var value:ImageReference?
    func begin(_ next:ImageBinding) -> UUID {
        lock.lock(); defer { lock.unlock() }
        revision = UUID()
        binding = next
        value = nil
        return revision
    }
    func current(_ token:UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return revision == token
    }
    func publish(_ ref:ImageReference,_ token:UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard revision == token, binding == ref.origin.binding, value == nil else { return false }
        value = ref
        return true
    }
    func clear(id:UUID? = nil, matching:ImageBinding? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let id, value?.id != id { return }
        if let matching, binding != matching { return }
        reset()
    }
    func take() -> ImageReference? {
        lock.lock(); defer { reset(); lock.unlock() }
        return value
    }
    private func reset() {
        revision = UUID()
        value = nil
        binding = nil
    }
}

private struct BackgroundReceipt {
    let id = UUID()
    let expires = DispatchTime.now() + .seconds(120)
    let origin:ImageOrigin
    let selection:MaterialSelection
    let asset:Object
}

private struct StickerReceipt {
    let id = UUID()
    let expires = DispatchTime.now() + .seconds(120)
    let origin:ImageOrigin
    let selection:MaterialSelection
    let asset:Object
    let createdFile:Bool
}

private extension Service {
    func studioOrigin(_ binding:ImageBinding, pro:Object = [:], watermark:Any? = nil) throws -> ImageOrigin {
        do { try projects.checkColorAccess() }
        catch let e as AIError { throw e }
        catch { throw AIError("READ_ONLY","当前工程不可编辑，请检查工程后再试。") }
        do {
            let old = try origin(binding)
            try photos.validateReuse(id:binding.photo,pro:pro,watermark:watermark)
            return old
        } catch { throw Studio.missing }
    }

    // Only the owning receipt can release the full, unmodified registration returned by Photos.
    func rollbackBackground(_ id:UUID? = nil) {
        guard let draft = background, id == nil || id == draft.id else { return }
        photos.rollbackMaterialBackground(draft.asset)
        background = nil
    }

    func rollbackSticker(_ id:UUID? = nil) {
        guard let draft = sticker, id == nil || id == draft.id else { return }
        let keepFile = (draft.asset["sha256"] as? String).map { projects.isStickerDigestReferenced($0) } ?? true
        photos.rollbackMaterialSticker(draft.asset,createdFile:draft.createdFile,keepFile:keepFile)
        sticker = nil
    }

    func rollbackMaterialReceipt(_ id:UUID) {
        rollbackBackground(id)
        rollbackSticker(id)
    }

    func stageBackground(_ d:Object) throws -> Object {
        guard background == nil && sticker == nil else { throw Studio.busy }
        let sel = try MaterialSelection(d,kinds:["background"],bound:true)
        let binding = try ImageBinding(d)
        let old = try studioOrigin(binding)
        guard try !photos.needs8BitConfirmation(binding.photo) else { throw Studio.precision }
        let png = try AIGenImage.materialPNG(bytes:sel.resolve(materials),edge:0)
        guard try studioOrigin(binding) == old else { throw AIError.stale }
        let asset:Object
        do { asset = try photos.registerMaterialBackground(png,directory:home.appendingPathComponent("material-backgrounds",isDirectory:true)) }
        catch let e as AIError { throw e }
        catch { throw AIError("STORAGE","无法保存清洗后的背景副本。") }
        let draft = BackgroundReceipt(origin:old,selection:sel,asset:asset)
        background = draft
        do {
            guard try studioOrigin(binding) == old else { throw AIError.stale }
            let id = draft.id
            // asyncAfter allows system coalescing of long delays. Keep this single deadline strict.
            let timer = DispatchSource.makeTimerSource(flags:.strict,queue:photoQueue)
            timer.schedule(deadline:draft.expires,leeway:.nanoseconds(0))
            timer.setEventHandler { [weak self] in self?.rollbackBackground(id) }
            backgroundTimer = timer
            timer.activate()
            return ["ok":true,"asset":asset,"receipt":id.uuidString]
        } catch { rollbackBackground(draft.id); throw error }
    }

    func finishBackground(_ d:Object) throws -> Object {
        guard Set(d.keys) == Studio.binding.union(["accept","receipt"]) else { throw AIError.invalid }
        let binding = try ImageBinding(d)
        let accept = try EditInput.flag(d["accept"])
        let id = try Studio.uuid(d["receipt"])
        guard let draft = background, draft.id == UUID(uuidString:id), draft.origin.binding == binding
        else { throw AIError.stale }
        defer { rollbackBackground(draft.id) }
        guard accept else { return ["ok":true] }
        guard draft.expires > .now(), try studioOrigin(binding) == draft.origin else { throw AIError.stale }
        _ = try draft.selection.resolve(materials)
        guard let key = draft.asset["id"] as? String, let source = photos.backgroundSource(key),
              source.sha256 == draft.asset["sha256"] as? String,
              let bytes = try? ProjectDisk.read(source.url,limit:96*1024*1024),
              ProjectDisk.digest(bytes) == source.sha256 else { throw Studio.missing }
        guard try studioOrigin(binding) == draft.origin, draft.expires > .now() else { throw AIError.stale }
        photos.setBackgroundSource(source,id:key)
        background = nil
        return ["ok":true]
    }

    func stageSticker(_ d:Object) throws -> Object {
        guard background == nil && sticker == nil else { throw Studio.busy }
        let sel = try MaterialSelection(d,kinds:["sticker"],bound:true)
        let binding = try ImageBinding(d)
        let old = try studioOrigin(binding)
        if try projects.stickerNeedsCopy() {
            throw AIError("COPY_REQUIRED","请另存副本保留原工程。旧版 0.3.0–0.8.4 无法编辑含贴纸的新版历史。")
        }
        let png = try AIGenImage.materialPNG(bytes:sel.resolve(materials),edge:0)
        guard try studioOrigin(binding) == old else { throw AIError.stale }
        let staged:(asset:Object,createdFile:Bool)
        do {
            staged = try photos.registerMaterialSticker(png,directory:home.appendingPathComponent("material-stickers",isDirectory:true))
        } catch let e as AIError { throw e }
        catch { throw AIError("STORAGE","无法保存清洗后的贴纸副本。") }
        let draft = StickerReceipt(origin:old,selection:sel,asset:staged.asset,createdFile:staged.createdFile)
        sticker = draft
        do {
            guard try studioOrigin(binding) == old else { throw AIError.stale }
            let id = draft.id
            let timer = DispatchSource.makeTimerSource(flags:.strict,queue:photoQueue)
            timer.schedule(deadline:draft.expires,leeway:.nanoseconds(0))
            timer.setEventHandler { [weak self] in self?.rollbackSticker(id) }
            stickerTimer = timer
            timer.activate()
            return ["ok":true,"asset":staged.asset,"receipt":id.uuidString]
        } catch { rollbackSticker(draft.id); throw error }
    }

    func finishSticker(_ d:Object) throws -> Object {
        guard Set(d.keys) == Studio.binding.union(["accept","receipt"]) else { throw AIError.invalid }
        let binding = try ImageBinding(d)
        let accept = try EditInput.flag(d["accept"])
        let id = try Studio.uuid(d["receipt"])
        guard let draft = sticker, draft.id == UUID(uuidString:id), draft.origin.binding == binding
        else { throw AIError.stale }
        defer { rollbackSticker(draft.id) }
        guard accept else { return ["ok":true] }
        guard draft.expires > .now(), try studioOrigin(binding) == draft.origin else { throw AIError.stale }
        _ = try draft.selection.resolve(materials)
        guard let key = draft.asset["id"] as? String, let source = photos.stickerSource(key),
              let expectedDigest = draft.asset["sha256"] as? String,
              let width = draft.asset["width"] as? Int, let height = draft.asset["height"] as? Int,
              source.sha256 == expectedDigest else { throw AIError("ASSET_INVALID","贴纸资产校验失败，请重新选择。") }
        _ = try photos.verifySticker(source,id:key,width:width,height:height)
        guard try studioOrigin(binding) == draft.origin, draft.expires > .now() else { throw AIError.stale }
        photos.setStickerSource(source,id:key)
        sticker = nil
        return ["ok":true]
    }

    func finishMaterial(_ d:Object) throws -> Object {
        guard Set(d.keys) == Studio.binding.union(["accept","receipt"]) else { throw AIError.invalid }
        let rawID = try Studio.uuid(d["receipt"])
        let id = UUID(uuidString:rawID)
        if let draft = background, draft.id == id { return try finishBackground(d) }
        if let draft = sticker, draft.id == id { return try finishSticker(d) }
        throw AIError.stale
    }

    func installReference(_ d:Object,_ selection:UUID?) throws -> Object {
        let sel = try MaterialSelection(d,kinds:["reference"],bound:true)
        let binding = try ImageBinding(d)
        guard !ai.imageBusy else { throw Studio.busy }
        let token = selection ?? references.begin(binding)
        guard references.current(token) else { throw AIError.stale }
        let old = try studioOrigin(binding)
        let bytes = try sel.resolve(materials)
        let png = try AIGenImage.reference(bytes:bytes)
        let thumb = try AIGenImage.materialPNG(bytes:bytes,edge:192)
        guard thumb.data.count <= 256*1024 else { throw Studio.limit }
        let ref = ImageReference(origin:old,png:png,material:sel)
        guard try studioOrigin(binding) == old, !ai.imageBusy, references.publish(ref,token)
        else { throw AIError.stale }
        return ["ok":true,"referenceId":ref.id.uuidString,"width":png.width,"height":png.height,
                "bytes":png.data.count,"thumb":"data:image/png;base64," + thumb.data.base64EncodedString()]
    }

    func colorCandidate(_ d:Object) throws -> Object {
        guard Set(d.keys) == Studio.binding.union(["revision","v","pro","layer","look","mix","format","bg","watermark"]),
              let v = d["v"] as? [NSNumber], v.count == 10, v.allSatisfy(validNumber),
              let pro = d["pro"] as? Object, d["layer"] is NSNull || d["layer"] is Object,
              let look = d["look"] as? Object, let format = d["format"] as? String, ["png","jpeg"].contains(format),
              d["watermark"] is NSNull || d["watermark"] is Object else { throw AIError.invalid }
        let b = try ImageBinding(d)
        let revision = Int(try number(d["revision"],0...2147483647,"版本"))
        let mix = Int(try number(d["mix"],0...100,"强度"))
        let bg = try Pro.parseHexColor(d["bg"])
        let wm = d["watermark"] as? Object
        let old = try studioOrigin(b,pro:pro,watermark:wm)
        let needsPro = try ColorRecipe.requiresPro(look)
        if try photos.needs8BitConfirmation(b.photo), needsPro { throw Studio.precision }
        let layer = d["layer"] as? Object
        // compose validates the active layer against v and pro before deriving the base.
        var candidate = try ColorRecipe.compose(v:v.map(\.intValue),pro:pro,layer:layer,look:look,mix:mix)
        guard let values = candidate["v"] as? [Int], let edits = candidate["pro"] as? Object else { throw AIError.invalid }
        let rendered:Object
        do { rendered = try photos.colorPreview(id:b.photo,v:values,pro:edits,format:format,bg:bg,watermark:wm) }
        catch let e as AIError { throw e }
        catch { throw AIError("RENDER","调色预览失败，请核对照片、填底和水印。") }
        guard try studioOrigin(b,pro:edits,watermark:wm) == old else { throw AIError.stale }
        candidate.merge(rendered) { _,new in new }
        candidate["photoId"] = b.photo
        candidate["baseIdx"] = b.index
        candidate["projectEpoch"] = b.epoch
        candidate["revision"] = revision
        candidate["ok"] = true
        return candidate
    }

    func studio(_ op:Operation,_ d:Object,_ urls:[URL],_ selection:UUID?) throws -> Object {
        let panel = [.materialAdd,.materialRelocate,.materialRelocateRoot].contains(op)
        guard urls.count == (panel ? 1 : 0) else { throw AIError.invalid }
        // These controls must not wait for disk I/O or for the operation they cancel.
        if op == .materialDiscardReference {
            guard Set(d.keys) == Studio.binding else { throw AIError.invalid }
            references.clear(matching:try ImageBinding(d))
            return ["ok":true]
        }
        if op == .materialCancel {
            guard Set(d.keys) == ["scanId"] else { throw AIError.invalid }
            _ = try Studio.uuid(d["scanId"])
            return try materials.perform(op.rawValue,data:d,urls:[])
        }
        if let draft = background, draft.expires <= .now() { rollbackBackground(draft.id) }
        if let draft = sticker, draft.expires <= .now() { rollbackSticker(draft.id) }
        try Studio.budget(d)
        if op == .materialFinish { return try finishMaterial(d) }
        do { try Stage4Data.validate(home,create:true) }
        catch { throw AIError("STORAGE","无法使用独立数据目录。") }
        let result:Object
        switch op {
        case .colorPreview: result = try colorCandidate(d)
        case .checkColorState:
            guard Set(d.keys) == ["state"], d["state"] is Object else { throw AIError.invalid }
            result = try projects.perform(op.rawValue,data:d,urls:[])
        case .materialLook:
            let sel = try MaterialSelection(d,kinds:["recipe","cube"],bound:false)
            let bytes = try sel.resolve(materials)
            let look:Object
            if sel.kind == "recipe" { look = try ColorRecipe.read(bytes) }
            else {
                look = ["format":"YJ-color-2","name":"素材色表","params":["lut":try ColorRecipe.cube(bytes)]]
                try ColorRecipe.validate(look)
            }
            result = ["ok":true,"look":look]
        case .materialReference: result = try installReference(d,selection)
        case .materialBackground: result = try stageBackground(d)
        case .materialSticker: result = try stageSticker(d)
        default: result = try materials.perform(op.rawValue,data:d,urls:urls)
        }
        do { try Studio.budget(result) }
        catch {
            if op == .materialBackground { rollbackBackground() }
            if op == .materialSticker { rollbackSticker() }
            if let raw = result["referenceId"] as? String, let id = UUID(uuidString:raw) { references.clear(id:id) }
            throw error
        }
        return result
    }
}

private extension Bridge {
    func invalidateStudio() {
        studioEpoch = UUID()
        colorRevision = UUID()
        let abandoned = colorPending
        colorPending = nil
        abandoned?()
        queue.async(execute:DispatchWorkItem { [service] in
            service.rollbackBackground()
            service.rollbackSticker()
        })
    }

    func handleStudio(_ op:Operation,data:Object,window:NSWindow?,reply:@escaping(Object)->Void) {
        let epoch = studioEpoch
        let photoEpoch = service.ai.epoch
        pending += 1
        func finish(_ value:Object) {
            pending -= 1
            reply(value)
            if pending == 0 { onIdle?() }
        }
        let stale = Studio.failure(AIError.stale)
        if op == .materialDiscardReference {
            // A stale binding must not clear a newer selection on a different photo.
            do { finish(try service.perform(op,data:data,urls:[])) }
            catch { finish(Studio.failure(error)) }
            return
        }
        let selection:UUID?
        if op == .materialReference {
            do {
                _ = try MaterialSelection(data,kinds:["reference"],bound:true)
                guard !service.ai.imageBusy else { throw Studio.busy }
                selection = service.references.begin(try ImageBinding(data))
            } catch { finish(Studio.failure(error)); return }
        } else { selection = nil }

        let color = op == .colorPreview
        let token = UUID()
        func start(_ urls:[URL]) {
            guard studioEpoch == epoch, !color || colorRevision == token else { finish(stale); return }
            if color { colorRunning = true }
            let worker = op == .materialCancel ? scanControl : queue
            let bound = color || op == .materialBackground || op == .materialSticker || op == .materialReference || op == .materialFinish || op == .checkColorState
            worker.async(execute:DispatchWorkItem { [service] in
                let value:Object
                do {
                    if bound && service.ai.epoch != photoEpoch { throw AIError.stale }
                    value = try service.perform(op,data:data,urls:urls,selection:selection)
                } catch { value = Studio.failure(error) }
                DispatchQueue.main.async {
                    let current = self.service === service && (!bound || (self.studioEpoch == epoch && service.ai.epoch == photoEpoch))
                        && (!color || self.colorRevision == token) && (selection.map(service.references.current) ?? true)
                    if !current, let raw = value["receipt"] as? String, let id = UUID(uuidString:raw) {
                        self.queue.async { service.rollbackMaterialReceipt(id) }
                    }
                    if !current, let raw = value["referenceId"] as? String, let id = UUID(uuidString:raw) {
                        service.references.clear(id:id)
                    }
                    finish(current ? value : stale)
                    if color {
                        self.colorRunning = false
                        let next = self.colorPending
                        self.colorPending = nil
                        next?()
                    }
                }
            })
        }
        if color {
            colorRevision = token
            if colorRunning {
                let obsolete = colorPending
                colorPending = { start([]) }
                obsolete?()
                return
            }
        }
        guard let panel = op.panel() as? NSOpenPanel else { start([]); return }
        guard let window, window.attachedSheet == nil else { finish(Studio.failure(Studio.busy)); return }
        panel.beginSheetModal(for:window) { response in
            guard response == .OK, panel.urls.count == 1 else { finish(["cancelled":true]); return }
            start(panel.urls)
        }
    }
}

private extension Bridge {
    func handleLocal(_ op:Operation, data:Object, window:NSWindow?, reply:@escaping(Object)->Void) {
        let session = localSession, token = service.local.epoch
        let panel = op == .localModelImport || op == .localModelRemove
        if panel {
            if op == .localModelImport ? !LocalCoordinator.validImport(data) : (try? LocalCoordinator.modelID(data)) == nil {
                reply(LocalFailure.response(AIError.invalid)); return
            }
            guard !localPanel, !service.local.busy, window != nil, window?.attachedSheet == nil else {
                reply(LocalFailure.response(LocalFailure.busy,data:data)); return
            }
            localPanel = true
        } else if localPanel && op != .localCancel {
            reply(LocalFailure.response(LocalFailure.busy,data:data)); return
        }
        pending += 1
        func finish(_ value:Object) {
            if panel { localPanel = false }
            pending -= 1
            if session == localSession {
                if (value["details"] != nil || op == .localPlan) && service.local.epoch != token {
                    reply(LocalFailure.response(AIError.stale,data:data))
                } else if (op == .localPreview || op == .localApply || (op == .localPlan && value["status"] as? String == "ready")), value["ok"] as? Bool == true,
                   !service.local.current(value) { reply(LocalFailure.response(AIError.stale,data:data)) }
                else { reply(value) }
            }
            if pending == 0 { onIdle?() }
        }
        func start(_ urls:[URL]) {
            guard localSession == session else { finish(LocalFailure.response(AIError.stale,data:data)); return }
            let lane = op == .localCancel ? localControl : queue
            lane.async(execute:DispatchWorkItem { [service] in
                let result:Object
                do { result = try service.perform(op,data:data,urls:urls,localEpoch:token,removalConfirmed:op == .localModelRemove) }
                catch { result = LocalFailure.response(error,data:data) }
                DispatchQueue.main.async { finish(result) }
            })
        }
        let cancelled:Object = ["ok":true,"cancelled":true]
        if op == .localModelImport, let window, let open = op.panel() as? NSOpenPanel {
            open.beginSheetModal(for:window) { answer in
                guard answer == .OK, open.urls.count == 1 else { finish(cancelled); return }
                start(open.urls)
            }
        } else if op == .localModelRemove, let window, let name = try? LocalCoordinator.modelID(data) {
            let alert = Bridge.localRemoveAlert(modelID:name,repair:Bridge.isRepair(data))
            alert.beginSheetModal(for:window) { response in
                guard response == .alertSecondButtonReturn else { finish(cancelled); return }
                start([])
            }
        } else if panel { finish(cancelled) }
        else { start([]) }
    }
}

extension Bridge {
    /// True only for the exact JSON boolean true. 1, "true", false and other types never count.
    nonisolated static func isRepair(_ data:Object) -> Bool {
        guard let flag = data["repair"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }

    /// Cancel is first and the Return default. Only the second button removes. The text never shows paths.
    @MainActor static func localRemoveAlert(modelID:String,repair:Bool) -> NSAlert {
        let names = ["migan-512-fp16":"MI-GAN-512 FP16","espcn-3x-fp16":"ESPCN 3× FP16"]
        let alert = NSAlert()
        alert.messageText = "卸载『\(names[modelID] ?? "本地模型")』1.0.0？"
        alert.informativeText = "将移除影简管理的模型副本和专用缓存。原模型文件夹、照片和已保存的处理结果都会保留。"
            + (repair ? "卸载后将请你选择文件夹重新导入。" : "")
        alert.addButton(withTitle:"取消").keyEquivalent = "\r"
        let remove = alert.addButton(withTitle:"卸载")
        remove.keyEquivalent = ""
        remove.hasDestructiveAction = true
        return alert
    }
}
