//
//  FontPicker.swift
//  lara
//
//  Created by ruter on 28.03.26.
//

import SwiftUI
import Foundation
import CoreText
import UIKit
import UniformTypeIdentifiers
import Combine

struct importedfont: Identifiable, Codable, Equatable {
    var id: String { name }
    let name: String
    let path: String
}

enum styletarget: String, CaseIterable {
    case standard = "Standard"
    case mono = "Mono"
    case italic = "Italic"
    case clock = "Lock Screen Clock"

    var path: String {
        switch self {
            case .standard: return laramgr.fontpath
            case .mono: return laramgr.monofontpath
            case .italic: return laramgr.italicfontpath
            case .clock: return "/System/Library/Fonts/Core/ADTNumeric.ttc"
        }
    }

    var fileName: String { (path as NSString).lastPathComponent }

    /// Shown under the target picker so people see exactly what gets replaced.
    var displayPath: String { path }
}

enum FontOverwriteSafety {
    private static let blockedFragments = [
        "/coreaddition/",
        "applecoloremoji",
        "/keyboard",
        "/keyboards/",
        "lastresort",
        "symbol"
    ]

    static func isBlockedTarget(_ path: String) -> Bool {
        let lower = path.lowercased()
        return blockedFragments.contains { lower.contains($0) }
    }

    static func validateSourceFont(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        guard ["ttf", "otf", "ttc"].contains(ext) else {
            return L("Only .ttf, .otf or .ttc font files are supported.")
        }
        guard let data = try? Data(contentsOf: url), data.count >= 12 else {
            return L("The font file is empty or unreadable.")
        }
        let magic = [UInt8](data.prefix(4))
        let ascii = String(bytes: magic, encoding: .ascii) ?? ""
        let validMagic = magic == [0, 1, 0, 0] || ascii == "true" || ascii == "OTTO" || ascii == "ttcf"
        guard validMagic else {
            return L("The file is not a valid TrueType/OpenType font.")
        }
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        guard let descriptors, !descriptors.isEmpty else {
            return L("CoreText could not read a font face from this file.")
        }
        return nil
    }

