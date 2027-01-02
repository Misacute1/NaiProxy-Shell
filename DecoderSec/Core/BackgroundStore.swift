//
//  BackgroundStore.swift
//  DecoderSec
//
//  User-chosen home background wallpaper (UI only).
//

import Combine
import Foundation
import UIKit

final class BackgroundStore: ObservableObject {
    static let shared = BackgroundStore()

    @Published private(set) var image: UIImage?

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("custom-background.jpg")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL) {
            image = UIImage(data: data)
        }
    }

    func setImage(from data: Data) {
        guard let ui = UIImage(data: data) else { return }
        let maxSide: CGFloat = 1600
        let scale = min(1, maxSide / max(ui.size.width, ui.size.height))
        let size = CGSize(width: ui.size.width * scale, height: ui.size.height * scale)
        // size is in points; default renderer scale is the screen scale
        // (3x), which turned a 1600pt cap into a ~4800px bitmap.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let resized = renderer.image { _ in ui.draw(in: CGRect(origin: .zero, size: size)) }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return }
        try? jpeg.write(to: fileURL, options: .atomic)
        image = resized
        PaletteStore.shared.wallpaperChanged()
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
        image = nil
        PaletteStore.shared.wallpaperChanged()
    }
}
