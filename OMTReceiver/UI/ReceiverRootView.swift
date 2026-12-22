import AVFoundation
import SwiftUI
import UIKit

struct ReceiverRootView: View {
    @ObservedObject var receiver: ReceiverSession
    @ObservedObject var discovery: OMTDiscovery
    @ObservedObject var controlServer: ReceiverControlServer
    @AppStorage("manualSourceAddress") private var address = ""
    @State private var manualError: String?
    @FocusState private var videoFocused: Bool

    private var listedSources: [OMTSource] {
        var unique = Dictionary(discovery.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let current = receiver.program.source, unique[current.id] == nil {
            unique[current.id] = current
        }
        return unique.values.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    private var manualEntryBinding: Binding<Bool> {
        Binding(
            get: { receiver.presentation == .manualEntry },
            set: { if !$0 { receiver.closeManualEntry() } }
        )
    }

    private var informationBinding: Binding<Bool> {
        Binding(
            get: { receiver.presentation == .information },
            set: { if !$0 { receiver.closeInformation() } }
        )
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(displayLayer: receiver.playback.displayLayer)
                .ignoresSafeArea()
                .accessibilityLabel("OMT video output")

            if receiver.presentation == .cleanFeed {
                Color.clear
                    .ignoresSafeArea()
                    .focusable()
                    .focused($videoFocused)
                    .focusEffectDisabled()
                    .accessibilityLabel("\(receiver.program.statusText). Press Back to open controls.")
                    .accessibilityIdentifier("fullscreen-video")
                    .onAppear { videoFocused = true }
            }

            if receiver.presentation != .cleanFeed {
                controls
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: receiver.presentation == .cleanFeed)
        .onExitCommand(perform: exitCommandAction)
        .sheet(isPresented: manualEntryBinding) { manualEntry }
        .fullScreenCover(isPresented: informationBinding) { AppInformationView() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 28) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("OMT Receiver", systemImage: "tv")
                        .font(.title2.weight(.semibold))
                    if let source = receiver.program.source {
                        Text(source.name).font(.headline)
                        Text(receiver.program.statusText).font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text(receiver.program.statusText).font(.headline)
                    }
                }
                Spacer()
                if !receiver.program.isOffAir {
                    Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                        receiver.closePanel()
                    }
                    .accessibilityIdentifier("fullscreen")
                }
            }

            if let holdMessage = receiver.program.holdMessage {
                Label(holdMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let bindError = controlServer.bindError {
                Label(bindError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .top, spacing: 60) {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Sources").font(.headline)
                    if listedSources.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            ProgressView().controlSize(.small)
                            Text(discovery.stateMessage ?? "Looking for OMT sources on your local network…")
                                .foregroundStyle(.secondary)
                            Text("Start an OMT sender on the same network, or enter its address.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(listedSources) { source in
                                    let isActive = receiver.program.source?.id == source.id
                                    Button {
                                        manualError = nil
                                        receiver.cut(to: source)
                                    } label: {
                                        Label(source.name, systemImage: isActive ? "checkmark.circle.fill" : "network")
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .accessibilityHint("Cut the program bus to this OMT source full screen")
                                    .accessibilityIdentifier("source-\(source.id)")
                                }
                            }
                            .padding(14)
                        }
                        .frame(height: min(320, CGFloat(listedSources.count) * 110 + 28))
                    }
                    Button("Enter Address…", systemImage: "keyboard") {
                        receiver.openManualEntry()
                    }
                    .accessibilityIdentifier("manual-address")
                    Button("About", systemImage: "info.circle") {
                        receiver.openInformation()
                    }
                    .accessibilityIdentifier("about")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 24) {
                    Text("Playback").font(.headline)
                    Toggle("Mute audio", isOn: $receiver.muted)
                        .accessibilityIdentifier("mute-audio")
                    Text("Suggested quality").font(.callout).foregroundStyle(.secondary)
                    Picker("Quality", selection: $receiver.quality) {
                        ForEach(OMTQuality.allCases) { quality in
                            Text(quality == .default ? "Auto" : quality.rawValue)
                                .font(.callout)
                                .tag(quality)
                        }
                    }
                    if receiver.isInterlaced {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Interlaced field order").font(.callout).foregroundStyle(.secondary)
                            Picker("Field order", selection: $receiver.fieldOrder) {
                                ForEach(ReceiverFieldOrder.allCases, id: \.self) { order in
                                    Text(order == .topFirst ? "Top first" : "Bottom first").tag(order)
                                }
                            }
                            .accessibilityIdentifier("interlaced-field-order")
                            .accessibilityHint("Reconnects using the selected field order. Change this if interlaced motion appears to step backward.")
                        }
                    }
                    Toggle("Show statistics", isOn: $receiver.diagnosticsVisible)
                    HStack(spacing: 20) {
                        if !receiver.program.isBlack {
                            Button("Black") {
                                receiver.cutToBlack()
                            }
                            .accessibilityIdentifier("cut-black")
                        }
                        if receiver.program.source != nil {
                            Button("Reconnect") {
                                receiver.reconnect()
                            }
                        }
                        if !receiver.program.isOffAir {
                            Button("Disconnect") {
                                receiver.disconnect()
                            }
                            .accessibilityIdentifier("disconnect")
                        }
                    }
                    Text("SDR · up to 1080p60 · Ethernet recommended")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(width: 520, alignment: .leading)
            }

