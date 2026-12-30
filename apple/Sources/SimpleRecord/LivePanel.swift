import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// Live outputs: streaming over RTMP and the replay buffer. Both send what
/// you see in the preview.
struct LivePanel: View {
    @Environment(AppModel.self) private var model
    @State private var showKey = false
    /// The earlier app has a key for this address.
    @State private var earlierKey = false

    private static let presets: [(String, String)] = [
        ("Twitch", "rtmp://live.twitch.tv/app"),
        ("YouTube", "rtmp://a.rtmp.youtube.com/live2"),
        ("Facebook", "rtmps://live-api-s.facebook.com:443/rtmp"),
        ("SRT server", "srt://host:9000"),
    ]

    var body: some View {
        @Bindable var model = model
        InspectorSection("") {
            VStack(alignment: .leading, spacing: 12) {
                stream
                Divider()
                replay
            }
            .controlSize(.small)
        }
        .onAppear(perform: loadKey)
        .onChange(of: model.streamURL) { _, _ in loadKey() }
    }

    private func loadKey() {
        model.loadStreamKey()
        earlierKey = Keychain.hasEarlierKey(for: model.streamURL)
    }

    private func useEarlierKey() {
        let url = model.streamURL
        Task {
            // The address may have changed while macOS was asking.
            if await model.useEarlierKey(for: url) != nil, url == model.streamURL { model.loadStreamKey() }
        }
    }

    @ViewBuilder private var stream: some View {
        streamBody
    }

