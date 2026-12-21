import Foundation

// Reject Unicode Cc only. CharacterSet.controlCharacters also includes format
// characters (Cf), such as the zero-width joiner in emoji sequences.
func hasControlCharacters(_ value: String) -> Bool {
    value.unicodeScalars.contains { $0.properties.generalCategory == .control }
}

func validMobileUser(_ id: String) -> Bool {
    !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasControlCharacters(id)
}

func isLowercaseHex(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

func isUUIDv4(_ id: UUID) -> Bool {
    id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2 // Version 4, RFC 4122 variant.
}
