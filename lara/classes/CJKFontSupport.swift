//
//  CJKFontSupport.swift
//  lara
//
//  中文字体（CJK）覆盖支持。
//
//  背景：原来的字体页只换 SF UI / ADTNumeric 这几个西文槽位，中文一直由
//  PingFang（iOS 的中文系统字体）渲染，所以导入中文字体后只有英文和数字变了。
//  这里做三件事：
//   1. 运行时扫描系统里的中文字体文件（不同 iOS 版本位置不一样，不写死路径）；
//   2. 判断导入的字体到底有没有中文字形（按 cmap 实际取字形，而不是看文件名）；
//   3. 优先复用 font_patcher 的“保留系统字体身份、换掉字形”流程；如果目标字体是
//      CFF（PostScript 轮廓）导致该流程不可用，就退回到“整文件替换 + 把系统字体的
//      name 表搬过去”，保证 CoreText 仍然能按 PingFang 的名字找到它。
//

import Foundation
import CoreText
import UIKit

// MARK: - 目标

struct CJKFontTarget: Identifiable, Hashable {
    let path: String
    let family: String
    let face: String

    var id: String { path }
    var fileName: String { (path as NSString).lastPathComponent }
    var displayName: String {
        face.isEmpty || face == family ? family : "\(family) · \(face)"
    }
}

// MARK: - 发现

enum CJKFontSupport {
    /// 中文字体可能出现的目录。iOS 13–26 之间 PingFang 换过位置，所以整目录扫。
    private static let searchDirs = [
        "/System/Library/Fonts/LanguageSupport",
        "/System/Library/Fonts/Core",
        "/System/Library/Fonts/CoreAddition",
        "/System/Library/Fonts/AppFonts",
        "/System/Library/Fonts",
        "/System/Library/AssetsV2",
    ]

    /// 只认这些家族名的文件，避免把西文/符号字体也列出来。
    private static let cjkHints = [
        "pingfang", "hiragino sans gb", "hiragino sans", "heiti", "songti",
        "kaiti", "yuanti", "stheiti", "stkaiti", "stsong", "libian", "weibei",
        "apple ligothic", "lantinghei",
    ]

    private static let fontExts: Set<String> = ["ttf", "otf", "ttc", "otc"]

    private static var cache: [CJKFontTarget] = []
    private static var cacheStamp: Date?

