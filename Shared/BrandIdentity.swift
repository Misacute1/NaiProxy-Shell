//
//  BrandIdentity.swift
//  DecoderSec
//

import Foundation

enum BrandIdentity {
    static let displayName = "˚✧₊+ 𝐍𝐚𝐢 +₊✧˚"
    static let shortName = "NaiProxy"
    static let legalName = "NaiProxy"
    static let tagline = "三内核 · sing-box + mihomo + Xray"

    /// Default IDs used at build time. After ESign remaps the bundle ID,
    /// prefer ``EVCore.Identifier/networkExtension`` which reads the embedded appex.
    static let bundleID = "com.decodersec.app"
    static let networkExtensionID = "com.decodersec.app.PacketTunnel"
}
