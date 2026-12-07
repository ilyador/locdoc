import SwiftUI

struct DocumentFooter: View {
    let session: SyncSession
    let format: String
    @Binding var help: Bool
    @Binding var options: Bool
    let showOptions: Bool
    @State private var words = 0
    @State private var status = ""
    @State private var counted: ContinuousClock.Instant?
    @State private var counting = false
    @State private var requested = -1

    var body: some View {
        let label = status.isEmpty ? session.status : status
        let warning = session.needsRecovery || session.error != nil
        HStack(spacing: 10) {
            Button {
                options = true
            } label: {
                HStack(spacing: 6) {
                    Glyph(warning ? "WarningCircle" : label == "Saved to disk" ? "CheckCircle" : "Clock", 15)
                    Text(label)
                    if showOptions { Glyph("DotsThree", 18) }
                }.foregroundStyle(warning ? LD.warning : LD.muted)
            }
            .disabled(!warning && !showOptions)
            .accessibilityHint(warning || showOptions ? "Open document options" : "")
            Spacer(minLength: 0)
            if session.ready {
                Text("\(words) \(words == 1 ? "word" : "words")")
                ViewThatFits {
                    Text("\(max(1, (words + 219) / 220)) min read").fixedSize()
                    Color.clear.frame(width: 0)
                }
                Button {
                    help.toggle()
                } label: {
                    Text(formatLabel(format)).padding(.horizontal, 6).frame(height: 22)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(LD.line))
                }.fixedSize()
            }
        }
        .lineLimit(1).font(LD.font(12)).foregroundStyle(LD.muted)
        .padding(.horizontal, 24).padding(.top, 1).frame(height: 36)
        .overlay(alignment: .top) { LD.line.frame(height: 1) }
        .task(id: session.status) {
            let value = session.status
            if ["Saving…", "Waiting for desktop file"].contains(value) {
                try? await Task.sleep(for: .seconds(2))
            }
            if !Task.isCancelled { status = value }
        }
        .onChange(of: session.revision, initial: true) { _, revision in
            if !counting { requested = revision }
        }
        .task(id: requested) {
            guard session.ready, requested >= 0 else { return }
            if let counted {
                let deadline = min(
                    ContinuousClock.now.advanced(by: .milliseconds(500)), counted.advanced(by: .seconds(2)))
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            // Finish one snapshot even during continuous typing. Coalesce all
            // intervening edits into the next count instead of starving it.
            counting = true
            let revision = session.revision
            let result = await ReadingWords.count(session.text, format: format)
            counting = false
            guard !Task.isCancelled else { return }
            words = result
            counted = .now
            if revision != session.revision { requested = session.revision }
        }
    }
}
