import Foundation

extension WidgetNode.Kind {
    /// The variants `mode` may name for this part.
    public var modes: [WidgetNode.Mode] {
        switch self {
        case .choice: [.chips, .segments, .swatch, .checks]
        case .date: [.slots, .strip, .range]
        case .slider: [.stepper, .range]
        case .input: [.amount]
        case .button: [.hold, .toggle]
        case .image: [.gallery, .people]
        case .callout: [.outcome]
        case .text, .row, .col, .card, .list, .table, .chart, .progress, .html, .stat, .ring, .timeline, .steps, .rating, .sources, .heatmap, .flashcards, .prompts, .timer: []
        }
    }
}

extension WidgetNode.Item {
    /// The file name of an `attachment:<64 hex>.<png|jpg|jpeg|webp>` link, the only picture source besides a symbol. Nothing else can pass: no web link, path or data.
    public var attachmentFile: String? {
        guard let url, url.hasPrefix("attachment:") else { return nil }
        let file = String(url.dropFirst("attachment:".count)), parts = file.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 64, parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ["png", "jpg", "jpeg", "webp"].contains(String(parts[1])) else { return nil }
        return file
    }
}

extension WidgetNode {
    /// A timer's start and deadline. Nil until Rick stamps them when it shows the card.
    public var deadline: (from: Date, to: Date)? {
        guard type == .timer, let from = from.flatMap(WidgetDates.Moment.init)?.instant, let to = to.flatMap(WidgetDates.Moment.init)?.instant else { return nil }
        return (from, to)
    }

    /// A heatmap's first and last day: the given window, else its first and last labeled day.
    public var heatWindow: (from: WidgetDates.Day, to: WidgetDates.Day)? {
        let labels = (points ?? []).compactMap { WidgetDates.Day($0.label) }
        guard let first = from.flatMap({ WidgetDates.Day($0) }) ?? labels.min(), let last = to.flatMap({ WidgetDates.Day($0) }) ?? labels.max() else { return nil }
        return (first, last)
    }

    private static let currencies = Set(Locale.commonISOCurrencyCodes)
    private static let datesLookLike = "Dates look like 2026-11-04."

    /// The rules every part with a mode, a step or a date bound answers to, run for each part before its own. Tolerant of what the part's own rules refuse.
    func validateVariant() throws {
        let kind = type.rawValue
        if let mode, !type.modes.contains(mode) {
            throw WidgetError(type.modes.isEmpty ? "A \(kind) cannot have a \"mode\"." : "A \(kind)'s \"mode\" is \(type.modes.map(\.rawValue).joined(separator: ", ")), or left out.")
        }
        guard step == nil || type == .slider else { throw WidgetError("Only a slider has a \"step\".") }
        guard (from == nil && to == nil) || type == .date || type == .heatmap || type == .timer || (type == .button && from == nil) else { throw WidgetError("A \(kind) has no \"from\" or \"to\". Only date and heatmap take them.") }
        switch type {
        case .chart:
            guard (text?.count ?? 0) <= WidgetLimits.titleChars, (unit?.count ?? 0) <= WidgetLimits.unitChars else { throw WidgetError("A chart's \"text\" is at most \(WidgetLimits.titleChars) characters and its \"unit\" at most \(WidgetLimits.unitChars).") }
        case .button:
            guard !(action?.hasPrefix("prompt.") ?? false) else { throw WidgetError("A button's \"action\" cannot start with \"prompt.\"; that is for prompt chips.") }
            guard to.map({ WidgetDates.Moment($0)?.instant != nil }) ?? true else { throw WidgetError("A button's \"to\" is when it goes away, an ISO 8601 time like 2026-11-04T09:30:00Z.") }
            guard mode != .toggle || (run != nil && (value.map { $0 == 0 || $0 == 1 } ?? true)) else { throw WidgetError("A toggle needs a \"run\" and a \"value\" of 0 (off) or 1 (on).") }
        case .callout where mode == .outcome:
            guard let tone, [.success, .error, .neutral].contains(tone) else { throw WidgetError("A callout in mode outcome needs \"tone\" success, error or neutral.") }
            guard (children?.count ?? 0) <= WidgetLimits.outcomeChildren else { throw WidgetError("A callout in mode outcome holds at most \(WidgetLimits.outcomeChildren) children.") }
        case .slider:
            guard let low = min, let high = max, low.isFinite, high.isFinite, low < high else { return }
            if let step {
                guard step.isFinite, step > 0, (high - low) / step <= Double(WidgetLimits.stepTicks) else { throw WidgetError("A slider's \"step\" is above 0, and (max - min) / step is at most \(WidgetLimits.stepTicks).") }
            }
            guard mode != .stepper || (value.map { (low...high).contains($0) } ?? true) else { throw WidgetError("A stepper's \"value\" is from \"min\" to \"max\".") }
        case .input where mode == .amount:
            guard let unit, unit.utf8.count == 3, Self.currencies.contains(unit) else { throw WidgetError("An input in mode amount needs \"unit\", a currency code such as \"USD\".") }
            guard max.map({ $0.isFinite && $0 >= 0 && $0 < 1e12 }) ?? true else { throw WidgetError("An amount's \"max\" is a number from 0 to under 12 digits.") }
        default: break
        }
    }

