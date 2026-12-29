import AppKit
import BobukCore
import BobukUI
import SwiftUI
import Network
import Darwin
import SplashFinishCore

/// The shared form lives in SplashFinishCore (`QuestionForm`); this file holds the
/// app's end of the question socket and the card that shows the form.
@MainActor final class QuestionConnection: Identifiable {
    let id: String
    private let connection: NWConnection
    private var buffer = Data()
    private var ended = false
    private var receivedForm = false
    var onQuestion: ((QuestionForm) -> Void)?
    /// Codex questions are handed over, not answered on the socket: the app keeps the cards.
    var onDelivery: ((QuestionForm) -> Void)?
    var onResult: ((Bool, String?) -> Void)?
    var onEnd: (() -> Void)?

    init?(id: String, directory url: URL = QuestionTransport.defaultDirectory) {
        guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let directory = url.path
        let socket = "\(directory)/\(id).sock"
        var dirInfo = stat(), socketInfo = stat()
        guard lstat(directory, &dirInfo) == 0, dirInfo.st_mode & S_IFMT == S_IFDIR,
              dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o077 == 0,
              lstat(socket, &socketInfo) == 0, socketInfo.st_mode & S_IFMT == S_IFSOCK,
              socketInfo.st_uid == getuid() else { return nil }
        self.id = id
        self.connection = NWConnection(to: .unix(path: socket), using: .tcp)
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.receive()
                case .failed, .cancelled: self?.end()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.ended else { return }
                if let data { self.buffer.append(data) }
                guard self.buffer.count <= 131072 else { self.end(); return }
                while let newline = self.buffer.firstIndex(of: 10) {
                    let line = Data(self.buffer.prefix(upTo: newline))
                    self.buffer.removeSubrange(...newline)
                    if !self.receivedForm {
                        guard let decoded = try? JSONDecoder().decode(QuestionForm.self, from: line),
                              let form = try? decoded.validated() else { self.end(); return }
                        self.receivedForm = true
                        if form.kind == .codex, form.codex != nil, let onDelivery = self.onDelivery {
                            onDelivery(form); self.confirmDelivery(); return
                        }
                        self.onQuestion?(form)
                    } else if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let type = object["type"] as? String {
                        if type == "result", let ok = object["ok"] as? Bool { self.onResult?(ok, object["message"] as? String) }
                        else if type == "closed" { self.end(); return }
                    } else { self.end(); return }
                }
                if complete || error != nil { self.end() } else { self.receive() }
            }
        }
    }
    @discardableResult func answer(_ value: QuestionResponse) -> Bool {
        guard !ended, let data = try? JSONEncoder().encode(value), data.count <= QuestionForm.maxBytes else { return false }
        connection.send(content: data + Data([10]), completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated { if error != nil { self?.end() } }
        })
        return true
    }
    /// Confirms a delivered form and closes the socket without `onEnd`: the cards stay.
    private func confirmDelivery() {
        ended = true
        let line = Data(#"{"type":"received"}"#.utf8) + Data([10])
        connection.send(content: line, completion: .contentProcessed { [connection] _ in connection.cancel() })
    }
    func end() {
        guard !ended else { return }; ended = true
        connection.cancel(); onEnd?()
    }
}

