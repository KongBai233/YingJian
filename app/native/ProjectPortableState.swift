import Foundation

enum ProjectStatePrivacy {
    private static let editKeys: Set<String> = [
        "protect", "portrait", "liquify", "retouchLayers", "cutout", "expand", "outfit"
    ]
    private static let photoKeys: Set<String> = ["points", "layers", "masks"]
    private static let decodedPhotoKeys: Set<String> = [
        "format", "bitDepth", "highPrecision", "colorSpace", "decode", "hasAlpha", "psdLayers", "warnings"
    ]
    private static let exportFormats: Set<String> = ["jpeg", "png", "tiff16", "psd"]
    private static let exportColorSpaces: Set<String> = ["srgb", "displayP3", "adobeRGB"]
    private static let transientKeys: Set<String> = [
        "confirm8bit", "tether", "device", "deviceid", "devicename", "deviceidentifier",
        "serialnumber", "deviceserial", "deviceserialnumber", "sessionid", "transport",
        "transferhandle", "transporthandle", "filehandle", "sourcehandle",
        "directory", "directoryauthorization", "destinationfolder", "folder",
        "printpreview", "printoutput", "printpath", "printdirectory", "printfile",
        "pdfpath", "temporarypreview", "preview", "previewcache",
        "diagnostics", "diagnostic", "faceboxes", "automaticfaces", "planid", "refineid",
        "priorplanid", "keeprules", "persistentmask", "localpreview", "localticket"
    ]
    private static let aiKeys: Set<String> = [
        "ai", "aiconfig", "aiprofile", "aiprofiles", "airouting", "aiusage", "aiauthorization",
        "aioffline", "aiconsent", "aidraft", "aidrafts", "aiplan", "aiprompt", "aicommand",
        "airesponse", "aisource", "airequest", "airequestid", "airequesttext", "aiattempts",
        "aicredential", "aicredentials", "aisecret", "aikey", "apikey", "keychainref",
        "cloudconsent", "offline", "profiles", "routing", "usage", "futuretasks",
        "secret", "authorization", "rawprompt", "rawresponse", "requestid", "projectepoch",
        "usagesaved", "attempts", "draft", "plan",
        "aigenerate", "aigeneration", "aiimage", "aiimagemetadata", "imagepreview", "imageinput",
        "imagerouting", "imagereference", "generationrequest", "generationresult", "generationpreview",
        "referenceid", "referenceimage", "referencebytes", "referencepng", "previewid", "pendingimage",
        "pendinggeneration", "pendingresult", "pendingpreview", "unconfirmedimage", "baseidx",
        "input", "inputtext", "prompt", "userprompt", "systemprompt", "response", "responsebody",
        "rawpayload", "payload", "base64", "b64json", "inlinedata", "imagedata", "imagebytes", "dataurl",
        "credentials", "keychainaccount", "account", "accountid", "address", "endpoint", "baseurl", "approved",
        "temporarypath", "temppath", "previewpath", "referencepath", "resultpath", "generationpath",
        "prompttokens", "completiontokens", "totaltokens", "model", "elapsedms"
    ]
    private static let materialKeys: Set<String> = [
        "material", "materials", "materialid", "materialroot", "materialrootid", "materialentry",
        "materialentryid", "materialversion", "materialcategory", "materialkind", "materiallicense",
        "sourcehash", "sourcesha256", "sourcename", "originalfilename", "sourcefilename", "rootid",
        "entryid", "referenceslot", "licensenote", "license", "permissionnote",
        "authorizationnote", "username", "receipt", "scanid", "rootpath", "relativecomponents",
        "assetindex", "repository", "thumbcache"
    ]
    static let materialBackgroundName = "素材背景.png"
    static let materialStickerName = "素材贴纸.png"
    private static let materialAssetKeys: Set<String> = ["id", "name", "sha256", "width", "height"]

