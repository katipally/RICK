import Foundation

/// The wording that marks an action as moving money, and the matcher every action check shares. Browsers on the Mac and the phone ask on a payment step even on Auto.
package enum ActionWording {
    /// The stems of moving money, which ask even on Auto. "transfer" is not one: it also names a file transfer, so only the phrases below count.
    package static let paymentStems: Set<String> = ["purchas", "paiem", "paie", "achet", "pagar", "compra", "bezahl", "kauf", "acquist", "betaal", "koop", "checkout", "subscrib", "donat", "donativ"]
    package static let paymentWords: Set<String> = ["pay", "pays", "paying", "buy", "buying", "paga", "pago", "payment", "zahlung", "pagamento", "betaling", "upgrade", "reserve", "reserver", "reservar", "prenota", "buchen", "spenden", "donar", "pujar"]
    package static let paymentPhrases = ["place order", "place your order", "complete order", "order now", "send money", "transfer money", "transfer funds", "wire transfer", "bank transfer",
                                         "submit order", "submit your order", "confirm order", "confirm your order", " book now", " book this", " book your", "place bid", "place a bid",
                                         "faire un don", "passer la commande", "valider la commande", "hacer pedido", "realizar pedido", "jetzt bestellen", "gebot abgeben", "ordina ora", "conferma ordine"]
    package static let paymentScriptStems = ["購入", "购买", "支払", "支付", "결제", "付款", "寄付", "捐款", "기부"]

    /// Cut out before matching, because the words in them name something else.
    package static let harmless = ["send to back", "send to front", "send backward", "send forward", "send later", "send a copy",
                                   "送信済", "送信履歴", "已发送", "已發送", "보낸"]

    package static func isPayment(_ texts: [String]) -> Bool { matches(texts, stems: paymentStems, words: paymentWords, phrases: paymentPhrases, scripts: paymentScriptStems) }

    /// Case, diacritic and ellipsis insensitive form used for every text comparison.
    package static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// O(total text x list sizes), all small.
    package static func matches(_ texts: [String], stems: Set<String>, words: Set<String>, phrases: [String], scripts: [String]) -> Bool {
        texts.contains { text in
            let folded = harmless.reduce(fold(text)) { $0.replacingOccurrences(of: $1, with: " ") }
            if scripts.contains(where: folded.contains) || phrases.contains(where: (" " + folded).contains) { return true }
            return folded.split { !$0.isLetter && !$0.isNumber }.contains { word in words.contains(String(word)) || stems.contains { word.hasPrefix($0) } }
        }
    }
}
