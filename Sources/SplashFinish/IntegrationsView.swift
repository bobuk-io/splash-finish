import BobukCore
import BobukUI
import SplashFinishCore
import SwiftUI

@MainActor struct IntegrationsView: View {
    let model: AppModel
    var theme: ThemeStore = .splash
    @State private var statuses: [IntegrationStatus] = []
    @State private var message: String?
    @State private var richPi = false
    @State private var claudeQuestions = false
    @State private var localStatuses: [LocalAppStatus] = []
    @State private var httpEnabled = false
    @State private var token: String?

    private func refresh() {
        do {
            let installer = try CLI.integrationInstaller()
            statuses = installer.inspect(inbox: model.inbox)
            localStatuses = LocalAppKind.allCases.map(installer.localAppStatus)
        } catch { message = error.localizedDescription }
    }
    private func changeLocalApp(_ app: LocalAppKind, install: Bool) {
        do {
            message = try CLI.integrationInstaller().runLocalApps(install: install, apps: [app], version: CLI.version,
                                                                  open: CLI.openFile).joined(separator: "\n")
            refresh()
        } catch { message = error.localizedDescription }
    }
    private func applyHTTPToggle(_ value: Bool) {
        guard value != (model.mcpHTTPURL != nil) || value != model.mcpHTTPEnabled else { return }
        model.setMCPHTTP(enabled: value)
        loadToken()
    }
    private func loadToken() {
        guard model.mcpHTTPEnabled else { token = nil; return }
        do { token = try MCPToken.load() } catch { token = nil; message = error.localizedDescription }
    }
    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private func install(_ agent: AgentKind) {
        do {
            let result = try CLI.integrationInstaller().run(install: true, agents: [agent], richQuestions: agent == .pi ? richPi : nil,
                                                             claudeQuestions: agent == .claude ? claudeQuestions : nil)
            message = result.joined(separator: "\n")
            refresh()
        } catch { message = error.localizedDescription }
    }
    /// The rich question checkbox takes effect immediately for an installed integration.
    /// Before the first install it only preselects the option for the Install button:
    /// opening this window, which sets the initial checkbox state, must never install
    /// an integration on its own.
    private func applyRichToggle(_ value: Bool) {
        guard let pi = statuses.first(where: { $0.agent == .pi }), pi.state != .notInstalled,
              pi.richQuestionsEnabled != value else { return }
        install(.pi)
    }
    /// Same rule as the pi toggle: immediate for an installed integration, a preselection before.
    private func applyClaudeQuestionsToggle(_ value: Bool) {
        guard let claude = statuses.first(where: { $0.agent == .claude }), claude.state != .notInstalled,
              claude.claudeQuestionsEnabled != value else { return }
        install(.claude)
    }
    private func displayName(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .copilot: return "GitHub Copilot CLI"
        case .agy: return "Antigravity (agy)"
        case .pi: return "pi"
        case .omp: return "OMP"
        }
    }
    private func header(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Integrations").font(.title2.weight(.semibold))
            Text("Check agent connections and update installed skills.").foregroundStyle(tokens.mutedColor)
        }
    }
    private func piDetails(_ status: IntegrationStatus, tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Answer pi-agent-ask questions here", isOn: $richPi).toggleStyle(.checkbox)
            Text(status.piAskDetected
                 ? "pi-agent-ask detected. Changes apply right away."
                 : "Not detected globally. Run: pi install npm:pi-agent-ask (project-local installs may still work).")
                .font(.caption).foregroundStyle(tokens.mutedColor)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func claudeDetails(_ status: IntegrationStatus, tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Answer Claude Code questions here", isOn: $claudeQuestions).toggleStyle(.checkbox)
            Text(status.claudeQuestionsEnabled
                 ? "AskUserQuestion is answered in Splash Finish. Changes apply right away; restart Claude Code to load them."
                 : "Off: Claude Code asks in the terminal. Only AskUserQuestion is affected.")
                .font(.caption).foregroundStyle(tokens.mutedColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private func lastEventText(_ status: IntegrationStatus) -> Text {
        guard let date = status.lastEvent else { return Text("No event recorded yet") }
        return Text("Last event: \(date.formatted(date: .abbreviated, time: .shortened))")
    }
    private func statusRow(_ status: IntegrationStatus, tokens: ThemeTokens, palette: PickerPalette) -> some View {
        let installed = status.state == .installed
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: installed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(installed ? tokens.successColor : tokens.accentColor)
                .frame(width: 20).padding(.top, 3)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(displayName(status.agent)).font(.headline)
                    Text(status.state.rawValue.capitalized).font(.caption).foregroundStyle(tokens.mutedColor)
                }
                Text(status.detail).font(.caption).foregroundStyle(tokens.mutedColor)
                    .fixedSize(horizontal: false, vertical: true)
                if status.agent == .pi { piDetails(status, tokens: tokens) }
                if status.agent == .claude { claudeDetails(status, tokens: tokens) }
                lastEventText(status).font(.caption).foregroundStyle(tokens.mutedColor)
            }
            Spacer(minLength: 8)
            Button(status.state == .notInstalled ? "Install" : "Reinstall") { install(status.agent) }
                .buttonStyle(QuietButtonStyle(palette: palette, prominent: !installed, height: 28))
                .help("Install or update the \(status.agent.rawValue) integration")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tokens.elevatedColor, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tokens.strokeColor, lineWidth: 1))
    }
    // MARK: - Local model and chat apps

    private func card<Content: View>(tokens: ThemeTokens, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tokens.elevatedColor, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tokens.strokeColor, lineWidth: 1))
    }
    private func caption(_ text: String, tokens: ThemeTokens) -> some View {
        Text(text).font(.caption).foregroundStyle(tokens.mutedColor).fixedSize(horizontal: false, vertical: true)
    }
    /// A value to paste elsewhere, shown in full with a Copy button.
    private func snippet(_ text: String, help: String, tokens: ThemeTokens, palette: PickerPalette) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(tokens.fieldColor, in: .rect(cornerRadius: 6))
            Button("Copy") { copy(text) }
                .buttonStyle(QuietButtonStyle(palette: palette, height: 24))
                .help(help)
        }
    }
    private func localHeader(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Local model and chat apps").font(.headline).padding(.top, 8)
            caption("These apps run splash-finish mcp and call its ask_choice tool: the question shows here and your choice goes back to the model. Use a model that can call tools. Install adds them only here or with install-skills --agent.", tokens: tokens)
        }
    }
    private func localRow(_ status: LocalAppStatus, tokens: ThemeTokens, palette: PickerPalette) -> some View {
        let installed = status.state == .installed
        return card(tokens: tokens) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: installed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(installed ? tokens.successColor : tokens.accentColor)
                    .frame(width: 20).padding(.top, 3)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(status.app.displayName).font(.headline)
                        if status.app == .lmstudio {
                            Text(status.state.rawValue.capitalized).font(.caption).foregroundStyle(tokens.mutedColor)
                        }
                    }
                    caption(status.detail, tokens: tokens)
                }
                Spacer(minLength: 8)
                if status.app == .lmstudio {
                    if status.state != .notInstalled && status.state != .error {
                        Button("Remove") { changeLocalApp(.lmstudio, install: false) }
                            .buttonStyle(QuietButtonStyle(palette: palette, height: 28))
                            .help("Remove the splash-finish server from ~/.lmstudio/mcp.json")
                    }
                    Button(status.state == .notInstalled ? "Install" : "Reinstall") { changeLocalApp(.lmstudio, install: true) }
                        .buttonStyle(QuietButtonStyle(palette: palette, prominent: !installed, height: 28))
                        .help("Add the splash-finish server to ~/.lmstudio/mcp.json")
                } else {
                    Button("Open in Claude") { changeLocalApp(.claudeDesktop, install: true) }
                        .buttonStyle(QuietButtonStyle(palette: palette, prominent: true, height: 28))
                        .help("Build splash-finish.mcpb and open Claude's install dialog")
                }
            }
        }
    }
    private func httpCard(tokens: ThemeTokens, palette: PickerPalette) -> some View {
        card(tokens: tokens) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Serve ask_choice at a local URL", isOn: $httpEnabled).toggleStyle(.checkbox).font(.headline)
                caption("For apps that take a URL. Listens on 127.0.0.1 only while Splash Finish runs; every request needs the token. Keep the token private.", tokens: tokens)
                if let error = model.mcpHTTPError { caption(error, tokens: tokens) }
                if let url = model.mcpHTTPURL {
                    snippet(url, help: "Copy the URL", tokens: tokens, palette: palette)
                    if let token { snippet(token, help: "Copy the token", tokens: tokens, palette: palette) }
                }
            }
        }
    }
    private func pasteCard(_ name: String, steps: String, extra: String? = nil, installer: IntegrationInstaller?,
                           tokens: ThemeTokens, palette: PickerPalette) -> some View {
        card(tokens: tokens) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.headline)
                caption(steps, tokens: tokens)
                if let installer {
                    snippet(installer.stdioSnippet, help: "Copy the command and its arguments", tokens: tokens, palette: palette)
                }
                if let url = model.mcpHTTPURL, let token {
                    caption("Or use the local URL:", tokens: tokens)
                    snippet(IntegrationInstaller.httpSnippet(url: url, token: token), help: "Copy the URL, the header and the timeout",
                            tokens: tokens, palette: palette)
                } else {
                    caption("To use a URL instead, turn on “Serve ask_choice at a local URL” above.", tokens: tokens)
                }
                if let extra { caption(extra, tokens: tokens) }
            }
        }
    }
    @ViewBuilder private func localSection(tokens: ThemeTokens, palette: PickerPalette) -> some View {
        let installer = try? CLI.integrationInstaller()
        localHeader(tokens: tokens)
        ForEach(localStatuses) { localRow($0, tokens: tokens, palette: palette) }
        httpCard(tokens: tokens, palette: palette)
        pasteCard("Bionic", steps: "Bionic has no config file: in Bionic, choose Add custom MCP, pick a local command and paste:",
                  installer: installer, tokens: tokens, palette: palette)
        pasteCard("Unsloth Studio", steps: "Unsloth Studio has no config file: in the chat toolbar choose MCP → Add custom MCP, put the command in URL or executable and mcp in Arguments:",
                  extra: "With Remote or LAN access on, Unsloth Studio refuses local commands; use the URL.",
                  installer: installer, tokens: tokens, palette: palette)
    }
    private func footer(tokens: ThemeTokens, palette: PickerPalette) -> some View {
        HStack {
            Text("Codex hook trust cannot be checked automatically.").font(.caption).foregroundStyle(tokens.mutedColor)
            Spacer()
            Button("Refresh", action: refreshAndSyncCheckboxes)
                .buttonStyle(QuietButtonStyle(palette: palette, height: 28))
                .keyboardShortcut("r", modifiers: .command)
        }
    }
    /// Reloads statuses and sets the checkboxes from them. The toggle handlers then see
    /// no difference from the installed state and install nothing.
    private func refreshAndSyncCheckboxes() {
        refresh()
        let checkboxes = IntegrationQuestionCheckboxes(statuses: statuses)
        richPi = checkboxes.richPi
        claudeQuestions = checkboxes.claudeQuestions
    }
    private func loadInitialState() {
        refreshAndSyncCheckboxes()
        httpEnabled = model.mcpHTTPEnabled
        loadToken()
    }
    var body: some View {
        let tokens = theme.tokens
        let palette = theme.pickerPalette
        VStack(alignment: .leading, spacing: 16) {
            header(tokens: tokens)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(statuses) { statusRow($0, tokens: tokens, palette: palette) }
                    localSection(tokens: tokens, palette: palette)
                }
            }
            if let message { Text(message).font(.caption).textSelection(.enabled).foregroundStyle(tokens.mutedColor) }
            Spacer(minLength: 0)
            footer(tokens: tokens, palette: palette)
        }
        .padding(22)
        .frame(minWidth: 520, minHeight: 400)
        .themedSurface(theme)
        .onAppear { loadInitialState() }
        // The checkbox applies immediately; Reinstall is not required for it.
        .onChange(of: richPi) { _, value in applyRichToggle(value) }
        .onChange(of: claudeQuestions) { _, value in applyClaudeQuestionsToggle(value) }
        .onChange(of: httpEnabled) { _, value in applyHTTPToggle(value) }
    }
}
