import SwiftUI

// MARK: - The wait for an automatic mashup

/// An automatic mashup takes minutes, not a moment: this card says which step is running, shows how far the whole
/// run is, and can be cancelled. Mixr's alert chrome, like the Auto dialog it follows.
struct MashupProgressAlert: View {
    /// 1.0 on a phone; roomier screens pass the layout's alert scale.
    var scale: CGFloat = 1
    /// The running step, e.g. "Finding the beat, song 1 of 2…".
    let line: String
    /// 0...1 over the whole run.
    let fraction: Double
    var onCancel: () -> Void = {}

    static let title = "Making Your Mashup"

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MixrAlertChrome.cornerRadius * scale, style: .continuous)
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 0) {
                VStack(spacing: 5 * scale) {
                    Text(Self.title)
                        .font(.system(size: MixrAlertChrome.titleFontSize * scale, weight: .semibold))
                        .foregroundStyle(MixrColors.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    // Two lines are reserved so the card keeps its height as the steps change.
                    Text(line)
                        .font(.system(size: MixrAlertChrome.messageFontSize * scale, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.74))
                        .multilineTextAlignment(.center)
                        .lineSpacing(1.5)
                        .lineLimit(2, reservesSpace: true)
                    ProgressView(value: min(max(fraction, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .padding(.top, 7 * scale)
                        .animation(.linear(duration: 0.25), value: fraction)
                        .accessibilityLabel("Progress")
                }
                .padding(.horizontal, MixrAlertChrome.horizontalPadding * scale)
                .padding(.top, MixrAlertChrome.messageVerticalPadding * scale)
                .padding(.bottom, (MixrAlertChrome.messageVerticalPadding + MixrAlertChrome.titleBottomExtraPadding) * scale)
                .frame(maxWidth: .infinity)

                MixrAlertDivider()
                Button("Cancel", action: onCancel)
                    .buttonStyle(MixrAlertActionPressStyle(kind: .cancel, scale: scale))
                    .frame(height: MixrAlertChrome.actionHeight * scale)
            }
            .frame(width: MixrAlertChrome.alertWidth * scale)
            .fixedSize(horizontal: true, vertical: true)
            .background { MixrAlertChrome.background(cornerRadius: MixrAlertChrome.cornerRadius * scale) }
            .clipShape(shape)
            .partyModeBorder(shape: shape, role: .dialog, lighting: .clockwise, glintOffset: .near)
            .shadow(color: .black.opacity(0.35), radius: 22, x: 0, y: 9)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }
}

#Preview("Mashup Progress") {
    ZStack {
        MixrGradients.backgroundLinear.ignoresSafeArea()
        MashupProgressAlert(line: "Separating vocals and instruments, song 1 of 2…", fraction: 0.22)
    }
    .frame(width: 932, height: 430)
    .preferredColorScheme(.dark)
}
