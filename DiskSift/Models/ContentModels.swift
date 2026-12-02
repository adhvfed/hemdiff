import Foundation
import UniformTypeIdentifiers

enum ContentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case video, audio, images, documents, archives, diskImages, virtualMachines
    case models, databases, sourceCode, applications, binaries, fonts, developerData, logs, other

    var id: String { rawValue }
    var title: String {
        switch self {
        case .video: "Video"
        case .audio: "Audio"
        case .images: "Images"
        case .documents: "Documents"
        case .archives: "Archives"
        case .diskImages: "Disk images & installers"
        case .virtualMachines: "Virtual machines"
        case .models: "AI models"
        case .databases: "Databases & datasets"
        case .sourceCode: "Code & configuration"
        case .applications: "Applications"
        case .binaries: "Binaries & libraries"
        case .fonts: "Fonts"
        case .developerData: "Developer indexes & state"
        case .logs: "Logs"
        case .other: "Other files"
        }
    }

    var icon: String {
        switch self {
        case .video: "film"
        case .audio: "waveform"
        case .images: "photo"
        case .documents: "doc.text"
        case .archives: "archivebox"
        case .diskImages: "opticaldisc"
        case .virtualMachines: "desktopcomputer"
        case .models: "cpu"
        case .databases: "externaldrive"
        case .sourceCode: "curlybraces"
        case .applications: "app"
        case .binaries: "terminal"
        case .fonts: "textformat"
        case .developerData: "tray.2"
        case .logs: "text.alignleft"
        case .other: "doc"
        }
    }

    static let classificationVersion = 2

    /// Use explicit formats first, then the system type registry. Never read file contents.
    static func classify(_ url: URL, isDirectory: Bool = false) -> ContentKind {
        classify(path: url.path, name: url.lastPathComponent, isDirectory: isDirectory)
    }

    static func classify(path: String, name rawName: String, isDirectory: Bool = false) -> ContentKind {
        let ext = Self.fileExtensionLowercased(of: rawName)
        if isDirectory {
            return directoryExtensionMap[ext] ?? .other
        }
        let name = rawName.lowercased()
        // Strong filename conventions, without opening files or traversing repositories.
        if let exact = exactNameMap[name] { return exact }
        if name.hasPrefix("terraform-provider-") || name.hasPrefix("tofu-provider-") { return .binaries }
        if name.hasPrefix(".env.") || name.hasPrefix("dockerfile.") { return .sourceCode }
        if name.contains(".so."), let last = name.split(separator: ".").last, Int(last) != nil { return .binaries }
        if name.hasSuffix(".sqlite-wal") || name.hasSuffix(".sqlite-shm") || name.hasSuffix(".db-wal") || name.hasSuffix(".db-shm") { return .databases }
        if name.contains("log") {
            let parts = name.split(separator: ".")
            if let logIndex = parts.lastIndex(of: "log"), logIndex + 1 < parts.count {
                let suffix = parts[(logIndex + 1)...]
                if suffix.allSatisfy({ compressedExtensions.contains(String($0)) || $0.allSatisfy({ $0.isNumber || $0 == "-" }) }) { return .logs }
            }
            if parts.contains("log") && (ext == "log" || Int(ext) != nil || compressedExtensions.contains(ext)) { return .logs }
        }
        if !ext.isEmpty, let mapped = extensionMap[ext] {
            return mapped
        }
        if path.range(of: "/.metadata/.plugins/org.eclipse.", options: .caseInsensitive) != nil
            || path.range(of: "/.cache/clangd/index/", options: .caseInsensitive) != nil
            || path.range(of: "/index.noindex/", options: .caseInsensitive) != nil
            || path.range(of: "/.swiftpm/security/", options: .caseInsensitive) != nil {
            return .developerData
        }
        guard !ext.isEmpty else { return .other }
        return UTTypeClassificationCache.shared.classify(extension: ext)
    }

    static func classifyDirectoryExtension(_ ext: String) -> ContentKind {
        directoryExtensionMap[ext.lowercased()] ?? .other
    }

    static func fileExtensionLowercased(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
        let after = name.index(after: dot)
        guard after < name.endIndex else { return "" }
        return name[after...].lowercased()
    }

    private static let compressedExtensions: Set<String> = ["gz", "zst", "bz2", "xz"]

    private static let directoryExtensionMap: [String: ContentKind] = [
        "app": .applications,
        "mlmodelc": .models, "mlpackage": .models,
        "vmwarevm": .virtualMachines, "pvm": .virtualMachines, "utm": .virtualMachines,
        "photoslibrary": .images, "photolibrary": .images,
        "sparsebundle": .diskImages,
        "pages": .documents, "numbers": .documents, "key": .documents,
    ]

    private static let exactNameMap: [String: ContentKind] = [
        "cmakelists.txt": .sourceCode, "makefile": .sourceCode, "gnumakefile": .sourceCode,
        "dockerfile": .sourceCode, "containerfile": .sourceCode, "gemfile": .sourceCode,
        "rakefile": .sourceCode, "justfile": .sourceCode, "procfile": .sourceCode,
        "brewfile": .sourceCode, ".npmrc": .sourceCode, ".yarnrc": .sourceCode,
        ".editorconfig": .sourceCode, ".env": .sourceCode, ".bashrc": .sourceCode,
        ".zshrc": .sourceCode, ".gitignore": .sourceCode, ".gitattributes": .sourceCode,
        ".gitmodules": .sourceCode, ".gitconfig": .sourceCode,
        "license": .documents, "licence": .documents, "readme": .documents,
        "notice": .documents, "authors": .documents, "changelog": .documents, "copying": .documents,
        "pytorch_model.bin": .models, "adapter_model.bin": .models, "diffusion_pytorch_model.bin": .models,
    ]

    private static let extensionMap: [String: ContentKind] = {
        var map: [String: ContentKind] = [:]
        func register(_ kind: ContentKind, _ exts: [String]) {
            for e in exts { map[e] = kind }
        }
        register(.other, ["bin", "dat", "pt", "pth", "ckpt"])
        register(.binaries, ["dylib", "so", "dll", "exe", "a", "o", "obj", "lib", "wasm", "class", "jar", "war", "node", "pyc", "pyo"])
        register(.fonts, ["ttf", "otf", "woff", "woff2", "ttc"])
        register(.databases, ["npy", "npz", "feather", "avro", "orc", "rdb", "mdb", "duckdb", "ndjson",
                              "sqlite", "sqlite3", "db", "db3", "parquet", "arrow", "h5", "hdf5", "csv", "tsv"])
        register(.sourceCode, ["ipynb", "vue", "svelte", "astro", "mjs", "cjs", "cts", "map", "less", "sass", "styl",
                               "mdx", "lua", "pl", "pm", "ex", "exs", "erl", "hrl", "hs", "lhs", "clj", "cljs",
                               "scala", "sc", "dart", "zig", "cmake", "gradle", "tf", "tfvars", "proto", "graphql",
                               "gql", "conf", "cfg", "properties", "plist", "nix", "bazel", "bzl", "sln", "csproj",
                               "cs", "fs", "fsx", "ps1", "bat", "cmd",
                               "rs", "swift", "py", "js", "jsx", "ts", "tsx", "c", "h", "cpp", "hpp", "go", "java",
                               "kt", "rb", "sh", "zsh", "fish", "sql", "html", "css", "scss", "json", "jsonl",
                               "yaml", "yml", "toml", "xml", "ini", "lock"])
        register(.models, ["gguf", "ggml", "safetensors", "onnx", "mlmodel", "mlmodelc"])
        register(.virtualMachines, ["vmdk", "vdi", "vhd", "vhdx", "qcow", "qcow2"])
        register(.diskImages, ["dmg", "iso", "img", "sparseimage", "pkg", "mpkg"])
        register(.archives, ["zip", "7z", "rar", "tar", "gz", "bz2", "xz", "zst", "tgz", "tbz2"])
        register(.video, ["mp4", "mkv", "mov", "avi", "webm", "m4v", "mts"])
        register(.audio, ["mp3", "wav", "flac", "aac", "m4a", "ogg", "aiff", "opus"])
        register(.images, ["jpg", "jpeg", "png", "heic", "gif", "tiff", "webp", "svg", "raw", "dng", "psd"])
        register(.documents, ["pdf", "txt", "md", "rtf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "epub"])
        return map
    }()
}

private final class UTTypeClassificationCache: @unchecked Sendable {
    static let shared = UTTypeClassificationCache()
    private let lock = NSLock()
    private var cache: [String: ContentKind] = [:]
    private var packageCache: [String: Bool] = [:]

    func classify(extension ext: String) -> ContentKind {
        lock.lock()
        if let cached = cache[ext] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved: ContentKind
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) { resolved = .video }
            else if type.conforms(to: .audio) { resolved = .audio }
            else if type.conforms(to: .image) { resolved = .images }
            else if type.conforms(to: .archive) { resolved = .archives }
            else if type.conforms(to: .sourceCode) { resolved = .sourceCode }
            else if type.conforms(to: .text) || type.conforms(to: .pdf) { resolved = .documents }
            else { resolved = .other }
        } else {
            resolved = .other
        }

        lock.lock()
        cache[ext] = resolved
        lock.unlock()
        return resolved
    }

    func isPackage(extension ext: String) -> Bool {
        lock.lock()
        if let cached = packageCache[ext] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = UTType(filenameExtension: ext)?.conforms(to: .package) ?? false

        lock.lock()
        packageCache[ext] = resolved
        lock.unlock()
        return resolved
    }
}

