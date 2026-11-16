import Foundation

/// The one catalog of what each part looks like. The model's manual, the on-demand lookup and the hint that ends a refusal all read it, and a test validates every example, so help cannot drift from the schema.
public enum WidgetGuide {
    /// What `card` shows the model every turn. Shapes of the rarer parts come from `shapes(for:)`.
    public static let manual = "One JSON object like {\"type\":\"col\",\"children\":[{\"type\":\"text\",\"text\":\"Hi\"}]}. Parts: text(text,style title|body|caption|mono) row col card(text=title) list(items:[{title,detail}] or source:{kind calendar|reminders|files|task}) table(columns,rows) button(text,action,run) input(name,text) slider(name,text,min,max) chart(chart bar|line,points:[{label,value}]) image(symbol) progress(text,value 0 to 1) stat(text,value) callout(text,tone) choice(name,items:[{title}]). Others, shape on request: html ring timeline steps rating sources heatmap flashcards date prompts timer. A variant is \"mode\": choice chips|segments|swatch|checks, slider range|stepper, input amount, button hold|toggle, image gallery|people, callout outcome. To see a part's exact shape, send its names alone as the tree, like \"heatmap,date\"; no card is shown. Give ids to parts you may change. Limits: \(WidgetLimits.bytes / 1_000) KB, \(WidgetLimits.nodes) parts, \(WidgetLimits.depth) deep."

    public static let lookupsPerTurn = 3, lookupKinds = 4, lookupChars = 1_200, teachingChars = 600

    struct Shape {
        let note: String, example: String, rules: String
    }

    static let emptyGallery = "attachment:" + String(repeating: "0", count: 64) + ".png"

