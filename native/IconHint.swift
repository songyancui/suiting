import SwiftUI

/// Keep hints inside the compact window without moving the controls.
extension View {
    func iconHint(_ text: String, at edge: Alignment = .top) -> some View {
        modifier(IconHint(text: text, edge: edge))
    }
}

private final class HoverState: ObservableObject {
    @Published var visible = false
    private var pending: Task<Void, Never>?

    func hover(_ inside: Bool) {
        pending?.cancel()
        guard inside else { visible = false; return }
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            self?.visible = true
        }
    }
}

private struct IconHint: ViewModifier {
    let text: String
    let edge: Alignment
    @StateObject private var state = HoverState()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onHover(perform: state.hover)
            .onDisappear { state.hover(false) }
            .overlay(alignment: edge) {
                if state.visible {
                    Text(text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                        .padding(.horizontal, 9).frame(height: 24)
                        .background(Color(white: scheme == .dark ? 0.94 : 0.15),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
                        .fixedSize()
                        .offset(y: edge.vertical == .bottom ? 27 : -27)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: state.visible)
    }
}