extension ContentKind {
    /// Fast macOS package check without per-directory LaunchServices IPC.
    static func isPackageDirectory(name: String, hasBundleBit: Bool) -> Bool {
        if hasBundleBit { return true }
        let ext = fileExtensionLowercased(of: name)
        guard !ext.isEmpty else { return false }
        if classifyDirectoryExtension(ext) != .other { return true }
        return UTTypeClassificationCache.shared.isPackage(extension: ext)
    }
}

struct ContentItem: Codable, Hashable, Identifiable, Sendable {
    var id: String { path }
    let path: String
    let kind: ContentKind
    let allocatedBytes: Int64
    let modifiedAt: Date?
    let isPackage: Bool
    var stamp: FileStamp? = nil
    var url: URL { URL(fileURLWithPath: path) }
}

struct ContentSummary: Codable, Equatable, Identifiable, Sendable {
    var id: ContentKind { kind }
    let kind: ContentKind
    var count: Int = 0
    var allocatedBytes: Int64 = 0
    var largestItems: [ContentItem] = []
}

struct ContentInventory: Codable, Equatable, Sendable {
    static let itemLimitPerKind = 100
    var summaries: [ContentSummary] = []
    var errorsSkipped = 0
    var indexPath: String? = nil
    var removedPaths: [String]? = nil
    var count: Int { summaries.reduce(0) { $0 + $1.count } }
    var allocatedBytes: Int64 { summaries.reduce(0) { $0 + $1.allocatedBytes } }

