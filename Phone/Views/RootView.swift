import SwiftUI

struct RootView: View {
    let model: PhoneModel

    var body: some View {
        if model.mac == nil { PairView(model: model) } else { ChatView(model: model) }
    }
}
