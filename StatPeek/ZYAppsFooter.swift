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

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 13) {
                signature
                if !Self.name.isEmpty || !Self.version.isEmpty {
                    Rectangle()
                        .fill(Color.primary.opacity(contrast == .increased ? 0.35 : 0.14))
                        .frame(width: 1, height: 26)
                    details(alignment: .leading)
                }
            }
            .fixedSize()

            // Keep larger accessibility text and long localized names fully readable.
            VStack(spacing: 8) {
                signature
                details(alignment: .center)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textCase(nil)
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
        .padding(.bottom, 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: ["ZY Apps", Self.name].filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityValue(Text(verbatim: Self.version))
    }

    private var signature: some View {
        Image(decorative: "ZYAppsSignature")
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 112, maxHeight: 29)
            .saturation(contrast == .increased ? 1 : 0.72)
            .opacity(contrast == .increased ? 1 : 0.78)
    }

    private func details(alignment: HorizontalAlignment) -> some View {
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