    /// Legacy snapshots retain only their largest items; remove known entries without inventing totals.
    func removing(paths: [String]) -> ContentInventory {
        var copy = self
        copy.removedPaths = Array(Set((removedPaths ?? []) + paths))
        for i in copy.summaries.indices {
            let removed = copy.summaries[i].largestItems.filter { item in
                paths.contains { item.path == $0 || item.path.hasPrefix($0 + "/") }
            }
            let ids = Set(removed.map(\.path))
            copy.summaries[i].largestItems.removeAll { ids.contains($0.path) }
            copy.summaries[i].count = max(0, copy.summaries[i].count - removed.count)
            copy.summaries[i].allocatedBytes = max(0, copy.summaries[i].allocatedBytes - removed.reduce(0) { $0 + $1.allocatedBytes })
        }
        copy.summaries.removeAll { $0.count == 0 }
        return copy
    }
}

struct ContentInventoryBuilder {
    var index: ContentIndex? = nil
    init(index: ContentIndex? = nil) { self.index = index }
    private var summaries: [ContentKind: ContentSummary] = [:]
    private(set) var totalCount = 0
    private(set) var totalAllocatedBytes: Int64 = 0
    var errorsSkipped = 0

    mutating func record(_ item: ContentItem) {
        totalCount += 1
        totalAllocatedBytes += item.allocatedBytes
        var summary = summaries[item.kind] ?? ContentSummary(kind: item.kind)
        summary.count += 1
        summary.allocatedBytes += item.allocatedBytes
        if summary.largestItems.count < ContentInventory.itemLimitPerKind
            || summary.largestItems.last.map({ Self.precedes(item, $0) }) == true {
            let position = summary.largestItems.firstIndex { Self.precedes(item, $0) } ?? summary.largestItems.endIndex
            summary.largestItems.insert(item, at: position)
            if summary.largestItems.count > ContentInventory.itemLimitPerKind { summary.largestItems.removeLast() }
        }
        summaries[item.kind] = summary
    }

    private static func precedes(_ lhs: ContentItem, _ rhs: ContentItem) -> Bool {
        lhs.allocatedBytes == rhs.allocatedBytes ? lhs.path < rhs.path : lhs.allocatedBytes > rhs.allocatedBytes
    }

    var inventory: ContentInventory {
        ContentInventory(summaries: summaries.values.sorted {
            $0.allocatedBytes == $1.allocatedBytes ? $0.kind.rawValue < $1.kind.rawValue : $0.allocatedBytes > $1.allocatedBytes
        }, errorsSkipped: errorsSkipped)
    }
}