    static func readFile(_ mgr: laramgr, _ path: String) -> Data? {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
            return data
        }
        if mgr.vfsready, let data = mgr.vfsread(path: path, maxSize: 32 * 1024 * 1024), !data.isEmpty {
            return data
        }
        return nil
    }

    static func backupURL(for target: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Fonts", isDirectory: true)
            .appendingPathComponent("Originals", isDirectory: true)
            .appendingPathComponent((target as NSString).lastPathComponent)
    }

    // MARK: - applied-state marker

    private static func appliedKey(_ target: String) -> String { "lara.fontapplied:" + target }

    static func appliedFontName(for target: String) -> String? {
        UserDefaults.standard.string(forKey: appliedKey(target))
    }

    private static func markApplied(_ name: String?, for target: String) {
        let key = appliedKey(target)
        if let name, !name.isEmpty {
            UserDefaults.standard.set(name, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - adapt + write

    /// Import path: validate, adapt the font to the system font (weight axes /
    /// collection faces), back up the original and write it. This is the single
    /// entry point used by the importer, the custom-font list and repo fonts.
    static func apply(mgr: laramgr, target: String, sourceURL: URL) -> (ok: Bool, message: String) {
        if isBlockedTarget(target) {
            return (false, L("Emoji/system-critical fonts are protected and cannot be overwritten."))
        }
        if let why = validateSourceFont(sourceURL) {
            return (false, why)
        }
        guard let original = readFile(mgr, target), !original.isEmpty else {
            return (false, L("Could not read the current system font."))
        }

        // Adapt to the system font's identity (same as Font Patcher). The C
        // helper also answers "no adaptation needed" by handing the source back.
        var outBuf = cyCStringBuffer(1024)
        var noteBuf = cyCStringBuffer(512)
        let adapted = target.withCString { tp in
            sourceURL.path.withCString { sp in
                cy_fontpatch_adapt_file(tp, sp, &outBuf, outBuf.count, &noteBuf, noteBuf.count)
            }
        }
        let note = cyString(from: noteBuf)
        guard adapted else {
            return (false, note.isEmpty ? L("Font adaptation failed.") : note)
        }
        let outPath = cyString(from: outBuf)
        guard let patched = try? Data(contentsOf: URL(fileURLWithPath: outPath)) else {
            return (false, L("Could not read the patched font."))
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }

        guard patched.count <= original.count else {
            return (false, LF("Font is too large (%ld > %ld bytes).", patched.count, original.count))
        }

        let backup = backupURL(for: target)
        do {
            try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: backup.path) {
                try original.write(to: backup, options: .atomic)
            }
        } catch {
            return (false, L("Could not back up the original font."))
        }

        let res = mgr.lara_overwritefile(target: target, data: patched)
        guard res.ok else { return (false, res.message) }
        if let check = readFile(mgr, target) {
            let prefixOK = check.count >= patched.count && check.prefix(patched.count) == patched
            let tailOK = check.dropFirst(patched.count).allSatisfy { $0 == 0 }
            if !(prefixOK && tailOK) {
                _ = mgr.lara_overwritefile(target: target, data: original)
                return (false, L("Font verification failed; original restored."))
            }
        }
        lara_flush_font_caches()
        markApplied(sourceURL.deletingPathExtension().lastPathComponent, for: target)
        let detail = note.isEmpty ? L("Font applied.") : note
        return (true, LF("Applied: %@", detail) + " " + L("Respring to see the change."))
    }

    static func restore(mgr: laramgr, target: String) -> (ok: Bool, message: String) {
        let backup = backupURL(for: target)
        guard let data = try? Data(contentsOf: backup), !data.isEmpty else {
            return (false, L("No original backup for this target."))
        }
        let res = mgr.lara_overwritefile(target: target, data: data)
        if res.ok {
            lara_flush_font_caches()
            markApplied(nil, for: target)
            return (true, L("Original font restored. Respring to apply."))
        }
        return (false, res.message)
    }

    /// 中文字体（PingFang 之类）专用的应用流程。
    /// 先按常规“保留系统字体身份、替换字形”的流程走；如果目标字体是 CFF
    /// （PostScript）轮廓，font_patcher 不支持，就退回“把系统字体的 name 表
    /// 搬到用户字体上，再整文件替换”，这样 CoreText 仍按原名找到它。
    static func applyCJK(mgr: laramgr, target: String, sourceURL: URL) -> (ok: Bool, message: String) {
        if let why = validateSourceFont(sourceURL) {
            return (false, why)
        }
        guard CJKFontSupport.hasCJKCoverage(sourceURL) else {
            return (false, L("This font has no Chinese glyphs, so Chinese text would turn into boxes. Pick a font that includes Chinese."))
        }
        let first = apply(mgr: mgr, target: target, sourceURL: sourceURL)
        if first.ok { return first }

        guard let sourceData = try? Data(contentsOf: sourceURL),
              let original = readFile(mgr, target), !original.isEmpty,
              let merged = CJKFontSupport.renaming(source: sourceData, toMatch: original),
              merged.count >= 12 else {
            return (false, first.message)
        }
        let backup = backupURL(for: target)
        do {
            try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: backup.path) {
                try original.write(to: backup, options: .atomic)
            }
        } catch {
            return (false, L("Could not back up the original font."))
        }
        let res = mgr.lara_overwritefile(target: target, data: merged)
        guard res.ok else { return (false, res.message) }
        lara_flush_font_caches()
        markApplied(sourceURL.deletingPathExtension().lastPathComponent, for: target)
        return (true, L("Font applied.") + " " + L("Respring to see the change."))
    }
}

struct FontPicker: View {
    @ObservedObject var mgr: laramgr
    @State private var showimporter = false
    @State private var customfonts: [importedfont] = load()
    @StateObject private var repostore = fontrepostore()
    @State private var showrepomgr = false
    @State private var selectedTarget: styletarget = .standard
    @State private var applying = false
    @State private var status: String = ""
    @State private var appliedName: String? = nil
    /// 扫描到的中文字体（PingFang 等），空字符串表示“不替换中文”
    @State private var cjkTargets: [CJKFontTarget] = []
    @State private var selectedCJK: String = ""
    private let emojipath = "/System/Library/Fonts/CoreAddition/AppleColorEmoji-160px.ttc"

    private var activePath: String { selectedCJK.isEmpty ? selectedTarget.path : selectedCJK }
    private var activeLabel: String {
        selectedCJK.isEmpty ? selectedTarget.rawValue : (selectedCJK as NSString).lastPathComponent
    }

