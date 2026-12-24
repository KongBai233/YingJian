import CoreFoundation
import Foundation

enum ColorRecipe {
    private static let invalid = AIError("INVALID", "调色配方、滤镜层或色表格式无效。")
    private static let limitError = AIError("LIMIT", "调色数据超过大小或层级限制。")
    private static let unsafeName = AIError("UNSAFE", "请使用不含路径、链接或敏感内容的配方名称。")
    private static let recipeLimit = 24 * 1024 * 1024
    private static let basicLimit = 128 * 1024
    private static let libraryLimit = 64 * 1024 * 1024
    private static let projectLimit = 32 * 1024 * 1024
    private static let channelLimit = 3 * 65 * 65 * 65
    private static let libraryChannelLimit = 4 * channelLimit

    private enum Group: String, CaseIterable {
        case basic, tone, curves, hsl, detail, lut

        var fields: [String] {
            switch self {
            case .basic: return []
            case .tone: return ["whites", "blacks", "vibrance"]
            case .detail: return ["texture", "clarity", "sharpen", "lumaNoise", "chromaNoise",
                                  "dehaze", "grain", "vignette"]
            case .curves, .hsl, .lut: return [rawValue]
            }
        }
    }

    private static let basicNames = ["亮度", "色温", "饱和度", "对比度", "高光", "阴影", "色调", "曝光"]
    private static let basicIndices = [0, 1, 2, 5, 6, 7, 8, 9]
    private static let positiveDetail: Set<String> = ["sharpen", "lumaNoise", "chromaNoise", "grain"]
    private static let proFields = Set(Group.allCases.flatMap(\.fields))
    private static let neutralCurve = [0, 64, 128, 192, 255]
    private static let legacyLayerKeys: Set<String> = ["title", "base", "target", "mix"]
    private static let extendedLayerKeys = legacyLayerKeys.union(["groups", "basePro", "targetPro"])
    private static let secretPattern = try! NSRegularExpression(pattern:
        #"(?i)(?:www\.|\b[a-z0-9-]+\.(?:com|net|org|cn|io|app|dev)\b|\beyJ[a-z0-9_-]{5,}\.[a-z0-9_-]+\.[a-z0-9_-]+|\bbearer\s+[a-z0-9._~+/-]{8,}|\b(?:bearer|api[ _-]?key|access[ _-]?token|token|password|secret)\s*[=:]|\b(?:sk|gh[pousr]|github_pat|xox[baprs])[-_][a-z0-9_-]{8,}|\bAIza[a-z0-9_-]{30,}|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|[a-z0-9+_=-]{40,})"#)

    static func checkJSON(_ data: Data, limit: Int) throws {
        // The two project budgets are distinct from the recipe and library budgets.
        let project = limit == projectLimit || limit == projectLimit * 3 / 4 - 1024
        _ = try scan(data, limit: limit, project: project, mode: .check)
    }

    static func read(_ bytes: Data) throws -> Object {
        guard let record = try scan(bytes, limit: recipeLimit, project: false, mode: .recipe).first
        else { throw invalid }
        return record
    }

    // The library and single-file import share one decoder. Direct Foundation
    // dictionary decoding can introduce a decimal intermediate for LUT channels.
    static func readLibrary(_ bytes: Data) throws -> [Object] {
        try scan(bytes, limit: libraryLimit, project: false, mode: .library)
    }

    static func validate(_ record: Object) throws {
        _ = try Look(record)
    }

    static func requiresPro(_ look: Object) throws -> Bool {
        try Look(look).groups != [.basic]
    }

    static func cube(_ bytes: Data) throws -> Object {
        guard bytes.count <= 16 * 1024 * 1024 else { throw limitError }
        let data = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes
        guard !data.isEmpty, !data.contains(0), let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains("\u{FEFF}") else { throw invalid }

        var size: Int?
        var minimum: SIMD3<Double>?
        var maximum: SIMD3<Double>?
        var hasTitle = false
        var values: [Double] = []
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.prefix(while: { $0 != "#" })
            let parts = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard let head = parts.first else { continue }
            switch head {
            case "TITLE":
                let title = line.drop(while: \.isWhitespace).dropFirst(head.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !hasTitle, values.isEmpty, title.count >= 2,
                      title.first == "\"", title.last == "\"",
                      !title.dropFirst().dropLast().contains("\"") else { throw invalid }
                hasTitle = true
            case "LUT_3D_SIZE":
                guard size == nil, values.isEmpty, parts.count == 2,
                      parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
                      let n = Int(parts[1]), (2...65).contains(n) else { throw invalid }
                size = n
                values.reserveCapacity(3 * n * n * n)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let isMinimum = head == "DOMAIN_MIN"
                guard values.isEmpty, parts.count == 4,
                      isMinimum ? minimum == nil : maximum == nil else { throw invalid }
                let vector = SIMD3(try cubeNumber(parts[1]), try cubeNumber(parts[2]), try cubeNumber(parts[3]))
                if isMinimum { minimum = vector } else { maximum = vector }
            default:
                guard let n = size, parts.count == 3, values.count < 3 * n * n * n else { throw invalid }
                for part in parts { values.append(try cubeNumber(part, unit: true)) }
            }
        }
        guard let size, values.count == 3 * size * size * size else { throw invalid }
        let minDomain = minimum ?? .zero, maxDomain = maximum ?? SIMD3(repeating: 1.0)
        let span = maxDomain - minDomain
        for axis in 0..<3 where !span[axis].isFinite || span[axis] <= 0 { throw invalid }
        let table = Cube(size: size, values: values, name: nil)
        if minDomain == .zero && maxDomain == SIMD3(repeating: 1) { return table.object }
        let remapped = try grid(size: min(65, max(size, 41))) { point in
            let mapped = (point - minDomain) / span
            for axis in 0..<3 where !mapped[axis].isFinite { throw invalid }
            let color = table.sample(SIMD3(unit(mapped.x), unit(mapped.y), unit(mapped.z)), legacyDomain: true)
            return SIMD3(unit(color.x), unit(color.y), unit(color.z))
        }
        return remapped.object
    }

    static func compose(v: [Int], pro: Object, layer: Object?, look: Object, mix: Int) throws -> Object {
        let recipe = try Look(look)
        _ = try vector(v)
        guard (0...100).contains(mix) else { throw invalid }
        let current = try Controlled(pro.filter { proFields.contains($0.key) })
        let existing = try layer.map { try Layer($0, tables: []) }
        if let existing {
            try existing.verify(v: v, current: current)
        }
        let base = existing?.base ?? v
        let basePro = existing?.basePro ?? current
        if mix == 0 {
            if existing == nil { return ["v": v, "pro": pro, "layer": NSNull()] }
            return ["v": base, "pro": merged(pro, with: basePro), "layer": NSNull()]
        }
        var target = base
        if let basic = recipe.basic {
            for (index, value) in zip(basicIndices, basic) { target[index] = value }
        }
        let targetPro = basePro.replacing(with: recipe.pro)
        let title = String(String.UnicodeScalarView(recipe.name.unicodeScalars.prefix(40)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let next = Layer(title: (try? safeName(title, limit: 40)) ?? "配方", base: base, target: target, mix: mix, groups: recipe.groups,
                         basePro: basePro, targetPro: targetPro)
        let result = try next.result()
        return ["v": result.v, "pro": merged(pro, with: result.pro), "layer": next.object]
    }

    static func verifyStep(_ step: Object, tables: [Object]) throws {
        let v = try vector(step["v"])
        let pro: Object
        if let raw = step["pro"] {
            guard let object = raw as? Object else { throw invalid }
            pro = object
        } else {
            pro = [:]
        }
        guard let raw = step["layer"], !(raw is NSNull) else {
            if let lut = pro["lut"], !(lut is NSNull) { _ = try resolveCube(lut, tables: tables) }
            return
        }
        guard let object = raw as? Object else { throw invalid }
        let layer = try Layer(object, tables: tables)
        if layer.groups == nil {
            // Legacy layers keep the stored rendering values, even when they differ from a new recomposition.
            if let lut = pro["lut"], !(lut is NSNull) { _ = try resolveCube(lut, tables: tables) }
            return
        }
        let current = try Controlled(pro.filter { proFields.contains($0.key) }, tables: tables)
        try layer.verify(v: v, current: current)
    }

    static func checkTables(_ tables: [Object]) throws {
        for table in tables { _ = try Cube(table, allowName: true, allowPacked: true) }
    }

    private struct Look {
        let name: String
        let basic: [Int]?
        let pro: Controlled
        let groups: [Group]

        init(_ record: Object) throws {
            guard Set(record.keys) == ["format", "name", "params"],
                  let format = record["format"] as? String, let params = record["params"] as? Object else {
                throw invalid
            }
            name = try safeName(record["name"], limit: 64)
            if format == "YJ-color-1" {
                basic = try basicValues(params)
                pro = try Controlled([:])
                groups = [.basic]
                return
            }
            guard format == "YJ-color-2", !params.isEmpty,
                  params.keys.allSatisfy({ Group(rawValue: $0) != nil }) else { throw invalid }
            groups = Group.allCases.filter { params[$0.rawValue] != nil }
            basic = try params["basic"].map { try basicValues($0) }
            var fields: Object = [:]
            for group in groups where group != .basic {
                let raw = params[group.rawValue]
                switch group {
                case .tone, .detail:
                    guard let object = raw as? Object, Set(object.keys) == Set(group.fields) else { throw invalid }
                    fields.merge(object) { _, new in new }
                case .lut:
                    guard let object = raw as? Object, Set(object.keys) == ["size", "values"] else { throw invalid }
                    fields[group.rawValue] = object
                case .curves, .hsl: fields[group.rawValue] = raw
                case .basic: break
                }
            }
            pro = try Controlled(fields)
        }
    }

    private struct Controlled: Equatable {
        var scalars: [String: Int] = [:]
        var curves: [[Int]]?
        var hsl: [[Int]]?
        var cube: Cube?

        init(_ object: Object, tables: [Object] = []) throws {
            for (key, value) in object {
                switch key {
                case "curves": curves = try matrix(value, rows: 4, columns: 5, range: 0...255)
                case "hsl": hsl = try matrix(value, rows: 8, columns: 3, range: -100...100)
                case "lut": cube = try resolveCube(value, tables: tables)
                default:
                    guard proFields.contains(key) else { throw invalid }
                    scalars[key] = try integer(value, positiveDetail.contains(key) ? 0...100 : -100...100)
                }
            }
        }

        var object: Object {
            var result: Object = scalars.mapValues { $0 as Any }
            result["curves"] = curves
            result["hsl"] = hsl
            result["lut"] = cube?.object
            return result
        }

        var keys: Set<String> {
            var result = Set(scalars.keys)
            if curves != nil { result.insert("curves") }
            if hsl != nil { result.insert("hsl") }
            if cube != nil { result.insert("lut") }
            return result
        }

        func replacing(with target: Controlled) -> Controlled {
            var result = self
            result.scalars.merge(target.scalars) { _, new in new }
            result.curves = target.curves ?? curves
            result.hsl = target.hsl ?? hsl
            result.cube = target.cube ?? cube
            return result
        }

        func dropping(_ fields: Set<String>) -> Controlled {
            var result = self
            for field in fields { result.scalars[field] = nil }
            if fields.contains("curves") { result.curves = nil }
            if fields.contains("hsl") { result.hsl = nil }
            if fields.contains("lut") { result.cube = nil }
            return result
        }
    }

    private struct Layer {
        let title: String
        let base: [Int]
        let target: [Int]
        let mix: Int
        let groups: [Group]?
        let basePro: Controlled?
        let targetPro: Controlled?

        init(title: String, base: [Int], target: [Int], mix: Int, groups: [Group],
             basePro: Controlled, targetPro: Controlled) {
            self.title = title
            self.base = base
            self.target = target
            self.mix = mix
            self.groups = groups
            self.basePro = basePro
            self.targetPro = targetPro
        }

        init(_ object: Object, tables: [Object]) throws {
            let keys = Set(object.keys)
            guard keys == legacyLayerKeys || keys == extendedLayerKeys else { throw invalid }
            title = try safeName(object["title"], limit: 40)
            base = try vector(object["base"])
            target = try vector(object["target"])
            mix = try integer(object["mix"], 0...100)
            if keys == legacyLayerKeys {
                groups = nil
                basePro = nil
                targetPro = nil
                return
            }
            guard let names = object["groups"] as? [String], !names.isEmpty,
                  names == Group.allCases.map(\.rawValue).filter(Set(names).contains),
                  let rawBase = object["basePro"] as? Object,
                  let rawTarget = object["targetPro"] as? Object else { throw invalid }
            let selected = names.compactMap(Group.init(rawValue:))
            let selectedFields = Set(selected.flatMap(\.fields))
            let baseControls = try Controlled(rawBase, tables: tables)
            let targetControls = try Controlled(rawTarget, tables: tables)
            guard base[3] == target[3], base[4] == target[4],
                  selected.contains(.basic) || base == target,
                  selectedFields.isSubset(of: targetControls.keys),
                  baseControls.dropping(selectedFields) == targetControls.dropping(selectedFields) else {
                throw invalid
            }
            groups = selected
            basePro = baseControls
            targetPro = targetControls
        }

        var object: Object {
            var result: Object = ["title": title, "base": base, "target": target, "mix": mix]
            result["groups"] = groups?.map(\.rawValue)
            result["basePro"] = basePro?.object
            result["targetPro"] = targetPro?.object
            return result
        }

        func verify(v: [Int], current: Controlled) throws {
            guard groups != nil else { return }
            let expected = try result()
            guard v == expected.v, current == expected.pro else { throw invalid }
        }

        func result() throws -> (v: [Int], pro: Controlled) {
            // Only extended layers need recomposition; the legacy format uses stored values.
            guard let groups, let basePro, let targetPro else {
                throw invalid
            }
            if mix == 0 { return (base, basePro) }
            if mix == 100 { return (target, targetPro) }
            var v = base
            var pro = basePro
            func blend(_ a: Int, _ b: Int) -> Int {
                let biased = (100 - mix) * a + mix * b + 50
                return biased >= 0 ? biased / 100 : (biased - 99) / 100
            }
            func blendRows(_ a: [[Int]], _ b: [[Int]]) -> [[Int]] {
                zip(a, b).map { left, right in zip(left, right).map(blend) }
            }
            for group in groups {
                switch group {
                case .basic:
                    for i in basicIndices { v[i] = blend(base[i], target[i]) }
                case .tone, .detail:
                    for key in group.fields {
                        guard let end = targetPro.scalars[key] else { throw invalid }
                        pro.scalars[key] = blend(basePro.scalars[key] ?? 0, end)
                    }
                case .curves:
                    guard let end = targetPro.curves else { throw invalid }
                    pro.curves = blendRows(basePro.curves ?? Array(repeating: neutralCurve, count: 4), end)
                case .hsl:
                    guard let end = targetPro.hsl else { throw invalid }
                    pro.hsl = blendRows(basePro.hsl ?? Array(repeating: [0, 0, 0], count: 8), end)
                case .lut:
                    guard let b = targetPro.cube else { throw invalid }
                    let a = basePro.cube
                    pro.cube = grid(size: max(a?.size ?? 2, b.size)) { point in
                        let left = a?.sample(point) ?? point
                        let right = b.sample(point)
                        let mixed = (Double(100 - mix) * left + Double(mix) * right) / 100
                        return SIMD3(Double(Float(unit(mixed.x))), Double(Float(unit(mixed.y))),
                                     Double(Float(unit(mixed.z))))
                    }
                }
            }
            return (v, pro)
        }
    }

    private struct Cube: Equatable {
        let size: Int
        let values: [Double]
        let name: String?

        var object: Object {
            var result: Object = ["size": size, "values": values]
            result["name"] = name
            return result
        }

        init(size: Int, values: [Double], name: String?) {
            self.size = size
            self.values = values
            self.name = name
        }

        init(_ object: Object, allowName: Bool, allowPacked: Bool = false) throws {
            let keys = Set(object.keys)
            size = try integer(object["size"], 2...65)
            let count = 3 * size * size * size
            if allowPacked, keys == ["size", "rgb"], size >= 33,
               let rgb = object["rgb"] as? String {
                name = nil
                values = try Self.unpack(rgb, channels: count)
                return
            }
            guard keys == ["size", "values"] || (allowName && keys == ["size", "values", "name"]),
                  let channels = object["values"] as? [NSNumber], channels.count == count else { throw invalid }
            if let raw = object["name"] {
                _ = try safeName(raw, limit: 64)
                name = raw as? String
            } else {
                name = nil
            }
            values = try channels.map { try numeric($0, 0...1) }
        }

        private static func unpack(_ text: String, channels: Int) throws -> [Double] {
            let width: Int
            if text.hasPrefix("f32.") { width = 4 }
            else if text.hasPrefix("f64.") { width = 8 }
            else { throw invalid }
            let count = width * channels
            guard text.utf8.count == 4 + 4 * ((count + 2) / 3) else { throw invalid }
            let encoded = String(text.dropFirst(4))
            guard let data = Data(base64Encoded: encoded), data.count == count,
                  data.base64EncodedString() == encoded else { throw invalid }
            return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var result: [Double] = []
                result.reserveCapacity(channels)
                for offset in stride(from: 0, to: count, by: width) {
                    let value: Double
                    if width == 4 {
                        let word = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        value = Double(Float(bitPattern: UInt32(littleEndian: word)))
                    } else {
                        let word = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                        value = Double(bitPattern: UInt64(littleEndian: word))
                    }
                    guard (0.0...1.0).contains(value) else { throw invalid }
                    result.append(value)
                }
                return result
            }
        }

        func sample(_ point: SIMD3<Double>, legacyDomain: Bool = false) -> SIMD3<Double> {
            let p = point * Double(size - 1)
            let last = size - 1
            let maxLower = legacyDomain ? last : last - 1
            let r = min(Int(p.x), maxLower), g = min(Int(p.y), maxLower), b = min(Int(p.z), maxLower)
            let fraction = p - SIMD3(Double(r), Double(g), Double(b))
            let rStep = r < last ? 3 : 0
            let gStep = g < last ? 3 * size : 0
            let bStep = b < last ? 3 * size * size : 0
            func rgb(_ index: Int) -> SIMD3<Double> {
                SIMD3(values[index], values[index + 1], values[index + 2])
            }
            func lerp(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> {
                // Direct .cube import remaps its domain in library.js with weighted sums.
                legacyDomain ? a * (1 - t) + b * t : a + (b - a) * t
            }
            func plane(_ start: Int) -> SIMD3<Double> {
                let next = start + gStep
                return lerp(lerp(rgb(start), rgb(start + rStep), fraction.x),
                            lerp(rgb(next), rgb(next + rStep), fraction.x), fraction.y)
            }
            let offset = 3 * ((b * size + g) * size + r)
            return lerp(plane(offset), plane(offset + bStep), fraction.z)
        }
    }

    private static func grid(size: Int, _ sample: (SIMD3<Double>) throws -> SIMD3<Double>) rethrows -> Cube {
        let divisor = Double(size - 1)
        var values: [Double] = []
        values.reserveCapacity(3 * size * size * size)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let color = try sample(SIMD3(Double(r), Double(g), Double(b)) / divisor)
                    values.append(color.x)
                    values.append(color.y)
                    values.append(color.z)
                }
            }
        }
        return Cube(size: size, values: values, name: nil)
    }

