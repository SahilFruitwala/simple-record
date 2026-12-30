import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// Hide parts of the screen for a stretch of time.
struct BlurPanel: View {
    let model: EditorModel

    var body: some View {
        InspectorSection("") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.project.blurRegions.sorted { $0.start < $1.start }) { b in
                    let on = model.selectedBlur == b.id
                    row(b, on: on)
                    if on, let binding = model.blurBinding(b.id) {
                        BlurEditor(blur: binding, playhead: model.sourceTimeAtPlayhead)
                            .padding(.leading, 6)
                    }
                }
                Button { model.addBlur() } label: { Label("Blur From Playhead", systemImage: "plus") }
                    .help("Hides part of the screen for 3 seconds from the playhead")
            }
            .controlSize(.small)
        }
    }

    private func row(_ b: BlurRegion, on: Bool) -> some View {
        let span = "\(timeLabel(b.start)) – \(timeLabel(b.end))"
        return HStack {
            Button { model.selectedBlur = on ? nil : b.id } label: {
                HStack {
                    Image(systemName: "eye.slash").foregroundStyle(.secondary)
                    Text(span).monospacedDigit()
                    Spacer()
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Blur, \(span)")
            .accessibilityAddTraits(on ? .isSelected : [])
            Button { model.removeBlur(b.id) } label: { Image(systemName: "trash") }
                .foregroundStyle(.secondary).help("Delete")
                .accessibilityLabel("Delete the blur, \(span)")
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(on ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct BlurEditor: View {
    @Binding var blur: BlurRegion
    let playhead: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Start Here") { blur.start = min(playhead, blur.end - 0.1) }
                Button("End Here") { blur.end = max(playhead, blur.start + 0.1) }
            }
            LabeledSlider(title: "Left", value: $blur.x, range: 0...1, format: .percent)
            LabeledSlider(title: "Top", value: $blur.y, range: 0...1, format: .percent)
            LabeledSlider(title: "Width", value: $blur.width, range: 0.01...1, format: .percent)
            LabeledSlider(title: "Height", value: $blur.height, range: 0.01...1, format: .percent)
            LabeledSlider(title: "Strength", value: $blur.strength, range: 0...1, format: .percent)
        }
    }
}

/// Make captions from the microphone, show or hide them, style them, and
/// save them as subtitles.
struct CaptionsPanel: View {
    let model: EditorModel

    /// A field may ask once more for a line that Remove or Redo took away.
    private func caption(_ i: Int) -> Binding<String> {
        Binding(get: { model.project.captions.indices.contains(i) ? model.project.captions[i].text : "" }, set: { text in
            guard model.project.captions.indices.contains(i) else { return }
            model.binding(\.captions[i].text, "Edit Caption").wrappedValue = text
        })
    }

    var body: some View {
        if model.project.recording.micTrack != nil {
            InspectorSection("") {
                VStack(alignment: .leading, spacing: 10) {
                    if let p = model.transcribing {
                        ProgressView("Listening on this Mac…", value: p).font(.caption)
                    } else if model.project.captions.isEmpty {
                        Button { model.makeCaptions() } label: { Label("Make Captions", systemImage: "captions.bubble") }
                        Text("Speech is recognised on this Mac; nothing is uploaded.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Toggle("Show captions", isOn: model.binding(\.captionStyle.show, "Show Captions"))
                        LabeledSlider(title: "Size", value: model.binding(\.captionStyle.size, "Caption Size"),
                                      range: 0.03...0.1, format: .percent)
                        LabeledSlider(title: "Height", value: model.binding(\.captionStyle.lift, "Caption Height"),
                                      range: 0.04...0.9, format: .percent)
                        LabeledSlider(title: "Backdrop", value: model.binding(\.captionStyle.band, "Caption Backdrop"),
                                      range: 0...1, format: .percent)
                        HStack {
                            Text("Colour")
                            Spacer()
                            ColorPicker("Caption colour", selection: model.binding(\.captionStyle.color, "Caption Colour").color,
                                        supportsOpacity: false).labelsHidden()
                        }
                        .font(.callout)
                        DisclosureGroup("\(model.project.captions.count) lines") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(model.project.captions.indices, id: \.self) { i in
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(timeLabel(model.project.captions[i].start))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        TextField("Caption", text: caption(i))
                                            .textFieldStyle(.plain)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }
                        .font(.callout)
                        HStack {
                            Button("Save .srt") { model.exportSRT() }
                            Button("Redo") { model.makeCaptions() }
                            Button("Remove", role: .destructive) {
                                model.binding(\.captions, "Remove Captions").wrappedValue = []
                            }
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }
}

/// Music under the recording.
struct MusicControls: View {
    let model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let m = model.project.audio.music {
                HStack {
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                    Text(m.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { model.binding(\.audio.music, "Remove Music").wrappedValue = nil } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove music")
                    .accessibilityLabel("Remove music")
                }
                .font(.callout)
                LabeledSlider(title: "Music", value: Binding(
                    get: { model.project.audio.music?.volume ?? 0.25 },
                    set: { v in model.binding(\.audio.music, "Music Volume").wrappedValue?.volume = v }),
                    range: 0...1, format: .percent)
                Toggle("Loop", isOn: Binding(
                    get: { model.project.audio.music?.loop ?? true },
                    set: { v in model.binding(\.audio.music, "Loop Music").wrappedValue?.loop = v }))
                LabeledSlider(title: "Fade out", value: Binding(
                    get: { model.project.audio.music?.fadeOut ?? 2 },
                    set: { v in model.binding(\.audio.music, "Music Fade").wrappedValue?.fadeOut = v }),
                    range: 0...8, format: .seconds)
            } else {
                Button { model.chooseMusic() } label: { Label("Add Music…", systemImage: "music.note") }
            }
        }
    }
}

func timeLabel(_ s: Double) -> String {
    let t = max(0, s)
    return String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
}