            if receiver.diagnosticsVisible && !receiver.statistics.isEmpty {
                Text(receiver.statistics)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("receiver-statistics")
            }

            HStack {
                Text(receiver.program.isOffAir
                     ? "Choose a source to go on air. Press Back to leave the app."
                     : "Press Back to leave the app, or choose Full Screen for the clean feed.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let port = controlServer.listeningPort {
                    let host = controlServer.localAddress ?? "this Apple TV"
                    Text("Companion control: \(host):\(String(port))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-control-address")
                } else if controlServer.isWaitingQuietly {
                    Text("Companion control: waiting for local network…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-control-waiting")
                }
            }
        }
        .padding(48)
        .frame(maxWidth: 1550)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
        .padding(.horizontal, 70)
        .padding(.vertical, 45)
    }

    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text("Connect to an OMT source").font(.title2)
            TextField("omt://192.168.1.10:6400", text: $address)
                .accessibilityIdentifier("manual-source-address")
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { connectManually() }
            Text("Use the source’s TCP port, usually 6400–6600. A Mac hostname such as studio.local also works.")
                .font(.callout).foregroundStyle(.secondary)
            if let manualError {
                Text(manualError).foregroundStyle(.orange)
            }
            HStack(spacing: 24) {
                Button("Connect") { connectManually() }
                    .accessibilityIdentifier("connect-manual")
                Button("Cancel") { receiver.closeManualEntry() }
            }
        }
        .frame(maxWidth: 950)
        .padding(60)
    }

    private func connectManually() {
        do {
            let source = try OMTSource.manual(address: address)
            manualError = nil
            receiver.cut(to: source)
        } catch {
            manualError = error.localizedDescription
        }
    }

    /// `nil` whenever the panel or a modal is visible lets tvOS dismiss
    /// modals or exit to the Home Screen natively.
    private var exitCommandAction: (() -> Void)? {
        guard receiver.presentation == .cleanFeed else { return nil }
        return { receiver.openPanel() }
    }
}

private struct VideoSurface: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.sampleLayer = displayLayer
        return view
    }

    func updateUIView(_ uiView: VideoSurfaceView, context: Context) {
        if uiView.sampleLayer !== displayLayer { uiView.sampleLayer = displayLayer }
    }

    final class VideoSurfaceView: UIView {
        var sampleLayer: AVSampleBufferDisplayLayer? {
            didSet {
                oldValue?.removeFromSuperlayer()
                if let sampleLayer { layer.addSublayer(sampleLayer) }
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sampleLayer?.frame = bounds
            CATransaction.commit()
        }
    }
}