    private static func resolveCube(_ raw: Any, tables: [Object]) throws -> Cube {
        guard let object = raw as? Object else { throw invalid }
        if Set(object.keys) == ["table"] {
            let index = try integer(object["table"], 0...max(0, tables.count - 1))
            guard tables.indices.contains(index) else { throw invalid }
            return try Cube(tables[index], allowName: true, allowPacked: true)
        }
        return try Cube(object, allowName: true)
    }

    private static func merged(_ current: Object, with controlled: Controlled) -> Object {
        current.filter { !proFields.contains($0.key) }.merging(controlled.object) { _, new in new }
    }

    private static func safeName(_ raw: Any?, limit: Int) throws -> String {
        guard let name = raw as? String else { throw invalid }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...limit).contains(trimmed.unicodeScalars.count) else { throw invalid }
        for candidate in [name, name.precomposedStringWithCompatibilityMapping] {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != ".", clean != "..",
                  !candidate.unicodeScalars.contains(where: {
                      $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ||
                      $0.properties.isDefaultIgnorableCodePoint || "/\\:<>∕⁄⧵".unicodeScalars.contains($0)
                  }),
                  secretPattern.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)) == nil
            else { throw unsafeName }
        }
        return trimmed
    }

    private static func basicValues(_ raw: Any) throws -> [Int] {
        guard let object = raw as? Object, Set(object.keys) == Set(basicNames) else { throw invalid }
        return try basicNames.map { try integer(object[$0], -100...100) }
    }

    private static func vector(_ raw: Any?) throws -> [Int] {
        guard let list = raw as? [NSNumber], list.count == 10 else { throw invalid }
        return try list.map { try integer($0, -100...100) }
    }

    private static func matrix(_ raw: Any, rows: Int, columns: Int, range: ClosedRange<Int>) throws -> [[Int]] {
        guard let list = raw as? [[NSNumber]], list.count == rows else { throw invalid }
        return try list.map { row in
            guard row.count == columns else { throw invalid }
            return try row.map { try integer($0, range) }
        }
    }

    private static func unit(_ x: Double) -> Double { min(1, max(0, x)) }

    private static func numeric(_ raw: Any?, _ range: ClosedRange<Double>, integral: Bool = false) throws -> Double {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { throw invalid }
        let x: Double
        if let decimal = number as? NSDecimalNumber {
            x = try Array(decimal.stringValue.utf8).withUnsafeBufferPointer { bytes in
                var pos = 0
                let token = try DecimalToken(bytes, position: &pos, json: false)
                guard pos == bytes.count, !integral || token.isInteger,
                      range != 0...1 || token.isUnit else { throw invalid }
                return try token.double(bytes)
            }
        } else {
            x = number.doubleValue
        }
        guard x.isFinite, range.contains(x), !integral || x == x.rounded(.towardZero) else { throw invalid }
        return x
    }

    private static func integer(_ raw: Any?, _ range: ClosedRange<Int>) throws -> Int {
        Int(try numeric(raw, Double(range.lowerBound)...Double(range.upperBound), integral: true))
    }

    private static func cubeNumber(_ part: Substring, unit: Bool = false) throws -> Double {
        return try Array(part.utf8).withUnsafeBufferPointer { bytes in
            var position = 0
            let token = try DecimalToken(bytes, position: &position, json: false)
            guard position == bytes.count, !unit || token.isUnit else { throw invalid }
            return try token.double(bytes)
        }
    }

    // Read decimal significance before binary rounding. Cap the exponent above
    // the maximum accepted file size, so the cap cannot affect a range decision.
    private struct DecimalToken {
        let range: Range<Int>
        let order: Int
        let first: UInt8
        let digits: Int
        let negative: Bool
        let exponent: Bool

        var isInteger: Bool { digits == 0 || order >= digits }
        var isUnit: Bool { digits == 0 || (!negative && (order < 1 || (order == 1 && first == 49 && digits == 1))) }

        init(_ bytes: UnsafeBufferPointer<UInt8>, position: inout Int, json: Bool) throws {
            let start = position
            func byte(_ at: Int) -> UInt8 { at < bytes.count ? bytes[at] : 0 }
            let sign = byte(position)
            negative = sign == 45
            if negative || (!json && sign == 43) { position += 1 }
            var before = 0, after = 0, leading = 0, trailing = 0
            var firstNonzero: UInt8 = 0
            func digit(_ b: UInt8) {
                if b == 48 {
                    if firstNonzero == 0 { leading += 1 }
                    trailing += 1
                } else {
                    if firstNonzero == 0 { firstNonzero = b }
                    trailing = 0
                }
            }
            let firstInteger = byte(position)
            while (48...57).contains(byte(position)) {
                guard !json || position - start < 64 else { throw limitError }
                digit(byte(position))
                before += 1
                position += 1
            }
            if json && (before == 0 || (before > 1 && firstInteger == 48)) { throw invalid }
            if byte(position) == 46 {
                position += 1
                while (48...57).contains(byte(position)) {
                    guard !json || position - start < 64 else { throw limitError }
                    digit(byte(position))
                    after += 1
                    position += 1
                }
                if json && after == 0 { throw invalid }
            }
            guard before + after > 0 else { throw invalid }
            exponent = byte(position) == 101 || byte(position) == 69
            var shift = 0
            if exponent {
                position += 1
                let exponentSign = byte(position)
                if exponentSign == 43 || exponentSign == 45 { position += 1 }
                guard (48...57).contains(byte(position)) else { throw invalid }
                while (48...57).contains(byte(position)) {
                    guard !json || position - start < 64 else { throw limitError }
                    shift = min(32 * 1024 * 1024, 10 * shift + Int(byte(position) - 48))
                    position += 1
                }
                if exponentSign == 45 { shift = -shift }
            }
            range = start..<position
            order = before - leading + shift
            first = firstNonzero
            digits = first == 0 ? 0 : before + after - leading - trailing
        }

        func double(_ bytes: UnsafeBufferPointer<UInt8>) throws -> Double {
            if digits == 0 { return negative ? -0.0 : 0.0 }
            guard let value = Double(String(decoding: bytes[range], as: UTF8.self)), value.isFinite else {
                throw invalid
            }
            return value
        }
    }

    private enum JSONMode { case check, recipe, library }

    private static func scan(_ data: Data, limit: Int, project: Bool, mode: JSONMode)
        throws -> [Object] {
        guard !data.isEmpty else { throw invalid }
        guard limit > 0, data.count <= limit else { throw limitError }
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var scanner = JSONScanner(bytes: raw.bindMemory(to: UInt8.self), depthLimit: project ? 64 : 12,
                                      mode: mode)
            return try scanner.document(project: project, limit: limit)
        }
    }

    private struct JSONScanner {
        enum Field {
            case opaque, library, recipe, params, scalars, curves, hsl, curveRow, hslRow
            case recipeCube, recipeChannels, cube, channels, tables, project, layer, controlled, vector
            case projectPro, projectCurves, projectHSL, projectCurveRow, projectHSLRow, projectInteger
            case integer, unit

            func child(_ key: String) -> Field {
                switch self {
                case .recipe: return key == "params" ? .params : .opaque
                case .params:
                    switch key {
                    case "basic", "tone", "detail": return .scalars
                    case "curves": return .curves
                    case "hsl": return .hsl
                    case "lut": return .recipeCube
                    default: return .integer
                    }
                case .scalars: return .integer
                case .recipeCube, .cube:
                    if key == "size" || key == "table" { return .integer }
                    if key == "values" { return self == .recipeCube ? .recipeChannels : .channels }
                    return .opaque
                case .project:
                    if key == "tables" { return .tables }
                    if key == "lut" { return .cube }
                    if key == "layer" { return .layer }
                    if key == "v" { return .vector }
                    if key == "pro" { return .projectPro }
                    return .project
                case .projectPro:
                    switch key {
                    case "curves": return .projectCurves
                    case "hsl": return .projectHSL
                    case "lut": return .cube
                    default: return proFields.contains(key) ? .projectInteger : .opaque
                    }
                case .layer:
                    switch key {
                    case "base", "target": return .vector
                    case "mix": return .integer
                    case "basePro", "targetPro": return .controlled
                    default: return .opaque
                    }
                case .controlled:
                    switch key {
                    case "curves": return .curves
                    case "hsl": return .hsl
                    case "lut": return .cube
                    default: return .integer
                    }
                default: return .opaque
                }
            }

            var element: (Field, Int) {
                switch self {
                case .recipeChannels, .channels: return (.unit, channelLimit)
                case .library: return (.recipe, Int.max)
                case .curves: return (.curveRow, 4)
                case .hsl: return (.hslRow, 8)
                case .curveRow: return (.integer, 5)
                case .hslRow: return (.integer, 3)
                case .vector: return (.integer, 10)
                case .projectCurves: return (.projectCurveRow, Int.max)
                case .projectHSL: return (.projectHSLRow, Int.max)
                case .projectCurveRow, .projectHSLRow: return (.projectInteger, Int.max)
                case .tables: return (.cube, Int.max)
                case .project: return (.project, Int.max)
                default: return (.opaque, Int.max)
                }
            }
        }

        let bytes: UnsafeBufferPointer<UInt8>
        let depthLimit: Int
        let mode: JSONMode
        var position = 0
        var libraryChannels = 0
        var projectFractions = 0
        var extendedLayers = 0
        var captured: [Double]?
        var records: [(range: Range<Int>, cube: [Double]?)] = []
        var byte: UInt8 { position < bytes.count ? bytes[position] : 0 }

        mutating func document(project: Bool, limit: Int) throws -> [Object] {
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }
            space()
            if byte == 123, mode != .library {
                let field: Field = mode == .recipe || limit == recipeLimit ? .recipe : .opaque
                try object(project ? .project : field, depth: 1)
            } else if byte == 91, !project, mode != .recipe {
                try array(mode == .library || limit == libraryLimit ? .library : .opaque, depth: 1)
            } else {
                throw invalid
            }
            space()
            guard position == bytes.count else { throw invalid }
            return try records.map { try record($0.range, values: $0.cube) }
        }

        mutating func space() {
            while byte == 32 || byte == 9 || byte == 13 || byte == 10 { position += 1 }
        }

        mutating func consume(_ expected: UInt8) -> Bool {
            guard byte == expected else { return false }
            position += 1
            return true
        }

        mutating func value(_ field: Field, depth: Int) throws {
            switch byte {
            case 123: try object(field, depth: depth)
            case 91: try array(field, depth: depth)
            case 34: _ = try string(key: false)
            case 116: try literal([116, 114, 117, 101])
            case 102: try literal([102, 97, 108, 115, 101])
            case 110: try literal([110, 117, 108, 108])
            case 45, 48...57: _ = try number(field)
            default: throw invalid
            }
        }

        mutating func literal(_ bytes: [UInt8]) throws {
            for wanted in bytes where !consume(wanted) { throw invalid }
        }

        mutating func object(_ field: Field, depth: Int) throws {
            guard depth <= depthLimit else { throw limitError }
            let start = position
            let channelsBefore = libraryChannels
            if field == .recipe { captured = nil }
            position += 1
            space()
            if consume(125) {
                if field == .recipe, mode != .check { throw invalid }
                return
            }
            var names: Set<String> = []
            var badProNumbers = false, extendedLayer = false
            repeat {
                guard byte == 34 else { throw invalid }
                let key = try string(key: true)
                guard names.insert(key).inserted else { throw invalid }
                space()
                guard consume(58) else { throw invalid }
                space()
                let fractionsBefore = projectFractions
                let extendedBefore = extendedLayers
                try value(field.child(key), depth: depth + 1)
                if field == .project {
                    if key == "pro" { badProNumbers = projectFractions != fractionsBefore }
                    if key == "layer" { extendedLayer = extendedLayers != extendedBefore }
                }
                space()
                if consume(125) {
                    if field == .layer, names.contains("groups") { extendedLayers += 1 }
                    if badProNumbers && extendedLayer { throw invalid }
                    if field == .recipe {
                        let budget = libraryChannels == channelsBefore ? basicLimit : recipeLimit
                        let size = depth == 1 ? bytes.count : position - start
                        guard size <= budget else { throw limitError }
                        if mode != .check { records.append((start..<position, captured)) }
                    }
                    return
                }
                guard consume(44) else { throw invalid }
                space()
            } while true
        }

        func record(_ range: Range<Int>, values: [Double]?) throws -> Object {
            let body = Data(bytes[range])
            guard var record = (try? JSONSerialization.jsonObject(with: body)) as? Object else { throw invalid }
            if let values {
                guard var params = record["params"] as? Object, var lut = params["lut"] as? Object else {
                    throw invalid
                }
                lut["values"] = values
                params["lut"] = lut
                record["params"] = params
            }
            _ = try Look(record)
            return record
        }

        mutating func array(_ field: Field, depth: Int) throws {
            guard depth <= depthLimit else { throw limitError }
            position += 1
            space()
            if consume(93) { return }
            let (item, maxCount) = field.element
            var count = 0
            var values: [Double] = []
            repeat {
                count += 1
                guard count <= maxCount else { throw limitError }
                if field == .recipeChannels || field == .channels {
                    let x = try number(.unit)
                    if field == .recipeChannels {
                        libraryChannels += 1
                        guard libraryChannels <= libraryChannelLimit else { throw limitError }
                        if mode != .check { values.append(x) }
                    }
                } else {
                    if field == .library, mode == .library, byte != 123 { throw invalid }
                    try value(item, depth: depth + 1)
                }
                space()
                if consume(93) {
                    if mode != .check, field == .recipeChannels { captured = values }
                    return
                }
                guard consume(44) else { throw invalid }
                space()
            } while true
        }

        mutating func number(_ field: Field) throws -> Double {
            let token = try DecimalToken(bytes, position: &position, json: true)
            guard field != .integer || token.isInteger, field != .unit || token.isUnit else { throw invalid }
            if field == .projectInteger, !token.isInteger { projectFractions += 1 }
            if field == .unit || token.exponent { return try token.double(bytes) }
            return 0
        }

        mutating func string(key: Bool) throws -> String {
            position += 1
            var begin = position
            var name = ""
            while position < bytes.count {
                switch byte {
                case 34:
                    if key { name += String(decoding: bytes[begin..<position], as: UTF8.self) }
                    position += 1
                    return name
                case 92:
                    if key { name += String(decoding: bytes[begin..<position], as: UTF8.self) }
                    position += 1
                    let escaped = byte
                    position += 1
                    let scalar: UInt32
                    switch escaped {
                    case 34, 47, 92: scalar = UInt32(escaped)
                    case 98: scalar = 8
                    case 102: scalar = 12
                    case 110: scalar = 10
                    case 114: scalar = 13
                    case 116: scalar = 9
                    case 117:
                        let high = try hex()
                        if (0xD800...0xDBFF).contains(high) {
                            guard consume(92), consume(117) else { throw invalid }
                            let low = try hex()
                            guard (0xDC00...0xDFFF).contains(low) else { throw invalid }
                            scalar = 0x10000 + (high - 0xD800) * 0x400 + low - 0xDC00
                        } else {
                            guard !(0xDC00...0xDFFF).contains(high) else { throw invalid }
                            scalar = high
                        }
                    default: throw invalid
                    }
                    guard let decoded = Unicode.Scalar(scalar) else { throw invalid }
                    if key { name.unicodeScalars.append(decoded) }
                    begin = position
                case 0...31: throw invalid
                case 32...127: position += 1
                default: try utf8Scalar()
                }
            }
            throw invalid
        }

        mutating func hex() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<4 {
                let digit: UInt32
                switch byte {
                case 48...57: digit = UInt32(byte - 48)
                case 65...70: digit = UInt32(byte - 55)
                case 97...102: digit = UInt32(byte - 87)
                default: throw invalid
                }
                value = 16 * value + digit
                position += 1
            }
            return value
        }

        mutating func utf8Scalar() throws {
            let first = byte
            let count: Int
            let next: ClosedRange<UInt8>
            switch first {
            case 0xC2...0xDF: count = 2; next = 0x80...0xBF
            case 0xE0: count = 3; next = 0xA0...0xBF
            case 0xE1...0xEC, 0xEE...0xEF: count = 3; next = 0x80...0xBF
            case 0xED: count = 3; next = 0x80...0x9F
            case 0xF0: count = 4; next = 0x90...0xBF
            case 0xF1...0xF3: count = 4; next = 0x80...0xBF
            case 0xF4: count = 4; next = 0x80...0x8F
            default: throw invalid
            }
            guard bytes.count - position >= count, next.contains(bytes[position + 1]) else { throw invalid }
            for offset in 2..<count where !(0x80...0xBF).contains(bytes[position + offset]) { throw invalid }
            position += count
        }
    }
}
