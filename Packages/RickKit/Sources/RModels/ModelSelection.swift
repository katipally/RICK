import Darwin
import Foundation
import Metal

/// Why Rick is not using the model you asked for.
public enum ModelProblem: Sendable, Equatable {
    case notDownloaded
    case lowMemory
    case loadFailed(String)
}

/// What a model needed and what the system could give, for a `lowMemory` choice.
public struct MemoryShortfall: Sendable, Equatable {
    public var needed: Int64
    public var available: Int64

    var plain: String { "it needs about \(Self.format(needed)), but only \(Self.format(available)) is free" }
    static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory) }
}

public struct ModelChoice: Sendable, Equatable {
    public var spec: ModelSpec
    public var requested: ModelSpec
    public var problem: ModelProblem?
    public var shortfall: MemoryShortfall?

    /// What will answer and why it is not the requested model, or nil when the request is being honored.
    public var banner: String? {
        guard let problem else { return nil }
        let reason = switch problem {
        case .notDownloaded: "\(requested.displayName) isn’t downloaded yet."
        case .lowMemory: "Not enough free memory for \(requested.displayName)\(shortfall.map { ": \($0.plain)" } ?? "")."
        case .loadFailed(let reason): "\(requested.displayName) couldn’t load: \(reason)\(reason.hasSuffix(".") ? "" : ".")"
        }
        return spec == requested ? reason : "Answering with \(spec.displayName). \(reason)"
    }
    /// The model a Download button should fetch.
    public var offeredDownload: ModelSpec? { problem == .notDownloaded ? requested : nil }
}

public enum ModelSelection {
    /// Memory to keep free beyond what a model itself needs. `memoryBytes` already carries a margin over the measured peak,
    /// and `SystemMemory` counts only memory the system can hand over, so this covers the app's own allocations during a load.
    static let headroomBytes: Int64 = 512_000_000

    static func requiredBytes(_ spec: ModelSpec, contextTokens: Int? = nil) -> Int64 { spec.memoryBytes(contextTokens: contextTokens) + headroomBytes }

    public static func fitsInMemory(_ spec: ModelSpec, available: Int64, contextTokens: Int? = nil) -> Bool {
        !spec.isDownloadable || available >= requiredBytes(spec, contextTokens: contextTokens)
    }

    /// Picks the requested model if usable, otherwise Apple's.
    public static func choose(requested: ModelSpec, isDownloaded: (ModelSpec) -> Bool, availableMemory: Int64, failures: [String: String] = [:], contextTokens: Int? = nil) -> ModelChoice {
        var chain = [requested]
        if requested.isDownloadable { chain.append(ModelCatalog.apple) }
        var problem: ModelProblem?
        var shortfall: MemoryShortfall?
        for spec in chain {
            let issue: ModelProblem? = if !spec.isDownloadable { nil }
                else if !isDownloaded(spec) { .notDownloaded }
                else if let reason = failures[spec.id] { .loadFailed(reason) }
                else if !fitsInMemory(spec, available: availableMemory, contextTokens: contextTokens) { .lowMemory }
                else { nil }
            guard let issue else { return ModelChoice(spec: spec, requested: requested, problem: problem, shortfall: shortfall) }
            if problem == nil, issue == .lowMemory { shortfall = MemoryShortfall(needed: requiredBytes(spec, contextTokens: contextTokens), available: availableMemory) }
            problem = problem ?? issue
        }
        return ModelChoice(spec: ModelCatalog.apple, requested: requested, problem: problem, shortfall: shortfall)
    }
}

public enum SystemMemory {
    private static let device = MTLCreateSystemDefaultDevice()

    /// Memory the system could hand to a new model right now: free pages, file cache and purgeable pages, which it drops
    /// without writing anything, capped by what the GPU may map. Inactive pages are not counted: the anonymous ones
    /// must be compressed or swapped first, and the file ones are already in the file cache. This is what Activity Monitor
    /// leaves out of Memory Used, within a few percent (6.2 GB against 5.8 GB on a 16 GB Mac, 2026-11-02).
    public static func availableBytes() -> Int64 {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return 0 }
        let reclaimable = (Int64(info.free_count) + Int64(info.external_page_count) + Int64(info.purgeable_count)) * Int64(sysconf(_SC_PAGESIZE))
        guard let device else { return reclaimable }
        return min(reclaimable, Int64(device.recommendedMaxWorkingSetSize))
    }
}
