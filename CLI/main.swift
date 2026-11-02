import Foundation
import RCLI

exit(await RickCLI.main(Array(CommandLine.arguments.dropFirst()), env: .live()))
