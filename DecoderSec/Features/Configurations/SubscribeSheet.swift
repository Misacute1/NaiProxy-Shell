//
//  SubscribeSheet.swift
//  DecoderSec
//
//  Modern subscribe UI: https URLs, happ://crypt…, and share links.
//

import SwiftUI
import UIKit

struct SubscribeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var deepLinks: DeepLinkCenter
    @State private var raw = ""
    @State private var localError: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 20) {
                Text(String(localized: "Paste a subscription URL, happ://crypt… link, or vless:// node."))
                    .font(Brand.Font.body(15))
                    .foregroundStyle(Brand.Color.secondaryText)

                TextField(String(localized: "https://… or happ://crypt5/…"), text: $raw)
                    .font(Brand.Font.mono(13))
                    .foregroundStyle(Brand.Color.primaryText)
                    .padding(14)
                    // Keep long links clear of the trailing clear button.
                    .padding(.trailing, raw.isEmpty ? 0 : 28)
                    .brandPanel(cornerRadius: 12)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .overlay(alignment: .trailing) {
                        if !raw.isEmpty {
                            Button { raw = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Brand.Color.secondaryText)
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 12)
                            .accessibilityLabel("清空")
                        }
                    }

                Button {
                    if let pasted = UIPasteboard.general.string {
                        raw = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        localError = nil
                    }
                } label: {
                    Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                        .font(Brand.Font.callout(14))
                        .foregroundStyle(Brand.Color.neon)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Brand.Color.neon.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(Brand.Color.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)

                if let localError {
                    Text(localError)
                        .font(Brand.Font.callout(13))
                        .foregroundStyle(Brand.Color.danger)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(Brand.Color.void.ignoresSafeArea())
            .navigationTitle("添加订阅")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(
                leading: Button("取消") { dismiss() }.disabled(deepLinks.isBusy),
                trailing: Button("导入") {
                    Task { await submit() }
                }
                .disabled(raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || deepLinks.isBusy)
            )
            .overlay {
                if deepLinks.isBusy {
                    ProgressView()
                        .tint(Brand.Color.neon)
                        .padding(20)
                        .background(Brand.Color.surface.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .onAppear { focused = true }
        }
        .brandTheme()
        .navigationViewStyle(.stack)
    }

    @MainActor
    private func submit() async {
        localError = nil
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.parse(trimmed) else {
            localError = String(localized: "Unrecognized link. Use https://, happ://crypt…, or a share link.")
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "http" || scheme == "https" {
            await deepLinks.perform(.addSubscription(url))
        } else {
            await deepLinks.handleAsync(url)
        }
        if let err = deepLinks.lastError {
            // Single error outlet: the root view also alerts on
            // lastError, so showing it here too popped it twice.
            localError = err
            deepLinks.lastError = nil
            return
        }
        dismiss()
    }

    static func parse(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Pasted text often carries a label glued to the link with
        // no space ("订阅:https://…。"): locate ://, walk back over
        // scheme letters, then cut at whitespace and strip trailing
        // sentence punctuation instead of rejecting the paste.
        if let sep = trimmed.range(of: "://") {
            var start = sep.lowerBound
            while start > trimmed.startIndex {
                let prev = trimmed.index(before: start)
                let c = trimmed[prev]
                guard c.isASCII, c.isLetter || c.isNumber || c == "+" || c == "-" || c == "." else { break }
                start = prev
            }
            var token = String(trimmed[start...])
            // Only cut trailing prose when a label preceded the link;
            // a bare share link may carry spaces in its #name fragment.
            if start != trimmed.startIndex,
               let cut = token.firstIndex(where: { $0.isWhitespace }) {
                token = String(token[..<cut])
            }
            trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"<>，。；;、）)】]」』"))
        }
        guard !trimmed.isEmpty else { return nil }
        // Fallback for links with spaces/non-ASCII names: encode only
        // illegal chars. urlFragmentAllowed alone encodes "#" (node
        // name fragment) and "[]" (IPv6 host), breaking both.
        var allowed = CharacterSet.urlFragmentAllowed
        allowed.insert(charactersIn: "#[]")
        let url = URL(string: trimmed)
            ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        if HappDeepLink.aliasSchemes.contains(scheme) { return url }
        if HappDeepLink.shareSchemes.contains(scheme) { return url }
        return nil
    }
}
