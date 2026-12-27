import AppKit
import SwiftUI

/// Optional, bundled presentation only. No payment SDK, network request, account or receipt state.
enum DonationResources {
    private struct Configuration: Decodable { let weChatQRCodeFile: String }
    static func qrCodeURL(in directory: URL) -> URL? {
        let config = directory.appendingPathComponent("Donation.plist")
        guard let bytes = try? Data(contentsOf: config), bytes.count <= 16_384,
              let value = try? PropertyListDecoder().decode(Configuration.self, from: bytes),
              value.weChatQRCodeFile.range(of: #"^[A-Za-z0-9_-]+\.(png|jpg|jpeg)$"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let file = directory.appendingPathComponent(value.weChatQRCodeFile)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 5 * 1024 * 1024,
              NSImage(contentsOf: file) != nil else { return nil }
        return file
    }
    static func image(bundle: Bundle = .main) -> NSImage? {
        guard let folder = bundle.resourceURL?.appendingPathComponent("Donation"),
              let file = qrCodeURL(in: folder) else { return nil }
        return NSImage(contentsOf: file)
    }
}

@MainActor
struct DonationDialog: View {
    var onClose: () -> Void
    private let code = DonationResources.image()
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "heart").font(.system(size: 27, weight: .light)).foregroundStyle(.secondary)
            Text(L10n.key("支持开发者")).font(.title2.weight(.semibold))
            Text(L10n.key("谢谢你的支持，让 Keyline 继续变好。")).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 12) {
                Text(L10n.key("微信扫码支持")).fontWeight(.medium)
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(code == nil ? Color.primary.opacity(0.035) : .white)
                    if let code {
                        Image(nsImage: code).interpolation(.none).resizable().scaledToFit().padding(12)
                            .accessibilityLabel(L10n.key("微信收款码"))
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "qrcode").font(.system(size: 32)).foregroundStyle(.tertiary)
                            Text(L10n.key("暂未配置收款码")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.frame(width: 220, height: 220)
            }
            HStack { Spacer(); Button(L10n.key("完成"), action: onClose).keyboardShortcut(.defaultAction) }
        }.padding(28).frame(width: 380)
    }
}