    @ViewBuilder private var streamBody: some View {
        @Bindable var model = model
        let live = model.streamState != .stopped
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Stream").font(.callout.weight(.medium))
                Spacer()
                status
            }
            HStack(spacing: 6) {
                TextField("rtmp://, rtmps:// or srt://", text: $model.streamURL).textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(Self.presets, id: \.0) { p in Button(p.0) { model.streamURL = p.1 } }
                } label: { Image(systemName: "list.bullet") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("Service presets")
                    .accessibilityLabel("Service presets")
            }
            .disabled(live)
            keyField.disabled(live)
            if earlierKey && model.streamKey.isEmpty {
                EarlierKeyButton(action: useEarlierKey).disabled(live)
            }
            Button {
                model.toggleStreaming()
            } label: {
                Label(live ? "Stop Streaming" : "Go Live", systemImage: live ? "stop.circle.fill" : "dot.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(live ? .red : .accentColor)
            .disabled(!live && model.streamKey.isEmpty && !model.streamURL.lowercased().hasPrefix("srt://"))
            DisclosureGroup("Quality") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Size", selection: $model.streamLongSide) {
                        Text("720p").tag(1280)
                        Text("1080p").tag(1920)
                        Text("1440p").tag(2560)
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Text("Bitrate")
                        Spacer()
                        TextField("", value: $model.streamKbps, format: .number)
                            .accessibilityLabel("Bitrate in kilobits per second")
                            .frame(width: 70).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                        Text("kbps").foregroundStyle(.secondary)
                    }
                    Toggle("Lower it when the network is slow", isOn: $model.autoBitrate)
                        .help("Backs off while the connection can't keep up, then climbs back to the bitrate above")
                    if live && model.autoBitrate {
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                            Text("Sending at \(model.session.liveBitrateNow / 1000) kbps")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Picker("Audio", selection: $model.streamAudioKbps) {
                        ForEach([96, 128, 160, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                    }
                    .disabled(live)
                    Picker("Keyframes every", selection: $model.keyframeSeconds) {
                        Text("1 s").tag(1.0)
                        Text("2 s").tag(2.0)
                        Text("4 s").tag(4.0)
                    }
                    Text("Twitch: up to 6000 kbps, keyframes every 2 s. YouTube 1080p: 4500 to 9000 kbps.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .font(.callout)
            DisclosureGroup("Also stream to (\(model.extraDestinations.filter(\.enabled).count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.extraDestinations) { d in
                        ExtraDestinationRow(destination: $model.extraDestinations.item(d), state: model.extraStates[d.id]) {
                            model.extraDestinations.removeAll { $0.id == d.id }
                        }
                        .disabled(live)
                    }
                    Button("Add Destination", systemImage: "plus") {
                        model.extraDestinations.append(StreamDestination())
                    }
                    .disabled(live)
                    Text("Every destination gets the same picture and sound, from one encode.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .font(.callout)
            Text(model.streamURL.lowercased().hasPrefix("srt://")
                 ? "SRT: add ?passphrase=… to the address to encrypt. The stream ID is kept in your keychain."
                 : "The key is kept in your keychain.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Writes to the keychain only what the user types.
    private var keyField: some View {
        let name = model.streamURL.lowercased().hasPrefix("srt://") ? "Stream ID" : "Stream key"
        let key = Binding(get: { model.streamKey }, set: { model.setStreamKey($0) })
        return HStack(spacing: 6) {
            Group {
                if showKey { TextField(name, text: key) } else { SecureField(name, text: key) }
            }
            .textFieldStyle(.roundedBorder)
            Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(showKey ? "Hide the key" : "Show the key")
                .accessibilityLabel(showKey ? "Hide the key" : "Show the key")
        }
    }

    @ViewBuilder private var status: some View {
        switch model.streamState {
        case .stopped: EmptyView()
        case .connecting: Label("Connecting…", systemImage: "circle.dotted").font(.caption).foregroundStyle(.secondary)
        case .live(let kbps):
            Label(kbps > 0 ? "Live · \(kbps) kbps" : "Live", systemImage: "circle.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(.red)
        case .reconnecting(let why):
            Label("Reconnecting", systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.orange)
                .help(why)
        case .failed(let why):
            Label("Failed", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.yellow)
                .help(why)
        }
    }

    @ViewBuilder private var replay: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $model.replayOn) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Replay buffer").font(.callout.weight(.medium))
                    Text("Keeps the last moments of what you see, even when not recording")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            Picker("Keep", selection: $model.replaySeconds) {
                Text("15 s").tag(15.0)
                Text("30 s").tag(30.0)
                Text("1 min").tag(60.0)
                Text("2 min").tag(120.0)
                Text("5 min").tag(300.0)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Button {
                model.saveReplay()
            } label: {
                Label(model.savingReplay ? "Saving…" : "Save Replay", systemImage: "arrow.counterclockwise.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!model.replayOn || model.savingReplay)
            .help("Save the last \(Int(model.replaySeconds)) seconds as an MP4 (⇧⌘S)")
            if model.replayOn {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let r = model.session.replay
                    Text("\(Int(r.span)) s held · \(ByteCountFormatter.string(fromByteCount: Int64(r.bytes), countStyle: .memory)) in memory")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// One extra destination: its address, key (kept in the keychain), on or
/// off, and how it is doing while live.
struct ExtraDestinationRow: View {
    @Binding var destination: StreamDestination
    var state: RTMPOutput.State?
    var remove: () -> Void
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @State private var earlierKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Toggle("Stream to \(destination.label)", isOn: $destination.enabled).labelsHidden().toggleStyle(.checkbox)
                TextField("rtmp://, rtmps:// or srt://", text: $destination.url).textFieldStyle(.roundedBorder)
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Remove this destination")
                    .accessibilityLabel("Remove \(destination.label)")
            }
            HStack(spacing: 6) {
                SecureField(destination.isSRT ? "Stream ID" : "Stream key", text: typedKey)
                    .textFieldStyle(.roundedBorder)
                if let state { stateLabel(state) }
            }
            if earlierKey && key.isEmpty { EarlierKeyButton(action: useEarlierKey) }
        }
        .onAppear(perform: loadKey)
        .onChange(of: destination.url) { _, _ in loadKey() }
    }

    /// Writes to the keychain only what the user types: a key that couldn't
    /// be read must not be replaced by the empty field.
    private var typedKey: Binding<String> {
        Binding(get: { key }, set: { new in
            guard new != key else { return }
            key = new
            model.saveKey(new, for: destination.url)
        })
    }

    private func loadKey() {
        key = Keychain.get(destination.url) ?? ""
        earlierKey = Keychain.hasEarlierKey(for: destination.url)
    }

    private func useEarlierKey() {
        let url = destination.url
        Task {
            if let found = await model.useEarlierKey(for: url), url == destination.url { key = found }
        }
    }

    @ViewBuilder private func stateLabel(_ s: RTMPOutput.State) -> some View {
        switch s {
        case .live: Image(systemName: "circle.fill").foregroundStyle(.red).help("Live").accessibilityLabel("Live")
        case .connecting, .reconnecting:
            Image(systemName: "circle.dotted").foregroundStyle(.secondary).help("Connecting").accessibilityLabel("Connecting")
        case .failed(let why):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).help(why)
                .accessibilityLabel("Failed: \(why)")
        case .stopped: EmptyView()
        }
    }
}

/// Shown when the earlier app has a key for an address that has none here.
struct EarlierKeyButton: View {
    let action: () -> Void

    var body: some View {
        Button("Use the Stream Key from the Earlier App", action: action)
            .help("macOS asks before it lets SimpleRecord read it. The earlier app keeps its key.")
    }
}
