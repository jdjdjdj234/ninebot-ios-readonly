import Foundation

/// Model lookup by the first four characters of the advertised name / SN.
/// Table transcribed from the MIT-licensed NinebotDebug VehicleModelCatalog
/// (see NOTICE.md), plus F90M (SN prefix N9DF, confirmed on the owner's
/// vehicle; DIS board). F90M support here is identification plus BFG
/// battery-capacity calibration only — no firmware plan.
enum VehicleModelCatalog {
    private static let table: [String: [String]] = [
        "2PDE": ["MzMIX 2025"],
        "2PDA": ["MzMAX 2025", "MMAX2 110P"],
        "0WDA": ["MzMIX 2024"],
        "2PDD": ["Mz110"],
        "2VDA": ["MMAX110 Mk2"],
        "1RDA": ["MMAX2 110P"],
        "1RDF": ["MMAX2 110P EVA"],
        "N4DE": ["Dz110P"],
        "N4DI": ["Dz110P Mk2"],
        "1PDB": ["Kz110"],
        "0KDK": ["F2z110 MAX"],
        "0MDA": ["Cz90"],
        "26DA": ["Fz1 60"],
        "36DC": ["FZ330"],
        "36DB": ["Fz3 110"],
        "3QDB": ["Fz5 110"],
        "4LDA": ["Mz3 30"],
        "4LDB": ["Mz3 30闪骑"],
        "2HDC": ["N3 70c"],
        "N9DF": ["F90M"]
    ]

    static func displayName(forAdvertisedName name: String?) -> String? {
        guard let name else { return nil }
        let normalized = name.trimmingCharacters(in: .whitespaces).uppercased()
        guard normalized.count >= 4 else { return nil }
        let code = String(normalized.prefix(4))
        guard let names = table[code], !names.isEmpty else { return nil }
        return names.joined(separator: " / ") + " (" + code + ")"
    }

    static func isKnownSerial(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.trimmingCharacters(in: .whitespaces).uppercased()
        guard normalized.count == 14 || normalized.count == 15 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard normalized.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return false
        }
        return table[String(normalized.prefix(4))] != nil
    }

    /// Same candidate rule as the Android app, plus a manual override in the
    /// UI because some models may be missing from the table.
    static func isVehicleCandidate(advertisedName: String?) -> Bool {
        guard let advertisedName, !advertisedName.isEmpty else { return false }
        if advertisedName.hasPrefix("NBNavi") { return false }
        if isKnownSerial(advertisedName) { return true }
        let normalized = advertisedName.uppercased()
        return normalized.count == 14 && normalized.hasPrefix("0W")
    }
}
