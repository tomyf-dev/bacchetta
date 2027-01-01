import Foundation

typealias Object = [String: Any]

func flag(_ value: Any?, is expected: Bool) -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
    return number.boolValue == expected
}
