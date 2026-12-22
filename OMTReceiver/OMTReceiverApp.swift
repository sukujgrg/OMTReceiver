import SwiftUI

@main
struct OMTReceiverApp: App {
    @StateObject private var receiver: ReceiverSession
    @StateObject private var discovery: OMTDiscovery
    @StateObject private var controlServer: ReceiverControlServer
    @Environment(\.scenePhase) private var scenePhase

    private var isUnitTest: Bool {
        if let explicit = ProcessInfo.processInfo.environment["OMT_UNIT_TESTS"] { return explicit == "1" }
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init() {
        let resources = ReceiverApplicationResources()
        let session = ReceiverSession(applicationResources: resources)
        let browser = OMTDiscovery()
        let server = ReceiverControlServer(receiver: session, discovery: browser, applicationResources: resources)
        _receiver = StateObject(wrappedValue: session)
        _discovery = StateObject(wrappedValue: browser)
        _controlServer = StateObject(wrappedValue: server)
    }

    var body: some Scene {
        WindowGroup {
            ReceiverRootView(receiver: receiver, discovery: discovery, controlServer: controlServer)
                .preferredColorScheme(.dark)
                .onAppear {
                    if !isUnitTest {
                        controlServer.setSceneActive(scenePhase == .active)
                        discovery.start()
                        controlServer.start()
                    }
                }
                .task { if !isUnitTest { receiver.startBenchmarkIfRequested() } }
                .onChange(of: scenePhase) { _, phase in
                    guard !isUnitTest else { return }
                    switch phase {
                    case .active:
                        controlServer.setSceneActive(true)
                        discovery.start()
                        controlServer.start()
                        receiver.resume()
                    case .inactive:
                        controlServer.setSceneActive(false)
                    case .background:
                        controlServer.setSceneActive(false)
                        controlServer.stop()
                        discovery.stop()
                        receiver.suspend()
                    @unknown default: break
                    }
                }
        }
    }
}
