import Foundation

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

if CommandLine.arguments.contains("--erase") {
    KeeperStore().erase()
    Task {
        _ = await LidLink().set(false)
        exit(0)
    }
} else {
    let keeper = Keeper()
    keeper.start()
    let signals = [SIGTERM, SIGINT].map { code in
        let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
        source.setEventHandler { Task { await keeper.shutdown() } }
        source.resume()
        return source
    }
    _ = signals
}
RunLoop.main.run()
