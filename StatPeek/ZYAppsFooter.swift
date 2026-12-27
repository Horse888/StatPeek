import SwiftUI

struct ZYAppsFooter: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private static func metadata(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty else { return nil }
        return value
    }

    private static let name = metadata("CFBundleDisplayName") ?? metadata("CFBundleName") ?? ""
    private static let version = metadata("CFBundleShortVersionString").map { "v\($0)" } ?? ""

    private var nameColor: Color {
        if contrast == .increased { return .primary }
        return scheme == .dark
            ? Color(red: 0.72, green: 0.70, blue: 0.77)
            : Color(red: 0.35, green: 0.33, blue: 0.41)
    }

    private var versionColor: Color {
        if contrast == .increased { return .primary }
        return scheme == .dark
            ? Color(red: 0.58, green: 0.61, blue: 0.66)
            : Color(red: 0.41, green: 0.43, blue: 0.48)
    }

    #if ZY_APPS_FOOTER_COMPARISON
    @State private var showOriginal = true
    #else
    private var showOriginal: Bool { contrast == .increased }
    #endif

    private static let website = URL(string: "https://zyapps.cc/")!

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 13) {
                signature
                if !Self.name.isEmpty || !Self.version.isEmpty {
                    LinearGradient(
                        colors: [.primary.opacity(0), .primary, .primary.opacity(0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .opacity(contrast == .increased ? 0.45 : 0.22)
                    .frame(width: 1, height: 26)
                    details(alignment: .leading)
                }
            }
            .fixedSize()

            // Keep larger accessibility text and long localized names fully readable.
            VStack(spacing: 1) {
                signature
                details(alignment: .center)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textCase(nil)
        .frame(maxWidth: .infinity)
        // Include the link's extra hit area in the existing visual margins.
        .padding(.top, 25)
        .padding(.bottom, 19)
    }

    private var signature: some View {
        Link(destination: Self.website) {
            Image(decorative: "ZYAppsSignature")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 112, maxHeight: 29)
                .saturation(showOriginal ? 1 : 0.72)
                .opacity(showOriginal ? 1 : 0.78)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "ZY Apps"))
        .accessibilityIdentifier("settings.footer.website")
    }

    private func details(alignment: HorizontalAlignment) -> some View {
        #if ZY_APPS_FOOTER_COMPARISON
        Button { showOriginal.toggle() } label: {
            metadataLabel(alignment: alignment)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.footer.compare")
        .accessibilityValue(Text(verbatim: showOriginal ? "原色" : "柔和"))
        #else
        metadataLabel(alignment: alignment)
            .accessibilityElement(children: .combine)
        #endif
    }

    private func metadataLabel(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 1) {
            if !Self.name.isEmpty {
                Text(verbatim: Self.name)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(nameColor)
            }
            if !Self.version.isEmpty {
                Text(verbatim: Self.version)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(versionColor)
            }
        }
    }
}