    private static let privateKeys: Set<String> = [
        "src", "thumb", "px", "pixelcache", "pixeldata", "imagedata", "dataurl",
        "analysis", "analysisp", "portraitcache", "previewcache", "landmarks", "personmask",
        "path", "filepath", "sourcepath", "originalpath", "directory",
        "url", "sourceurl", "fileurl", "bookmark", "securityscopedbookmark", "confirm8bit"
    ]
    private static let embeddedPath = try! NSRegularExpression(
        pattern: #"(?:\s|["'=:：‘’“” \[\(（「【])(?:file:|(?:[A-Za-z]:|~)?[/\\]+)[^\s/\\]"#,
        options: [.caseInsensitive]
    )

    static func localState(_ raw: Object) throws -> Object {
        var references = [String: BackgroundAssetRef]()
        var stickers = [String: StickerAssetRef]()
        return try localState(raw, backgrounds: &references, stickers: &stickers)
    }

    static func localState(_ input: Object, backgrounds: inout [String: BackgroundAssetRef]) throws -> Object {
        var stickers = [String: StickerAssetRef]()
        return try localState(input, backgrounds: &backgrounds, stickers: &stickers)
    }

    static func localState(_ input: Object, backgrounds: inout [String: BackgroundAssetRef],
                           stickers: inout [String: StickerAssetRef]) throws -> Object {
        try checkColor(input)
        let raw = try withoutAI(input, depth: 0) as? Object ?? [:]
        var state = raw.filter { !privateField($0.key) }
        state.removeValue(forKey: "flattenPSD")
        if let raw = state["printSettings"] {
            guard let settings = raw as? Object else { throw Failure("工程的印刷设置必须是对象。") }
            try PrintPDF.validate(settings)
        }
        try checkExportOptions(state, backgrounds: &backgrounds)
        if let photos = raw["photos"] as? [Object] {
            state["photos"] = try photos.map { photo in
                // Imported source details come from Photos after checking the original.
                let edits = photo.filter { !decodedPhotoKeys.contains($0.key) }
                var cleaned = try editingSteps(edits, depth: 0, backgrounds: &backgrounds, stickers: &stickers) as? Object ?? edits
                for key in photoKeys {
                    guard let value = photo[key] else { continue }
                    guard value is [Any] || value is Object || value is NSNull else {
                        throw Failure("工程的照片保护点、图层或蒙版格式不正确。")
                    }
                    cleaned[key] = try cleanEdit(value, depth: 0)
                }
                return cleaned
            }
        }
        // Versions, Records and queued jobs can carry the same render settings as a history step.
        if let batches = raw["batches"] {
            state["batches"] = try editingSteps(batches, depth: 0, backgrounds: &backgrounds, stickers: &stickers)
        }
        if let jobs = raw["jobs"] as? [Object] {
            state["jobs"] = try jobs.map { job in
                var options = job
                if job["kind"] as? String == "export" {
                    try checkExportOptions(job, backgrounds: &backgrounds)
                    if try !EditInput.flag(job["flattenPSD"]) { options.removeValue(forKey: "flattenPSD") }
                } else {
                    options.removeValue(forKey: "flattenPSD")
                }
                if let bg = job["bg"], !(bg is NSNull) { _ = try Pro.parseHexColor(bg) }
                if let rows = job["rows"] as? [Object] {
                    for row in rows {
                        if let item = row["item"] as? Object, let bg = item["bg"], !(bg is NSNull) {
                            _ = try Pro.parseHexColor(bg)
                        }
                    }
                }
                return try editingSteps(options, depth: 0, backgrounds: &backgrounds, stickers: &stickers)
            }
        }
        for (key, value) in state where !["photos", "batches", "jobs"].contains(key) {
            state[key] = try editingSteps(value, depth: 0, backgrounds: &backgrounds, stickers: &stickers)
        }
        return state
    }

    struct ResultUse {
        let photoID: String
        let location: String
        let reference: Object
        let assets: [String: ResultRaster.Info]
    }