    /// 扫描中文字体文件。带 30 秒缓存，避免每次进页面都扫磁盘。
    static func discover(force: Bool = false) -> [CJKFontTarget] {
        if !force, let stamp = cacheStamp, Date().timeIntervalSince(stamp) < 30 {
            return cache
        }
        var found: [CJKFontTarget] = []
        var seen = Set<String>()
        let fm = FileManager.default

        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items {
                let full = (dir as NSString).appendingPathComponent(item)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    // AssetsV2 里字体藏在很深的 .asset/AssetData 下面，限两层
                    guard dir.hasSuffix("AssetsV2") || dir.hasSuffix("Fonts") else { continue }
                    collect(at: full, depth: 0, into: &found, seen: &seen)
                } else {
                    appendIfCJK(path: full, into: &found, seen: &seen)
                }
            }
        }
        // 同一路径只留一次，按家族名排序，PingFang 排前面
        found.sort { a, b in
            if (a.family.hasPrefix("PingFang")) != (b.family.hasPrefix("PingFang")) {
                return a.family.hasPrefix("PingFang")
            }
            return a.displayName < b.displayName
        }
        cache = found
        cacheStamp = Date()
        return found
    }

    private static func collect(at dir: String, depth: Int, into found: inout [CJKFontTarget], seen: inout Set<String>) {
        guard depth <= 3 else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for item in items {
            let full = (dir as NSString).appendingPathComponent(item)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                // 只看 .asset / AssetData / 字体相关目录，别把整个 AssetsV2 走穿
                let lower = item.lowercased()
                if depth < 3, lower.hasSuffix(".asset") || lower == "assetdata" || lower.hasPrefix("com_apple_mobileasset_font") {
                    collect(at: full, depth: depth + 1, into: &found, seen: &seen)
                }
            } else {
                appendIfCJK(path: full, into: &found, seen: &seen)
            }
        }
    }

    private static func appendIfCJK(path: String, into found: inout [CJKFontTarget], seen: inout Set<String>) {
        guard fontExts.contains((path as NSString).pathExtension.lowercased()) else { return }
        guard !seen.contains(path) else { return }
        let lower = path.lowercased()
        guard !lower.contains("emoji"), !lower.contains("keyboard"), !lower.contains("lastresort") else { return }
        guard let descriptors = faces(at: path), !descriptors.isEmpty else { return }

        for descriptor in descriptors {
            let family = (CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String) ?? ""
            let face = (CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String) ?? ""
            let familyLower = family.lowercased()
            guard cjkHints.contains(where: { familyLower.contains($0) }) else { continue }
            seen.insert(path)
            found.append(CJKFontTarget(path: path, family: family, face: face))
            return
        }
    }

    static func faces(at path: String) -> [CTFontDescriptor]? {
        let url = URL(fileURLWithPath: path)
        return CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
    }

    // MARK: - 字形覆盖判断

    /// 字体里是否真的有中文字形。取几个常用汉字 + 标点去问 CoreText。
    static func hasCJKCoverage(_ url: URL) -> Bool {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first else { return false }
        let font = CTFontCreateWithFontDescriptor(first, 16, nil)
        let sample = Array("中文汉字测试，。！".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: sample.count)
        let ok = CTFontGetGlyphsForCharacters(font, sample, &glyphs, sample.count)
        guard ok else { return false }
        // 全部非 0 才算覆盖（.notdef 是 0）
        return glyphs.allSatisfy { $0 != 0 }
    }

    // MARK: - 退回路径：整文件替换 + 搬 name 表

    /// 目标字体是 CFF 轮廓时，font_patcher 的“换字形”流程不能用。
    /// 这里改成把系统字体的 name 表搬到用户字体上，再整文件写回，
    /// 这样 CoreText 仍按 PingFang 的名字能找到它。
    static func renaming(source: Data, toMatch target: Data) -> Data? {
        guard var tables = sfntTables(source), let targetName = sfntNameTable(target) else { return nil }
        tables["name"] = targetName
        return assemble(tables)
    }

    private static func sfntTables(_ font: Data) -> [String: Data]? {
        guard font.count >= 12 else { return nil }
        var base = 0
        let bytes = [UInt8](font)
        if String(bytes: bytes[0..<4], encoding: .ascii) == "ttcf" {
            guard bytes.count >= 16 else { return nil }
            base = Int(be32(bytes, 12))
        }
        guard base + 12 <= bytes.count else { return nil }
        let numTables = Int(be16(bytes, base + 4))
        guard base + 12 + numTables * 16 <= bytes.count else { return nil }
        var out: [String: Data] = [:]
        for i in 0..<numTables {
            let rec = base + 12 + i * 16
            let tag = String(bytes: bytes[rec..<rec + 4], encoding: .ascii) ?? ""
            let off = Int(be32(bytes, rec + 8)), len = Int(be32(bytes, rec + 12))
            guard off + len <= bytes.count else { return nil }
            out[tag] = font.subdata(in: off..<(off + len))
        }
        return out
    }

    private static func sfntNameTable(_ font: Data) -> Data? {
        sfntTables(font)?["name"]
    }

    private static func be16(_ b: [UInt8], _ i: Int) -> UInt16 {
        (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    private static func assemble(_ tables: [String: Data]) -> Data? {
        let tags = tables.keys.sorted()
        guard let n = UInt16(exactly: tags.count) else { return nil }
        var out = Data()
        func ap16(_ v: UInt16) { out.append(UInt8(v >> 8)); out.append(UInt8(v & 0xff)) }
        func ap32(_ v: UInt32) {
            out.append(UInt8((v >> 24) & 0xff)); out.append(UInt8((v >> 16) & 0xff))
            out.append(UInt8((v >> 8) & 0xff)); out.append(UInt8(v & 0xff))
        }
        var range: UInt16 = 1, entrySel: UInt16 = 0
        while UInt32(range) * 2 <= UInt32(n) { range *= 2; entrySel += 1 }
        ap32(0x0001_0000); ap16(n); ap16(range * 16); ap16(entrySel); ap16(n * 16 - range * 16)

        let dirAt = out.count
        out.append(Data(repeating: 0, count: Int(n) * 16))
        var offsets: [(Int, Data)] = []
        for tag in tags {
            guard let data = tables[tag] else { return nil }
            let at = out.count
            out.append(data)
            while out.count % 4 != 0 { out.append(0) }
            offsets.append((at, data))
        }
        // head 的 checkSumAdjustment 归零
        var bytes = [UInt8](out)
        var headAt = -1
        for (i, tag) in tags.enumerated() {
            let rec = dirAt + i * 16
            let tagBytes = Array(tag.utf8.prefix(4))
            for k in 0..<min(4, tagBytes.count) { bytes[rec + k] = tagBytes[k] }
            let (at, data) = offsets[i]
            if tag == "head" { headAt = at }
            wr32(&bytes, rec + 8, UInt32(at))
            wr32(&bytes, rec + 12, UInt32(data.count))
            wr32(&bytes, rec + 4, checksum(bytes, at, data.count))
        }
        if headAt >= 0, headAt + 12 <= bytes.count {
            wr32(&bytes, headAt + 8, 0)
            wr32(&bytes, headAt + 8, 0xB1B0_AFBA &- checksum(bytes, 0, bytes.count))
        }
        return Data(bytes)
    }

    private static func wr32(_ b: inout [UInt8], _ i: Int, _ v: UInt32) {
        guard i + 3 < b.count else { return }
        b[i] = UInt8((v >> 24) & 0xff); b[i + 1] = UInt8((v >> 16) & 0xff)
        b[i + 2] = UInt8((v >> 8) & 0xff); b[i + 3] = UInt8(v & 0xff)
    }

    private static func checksum(_ b: [UInt8], _ at: Int, _ len: Int) -> UInt32 {
        var sum: UInt32 = 0
        var i = at
        while i < at + len {
            var w: UInt32 = 0
            for k in 0..<4 {
                w <<= 8
                if i + k < at + len, i + k < b.count { w |= UInt32(b[i + k]) }
            }
            sum = sum &+ w
            i += 4
        }
        return sum
    }
}