    func validateChoice() throws {
        let count = items?.count ?? 0, titles = (items ?? []).map(\.title)
        let allowed: ClosedRange<Int> = switch mode {
        case .segments?: 2...WidgetLimits.segmentItems
        case .swatch?: 2...WidgetLimits.swatchItems
        case .checks?: 1...WidgetLimits.checkItems
        default: 2...WidgetLimits.choiceItems
        }
        guard name != nil, allowed.contains(count) else { throw WidgetError("A choice needs a \"name\" and \(allowed.lowerBound) to \(allowed.upperBound) \"items\" with a \"title\"; \"multi\" lets several be picked.") }
        let several = mode == .checks || (multi ?? (mode == .chips))
        guard Set(titles).count == count, !titles.contains(""), !several || !titles.contains(where: { $0.contains(", ") }) else {
            throw WidgetError("A choice's item titles must be non-empty and different, and cannot contain a comma and space when it lets several be picked.")
        }
        switch mode {
        case .segments?:
            guard multi != true, titles.allSatisfy({ $0.count <= WidgetLimits.segmentChars }) else { throw WidgetError("A segments choice picks one, with titles of at most \(WidgetLimits.segmentChars) characters. Use chips for longer ones.") }
        case .swatch?:
            guard multi != true, (items ?? []).allSatisfy({ $0.detail.map(Self.isHexColor) ?? false }) else { throw WidgetError("A swatch choice picks one, and each item's \"detail\" is its color as #RRGGBB.") }
        case .checks?:
            guard multi != false else { throw WidgetError("A checks choice always lets several be picked.") }
        default: break
        }
        guard mode == .checks || (value.map { $0 >= 0 && $0 < Double(count) && $0.rounded() == $0 } ?? true) else { throw WidgetError("A choice's \"value\" preselects an item by its 0-based index, from 0 to \(count - 1).") }
    }