struct AnswerDraft {
    var values = Set<String>()
    var customText = ""
    var note = ""
    var optionNotes = [String: String]()
    var hasAnswer: Bool { !values.isEmpty || !customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

private struct QuestionItemView: View {
    let question: QuestionForm.Item
    let form: QuestionForm
    let tokens: ThemeTokens
    var readOnly = false
    @Binding var draft: AnswerDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(question.label.uppercased()).font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(tokens.mutedColor)
            Text(question.prompt).font(.system(size: 15, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            if let context = question.context, !context.isEmpty {
                Text(context).font(.caption).foregroundStyle(tokens.mutedColor).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(question.options.enumerated()), id: \.element.id) { index, option in
                let isSelected = draft.values.contains(option.value)
                Button {
                    if question.type == "multi" {
                        if draft.values.contains(option.value) { draft.values.remove(option.value) } else { draft.values.insert(option.value) }
                    } else { draft.values = [option.value]; draft.customText = "" }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: isSelected ? (question.type == "multi" ? "checkmark.square.fill" : "largecircle.fill.circle") : (question.type == "multi" ? "square" : "circle"))
                            .foregroundStyle(isSelected ? tokens.accentColor : tokens.mutedColor)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack { Text(option.label); if option.recommended == true { Text("Recommended").font(.caption).foregroundStyle(tokens.mutedColor) } }
                            if let description = option.description, !description.isEmpty { Text(description).font(.caption).foregroundStyle(tokens.mutedColor) }
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(readOnly)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    // ⌘1…⌘9 select options without stealing plain digits from text fields.
                    .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command) : nil)
                    .help(index < 9 ? "\(option.label) (⌘\(index + 1))" : option.label)
                if isSelected && form.showsNotes {
                    TextField("Option note (optional)", text: Binding(get: { draft.optionNotes[option.value] ?? "" }, set: { draft.optionNotes[option.value] = $0 }))
                        .textFieldStyle(.roundedBorder).padding(.leading, 20)
                }
            }
            if form.allowsCustomAnswer && !readOnly {
                TextField("Your own answer (optional)", text: $draft.customText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: draft.customText) { _, value in if question.type == "single" && !value.isEmpty { draft.values.removeAll() } }
            }
            if form.showsNotes {
                TextField("Question note (optional)", text: $draft.note).textFieldStyle(.roundedBorder)
            }
        }
    }
}

/// One card for every client: pi, Claude Code, Codex and MCP clients.
struct QuestionView: View {
    let question: QuestionForm
    let submit: (QuestionResponse) -> Void
    let leave: () -> Void
    let submitting: Bool
    let error: String?
    /// The card shows the questions and options without Submit, e.g. Codex without `codex`.
    var readOnly = false
    var tokens: ThemeTokens = ThemeTokens(colors: ThemePreset.amber.colors(dark: true))
    var palette: PickerPalette = .bobukAmber
    @State private var drafts: [String: AnswerDraft] = [:]
    private var canSubmit: Bool { question.questions.allSatisfy { drafts[$0.id]?.hasAnswer == true } }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(question.header).font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(question.kind.via.uppercased()).font(.system(size: 9, design: .monospaced)).foregroundStyle(tokens.mutedColor)
            }
            if let title = question.title, !title.isEmpty { Text(title).font(.headline) }
            ForEach(question.questions) { item in
                QuestionItemView(question: item, form: question, tokens: tokens, readOnly: readOnly,
                                 draft: Binding(get: { drafts[item.id] ?? AnswerDraft() }, set: { drafts[item.id] = $0 }))
                if item.id != question.questions.last?.id { Rectangle().fill(tokens.strokeColor).frame(height: 1) }
            }
            if let error { Text(error).font(.caption).foregroundStyle(tokens.dangerColor).fixedSize(horizontal: false, vertical: true) }
            if readOnly {
                Text("Read-only: Splash Finish found no `codex` command to answer through.")
                    .font(.caption).foregroundStyle(tokens.mutedColor).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(question.kind.leaveLabel, action: leave)
                    .buttonStyle(QuietButtonStyle(palette: palette, height: 28))
                    .help(question.kind.leaveHelp)
                Spacer()
                if !readOnly { submitButton }
            }
        }.padding(12)
            .background(tokens.elevatedColor, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tokens.strokeColor, lineWidth: 1))
    }
    private var submitButton: some View {
                Button(submitting ? "Submitting…" : "Submit") {
                    submit(Self.response(for: question, drafts: drafts))
                }.buttonStyle(QuietButtonStyle(palette: palette, prominent: true, height: 28))
                    .disabled(!canSubmit || submitting)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Submit the answers to \(question.kind.displayName) (⌘⏎)")
    }
}

extension QuestionView {
    /// Values keep the option order. Notes are sent only to clients that show them.
    static func response(for form: QuestionForm, drafts: [String: AnswerDraft]) -> QuestionResponse {
        var answers = [String: QuestionResponse.Answer]()
        for item in form.questions {
            let draft = drafts[item.id] ?? AnswerDraft()
            let text = draft.customText.trimmingCharacters(in: .whitespacesAndNewlines)
            let note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = draft.optionNotes.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            answers[item.id] = QuestionResponse.Answer(
                values: item.options.map(\.value).filter { draft.values.contains($0) },
                customText: form.allowsCustomAnswer && !text.isEmpty ? text : nil,
                note: form.showsNotes && !note.isEmpty ? note : nil,
                optionNotes: form.showsNotes && !notes.isEmpty ? notes : nil)
        }
        return QuestionResponse(answers: answers)
    }
}
