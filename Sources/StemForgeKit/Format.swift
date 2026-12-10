import Foundation

// Number formatting shared by both windows: a real minus sign, one decimal.

public func dB(_ v: Double?, _ digits: Int = 1, unit: String = "dB") -> String {
    guard let v else { return "—" }
    return String(format: "%.\(digits)f \(unit)", v).replacingOccurrences(of: "-", with: "−")
}

public func pct(_ v: Double?) -> String { v.map { String(format: "%.0f %%", $0) } ?? "—" }

/// "+1.5 dB", "−3.0 dB", "0.0 dB".
public func dB(_ v: Double?, signed: Bool, _ digits: Int = 1, unit: String = "dB") -> String {
    guard let v else { return "—" }
    let s = dB(v, digits, unit: unit)
    return signed && v > 0.5 * pow(10, -Double(digits)) ? "+" + s : s
}
