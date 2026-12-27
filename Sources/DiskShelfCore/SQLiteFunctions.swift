import Foundation
import SQLite3

func dixLowerFunction(
    _ context: OpaquePointer?,
    _ argc: Int32,
    _ argv: UnsafeMutablePointer<OpaquePointer?>?
) {
    guard let context, let argv, argc == 1 else { return }
    let value = argv[0]
    if sqlite3_value_type(value) == SQLITE_NULL {
        sqlite3_result_null(context)
        return
    }
    guard let cString = sqlite3_value_text(value) else {
        sqlite3_result_null(context)
        return
    }
    let lowered = String(cString: cString).lowercased()
    lowered.withCString { pointer in
        sqlite3_result_text(context, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
}