    private static func isHexColor(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 7 && bytes[0] == 35 && bytes[1...].allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    func validateImage() throws {
        let count = items?.count ?? 0, kind = mode?.rawValue ?? "image"
        switch mode {
        case nil:
            guard let symbol, WidgetTree.valid(symbol), items == nil else { throw WidgetError("An image part needs \"symbol\", an SF Symbol name such as \"calendar\", or a \"mode\" gallery or people with \"items\".") }
        case .gallery?, .people?:
            let limit = mode == .gallery ? WidgetLimits.galleryItems : WidgetLimits.peopleItems
            guard symbol == nil, (1...limit).contains(count) else { throw WidgetError("An image in mode \(kind) has 1 to \(limit) \"items\" and no \"symbol\" of its own.") }
            guard (items ?? []).allSatisfy({ $0.symbol.map(WidgetTree.valid) ?? true }) else { throw WidgetError("An item's \"symbol\" must be an SF Symbol name such as \"photo\".") }
            if mode == .gallery {
                guard (items ?? []).allSatisfy({ $0.url == nil ? $0.symbol != nil : $0.attachmentFile != nil }) else {
                    throw WidgetError("A gallery item needs \"url\" as attachment:<file> from generate_image, or a \"symbol\". Web links, paths and data are refused.")
                }
            } else {
                guard (items ?? []).allSatisfy({ !$0.title.isEmpty }) else { throw WidgetError("Each person needs a \"title\", the name.") }
            }
        default: break
        }
    }

    func validateHeatmap() throws {
        guard let points, (1...WidgetLimits.heatDays).contains(points.count), points.allSatisfy({ $0.value >= 0 }) else {
            throw WidgetError("A heatmap needs 1 to \(WidgetLimits.heatDays) \"points\", each a day label and a count of 0 or more.")
        }
        guard points.allSatisfy({ WidgetDates.Day($0.label) != nil }), from.map({ WidgetDates.Day($0) != nil }) ?? true, to.map({ WidgetDates.Day($0) != nil }) ?? true else { throw WidgetError(Self.datesLookLike) }
        guard let window = heatWindow, window.from <= window.to, window.from.span(to: window.to) <= WidgetLimits.heatSpanDays else { throw WidgetError("A heatmap's window runs from first to last day and is at most \(WidgetLimits.heatSpanDays) days.") }
    }

    func validateFlashcards() throws {
        guard let items, (1...WidgetLimits.flashcards).contains(items.count),
              items.allSatisfy({ !$0.title.isEmpty && !($0.detail?.isEmpty ?? true) && $0.title.count <= WidgetLimits.cardSideChars && ($0.detail?.count ?? 0) <= WidgetLimits.cardSideChars }) else {
            throw WidgetError("Flashcards need 1 to \(WidgetLimits.flashcards) \"items\", each with a \"title\" (front) and a \"detail\" (back) of at most \(WidgetLimits.cardSideChars) characters.")
        }
    }

    func validatePrompts() throws {
        let titles = (items ?? []).map(\.title)
        guard (1...WidgetLimits.prompts).contains(titles.count), titles.allSatisfy({ (1...WidgetLimits.promptChars).contains($0.count) && !$0.contains(where: \.isNewline) }), Set(titles).count == titles.count else {
            throw WidgetError("Prompts need 1 to \(WidgetLimits.prompts) \"items\", each a different \"title\" of 1 to \(WidgetLimits.promptChars) characters on one line.")
        }
    }

    func validateTimer() throws {
        guard let value, value.rounded() == value, (1...Double(WidgetLimits.timerMax)).contains(value) else { throw WidgetError("A timer needs \"value\", whole seconds from 1 to \(WidgetLimits.timerMax).") }
        guard (from == nil) == (to == nil), from == nil || (deadline.map { $0.from < $0.to } ?? false) else { throw WidgetError("A timer's \"from\" and \"to\" are set by Rick. Leave them out.") }
    }

    func validateDate() throws {
        guard let mode else { throw WidgetError("A date needs \"mode\": strip, slots or range.") }
        guard name != nil else { throw WidgetError("A date needs a \"name\"; its value comes back when a button is pressed.") }
        let count = items?.count ?? 0, bounds = [from, to].compactMap { $0.flatMap { WidgetDates.Day($0) } }
        guard [from, to].allSatisfy({ $0 == nil || WidgetDates.Day($0!) != nil }) else { throw WidgetError(Self.datesLookLike) }
        let span = bounds.count == 2 ? bounds[0].span(to: bounds[1]) : 1
        guard bounds.count < 2 || (span >= 1 && span <= WidgetLimits.dateSpanDays) else { throw WidgetError("A date in mode \(mode.rawValue) runs from \"from\" to \"to\", at most \(WidgetLimits.dateSpanDays) days.") }
        switch mode {
        case .strip:
            guard items == nil, max == nil, (from == nil) == (to == nil) else { throw WidgetError("A date in mode strip has \"from\" and \"to\" together or neither, and no \"items\" or \"max\".") }
        case .range:
            guard items == nil, bounds.count == 2 else { throw WidgetError("A date in mode range needs \"from\" and \"to\" and no \"items\". Dates look like 2026-11-04.") }
            guard max.map({ $0.rounded() == $0 && (1...Double(WidgetLimits.dateSpanDays)).contains($0) }) ?? true else { throw WidgetError("A date in mode range has \"max\" as a whole number of days from 1 to \(WidgetLimits.dateSpanDays).") }
        case .slots:
            guard from == nil, to == nil, max == nil, (1...WidgetLimits.slots).contains(count) else { throw WidgetError("A date in mode slots has 1 to \(WidgetLimits.slots) \"items\" and no \"from\", \"to\" or \"max\".") }
            let moments = (items ?? []).compactMap { WidgetDates.Moment($0.title) }
            guard moments.count == count else { throw WidgetError("A slot's \"title\" is an ISO 8601 date and time like 2026-11-04T09:00.") }
            guard Set((items ?? []).map(\.title)).count == count, (items ?? []).contains(where: { $0.status != .failed }) else { throw WidgetError("Slot titles must be different, and at least one slot must not be \"failed\".") }
            let days = moments.map(\.day.ordinal)
            guard let first = days.min(), let last = days.max(), last - first + 1 <= WidgetLimits.dateSpanDays else { throw WidgetError("Slots must fall within \(WidgetLimits.dateSpanDays) days of each other.") }
        default: break
        }
    }
}