    private var fontsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fonts", isDirectory: true)
            .appendingPathComponent("Imported", isDirectory: true)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Target Style", selection: $selectedTarget) {
                        ForEach(styletarget.allCases, id: \.self) { target in
                            Text(L(target.rawValue)).tag(target)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(!selectedCJK.isEmpty)

                    if !cjkTargets.isEmpty {
                        Picker(L("Chinese (CJK)"), selection: $selectedCJK) {
                            Text(L("Don't replace Chinese")).tag("")
                            ForEach(cjkTargets) { target in
                                Text(target.displayName).tag(target.path)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    HStack {
                        Text(L("Writes to"))
                        Spacer()
                        Text(activeLabel)
                            .font(.caption).monospaced().foregroundColor(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }

                    Button {
                        showimporter = true
                    } label: {
                        Label(L("Import Font File & Apply"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(applying)

                    if applying {
                        HStack {
                            Text(L("Applying…"))
                            Spacer()
                            ProgressView()
                        }
                    }

                    if !status.isEmpty {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(status.hasPrefix("❌") ? .orange : .secondary)
                    }
                } header: {
                    Text(L("Import & Switch System Font"))
                } footer: {
                    Text(L("Pick a .ttf / .otf / .ttc from Files. The font is adapted to the system font's weight axes (and every Lock Screen clock face), the original is backed up in Documents/Fonts/Originals, then written over the target. Needs VFS or sandbox escape. Respring to apply."))
                    Text(L("Chinese is drawn by a separate font (PingFang). To change Chinese text as well, pick a Chinese (CJK) target above — the font must contain Chinese glyphs, otherwise Chinese turns into boxes."))
                }

                Section {
                    if customfonts.isEmpty {
                        Text(L("No fonts imported yet.")).foregroundColor(.secondary)
                    }
                    ForEach(customfonts) { font in
                        Button {
                            applyFont(path: font.path, name: font.name)
                        } label: {
                            HStack {
                                Text(font.name)
                                    .font(viewfontfile(path: font.path, size: 17))
                                    .lineLimit(1)
                                Spacer()
                                if appliedName == font.name {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                        .disabled(applying)
                        .swipeActions {
                            Button(role: .destructive) {
                                removeFont(font)
                            } label: {
                                Text(L("Remove"))
                            }
                        }
                    }
                } header: {
                    Text(L("My Fonts"))
                } footer: {
                    Text(L("Tap a font to switch the selected target to it. Grey/large text may fail to fit — the system font slot is a fixed size."))
                }

                Section {
                    if repostore.repos.isEmpty {
                        Text(L("No repos added yet."))
                            .foregroundColor(.secondary)
                    }
                }

                ForEach(repostore.repos) { repo in
                    Section {
                        if let repodata = repo.data {
                            ForEach(repodata.fonts) { font in
                                repofontrow(mgr: mgr, repo: repodata, font: font, repostore: repostore, target: selectedTarget)
                            }
                        } else {
                            HStack {
                                Text(L("Loading..."))
                                Spacer()
                                
                                if repo.isloading {
                                    ProgressView()
                                } else if let error = repo.error {
                                    Text(L(error))
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    } header: {
                        Text(repo.data?.name ?? repo.url)
                    }
                }

                ForEach(repostore.repos) { repo in
                    if let repodata = repo.data, !repodata.emojis.isEmpty {
                        Section {
                            ForEach(repodata.emojis) { emoji in
                                repoemojirow(mgr: mgr, repo: repodata, emoji: emoji, repostore: repostore, emojipath: emojipath)
                            }
                        } header: {
                            Text("Emojis — \(repodata.name)")
                        } footer: {
                            Text(L("Emoji/system-critical font overwrite is disabled for stability (keyboard/emoji crashes)."))
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        let result = FontOverwriteSafety.restore(mgr: mgr, target: activePath)
                        appliedName = FontOverwriteSafety.appliedFontName(for: activePath)
                        status = result.message
                        mgr.logmsg("[Fonts] restore target=\(activeLabel) ok=\(result.ok) \(result.message)")
                    } label: {
                        Label(L("Restore Original Font"), systemImage: "arrow.counterclockwise")
                    }
                    .disabled(applying)
                } footer: {
                    Text(L("Restores the backup taken before the first overwrite of the selected target."))
                }

                Section {
                    Text(globallogger.logs.last ?? L("No logs yet"))
                        .font(.system(size: 13, design: .monospaced))
                    
                    Button(L("Respring")) {
                        mgr.respring()
                    }
                }
            }
            .navigationTitle(L("Font Overwrite"))
            .task {
                rescanImported()
                cjkTargets = CJKFontSupport.discover()
                appliedName = FontOverwriteSafety.appliedFontName(for: activePath)
                await repostore.refreshrepos()
            }
            // 用单参数版：双参数 + initial: 的 onChange 需要 iOS 17，工程部署目标是 16.0
            .onChange(of: selectedTarget) { _ in
                appliedName = FontOverwriteSafety.appliedFontName(for: activePath)
                status = ""
            }
            .onChange(of: selectedCJK) { _ in
                appliedName = FontOverwriteSafety.appliedFontName(for: activePath)
                status = ""
            }
            .fileImporter(
                isPresented: $showimporter,
                allowedContentTypes: [
                    UTType(filenameExtension: "ttf") ?? .font,
                    UTType(filenameExtension: "otf") ?? .font,
                    UTType(filenameExtension: "ttc") ?? .font
                ],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let importurl = urls.first {
                    importfont(importurl)
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showrepomgr = true
                    } label: {
                        Image(systemName: "shippingbox")
                    }
                }
            }
            .sheet(isPresented: $showrepomgr) {
                FontRepoView(repostore: repostore)
            }
        }
    }

    /// Import a picked file into Documents/Fonts/Imported and apply it right away.
    func importfont(_ url: URL) {
        if let why = FontOverwriteSafety.validateSourceFont(url) {
            status = "❌ " + why
            mgr.logmsg("[Fonts] import refused: \(why)")
            return
        }
        let fm = FileManager.default
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try? fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)
        let dest = fontsDir.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: url, to: dest)
        } catch {
            status = "❌ " + L("Could not copy the font file into the app.")
            mgr.logmsg("[Fonts] import copy failed: \(error.localizedDescription)")
            return
        }
        let name = dest.deletingPathExtension().lastPathComponent
        if !customfonts.contains(where: { $0.name == name }) {
            customfonts.append(importedfont(name: name, path: dest.path))
            save(customfonts)
        }
        applyFont(path: dest.path, name: name)
    }

    /// Apply an already imported font to the selected target, off the main thread.
    func applyFont(path: String, name: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            customfonts.removeAll { $0.path == path }
            save(customfonts)
            status = "❌ " + L("The font file is missing.")
            return
        }
        guard mgr.sbxready || mgr.vfsready else {
            status = "❌ " + L("VFS / sandbox escape is not ready. Run the exploit and initialize it first.")
            return
        }
        applying = true
        status = L("Adapting font…")
        let targetPath = activePath
        let targetLabel = activeLabel
        let wantsCJK = !selectedCJK.isEmpty
        DispatchQueue.global(qos: .userInitiated).async {
            let result = wantsCJK
                ? FontOverwriteSafety.applyCJK(mgr: mgr, target: targetPath, sourceURL: URL(fileURLWithPath: path))
                : FontOverwriteSafety.apply(mgr: mgr, target: targetPath, sourceURL: URL(fileURLWithPath: path))
            DispatchQueue.main.async {
                applying = false
                status = (result.ok ? "" : "❌ ") + result.message
                appliedName = FontOverwriteSafety.appliedFontName(for: targetPath)
                mgr.logmsg("[Fonts] target=\(targetLabel) font=\(name) ok=\(result.ok) \(result.message)")
            }
        }
    }

    func removeFont(_ font: importedfont) {
        try? FileManager.default.removeItem(atPath: font.path)
        customfonts.removeAll { $0.path == font.path }
        save(customfonts)
    }

    /// Merge the saved list with whatever is on disk in Documents/Fonts/Imported
    /// and the legacy Documents/Custom folder.
    func rescanImported() {
        let fm = FileManager.default
        var found: [importedfont] = []
        var dirs: [URL] = [fontsDir]
        dirs.append(fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Custom"))
        for dir in dirs {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for f in files where ["ttf", "otf", "ttc"].contains(f.pathExtension.lowercased()) {
                let name = f.deletingPathExtension().lastPathComponent
                if !found.contains(where: { $0.name == name }) {
                    found.append(importedfont(name: name, path: f.path))
                }
            }
        }
        if found != customfonts {
            customfonts = found.sorted { $0.name.lowercased() < $1.name.lowercased() }
            save(customfonts)
        }
    }

    
}

private func viewfontfile(path: String, size: CGFloat) -> Font {
    let fileurl = URL(fileURLWithPath: path)

    if let data = try? Data(contentsOf: fileurl) as CFData,
       let provider = CGDataProvider(data: data),
       let cgFont = CGFont(provider) {

        let ctFont = CTFontCreateWithGraphicsFont(cgFont, size, nil, nil)
        let uiFont = ctFont as UIFont
        return Font(uiFont)
    }

    return .system(size: size)
}

private let fontkey = "customfonts"
private let fontrepokey = "fontrepos"
private let defaultrepo = "https://raw.githubusercontent.com/rooootdev/larafonts/main/fonts.json"

private func load() -> [importedfont] {
    guard let storeddata = UserDefaults.standard.data(forKey: fontkey),
          let fonts = try? JSONDecoder().decode([importedfont].self, from: storeddata)
    else { return [] }
    let fm = FileManager.default
    let filtered = fonts.filter { fm.fileExists(atPath: $0.path) }
    if filtered.count != fonts.count {
        save(filtered)
    }
    return filtered
}

private func save(_ fonts: [importedfont]) {
    if let encoded = try? JSONEncoder().encode(fonts) {
        UserDefaults.standard.set(encoded, forKey: fontkey)
    }
}

private func loadrepourls() -> [String] {
    if let storeddata = UserDefaults.standard.data(forKey: fontrepokey),
       let urls = try? JSONDecoder().decode([String].self, from: storeddata),
       !urls.isEmpty {
        return urls
    }
    return [defaultrepo]
}

private func saverepourls(_ urls: [String]) {
    if let encoded = try? JSONEncoder().encode(urls) {
        UserDefaults.standard.set(encoded, forKey: fontrepokey)
    }
}

private func isdefaultrepo(_ url: String) -> Bool {
    url == defaultrepo
}

struct fontrepostate: Identifiable {
    let id: String
    let url: String
    var isloading: Bool
    var error: String?
    var data: fontrepodata?

    init(url: String, isloading: Bool, error: String?, data: fontrepodata?) {
        self.id = url
        self.url = url
        self.isloading = isloading
        self.error = error
        self.data = data
    }
}

	struct fontrepodata: Decodable, Identifiable {
	    var id: String { name }
	    let name: String
	    let author: String
	    let icon: String?
	    let fonts: [fontrepofont]
	    let emojis: [fontrepofont]

	    enum CodingKeys: String, CodingKey {
	        case name = "repo_name"
	        case author = "repo_author"
	        case icon = "repo_icon"
	        case fonts
	        case emojis
	        case emoji
	    }

	    init(from decoder: Decoder) throws {
	        let container = try decoder.container(keyedBy: CodingKeys.self)
	        name = try container.decode(String.self, forKey: .name)
	        author = try container.decode(String.self, forKey: .author)
	        icon = try container.decodeIfPresent(String.self, forKey: .icon)
	        fonts = try container.decodeIfPresent([fontrepofont].self, forKey: .fonts) ?? []
	        emojis = try container.decodeIfPresent([fontrepofont].self, forKey: .emojis)
	            ?? container.decodeIfPresent([fontrepofont].self, forKey: .emoji)
	            ?? []
	    }
	}

struct fontrepofont: Decodable, Identifiable {
    var id: String { url }
    let name: String
    let url: String
    let format: String?
}

struct repofontrow: View {
    @ObservedObject var mgr: laramgr
    let repo: fontrepodata
    let font: fontrepofont
    @ObservedObject var repostore: fontrepostore
    let target: styletarget

    var body: some View {
        let localurl = localfonturl(repo: repo, font: font)
        let iddownloaded = localurl.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        Button {
            if iddownloaded, let localurl {
                let result = FontOverwriteSafety.apply(mgr: mgr, target: target.path, sourceURL: localurl)
                result.ok ? mgr.logmsg("font changed to \(font.name)") : mgr.logmsg("font overwrite refused: \(result.message)")
            } else {
                Task {
                    await repostore.dlfont(font, repo: repo)
                }
            }
        } label: {
            HStack {
                Text(font.name)
                    .font(iddownloaded && localurl != nil
                        ? viewfontfile(path: localurl!.path, size: 17)
                        : .system(size: 17))
                Spacer()
                if repostore.downloading.contains(font.url) {
                    ProgressView()
                }
            }
        }
    }
}

private struct repoemojirow: View {
    @ObservedObject var mgr: laramgr
    let repo: fontrepodata
    let emoji: fontrepofont
    @ObservedObject var repostore: fontrepostore
    let emojipath: String

    var body: some View {
        let localurl = localemojiurl(repo: repo, emoji: emoji)
        let isdownloaded = localurl.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        Button {
            mgr.logmsg("[Fonts] emoji font overwrite refused for safety: \(emoji.name)")
        } label: {
            HStack {
                Text(emoji.name)
                Text(L("Disabled"))
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.1))
                    .clipShape(Capsule())
                Spacer()
                if repostore.downloading.contains(emoji.url) {
                    ProgressView()
                }
            }
        }
        .disabled(true)
    }
}

struct FontRepoView: View {
    @ObservedObject var repostore: fontrepostore
    @State private var showaddrepo = false
    @State private var newrepourl = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(repostore.repos) { repo in
                        HStack {
                            if let iconurl = repo.data?.icon, let iconimgurl = URL(string: iconurl) {
                                AsyncImage(url: iconimgurl) { image in
                                    image
                                        .resizable()
                                        .scaledToFill()
                                } placeholder: {
                                    ProgressView()
                                }
                                .frame(width: 32, height: 32)
                                .clipShape(Circle())
                            } else {
                                ProgressView()
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(repo.data?.name ?? repo.url)
                                    .font(.headline)
                                if let author = repo.data?.author, !author.isEmpty {
                                    Text(author)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if repo.isloading {
                                ProgressView()
                            } else if let error = repo.error {
                                Text(L(error))
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            } else if !isdefaultrepo(repo.url) {
                                Button(role: .destructive) {
                                    repostore.removerepo(repo.url)
                                } label: {
                                    Image(systemName: "trash")
                                }
                            }
                        }
                        .swipeActions {
                            if !isdefaultrepo(repo.url) {
                                Button(role: .destructive) {
                                    repostore.removerepo(repo.url)
                                } label: {
                                    Text("Remove")
                                }
                            }
                        }
                    }
                } header: {
                    Text("Repos")
                } footer: {
                    Text("Make a repo by forking the [template repo](https://github.com/rooootdev/larafonts/) on GitHub and adding your custom fonts there.")
                }
            }
            .navigationTitle("Font Repos")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        newrepourl = ""
                        showaddrepo = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Task { await repostore.refreshrepos() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .alert("Add Font Repo", isPresented: $showaddrepo) {
                TextField("URL:", text: $newrepourl)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                Button("Add") {
                    Task { await repostore.addrepo(newrepourl) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(LF("Example:\n%@", defaultrepo))
            }
        }
    }
}

private func localfonturl(repo: fontrepodata, font: fontrepofont) -> URL? {
    guard let remoteurl = URL(string: font.url) else { return nil }
    let fm = FileManager.default
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let repoDir = docs.appendingPathComponent("FontRepos")
        .appendingPathComponent(sanitizefilename(repo.name))
    return repoDir.appendingPathComponent(remoteurl.lastPathComponent)
}

private func localemojiurl(repo: fontrepodata, emoji: fontrepofont) -> URL? {
    guard let remoteurl = URL(string: emoji.url) else { return nil }
    let fm = FileManager.default
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let repoDir = docs.appendingPathComponent("EmojiRepos")
        .appendingPathComponent(sanitizefilename(repo.name))
    return repoDir.appendingPathComponent(remoteurl.lastPathComponent)
}

private func sanitizefilename(_ name: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "._-"))
    let cleaned = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
    return String(cleaned)
}

final class fontrepostore: ObservableObject {
    @Published var repos: [fontrepostate] = []
    @Published var downloading: Set<String> = []

    private var repourls: [String] = loadrepourls()
    private var pendingdownload: Set<String> = []

    @MainActor
    func refreshrepos() async {
        let urls = repourls
        repos = urls.map { fontrepostate(url: $0, isloading: true, error: nil, data: nil) }

        await withTaskGroup(of: (String, Result<fontrepodata, Error>).self) { group in
            for url in urls {
                group.addTask {
                    do {
                        let repodata = try await self.fetchrepo(url)
                        return (url, .success(repodata))
                    } catch {
                        return (url, .failure(error))
                    }
                }
            }

            for await (url, result) in group {
                if let idx = repos.firstIndex(where: { $0.url == url }) {
                    repos[idx].isloading = false
                    switch result {
                    case .success(let repodata):
                        repos[idx].data = repodata
                        repos[idx].error = nil
                        let repo = repodata
                        Task {
                            await self.ensurerepofontsdownloaded(repo)
                            await MainActor.run {
                                self.pendingdownload.remove(url)
                            }
                        }
                    case .failure(let error):
                        repos[idx].data = nil
                        repos[idx].error = error.localizedDescription
                    }
                }
            }
        }
    }

    func addrepo(_ urlString: String) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, URL(string: trimmed) != nil else { return }
        guard !repourls.contains(trimmed) else { return }
        repourls.append(trimmed)
        saverepourls(repourls)
        pendingdownload.insert(trimmed)
        await refreshrepos()
    }

    func removerepo(_ url: String) {
        repourls.removeAll { $0 == url }
        if repourls.isEmpty {
            repourls = [defaultrepo]
        }
        saverepourls(repourls)
        Task { @MainActor in
            await refreshrepos()
        }
    }

    func dlallfonts(for repoURL: String, repo: fontrepodata? = nil) async {
        let repoData = repo ?? repos.first(where: { $0.url == repoURL })?.data
        guard let repoData else { return }
        for font in repoData.fonts {
            await dlfont(font, repo: repoData)
        }
    }

    func ensurerepofontsdownloaded(_ repo: fontrepodata) async {
        for font in repo.fonts {
            guard let localurl = localfonturl(repo: repo, font: font) else { continue }
            if FileManager.default.fileExists(atPath: localurl.path) {
                continue
            }
            await dlfont(font, repo: repo)
        }
    }

    func dlfont(_ font: fontrepofont, repo: fontrepodata) async {
        await MainActor.run { downloading.insert(font.url) }
        defer { Task { @MainActor in downloading.remove(font.url) } }

        guard let remoteurl = URL(string: font.url) else { return }
        guard let localurl = localfonturl(repo: repo, font: font) else { return }
        if FileManager.default.fileExists(atPath: localurl.path) { return }

        do {
            let (tempurl, _) = try await URLSession.shared.download(from: remoteurl)
            let fm = FileManager.default
            try fm.createDirectory(at: localurl.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: localurl.path) {
                try fm.removeItem(at: localurl)
            }
            try fm.moveItem(at: tempurl, to: localurl)
        } catch {
            await MainActor.run {
                if let idx = repos.firstIndex(where: { $0.data?.name == repo.name }) {
                    repos[idx].error = error.localizedDescription
                }
            }
        }
    }

    func dlemoji(_ emoji: fontrepofont, repo: fontrepodata) async {
        await MainActor.run { downloading.insert(emoji.url) }
        defer { Task { @MainActor in downloading.remove(emoji.url) } }

        guard let remoteurl = URL(string: emoji.url) else { return }
        guard let localurl = localemojiurl(repo: repo, emoji: emoji) else { return }
        if FileManager.default.fileExists(atPath: localurl.path) { return }

        do {
            let (tempurl, _) = try await URLSession.shared.download(from: remoteurl)
            let fm = FileManager.default
            try fm.createDirectory(at: localurl.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: localurl.path) {
                try fm.removeItem(at: localurl)
            }
            try fm.moveItem(at: tempurl, to: localurl)
        } catch {
            await MainActor.run {
                if let idx = repos.firstIndex(where: { $0.data?.name == repo.name }) {
                    repos[idx].error = error.localizedDescription
                }
            }
        }
    }

    private func fetchrepo(_ urlString: String) async throws -> fontrepodata {
        guard let repourl = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        let (repodata, _) = try await URLSession.shared.data(from: repourl)
        return try JSONDecoder().decode(fontrepodata.self, from: repodata)
    }
}
