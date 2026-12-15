import AppKit
import Carbon

/// Ordinary English key events belong to the host. Count them only after confirming the edit.
@MainActor
final class EnglishInputCounter {
    private struct Pending {
        let target: CompositionTarget
        let range: NSRange
        let selectedLength: Int
        let oldLength: Int?
        let hadExpectedText: Bool?
        let endAnchor: (text: String, range: NSRange)?
        let text: String
        let date: Date
        let statistics: UsageStatistics
    }
    private var pending: Pending?
    var hasPendingEdit: Bool { pending != nil }
    private var generation: UInt64 = 0
    var didInsert: ((String, NSRange, CompositionTarget) -> Void)?

    func cancel() {
        pending = nil
        generation &+= 1
    }

    func expect(_ event: NSEvent, in target: CompositionTarget, statistics: UsageStatistics?,
                using reads: CompositionTarget.KeyReads? = nil) {
        cancel()
        let ticket = generation
        guard let statistics, event.type == .keyDown, event.modifierFlags.intersection([.command, .control]).isEmpty,
              let text = event.characters, !text.isEmpty, UsageStatistics.visibleCount(text) > 0 || text == " ",
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse || $0.properties.generalCategory == .control }),
              target.allowsAssistance else { return }
        let selected = reads?.selection(in: target) ?? target.selection
        let size = text.utf16.count
        guard selected.location >= 0, selected.location < NSNotFound, selected.length >= 0,
              max(selected.length, size) < NSNotFound - selected.location,
              !target.hasMarkedText(using: reads), generation == ticket, !IsSecureEventInputEnabled() else { return }
        let range = NSRange(location: selected.location, length: size)
        let hadExpectedText = target.containsText(text, in: range)
        // A different character at this range already proves an edit if it becomes
        // the typed character. Only ambiguous cases need the client's length.
        let oldLength = hadExpectedText == false ? nil : target.length(using: reads)
        var endAnchor: (text: String, range: NSRange)?
        let reportedLength = oldLength ?? 0
        if hadExpectedText == nil, selected.length == 0, reportedLength == 0 || reportedLength < selected.location,
           case .system(let host) = target, host.supportsProperty(UInt32(kTSMDocumentSupportDocumentAccessPropertyTag)),
           !target.hasText(at: selected.location) {
            endAnchor = selected.location == 0 && oldLength == 0 ? ("", selected) : target.characterBefore(selected.location)
        }
        guard generation == ticket, !IsSecureEventInputEnabled() else { return }
        pending = Pending(target: target, range: range, selectedLength: selected.length, oldLength: oldLength,
                          hadExpectedText: hadExpectedText, endAnchor: endAnchor, text: text, date: Date(), statistics: statistics)
        // IMK returns the passthrough key before the host's edit is visible. A later key can
        // also confirm its predecessor synchronously, before this run-loop callback executes.
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == ticket else { return }
            if confirm() {
                if generation == ticket { cancel() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                if let self, generation == ticket { finish() }
            }
        }
    }

    func finish(using reads: CompositionTarget.KeyReads? = nil) {
        guard pending != nil else { return }
        let ticket = generation
        // Some hosts still return the caret from before the previous key.
        // A failed confirmation must not seed the next edit with that position.
        if !confirm(using: reads), reads != nil { CompositionTarget.KeyReads.invalidate() }
        if generation == ticket { cancel() }
    }

    private func confirm(using reads: CompositionTarget.KeyReads? = nil) -> Bool {
        let ticket = generation
        guard let edit = pending, edit.target.allowsAssistance,
              (reads?.selection(in: edit.target) ?? edit.target.selection) == NSRange(location: NSMaxRange(edit.range), length: 0),
              !edit.target.hasMarkedText(using: reads), generation == ticket, !IsSecureEventInputEnabled(),
              edit.target.containsText(edit.text, in: edit.range) == true else { return false }
        // Moving a Vim caret across an identical letter can reproduce both caret and text.
        // Require a proven change in the document length or in this very range.
        let grewOrShrank: Bool
        if let old = edit.oldLength, let new = edit.target.length(using: reads),
           old >= edit.range.location + edit.selectedLength, new >= NSMaxRange(edit.range) {
            grewOrShrank = new != old && new - old == edit.range.length - edit.selectedLength
        } else { grewOrShrank = false }
        if !grewOrShrank && edit.hadExpectedText != false {
            // Some IMK clients report length zero. Verify that their readable end advanced from the same anchor.
            guard let anchor = edit.endAnchor, edit.target.containsText(anchor.text, in: anchor.range) == true,
                  !edit.target.hasText(at: NSMaxRange(edit.range)) else { return false }
        }
        guard generation == ticket, !IsSecureEventInputEnabled() else { return false }
        edit.statistics.record(text: edit.text, at: edit.date)
        didInsert?(edit.text, edit.range, edit.target)
        return true
    }
}