    // Validate the raw tree before any filter can erase a forbidden reference or field.
    static func results(in state: Object, fingerprints: [String: String]) throws -> [ResultUse] {
        let invalid = ResultReference.invalid
        var found = [ResultUse]()
        typealias Field = String?
        let ownerPaths: [[Field]] = [["photos", nil], ["batches", nil, "entries", nil], ["jobs", nil, "rows", nil]]
        let stepPaths: [[Field]] = [
            ["photos", nil, "log", nil], ["photos", nil, "versions", nil, "step"],
            ["batches", nil, "entries", nil, "before"], ["batches", nil, "entries", nil, "after"],
            ["jobs", nil, "rows", nil, "before"], ["jobs", nil, "rows", nil, "item"]
        ]
        func walk(_ value: Any, at path: [Field], owner: String?, location: String) throws {
            guard path.count <= 48 else { throw Failure("工程记录嵌套过深，无法保存或恢复。") }
            if let object = value as? Object {
                let id = ownerPaths.contains(path) ? object["id"] as? String : owner
                for (key, child) in object {
                    if ResultReference.isReferenceKey(key) { throw invalid }
                    if key == "pro", var pro = child as? Object,
                       let ref = pro.removeValue(forKey: "localResult") {
                        guard stepPaths.contains(path), let id, let origin = fingerprints[id],
                              let v = object["v"] as? [Any], v.count == 10,
                              v.allSatisfy({ ResultRaster.integer($0).map { (-100...100).contains($0) } == true }),
                              let reference = ref as? Object,
                              Set(pro.keys).isSubset(of: editKeys.union(["lut", "generated", "psdLayers", "stickers"]))
                        else { throw invalid }
                        let assets = try ResultReference.check(reference, origin: origin)
                        if reference["lockAsset"] != nil {
                            if let rawStickers = pro["stickers"], !(rawStickers is NSNull) {
                                guard let items = rawStickers as? [Any], items.isEmpty else {
                                    throw AIError("UNSUPPORTED", "含持久保护区的本地处理步骤不能叠加贴纸。")
                                }
                            }
                            // Legacy colour, geometry and scene effects cannot safely render over a
                            // baked lock. Adding explicit protection marks alone does not repaint.
                            guard v.allSatisfy({ ResultRaster.integer($0) == 0 }),
                                  object["layer"] == nil || object["layer"] is NSNull,
                                  Set(pro.keys).isSubset(of: ["protect", "stickers"]) else { throw invalid }
                        }
                        found.append(ResultUse(photoID: id, location: location, reference: reference, assets: assets))
                        try walk(pro, at: path + [key], owner: id, location: location)
                    } else {
                        let description: String
                        switch key {
                        case "log": description = "历史"
                        case "versions": description = "版本"
                        case "batches": description = "批次"
                        case "jobs": description = "任务"
                        case "photos": description = ""
                        default: description = location
                        }
                        try walk(child, at: path + [key], owner: id, location: description)
                    }
                }
            } else if let list = value as? [Any], !(value is [NSNumber]) {
                for (index, child) in list.enumerated() {
                    let description = location.isEmpty ? "" : "\(location)第 \(index + 1) 项"
                    try walk(child, at: path + [nil], owner: owner, location: description)
                }
            }
        }
        try walk(state, at: [], owner: nil, location: "")
        return found
    }

    static func lockTransitions(in state: Object) -> [(Object, Object?)] {
        func reference(_ step: Object) -> Object? {
            (step["pro"] as? Object)?["localResult"] as? Object
        }
        func transition(_ first: Object, _ second: Object) -> (Object, Object?)? {
            guard let old = reference(first), old["lockAsset"] != nil else { return nil }
            return (old, reference(second))
        }
        var transitions = [(Object, Object?)]()
        for photo in state["photos"] as? [Object] ?? [] {
            let log = photo["log"] as? [Object] ?? []
            transitions.append(contentsOf: zip(log, log.dropFirst()).compactMap(transition))
        }
        for batch in state["batches"] as? [Object] ?? [] {
            for row in batch["entries"] as? [Object] ?? [] {
                if let before = row["before"] as? Object, let after = row["after"] as? Object,
                   let pair = transition(before, after) { transitions.append(pair) }
            }
        }
        for job in state["jobs"] as? [Object] ?? [] where job["kind"] as? String == "sync" {
            for row in job["rows"] as? [Object] ?? [] {
                if let before = row["before"] as? Object, let after = row["item"] as? Object,
                   let pair = transition(before, after) { transitions.append(pair) }
            }
        }
        return transitions
    }

