import SwiftUI

/// The app's few design tokens. The stage is a dark monitor surround;
/// panels use the system's materials; selection uses the user's accent;
/// red (tally) is kept for recording and live, as on a camera.
enum Theme {
    static let stage = Color(red: 0x16 / 255, green: 0x17 / 255, blue: 0x1A / 255)
    static let hairline = Color(red: 0x2E / 255, green: 0x30 / 255, blue: 0x36 / 255)
    static let ink = Color(red: 0xE9 / 255, green: 0xEA / 255, blue: 0xEE / 255)
    static let muted = Color(red: 0x8B / 255, green: 0x8E / 255, blue: 0x98 / 255)
    static let tally = Color(red: 1, green: 0x3B / 255, blue: 0x30 / 255)
    /// Resting fill of controls on the panel.
    static let well = Color.white.opacity(0.055)
    static let wellHover = Color.white.opacity(0.09)

    // Type scale (pt).
    static let caption: CGFloat = 11
    static let body: CGFloat = 13
    static let heading: CGFloat = 15
    static let title: CGFloat = 22

    static let inspectorWidth: CGFloat = 320
}

extension View {
    /// Moves and fades happen at once with Reduce Motion on (set per window:
    /// it covers every animation inside).
    func respectsReduceMotion() -> some View { modifier(ReduceMotion()) }
}

private struct ReduceMotion: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transaction { t in
            guard reduceMotion else { return }
            t.animation = nil
            t.disablesAnimations = true
        }
    }
}

extension Binding {
    /// An item of a list, found by its ID each time: SwiftUI may still ask
    /// for a row's value after the item was deleted, which an index into the
    /// list doesn't survive.
    func item<Item: Identifiable>(_ item: Item) -> Binding<Item> where Value == [Item] {
        Binding<Item>(get: { wrappedValue.first { $0.id == item.id } ?? item }, set: { new in
            guard let i = wrappedValue.firstIndex(where: { $0.id == item.id }) else { return }
            wrappedValue[i] = new
        })
    }
}

/// A row of icon tabs at the top of an inspector, with the name of the
/// current one beside them.
struct InspectorTabBar<Tab: Hashable & CaseIterable & Identifiable>: View where Tab.AllCases: RandomAccessCollection {
    @Binding var selection: Tab
    let symbol: (Tab) -> String
    let name: (Tab) -> String
    @Namespace private var marker

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases) { tab in
                let on = tab == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { selection = tab }
                } label: {
                    Image(systemName: symbol(tab))
                        .font(.system(size: 13, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Theme.ink : Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.white.opacity(0.1))
                                    .matchedGeometryEffect(id: "tab", in: marker)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(name(tab))
                .accessibilityLabel(name(tab))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// The recorder's inspector pages.
enum RecorderTab: String, CaseIterable, Identifiable {
    case scene, camera, style, layers, live
    var id: String { rawValue }
    var name: String {
        switch self {
        case .scene: "Scene"
        case .camera: "Camera"
        case .style: "Style"
        case .layers: "Layers"
        case .live: "Live"
        }
    }
    var symbol: String {
        switch self {
        case .scene: "rectangle.3.group"
        case .camera: "video"
        case .style: "paintpalette"
        case .layers: "square.3.layers.3d"
        case .live: "dot.radiowaves.left.and.right"
        }
    }
}
