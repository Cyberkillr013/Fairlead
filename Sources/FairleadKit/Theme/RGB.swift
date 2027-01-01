import Foundation

/// An opaque sRGB colour, written "#rrggbb".
public struct RGB: Hashable, Sendable {
    public let red: UInt8, green: UInt8, blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) { self.red = red; self.green = green; self.blue = blue }
    public init(_ hex: UInt32) { self.init(red: UInt8(hex >> 16 & 0xFF), green: UInt8(hex >> 8 & 0xFF), blue: UInt8(hex & 0xFF)) }

    /// `nil` for anything but "#" and six hex digits.
    public init?(hex: String) {
        // The digits are checked first, because UInt32 also takes a plus sign.
        guard hex.utf8.count == 7, hex.first == "#", hex.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(value)
    }

    public var hex: String { "#" + [red, green, blue].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() }

    public static let black = RGB(0x000000), white = RGB(0xFFFFFF)

    public func mixed(with other: RGB, by part: Double) -> RGB {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8(min(max((Double(a) + (Double(b) - Double(a)) * part).rounded(), 0), 255)) }
        return RGB(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    // MARK: Contrast, as WCAG 2 defines it

    public var luminance: Double {
        func linear(_ value: UInt8) -> Double {
            let v = Double(value) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// From 1 (the same) to 21 (black and white).
    public func contrast(with other: RGB) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// This colour, moved toward white or black until it can be read on `background`.
    public func readable(on background: RGB, atLeast wanted: Double = 4.5) -> RGB {
        let end: RGB = background.contrast(with: .white) >= background.contrast(with: .black) ? .white : .black
        var part = 0.0, color = self
        while color.contrast(with: background) < wanted, part < 1 {
            part = min(part + 0.04, 1)
            color = mixed(with: end, by: part)
        }
        return color
    }
}
