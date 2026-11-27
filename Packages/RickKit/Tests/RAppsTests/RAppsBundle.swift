import Foundation
@testable import RApps

/// `Bundle.module` is ambiguous in a file that also imports RComputer with `@testable`, so the RApps one is taken here.
let rappsBundle = Bundle.module
