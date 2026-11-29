import ReplayKit
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var broadcast = BroadcastModel()

    var body: some View {
        ZStack {
            Palette.canvas.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: 24)
                VStack(spacing: 16) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Palette.accentGlyph)
                        .frame(width: 64, height: 64)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Palette.accentTonal)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Palette.accentTonalBorder, lineWidth: 1)
                        )
                        .accessibilityHidden(true)
                    Text("Экран на ПК")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    HStack(spacing: 8) {
                        StatusDot(live: broadcast.capturing)
                        Text(broadcast.capturing ? "Экран транслируется" : "Трансляция выключена")
                            .font(.subheadline)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 24)
                Button(action: broadcast.toggle) {
                    Text(broadcast.capturing ? "Остановить трансляцию" : "Начать трансляцию")
                }
                .buttonStyle(PrimaryButtonStyle())
                // The system picker presents the start and stop sheet. It stays
                // in the hierarchy, invisible, and the button above opens it.
                BroadcastPickerHost(picker: broadcast.picker)
                    .frame(width: 1, height: 1)
                    .opacity(0.02)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }
}

@MainActor
final class BroadcastModel: ObservableObject {
    @Published private(set) var capturing = false
    let picker: RPSystemBroadcastPickerView
    private var observer: NSObjectProtocol?

    init() {
        capturing = UIScreen.main.isCaptured
        picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.showsMicrophoneButton = false
        picker.preferredExtension = Self.extensionIdentifier()
        observer = NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.capturing = UIScreen.main.isCaptured
            }
        }
    }

    func toggle() {
        for case let button as UIButton in picker.subviews {
            button.sendActions(for: .allTouchEvents)
        }
    }

    /// Sideloading renames the bundles, so look up the extension shipped inside the app.
    private static func extensionIdentifier() -> String? {
        guard let folder = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                  at: folder,
                  includingPropertiesForKeys: nil
              )
        else {
            return nil
        }
        return items
            .first { $0.pathExtension == "appex" }
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
    }
}

struct BroadcastPickerHost: UIViewRepresentable {
    let picker: RPSystemBroadcastPickerView

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Palette.accentInk)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(configuration.isPressed ? Palette.accentHover : Palette.accent)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The 8 pt status point of iPhone Mirror: a gradient while live, a ring otherwise.
struct StatusDot: View {
    let live: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if live {
                Circle().fill(
                    LinearGradient(
                        colors: Palette.spark(scheme),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            } else {
                Circle().strokeBorder(Palette.textMuted, lineWidth: 1.5)
            }
        }
        .frame(width: 8, height: 8)
    }
}

/// Colours of the iPhone Mirror design system: Claude Dark and Gemini Light.
enum Palette {
    static let canvas = dynamic(dark: 0x21201C, light: 0xF3F5F8)
    static let textPrimary = dynamic(dark: 0xF0EEE6, light: 0x1B1C1F)
    static let textSecondary = dynamic(dark: 0xB0AEA5, light: 0x5E6470)
    static let textMuted = dynamic(dark: 0x9A988F, light: 0x5D6472)
    static let accent = dynamic(dark: 0xC96442, light: 0x0B57D0)
    static let accentHover = dynamic(dark: 0xD97757, light: 0x0842A0)
    static let accentInk = dynamic(dark: 0xFAF9F5, light: 0xFFFFFF)
    static let accentGlyph = dynamic(dark: 0xD97757, light: 0x0B57D0)
    static let accentTonal = dynamic(dark: 0xD97757, light: 0x0B57D0, darkAlpha: 0.14, lightAlpha: 0.10)
    static let accentTonalBorder = dynamic(dark: 0xD97757, light: 0x0B57D0, darkAlpha: 0.44, lightAlpha: 0.34)

    static func spark(_ scheme: ColorScheme) -> [Color] {
        let stops: [UInt32] = scheme == .dark
            ? [0xE59560, 0xD97757, 0xC96442]
            : [0x1A73E8, 0x6366F1, 0x9333EA]
        return stops.map { Color(UIColor(hex: $0)) }
    }

    private static func dynamic(
        dark: UInt32,
        light: UInt32,
        darkAlpha: CGFloat = 1,
        lightAlpha: CGFloat = 1
    ) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(hex: dark, alpha: darkAlpha)
                : UIColor(hex: light, alpha: lightAlpha)
        })
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: alpha
        )
    }
}