    /// A part's own shape. The `switch` has no default, so a new kind does not compile until it has an example.
    static func entry(_ kind: WidgetNode.Kind) -> Shape {
        switch kind {
        case .text: Shape(note: "style title|body|caption|mono", example: #"{"type":"text","text":"Hello","style":"title"}"#, rules: "Long body text folds behind a more button.")
        case .row: Shape(note: "parts side by side", example: #"{"type":"row","children":[{"type":"stat","text":"Open","value":3},{"type":"stat","text":"Done","value":9}]}"#, rules: "Only row, col, card and callout hold children. A row wraps when it is narrow.")
        case .col: Shape(note: "parts top to bottom", example: #"{"type":"col","children":[{"type":"text","text":"Hi"}]}"#, rules: "Only row, col, card and callout hold children.")
        case .card: Shape(note: "a titled group", example: #"{"type":"card","text":"Today","children":[{"type":"text","text":"Standup at 9"}]}"#, rules: "text is the title.")
        case .list: Shape(note: "rows of text", example: #"{"type":"list","items":[{"title":"Standup","detail":"9:00"},{"title":"Lunch"}]}"#,
                          rules: #"Or "source":{"kind":"calendar|reminders|files|task","target":"folder or task id","limit":5}: the app reads and refreshes live items itself, you never see them, so write no items."#)
        case .table: Shape(note: "columns and rows", example: #"{"type":"table","columns":["Name","Qty"],"rows":[["Tea","2"],["Milk","1"]]}"#, rules: "At most \(WidgetLimits.tableColumns) columns and \(WidgetLimits.tableRows) rows. A row cannot have more cells than columns.")
        case .chart: Shape(note: "chart bar|line", example: #"{"type":"chart","chart":"line","text":"Weight","unit":"kg","tone":"accent","points":[{"label":"Mon","value":81.2},{"label":"Tue","value":80.9}]}"#,
                           rules: "At most \(WidgetLimits.chartPoints) points. text titles it, unit follows the number shown, tone colors it. A person can scrub a line.")
        case .button: Shape(note: "sends a message to you when pressed, or runs a tool call", example: #"{"type":"button","text":"Move it","action":"move","payload":{"event":"budget"}}"#,
                            rules: #"action is 1 to 40 letters, digits, dot, dash or underscore, and cannot start with prompt. Without "run" a press only messages you. With "run":{"tool":"files","args":{"action":"read"}} a tap runs that call at once, asked and audited like your own, and "undo" takes a call that reverses it. tone error tints a destructive action."#)
        case .input: Shape(note: "a field; its value comes back on a button press", example: #"{"type":"input","name":"time","text":"New time","placeholder":"2:00"}"#, rules: "name is its key and is unique in the card.")
        case .slider: Shape(note: "a field; its value comes back on a button press", example: #"{"type":"slider","name":"mins","text":"Minutes","min":0,"max":60,"value":15,"step":5}"#, rules: "min is below max. step is optional.")
        case .image: Shape(note: "one glyph", example: #"{"type":"image","symbol":"calendar","text":"Caption"}"#, rules: "symbol is an SF Symbol name. For pictures use mode gallery or people.")
        case .progress: Shape(note: "a bar", example: #"{"type":"progress","text":"Upload","value":0.4}"#, rules: "value is from 0 to 1.")
        case .html: Shape(note: "free-form page, Mac only", example: #"{"type":"html","html":"<p style=\"color:teal\">Hi</p>"}"#, rules: "Plain HTML and CSS up to \(WidgetLimits.html) bytes. No script, no network, no way back into Rick.")
        case .stat: Shape(note: "one number", example: #"{"type":"stat","text":"Revenue","value":12400,"unit":"USD","delta":0.12,"points":[{"label":"a","value":1},{"label":"b","value":2}]}"#, rules: "delta 0.12 reads +12%. points draw a trend.")
        case .ring: Shape(note: "shares of a whole", example: #"{"type":"ring","text":"Spend","points":[{"label":"Rent","value":1200},{"label":"Food","value":400}]}"#, rules: "1 to \(WidgetLimits.ringPoints) points, each 0 or more.")
        case .timeline: Shape(note: "steps with state", example: #"{"type":"timeline","items":[{"title":"Packed","detail":"Warehouse","status":"complete"},{"title":"Shipped","status":"current"}]}"#, rules: "1 to \(WidgetLimits.timelineItems) items. status is pending, current, complete or failed.")
        case .callout: Shape(note: "tone neutral|success|warning|error|accent", example: #"{"type":"callout","tone":"warning","symbol":"exclamationmark.triangle","text":"Disk 92% full","children":[{"type":"text","text":"Clean up"}]}"#,
                             rules: "symbol is an SF Symbol name. A banner is a callout. mode outcome is the big centered result.")
        case .steps: Shape(note: "a progress path", example: #"{"type":"steps","items":[{"title":"Cart"},{"title":"Pay"},{"title":"Ship"}],"value":1}"#, rules: "1 to \(WidgetLimits.stepItems) items. value is the current step's index, a whole number from 0.")
        case .rating: Shape(note: "stars", example: #"{"type":"rating","text":"Quality","value":4.5,"max":5}"#, rules: "max is a whole number from 1 to \(WidgetLimits.ratingMax), 5 by default. With a name and no value it is a field the person fills.")
        case .sources: Shape(note: "links", example: #"{"type":"sources","items":[{"title":"Swift Evolution","detail":"Proposals","url":"https://www.swift.org/"},{"title":"Notes"}]}"#,
                             rules: "1 to \(WidgetLimits.sourceItems) items. url is https with a host, no user name. One item draws a large link card. Nothing is fetched.")
        case .choice: Shape(note: "a field; the picked title comes back on a button press", example: #"{"type":"choice","name":"size","text":"Size","items":[{"title":"S"},{"title":"M"}],"value":1}"#,
                            rules: "2 to \(WidgetLimits.choiceItems) items with different titles. multi lets several be picked. value preselects an item by index.")
        case .heatmap: Shape(note: "activity by day", example: #"{"type":"heatmap","text":"Runs","points":[{"label":"2026-10-03","value":4},{"label":"2026-10-05","value":1}],"tone":"success"}"#,
                             rules: "label is a day like 2026-10-03, value a count. Send only active days. 1 to \(WidgetLimits.heatDays) points. from and to are an optional window of at most \(WidgetLimits.heatSpanDays) days. unit names the count.")
        case .flashcards: Shape(note: "cards that flip", example: #"{"type":"flashcards","text":"Spanish","items":[{"title":"hola","detail":"hello"},{"title":"gracias","detail":"thanks"}]}"#, rules: "1 to \(WidgetLimits.flashcards) items. title is the front and detail the back, each up to \(WidgetLimits.cardSideChars) characters.")
        case .date: Shape(note: "a field; the pick comes back on a button press", example: slots,
                          rules: "name is required. Slots are ISO 8601 date and time, and status failed marks a taken one. strip and range take from and to as days like 2026-11-04. Ask for strip, slots or range for exact shapes.")
        case .prompts: Shape(note: "follow-up chips", example: #"{"type":"prompts","items":[{"title":"Show last month"},{"title":"Compare with last year"}]}"#, rules: "1 to \(WidgetLimits.prompts) items, titles up to \(WidgetLimits.promptChars) characters and different. A tap sends the title as the person's message. One prompts part per card.")
        case .timer: Shape(note: "countdown", example: #"{"type":"timer","text":"Tea","value":180}"#, rules: "value is seconds, 1 to \(WidgetLimits.timerMax). Rick sets the deadline. At most \(WidgetLimits.timers) per card. A card cannot alert anyone. For an alert at the end, also use reminders or notify.")
        }
    }

    private static let slots = #"{"type":"date","mode":"slots","name":"slot","text":"Pick a time","items":[{"title":"2026-11-04T09:00"},{"title":"2026-11-04T09:30","status":"failed"}]}"#

    /// A variant's own shape. `range` is both a date's and a slider's, so the kind picks.
    static func entry(_ kind: WidgetNode.Kind, _ mode: WidgetNode.Mode) -> Shape? {
        guard kind.modes.contains(mode) else { return nil }
        return switch mode {
        case .chips: Shape(note: "choice, tags", example: #"{"type":"choice","mode":"chips","name":"tags","multi":true,"text":"Interests","items":[{"title":"Hiking"},{"title":"Chess"}],"placeholder":"Add your own"}"#,
                           rules: "2 to \(WidgetLimits.choiceItems) items. multi defaults to true. A placeholder lets the person add tags. The value is the picked titles joined with a comma and space.")
        case .segments: Shape(note: "choice, one of a few", example: #"{"type":"choice","mode":"segments","name":"size","items":[{"title":"S"},{"title":"M"},{"title":"L"}]}"#, rules: "2 to \(WidgetLimits.segmentItems) items, titles up to \(WidgetLimits.segmentChars) characters. One pick, never multi.")
        case .swatch: Shape(note: "choice, colors", example: ##"{"type":"choice","mode":"swatch","name":"color","items":[{"title":"Coral","detail":"#E5484D"},{"title":"Sky","detail":"#3E9BFF"}]}"##, rules: "2 to \(WidgetLimits.swatchItems) items. detail is the color as #RRGGBB and is required. One pick, the value is its title.")
        case .checks: Shape(note: "choice, checklist", example: #"{"type":"choice","mode":"checks","name":"done","text":"Groceries","items":[{"title":"Milk","detail":"today","status":"complete"},{"title":"Eggs"}]}"#,
                            rules: "1 to \(WidgetLimits.checkItems) items. status complete means pre-checked. detail shows under the title. The value is the checked titles, or none.")
        case .strip: Shape(note: "date, one day", example: #"{"type":"date","mode":"strip","name":"day","text":"Pick a day","from":"2026-11-03","to":"2026-11-16"}"#,
                           rules: "from and to are days like 2026-11-04, at most \(WidgetLimits.dateSpanDays) days apart. Give both or neither; neither means the next 14 days. The value is the day.")
        case .slots: Shape(note: "date, a time", example: slots, rules: "1 to \(WidgetLimits.slots) items, each title ISO 8601 date and time and different. status failed marks a taken slot; one must stay free. The value is the chosen title.")
        case .range where kind == .date: Shape(note: "date, from and to", example: #"{"type":"date","mode":"range","name":"stay","text":"Check in and out","from":"2026-11-03","to":"2027-01-31","max":14}"#,
                                             rules: "from and to are required days at most \(WidgetLimits.dateSpanDays) apart. max is the longest stay in days. The value is like 2026-11-04 to 2026-11-09.")
        case .range: Shape(note: "slider, two thumbs", example: #"{"type":"slider","mode":"range","name":"price","text":"Price","min":0,"max":500,"step":10}"#, rules: "(max - min) / step is at most \(WidgetLimits.stepTicks). The value is like 20 to 80.")
        case .stepper: Shape(note: "slider, plus and minus", example: #"{"type":"slider","mode":"stepper","name":"guests","text":"Guests","min":1,"max":12,"value":2,"step":1}"#, rules: "value is the start, from min to max. The value is the number.")
        case .amount: Shape(note: "input, money", example: #"{"type":"input","mode":"amount","name":"budget","text":"Budget","unit":"USD","max":10000}"#, rules: "unit is a currency code like USD and is required. max is optional, under 12 digits. The value is a plain decimal like 12.50.")
        case .toggle: Shape(note: "button, an on and off switch", example: #"{"type":"button","mode":"toggle","text":"Dark mode","action":"dark","value":0,"run":{"tool":"system","args":{"action":"dark_mode","value":"$value"}}}"#,
                            rules: #"value is 0 (off) or 1 (on). run is required; "$value" in its args becomes true or false when the switch flips. Steppers and single choices take "run" the same way, with their number or picked title."#)
        case .hold: Shape(note: "button, hold to confirm", example: #"{"type":"button","mode":"hold","text":"Delete 12 files","action":"delete","tone":"error"}"#, rules: "The person must hold it. This is friction, not consent.")
        case .gallery: Shape(note: "image, pictures", example: #"{"type":"image","mode":"gallery","items":[{"title":"Sunset","url":"\#(emptyGallery)","symbol":"photo"}]}"#,
                             rules: "1 to \(WidgetLimits.galleryItems) items, each a url attachment:<file> that generate_image gave you, or a symbol. title is the caption. No web links, no paths.")
        case .people: Shape(note: "image, people", example: #"{"type":"image","mode":"people","items":[{"title":"Ada Lovelace"},{"title":"Alan Turing"}]}"#, rules: "1 to \(WidgetLimits.peopleItems) items. title is the name; symbol is optional.")
        case .outcome: Shape(note: "callout, a result", example: #"{"type":"callout","mode":"outcome","tone":"success","text":"Booked","children":[{"type":"text","text":"Table for 2 at 7pm"},{"type":"button","text":"Add to calendar","action":"add"}]}"#,
                             rules: "tone is success, error or neutral. At most \(WidgetLimits.outcomeChildren) children, shown under the headline.")
        }
    }

    /// Every example in the catalog, with the kind and variant it shows.
    static var all: [(kind: WidgetNode.Kind, mode: WidgetNode.Mode?, shape: Shape)] {
        WidgetNode.Kind.allCases.flatMap { kind in
            [(kind, nil, entry(kind))] + kind.modes.compactMap { mode in entry(kind, mode).map { (kind, mode, $0) } }
        }
    }

    private static func render(_ header: String, _ shape: Shape) -> String { header + " (" + shape.note + "):\n" + shape.example + "\n" + shape.rules }

    private static func entries(for name: String) -> [String] {
        if let kind = WidgetNode.Kind(rawValue: name) {
            let base = entry(kind), modes = kind.modes.map(\.rawValue).joined(separator: "|")
            return [render(name, Shape(note: (modes.isEmpty ? "" : "mode \(modes); ") + base.note, example: base.example, rules: base.rules))]
        }
        guard let mode = WidgetNode.Mode(rawValue: name) else { return [] }
        return WidgetNode.Kind.allCases.compactMap { kind in entry(kind, mode).map { render("\(kind.rawValue) mode \(name)", $0) } }
    }

    /// The exact shapes for the part and mode names in `request`, or nil when it names none, so it is not a lookup at all.
    /// At most `lookupKinds` names and `lookupChars` characters of shapes; the rest are listed to ask again for.
    public static func shapes(for request: String) -> String? {
        guard request.count <= 200 else { return nil }
        var seen = Set<String>(), found: [(name: String, text: String)] = [], unknown: [String] = []
        for name in request.lowercased().split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) where seen.insert(name).inserted {
            let entry = entries(for: name)
            if entry.isEmpty { unknown.append(name) } else { found.append((name, entry.joined(separator: "\n"))) }
        }
        guard !found.isEmpty else { return nil }
        var out = "Nothing was shown. Shapes:", later: [String] = [], shown = 0
        for (name, text) in found {
            if shown < lookupKinds, shown == 0 || out.count + text.count < lookupChars { out += "\n" + text; shown += 1 } else { later.append(name) }
        }
        if !later.isEmpty { out += "\nAsk again for: " + later.joined(separator: ", ") + "." }
        if !unknown.isEmpty { out += "\nUnknown: " + unknown.joined(separator: ", ") + ". Parts are: " + WidgetNode.Kind.allCases.map(\.rawValue).joined(separator: ", ") + "." }
        return out
    }

    /// What ends a refusal: the exact shape of the part that was refused, in its mode when it named a valid one.
    static func teaching(_ node: WidgetNode) -> String {
        let shape = node.mode.flatMap { entry(node.type, $0) } ?? entry(node.type)
        return String(("Shape: " + shape.example + " " + shape.rules).prefix(teachingChars))
    }
}

extension WidgetError {
    func teaching(_ node: WidgetNode) -> WidgetError { WidgetError(message + " " + WidgetGuide.teaching(node)) }
}
