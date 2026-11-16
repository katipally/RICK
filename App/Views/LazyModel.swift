/// Builds its model on the first read. A view's `@State` initial value is evaluated on every re-init of the view and thrown away after the first,
/// so a model held in this box is built once per view identity, not once per parent update.
@MainActor
final class LazyModel<Model> {
    private var make: (() -> Model)?
    private var made: Model?

    init(_ make: @escaping () -> Model) { self.make = make }

    var value: Model {
        if let made { return made }
        let model = make!()
        (made, make) = (model, nil)
        return model
    }
}

/// Holds a model for a longer life than the view that shows it, which a tab swap builds and tears down, so coming back shows what was last loaded and refreshes in place.
@MainActor
final class ModelKeep<Model> {
    private var kept: Model?

    func model(_ make: () -> Model) -> Model {
        if let kept { return kept }
        let model = make()
        kept = model
        return model
    }
}
