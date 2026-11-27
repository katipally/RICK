import RStore
import SwiftUI

extension EnvironmentValues {
    /// Where a card's images are read from. Nil draws their symbols until the app supplies the store.
    @Entry var attachmentStore: AttachmentStore?
    /// Always false on the phone: a card is never behind a closed notch.
    @Entry var rickContentHidden = false
}
