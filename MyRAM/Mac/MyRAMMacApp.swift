#if os(macOS)
import SwiftUI
import AppKit

@main
struct MyRAMMacApp: App {
    @NSApplicationDelegateAdaptor(MyRAMMacApplicationDelegate.self) private var applicationDelegate
    var body: some Scene {
        WindowGroup {
#if DEBUG || MYRAM_RAM22_SANDBOX_VERIFICATION
            MyRAMMacAppRootFactory.makeRoot(
                environment: ProcessInfo.processInfo.environment,
                isXCTestRuntimeLoaded: NSClassFromString("XCTestCase") != nil
            )
#else
            MyRAMMacAppRootFactory.makeProductionRoot()
#endif
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About MyRAM", action: MyRAMMacAboutInformation.show)
            }
            // No Help Book is shipped. Offer the real About panel here too,
            // instead of the system's unavailable Help alert.
            CommandGroup(replacing: .help) {
                Button("About MyRAM", action: MyRAMMacAboutInformation.show)
                Button("Privacy Policy") {
                    NSWorkspace.shared.open(MyRAMPublicLinks.privacyPolicy)
                }
            }
            TextEditingCommands()
            MacFormattingMenuCommands()
            SidebarCommands()
            MacNoteViewZoomCommands()
            MacMarkdownFileCommands()
        }
    }
}

/// Use the platform About panel and actual bundle metadata, never a guessed build number.
@MainActor
enum MyRAMMacAboutInformation {
    static func show() {
        NSApplication.shared.orderFrontStandardAboutPanel(
            options: options(info: Bundle.main.infoDictionary ?? [:])
        )
    }

    static func options(info: [String: Any]) -> [NSApplication.AboutPanelOptionKey: Any] {
        var result: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: "MyRAM"]
        if let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty {
            result[.applicationVersion] = version
        }
        if let build = info["CFBundleVersion"] as? String, !build.isEmpty {
            result[.version] = build
        }
        var details = ["North Signal Studio", "Local-first notes with nearby device synchronization."]
        if let revision = info["MyRAMVerificationCandidateSHA"] as? String, !revision.isEmpty {
            details += ["Verification build", "Revision: \(revision)"]
        }
        details.append(ProcessInfo.processInfo.operatingSystemVersionString)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        result[.credits] = NSAttributedString(
            string: details.joined(separator: "\n\n"),
            attributes: [.paragraphStyle: style, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]
        )
        return result
    }
}

@MainActor
final class MyRAMMacApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
#if DEBUG || MYRAM_RAM22_SANDBOX_VERIFICATION
        guard !MacStartupNetworkingPolicy.isHostedTest(
            environment: ProcessInfo.processInfo.environment,
            isXCTestRuntimeLoaded: NSClassFromString("XCTestCase") != nil
        ) else { return }
#endif
        guard case .success = MacStorageAdmission.current else { return }
        MyRAMMacProcessSyncCompositionRoot.syncController.stopNetworking()
    }
}

@MainActor
enum MyRAMMacAppRootFactory {
#if DEBUG || MYRAM_RAM22_SANDBOX_VERIFICATION
    static func makeRoot(
        environment: [String: String],
        isXCTestRuntimeLoaded: Bool,
        hostedRoot: () -> AnyView = { AnyView(MyRAMMacHostedTestRoot()) },
        storageAdmission: () -> Result<URL, Error> = { MacStorageAdmission.current },
        productionRoot: () -> AnyView = { AnyView(MyRAMMacProductionRoot()) }
    ) -> AnyView {
        if MacStartupNetworkingPolicy.isHostedTest(
            environment: environment,
            isXCTestRuntimeLoaded: isXCTestRuntimeLoaded
        ) {
            return hostedRoot()
        }
        return makeProductionRoot(storageAdmission: storageAdmission, productionRoot: productionRoot)
    }
#endif

    static func makeProductionRoot(
        storageAdmission: () -> Result<URL, Error> = { MacStorageAdmission.current },
        productionRoot: () -> AnyView = { AnyView(MyRAMMacProductionRoot()) }
    ) -> AnyView {
        switch storageAdmission() {
        case .success:
            return productionRoot()
        case .failure(let error):
            return AnyView(MyRAMMacStorageRecoveryView(error: error))
        }
    }
}

@MainActor
private struct MyRAMMacStorageRecoveryView: View {
    let error: Error
    @State private var status: String?

    var body: some View {
        VStack(spacing: 12) {
            Text("MyRAM storage unavailable").font(.headline)
            Text(status ?? error.localizedDescription)
            Text("Your existing data has not been replaced.")
            Button("Choose verified migration package…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    try MacStorageAdmission.recover(from: url)
                    status = "Migration verified. Quit and reopen MyRAM to continue."
                } catch {
                    status = error.localizedDescription
                }
            }
            Button("Quit MyRAM") { NSApplication.shared.terminate(nil) }
        }.padding(24).frame(maxWidth: 440)
    }
}

#if DEBUG || MYRAM_RAM22_SANDBOX_VERIFICATION
private struct MyRAMMacHostedTestRoot: View {
    var body: some View {
        Color.clear
            .frame(minWidth: 1, minHeight: 1)
            .accessibilityHidden(true)
    }
}

#endif

struct MyRAMMacProductionRoot: View {
    @StateObject private var markdownExternalImportCoordinator =
        MacMarkdownExternalImportCoordinator()
    @StateObject private var widgetCoordinator: MyRAMWidgetHostCoordinator
    @StateObject private var externalOpenDispatcher = MyRAMExternalOpenDispatcher()

    init() {
        _widgetCoordinator = StateObject(wrappedValue: MyRAMWidgetHostCoordinator(
            container: PersistenceManager.shared.container,
            observedContext: PersistenceManager.shared.context,
            platform: .macOS
        ))
    }

    var body: some View {
        MyRAMMacRootView()
            .environmentObject(markdownExternalImportCoordinator)
            .environmentObject(externalOpenDispatcher)
            .environmentObject(widgetCoordinator)
            .onAppear {
                widgetCoordinator.start()
            }
    }
}
#endif
