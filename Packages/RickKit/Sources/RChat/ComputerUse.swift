import Foundation

@MainActor
public final class ComputerUseSession {
    public typealias Approval = @MainActor @Sendable (String) async -> Bool

    private let backend: any ComputerBackend
    private let trace: ToolTrace
    private let budget: ComputerBudget
    private var busy = false
    private var stopped = false

    public func finish() { stopped = true }

    public convenience init(budget: ComputerBudget = ComputerBudget(), trace: ToolTrace = ToolTrace()) {
        self.init(backend: SystemComputerBackend(), budget: budget, trace: trace)
    }

    init(backend: any ComputerBackend, budget: ComputerBudget = ComputerBudget(), trace: ToolTrace = ToolTrace()) {
        self.backend = backend; self.budget = budget; self.trace = trace
    }

    func verifyTask(_ args: TaskVerificationArguments) async throws -> TaskVerificationReceipt {
        try Task.checkCancellation()
        guard !stopped, !busy else { throw SoftFailure("Computer session is stopped or busy.") }
        guard backend.permissions.accessibility else { throw SoftFailure(ComputerPermissions.accessibilityMessage) }
        try budget.spend()
        busy = true
        defer { busy = false }
        guard let app = backend.apps().first(where: { $0.bundleID == args.bundleID }) else {
            throw SoftFailure("Verification requires an exact running app bundle ID.")
        }
        let backend = backend
        return try await trace.run("verify_task", "Check \(app.name): \(args.target.brief(80))", summary: { $0.satisfied ? "Literal condition matched; task completion still requires review." : "Literal condition did not match." }) {
            let outcome = try await bounded(3.5) { () -> Result<TaskVerificationReceipt, Error> in
                Result { try TaskStateReader.read(args, root: backend.root(pid: app.pid)) }
            }
            try Task.checkCancellation()
            guard !stopped, backend.permissions.accessibility,
                  backend.apps().contains(where: { $0.bundleID == app.bundleID && $0.pid == app.pid }) else {
                throw SoftFailure("The app or computer access changed during verification.")
            }
            guard let outcome else { throw SoftFailure("The app did not answer the verification read in time.") }
            return try outcome.get()
        }
    }
}
