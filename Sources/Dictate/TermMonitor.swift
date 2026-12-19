import SwiftUI

struct TermMonitor: View {
    @ObservedObject var app: DictateApp

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(app.state == .idle ? Color.secondary : Color.red)
                    .frame(width: 8, height: 8)
                Text(app.state == .idle ? "Last session" : app.state.rawValue)
                Spacer()
                Text("\(app.accepted.count) accepted").fontWeight(.medium)
            }
            if app.lateTerms {
                Text("Updated after streaming began. New terms may apply only after the next commit.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            if !app.info.isEmpty {
                Text(app.info).foregroundStyle(.orange)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let context = app.cursorContext {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Cursor context · previous_text").font(.headline)
                            switch context {
                            case .disabled: Text("Window context is off.")
                            case .noField: Text("No focused field found.")
                            case .unavailable: Text("Accessibility couldn’t read the cursor position or preceding text.")
                            case .atStart: Text("No text before the cursor.")
                            case .captured(let text): preview(text, status: "Not sent")
                            case .sent(let text): preview(text, status: "Sent with first audio chunk")
                            }
                        }
                        Divider()
                    }
                    if app.proposed != app.accepted {
                        group("Submitted · not confirmed", app.proposed)
                    }
                    if !app.accepted.isEmpty {
                        group("Accepted by ElevenLabs", app.accepted)
                    } else if app.proposed.isEmpty {
                        Text("No terms yet. Start dictation with window context enabled.")
                            .foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(16).frame(minWidth: 260, minHeight: 220)
    }

    private func preview(_ text: String, status: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: text.debugDescription)
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text("\(status) · \(text.count)/50 characters")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func group(_ label: String, _ terms: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.headline)
            Text(terms.joined(separator: "\n")).font(.system(.body, design: .monospaced))
                .lineSpacing(5).textSelection(.enabled)
        }
    }
}
