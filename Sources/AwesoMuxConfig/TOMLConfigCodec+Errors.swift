import Foundation
import TOML

extension TOMLConfigCodec {
    func normalize(_ error: any Error) -> ConfigLoadError {
        if let tomlError = error as? TOMLDecodingError {
            return normalize(tomlError)
        }

        if let decodingError = error as? DecodingError {
            return normalize(decodingError)
        }

        if let encodingError = error as? TOMLEncodingError {
            return .invalidValue(path: "$", message: encodingError.description)
        }

        return .invalidValue(path: "$", message: String(describing: error))
    }

    private func normalize(_ error: TOMLDecodingError) -> ConfigLoadError {
        switch error {
        case .invalidSyntax(let line, let column, let message):
            return .invalidSyntax(line: line, column: column, message: message)
        case .typeMismatch(let expected, let found, let codingPath):
            return .invalidValue(
                path: pathDescription(codingPath),
                message: "Expected \(expected), found \(found)"
            )
        case .keyNotFound(let key, let availableKeys):
            return .invalidValue(
                path: key.stringValue,
                message: "Required key is missing. Available keys: \(availableKeys.joined(separator: ", "))"
            )
        case .valueNotFound(let type, let codingPath):
            return .invalidValue(
                path: pathDescription(codingPath),
                message: "Expected value of type \(type)"
            )
        case .dataCorrupted(let message, let codingPath):
            return .invalidValue(path: pathDescription(codingPath), message: message)
        case .invalidData(let message):
            return .invalidValue(path: "$", message: message)
        }
    }

    private func normalize(_ error: DecodingError) -> ConfigLoadError {
        switch error {
        case .typeMismatch(let type, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: "Expected \(type): \(context.debugDescription)"
            )
        case .valueNotFound(let type, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: "Expected \(type): \(context.debugDescription)"
            )
        case .keyNotFound(let key, let context):
            return .invalidValue(
                path: pathDescription(context.codingPath + [key]),
                message: context.debugDescription
            )
        case .dataCorrupted(let context):
            return .invalidValue(
                path: pathDescription(context.codingPath),
                message: context.debugDescription
            )
        @unknown default:
            return .invalidValue(path: "$", message: String(describing: error))
        }
    }

    private func pathDescription(_ codingPath: [any CodingKey]) -> String {
        guard !codingPath.isEmpty else {
            return "$"
        }

        return codingPath.map { key in
            if let intValue = key.intValue {
                return "[\(intValue)]"
            }
            return key.stringValue
        }
        .joined(separator: ".")
    }
}
