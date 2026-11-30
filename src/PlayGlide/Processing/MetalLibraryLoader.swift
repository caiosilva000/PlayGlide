import Foundation
import Metal
import Synchronization

/// Loads a precompiled `default.metallib` when bundled and enabled (`PLAYGLIDE_PRECOMPILED_METALLIB=0` forces
/// runtime MSL source compilation for A/B comparison), validating that every required shader entry point is present
/// before falling back cleanly to the bundled `.metal` shader resource.
enum MetalLibraryLoader {
    static var precompiledMetallibEnabled: Bool {
        ProcessInfo.processInfo.environment["PLAYGLIDE_PRECOMPILED_METALLIB"] != "0"
    }

    private final class LibraryBox: @unchecked Sendable {
        let library: any MTLLibrary
        init(_ library: any MTLLibrary) { self.library = library }
    }

    private static let cachedDefaultLibraries = Mutex<[UInt64: LibraryBox]>([:])

    static func loadLibrary(
        device: any MTLDevice,
        requiredFunctions: [String],
        shaderFile: String,
        fallbackSource: String? = nil,
        usePrecompiled: Bool = precompiledMetallibEnabled,
        bundle: Bundle = .main,
        metallibURL: URL? = nil
    ) throws -> (library: any MTLLibrary, precompiled: Bool) {
        if usePrecompiled,
            let library = resolvePrecompiledLibrary(device: device, bundle: bundle, metallibURL: metallibURL),
            hasRequiredFunctions(library, names: requiredFunctions)
        {
            return (library, true)
        }
        let source = try fallbackSource ?? loadShaderSource(named: shaderFile, bundle: bundle)
        return (try device.makeLibrary(source: source, options: nil), false)
    }

    static func loadShaderSource(named fileName: String, bundle: Bundle = .main) throws -> String {
        let url = try resolveShaderFileURL(named: fileName, bundle: bundle)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func resolveShaderFileURL(named fileName: String, bundle: Bundle) throws -> URL {
        let fileURL = URL(fileURLWithPath: fileName)
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension.isEmpty ? "metal" : fileURL.pathExtension

        func find(in candidate: Bundle) -> URL? {
            if let nested = candidate.url(forResource: stem, withExtension: ext, subdirectory: "Shaders") {
                return nested
            }
            return candidate.url(forResource: stem, withExtension: ext)
        }

        if let found = find(in: bundle) { return found }
        #if SWIFT_PACKAGE
            if let found = find(in: Bundle.module) { return found }
        #endif
        for loadedBundle in Bundle.allBundles {
            if let found = find(in: loadedBundle) { return found }
        }
        #if DEBUG || PLAYGLIDE_DEVELOPMENT
            let devURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Shaders")
                .appendingPathComponent("\(stem).\(ext)")
            if FileManager.default.fileExists(atPath: devURL.path) {
                return devURL
            }
        #endif
        throw PipelineError(
            AppText("缺少 Metal 着色器资源：\(fileName)", "Missing Metal shader resource: \(fileName)"))
    }

    private static func resolvePrecompiledLibrary(
        device: any MTLDevice, bundle: Bundle, metallibURL: URL?
    ) -> (any MTLLibrary)? {
        if let metallibURL {
            return try? device.makeLibrary(URL: metallibURL)
        }
        if bundle === Bundle.main,
            let cached = cachedDefaultLibraries.withLock({ $0[device.registryID] })
        {
            return cached.library
        }
        let candidate: (any MTLLibrary)?
        if let url = bundle.url(forResource: "default", withExtension: "metallib"),
            let loaded = try? device.makeLibrary(URL: url)
        {
            candidate = loaded
        } else if let loaded = try? device.makeDefaultLibrary(bundle: bundle) {
            candidate = loaded
        } else {
            candidate = nil
        }
        if let candidate, bundle === Bundle.main {
            let box = LibraryBox(candidate)
            cachedDefaultLibraries.withLock { $0[device.registryID] = box }
        }
        return candidate
    }

    private static func hasRequiredFunctions(_ library: any MTLLibrary, names: [String]) -> Bool {
        let available = Set(library.functionNames)
        return names.allSatisfy { available.contains($0) }
    }
}