    // Canonical form of a step's pro, as it would be stored, for comparing a renderer-supplied
    // value with the saved one without trusting transient or private fields.
    static func canonicalPro(_ pro: Object) throws -> Data {
        var references = [String: BackgroundAssetRef]()
        var stickers = [String: StickerAssetRef]()
        let clean = try withoutAI(["pro": pro], depth: 0)
        guard let step = try editingSteps(clean, depth: 0, backgrounds: &references, stickers: &stickers) as? Object,
              let result = step["pro"] as? Object, JSONSerialization.isValidJSONObject(result)
        else { throw AIError.invalid }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    static func checkColor(_ input: Object) throws {
        let tables: [Object]
        if let stored = input["tables"] {
            guard let list = stored as? [Object] else { throw Failure("工程色表清单无效。") }
            tables = list
        } else { tables = [] }
        try ColorRecipe.checkTables(tables)

        func verify(_ value: Any, depth: Int) throws {
            guard depth <= 48 else { throw Failure("工程记录嵌套过深，无法保存或恢复。") }
            if let object = value as? Object {
                let pro = object["pro"] as? Object
                if (object["layer"] != nil && !(object["layer"] is NSNull)) || pro?["lut"] != nil {
                    try ColorRecipe.verifyStep(object, tables: tables)
                }
                if let asset = (pro?["cutout"] as? Object)?["bgAsset"] as? Object,
                   asset["name"] as? String == materialBackgroundName {
                    try checkMaterialAsset(asset)
                }
                if let asset = (pro?["outfit"] as? Object)?["bgAsset"] as? Object,
                   asset["name"] as? String == materialBackgroundName {
                    throw Failure("素材换装参考不能写入工程。")
                }
                for (key, child) in object where key != "lut" && key != "tables" && key != "layer" {
                    try verify(child, depth: depth + 1)
                }
            } else if let values = value as? [Any], !(value is [NSNumber]) {
                for child in values { try verify(child, depth: depth + 1) }
            }
        }
        try verify(input, depth: 0)
    }

    private static func checkMaterialAsset(_ asset: Object) throws {
        guard Set(asset.keys) == materialAssetKeys,
              let id = asset["id"] as? String, id.hasPrefix("bg-"), id.utf8.count == 39,
              UUID(uuidString: String(id.dropFirst(3))) != nil,
              let digest = asset["sha256"] as? String, ProjectDisk.isDigest(digest),
              let w = asset["width"] as? NSNumber, let h = asset["height"] as? NSNumber,
              CFGetTypeID(w) != CFBooleanGetTypeID(), CFGetTypeID(h) != CFBooleanGetTypeID(),
              w.doubleValue == Double(w.intValue), h.doubleValue == Double(h.intValue),
              (1...8192).contains(w.intValue), (1...8192).contains(h.intValue)
        else { throw Failure("素材背景引用无效，请从素材中心重新选择。") }
        try AIGenImage.checkCanvas(w.intValue, h.intValue)
    }

    private static func checkExportOptions(_ options: Object,
                                           backgrounds: inout [String: BackgroundAssetRef]) throws {
        if let format = options["format"], !(format is NSNull),
           (format as? String).map(exportFormats.contains) != true {
            throw Failure("工程的导出格式无效。")
        }
        if let icc = options["icc"], !(icc is NSNull),
           (icc as? String).map(exportColorSpaces.contains) != true {
            throw Failure("工程的导出色彩空间无效。")
        }
        try checkNaming(options["naming"])
        let watermark = options["watermark"]
        try WatermarkRender.validate(watermark)
        if let object = watermark as? Object {
            for key in ["text", "name"] {
                if let label = object[key] as? String, privateString(label) {
                    throw Failure("工程的水印文字或名称不能包含本机路径或链接。")
                }
            }
        }
        if let asset = try Pro.watermarkAsset(watermark) {
            try registerBackground(asset, into: &backgrounds)
        }
    }

    private static func checkNaming(_ raw: Any?) throws {
        guard let raw, !(raw is NSNull) else { return }
        guard let naming = raw as? Object,
              Set(naming.keys).isSubset(of: ["prefix", "suffix", "start", "digits"])
        else { throw Failure("工程的导出命名设置无效。") }
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        for field in ["prefix", "suffix"] {
            guard let value = naming[field] else { continue }
            guard let label = value as? String, label.precomposedStringWithCanonicalMapping.utf8.count <= 48,
                  label.rangeOfCharacter(from: forbidden) == nil, label != ".", !label.contains(".."),
                  field != "prefix" || !label.hasPrefix(".")
            else { throw Failure("工程的导出前后缀不合法，请使用不含路径的简短名称。") }
        }
        if let start = naming["start"] { _ = try number(start, 0...999_999_999, "导出编号起点") }
        if let digits = naming["digits"] { _ = try number(digits, 1...9, "导出编号位数") }
    }

    private static func editingSteps(_ value: Any, depth: Int,
                                     backgrounds: inout [String: BackgroundAssetRef],
                                     stickers: inout [String: StickerAssetRef]) throws -> Any {
        guard depth <= 32 else { throw Failure("工程记录嵌套过深，无法保存或恢复。") }
        if var object = value as? Object {
            if var pro = object["pro"] as? Object {
                var layerSettings: Object = [:]
                for key in Array(pro.keys) {
                    if privateField(key) {
                        pro.removeValue(forKey: key)
                        continue
                    }
                    guard let val = pro[key] else { continue }
                    if key == "localResult" {
                        // Already validated against the closed schema by `results(in:)`.
                        pro[key] = val
                    } else if key == "generated" {
                        // The validator receives the original object, including any unexpected fields.
                        if let asset = try AIGenImage.asset(val) {
                            try registerBackground(asset, into: &backgrounds)
                        }
                    } else if key == "stickers" {
                        if val is NSNull {
                            pro.removeValue(forKey: "stickers")
                            continue
                        }
                        let items = try StickerRender.parseList(val)
                        if items.isEmpty {
                            pro.removeValue(forKey: "stickers")
                            continue
                        }
                        var normalized = [Object]()
                        normalized.reserveCapacity(items.count)
                        for item in items {
                            let ref = item.assetRef
                            try registerSticker(ref, into: &stickers)
                            normalized.append([
                                "id": item.id, "assetId": item.assetId, "sha256": item.sha256,
                                "name": item.name, "width": item.width, "height": item.height,
                                "x": item.x, "y": item.y, "scale": item.scale,
                                "rotation": item.rotation, "opacity": item.opacity, "visible": item.visible
                            ])
                        }
                        pro["stickers"] = normalized
                    } else if key == "psdLayers" {
                        // Pass the original edit through strict layer validation before any redaction.
                        layerSettings[key] = val
                    } else if editKeys.contains(key) {
                        try checkShape(val, key: key)
                        try checkSceneEdit(val, key: key, backgrounds: &backgrounds)
                        let cleaned = try cleanEdit(val, depth: 0)
                        pro[key] = cleaned
                        if let cleaned { layerSettings[key] = cleaned }
                    } else if key == "lut" {
                        // ColorRecipe already checked the raw inline table or reference.
                        pro[key] = val
                    } else {
                        pro[key] = try cleanEdit(val, depth: 0)
                    }
                }
                if !layerSettings.isEmpty { _ = try LayerPlan(layerSettings) }
                object["pro"] = pro
            }
            // The color-table payload is unchanged and can hold hundreds of thousands of values.
            for key in Array(object.keys) where key != "pro" {
                if transientField(key) || ["analysis", "analysisp", "portraitcache", "previewcache", "landmarks", "personmask"]
                    .contains(normalizedField(key)) {
                    object.removeValue(forKey: key)
                    continue
                }
                if let child = object[key] {
                    object[key] = try editingSteps(child, depth: depth + 1, backgrounds: &backgrounds, stickers: &stickers)
                }
            }
            return object
        }
        if let list = value as? [Any] {
            return try list.map { try editingSteps($0, depth: depth + 1, backgrounds: &backgrounds, stickers: &stickers) }
        }
        return value
    }

    private static func registerSticker(_ ref: StickerAssetRef,
                                        into references: inout [String: StickerAssetRef]) throws {
        if let previous = references[ref.id] {
            guard previous == ref else {
                throw AIError("ASSET_INVALID", "工程的贴纸资产表与编辑记录不符，已拒绝。")
            }
            return
        }
        references[ref.id] = ref
    }

    private static func checkSceneEdit(_ value: Any, key: String,
                                       backgrounds: inout [String: BackgroundAssetRef]) throws {
        guard let settings = value as? Object else { return }
        // Check before privacy filtering so malformed values cannot silently become defaults.
        switch key {
        case "cutout":
            try checkCutout(settings)
            try collectBackground(settings["bgAsset"], into: &backgrounds)
        case "outfit":
            _ = try EditInput.flag(settings["enabled"])
            _ = try EditInput.flag(settings["matchLight"])
            for field in ["threshold", "expand", "feather"] {
                if settings[field] is String {
                    throw Failure("工程的换装选区参数必须为数字。")
                }
            }
            try collectBackground(settings["bgAsset"], into: &backgrounds)
        case "expand":
            _ = try EditInput.flag(settings["enabled"])
            _ = try EditInput.flag(settings["lockOriginal"], true)
            for field in ["direction", "fill", "color"] {
                if let text = settings[field] as? String, privateString(text) {
                    throw Failure("工程的扩图设置不能包含路径或链接。")
                }
            }
        default: break
        }
    }

    private static func checkCutout(_ cutout: Object) throws {
        for key in ["bgMode", "bgFit", "bgBlur", "matchLight", "enabled"] {
            if let text = cutout[key] as? String, privateString(text) {
                throw Failure("工程的背景设置不能包含路径或链接。")
            }
        }
        if let light = cutout["matchLight"] as? Object {
            for key in ["enabled", "auto", "strength", "brightness", "temperature", "skinProtect", "edgeBlend", "shadow"] {
                if light[key] is String { throw Failure("背景光色匹配的参数类型不正确。") }
            }
        }
        if cutout["bgAsset"] == nil || cutout["bgAsset"] is NSNull,
           cutout["bgMode"] as? String == "image", try EditInput.flag(cutout["enabled"]) {
            throw Failure("工程缺少背景图片信息。")
        }
    }

    // Both layers use the same project registry, including references in disabled layers and history.
    // Validate the reference before stripping any local-only values.
    private static func collectBackground(_ raw: Any?, into references: inout [String: BackgroundAssetRef]) throws {
        guard let raw, !(raw is NSNull) else { return }
        func safeLabel(_ value: String, limit: Int) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= limit &&
            !value.contains("/") && !value.contains("\\") && !privateString(value) &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard let asset = raw as? Object,
              let id = asset["id"] as? String, safeLabel(id, limit: 128),
              let name = asset["name"] as? String, safeLabel(name, limit: 256),
              name != ".", name != "..", !name.contains(":"),
              let hash = asset["sha256"] as? String, ProjectDisk.isDigest(hash.lowercased())
        else { throw Failure("工程的背景图片编号、文件名或指纹无效。") }
        for key in ["width", "height"] where asset[key] != nil {
            _ = try number(asset[key], 1...Double(Int.max), "背景图片尺寸")
        }
        try registerBackground(BackgroundAssetRef(id: id, name: name, sha256: hash.lowercased()),
                               into: &references)
    }

    private static func registerBackground(_ ref: BackgroundAssetRef,
                                           into references: inout [String: BackgroundAssetRef]) throws {
        if let previous = references[ref.id], previous.sha256 != ref.sha256 {
            throw Failure("同一背景图片编号对应多个指纹，请检查工程。")
        }
        references[ref.id] = ref
    }

    private static func checkShape(_ value: Any, key: String) throws {
        if value is NSNull { return }
        let invalid = Failure("工程的扩图、换装、人像、保护区或局部图层结构无效或超过数量限制。")
        if key == "retouchLayers" {
            guard let layers = value as? [Object], layers.count <= 32 else { throw invalid }
            return
        }
        guard let object = value as? Object else { throw invalid }
        func checkList(_ field: String, limit: Int) throws {
            if let raw = object[field] {
                guard let list = raw as? [Any], list.count <= limit else { throw invalid }
            }
        }
        switch key {
        case "protect":
            try checkList("points", limit: 64)
            try checkList("strokes", limit: 64)
        case "portrait":
            if let raw = object["people"] {
                guard let people = raw as? [String: Object], people.count <= 32 else { throw invalid }
            }
        case "liquify": try checkList("strokes", limit: 128)
        default: break
        }
    }

    private static func cleanEdit(_ value: Any, depth: Int) throws -> Any? {
        let invalid = Failure("工程的局部编辑数据过大或嵌套过深，请减少笔划或拆分工程。")
        guard depth <= 16 else { throw invalid }
        if let object = value as? Object {
            // Validate before redaction, which could otherwise remove invalid path-like values.
            if object["kind"] as? String == "inpaint", let inpaint = object["inpaint"] as? Object {
                if let raw = inpaint["allowFaces"], !(raw is NSNull) {
                    guard let faces = raw as? [String], faces.count <= 16, faces.allSatisfy(EditInput.label) else {
                        throw Failure("工程消除层的可移除人脸必须是最多 16 个有效编号的字符串数组。")
                    }
                }
                if let mask = inpaint["usePersonMask"], !(mask is NSNull),
                   (try? EditInput.flag(mask)) == nil {
                    throw Failure("工程消除层的人物分割开关必须为布尔值。")
                }
            }
            var result: Object = [:]
            for (key, child) in object where key.lowercased() != "file" && key != "generated" && !privateField(key) {
                result[key] = try cleanEdit(child, depth: depth + 1)
            }
            guard result.count <= 256 else { throw invalid }
            return result
        }
        if let list = value as? [Any] {
            guard list.count <= 512 else { throw invalid }
            return try list.map { try cleanEdit($0, depth: depth + 1) ?? NSNull() }
        }
        if let string = value as? String {
            if privateString(string) { return nil }
            guard string.utf8.count <= 4096 else { throw invalid }
        }
        return value
    }

    static func portableValue(_ value: Any, depth: Int = 0, field: String? = nil) -> Any? {
        // Valid project data is much shallower. Keep the public walk bounded even
        // for independent extension fields that native code does not interpret.
        guard depth <= 48 else { return nil }
        if let object = value as? Object {
            var result: Object = [:]
            for (key, child) in object where !privateField(key) {
                if key == "localResult" || key == "generated" || key == "stickers" {
                    // A ProjectDocument validates the closed schema before projecting it.
                    if field == "pro" { result[key] = child }
                } else {
                    result[key] = portableValue(child, depth: depth + 1, field: key)
                }
            }
            return result
        }
        if let list = value as? [Any] {
            return list.map { portableValue($0, depth: depth + 1) ?? NSNull() }
        }
        if let string = value as? String, privateString(string) { return nil }
        return value
    }

    private static func withoutAI(_ value: Any, depth: Int, field: String? = nil) throws -> Any {
        guard depth <= 48 else { throw Failure("工程记录嵌套过深，无法保存或恢复。") }
        if let object = value as? Object {
            var result: Object = [:]
            for (key, child) in object {
                let normalized = normalizedField(key)
                guard !aiKeys.contains(normalized), !materialField(normalized) else { continue }
                if key == "layer" || key == "lut" || (key == "tables" && depth == 0) {
                    // These closed objects were validated before filtering.
                    result[key] = child
                    continue
                }
                if key == "localResult", field == "pro" {
                    result[key] = child
                    continue
                }
                if key == "stickers", field == "pro" {
                    result[key] = child
                    continue
                }
                if normalized == "generated" {
                    if field == "pro", key == "generated" { result[key] = child }
                    continue
                }
                // Watermark text and structured batch before/after steps are persistent edits.
                if normalized == "text", field != "watermark" { continue }
                if ["before", "after"].contains(normalized), child is String { continue }
                // Only an export job's local token is needed to resume a job.
                if normalized == "token", !(field == "jobs" && key == "token" && object["kind"] as? String == "export") {
                    continue
                }
                if let string = child as? String, privateString(string),
                   !(field == "rows" && key == "file") { continue }
                result[key] = try withoutAI(child, depth: depth + 1, field: key)
            }
            return result
        }
        if let list = value as? [Any], !(value is [NSNumber]) {
            return try list.map { try withoutAI($0, depth: depth + 1, field: field) }
        }
        return value
    }

    private static func privateField(_ key: String) -> Bool {
        let normalized = normalizedField(key)
        return normalized.hasSuffix("token") || normalized.hasSuffix("path") || normalized.hasSuffix("url") ||
            transientField(key) || materialField(normalized) || privateKeys.contains(normalized) || aiKeys.contains(normalized) || privateString(key)
    }

    private static func materialField(_ key: String) -> Bool {
        materialKeys.contains(key) || key.hasPrefix("material") || key.hasPrefix("reference")
    }

    private static func normalizedField(_ key: String) -> String {
        key.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func transientField(_ key: String) -> Bool {
        let normalized = normalizedField(key)
        return transientKeys.contains(normalized) || normalized.hasPrefix("tether")
    }

    private static func privateString(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = value.lowercased()
        return isAbsolute(value) || lower.hasPrefix("data:") || lower.hasPrefix("blob:") || value.contains("://") ||
            embeddedPath.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    static func isAbsolute(_ value: String) -> Bool {
        if value.hasPrefix("/") || value.hasPrefix("\\") || value.hasPrefix("~/") ||
            value.lowercased().hasPrefix("file:") { return true }
        let head = Array(value.utf8.prefix(3))
        return head.count == 3 && head[1] == 58 && [47, 92].contains(head[2])
    }
}

// The portable manifest can leave this Mac. Keep only the authorization token
// and local output paths in the private index when editing an open portable project.
struct ProjectPortableState {
    let state: Object
    let localJobs: [Object]

    init(_ raw: Object) {
        let state = ProjectStatePrivacy.portableValue(raw) as? Object ?? [:]
        var local = [Object]()
        for (index, job) in (raw["jobs"] as? [Object] ?? []).enumerated() {
            var saved: Object = ["job": index]
            if let token = job["token"] as? String { saved["token"] = token }
            if let rows = job["rows"] as? [Object] {
                var files = [String: String]()
                for (offset, row) in rows.enumerated() {
                    if let file = row["file"] as? String, ProjectStatePrivacy.isAbsolute(file) {
                        files[String(offset)] = file
                    }
                }
                if !files.isEmpty { saved["files"] = files }
            }
            if saved.count > 1 { local.append(saved) }
        }
        self.state = state
        self.localJobs = local
    }

    static func restoring(_ local: [Object], in raw: Object) -> Object {
        var state = raw
        guard var jobs = raw["jobs"] as? [Object] else { return state }
        for saved in local {
            guard let index = saved["job"] as? Int, jobs.indices.contains(index) else { continue }
            if let token = saved["token"] as? String { jobs[index]["token"] = token }
            if let files = saved["files"] as? [String: String], var rows = jobs[index]["rows"] as? [Object] {
                for (offset, file) in files {
                    if let row = Int(offset), rows.indices.contains(row) { rows[row]["file"] = file }
                }
                jobs[index]["rows"] = rows
            }
        }
        state["jobs"] = jobs
        return state
    }

}
