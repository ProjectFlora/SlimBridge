//
// The native test API of the conformance suite (conformance/README.md,
// "Native test API"), registered on the Apple adapter under test.
//

import Foundation
@_spi(Conformance) @testable import SlimBridge

/// Registers the `conformance` module on a ``Bridge``, and allows it for the
/// runner page's origin only.
///
/// Every method checks its params as the README's table says; params that
/// do not follow it are answered with -32602 (Invalid params).
/// `conformance.events` is not registered: the Apple adapter has no native
/// event listener, so the harness does not offer the `nativeEvents`
/// capability.
enum ConformanceNative {
    /// The module every method of the native test API belongs to.
    static let module = "conformance"

    /// The default timeout of `conformance.callJs`, in milliseconds.
    static let defaultCallTimeoutMs = 5000

    @MainActor
    static func register(on bridge: Bridge, allowedOrigin: String) throws {
        try bridge.setAllowedOrigins(.origins([allowedOrigin]), forModule: module)
        // `conformance.emit` and `conformance.callJs` deliver native → JS
        // messages to the runner page, which is delivered to only when its
        // origin is on the delivery allowlist (spec §12.1).
        try bridge.setDeliveryAllowedOrigins(.origins([allowedOrigin]))

        try bridge.register("conformance.echo") { (params: JSONValue) async throws -> JSONValue in
            // An absent `params` already arrives as `{}` (spec §4).
            params
        }

        try bridge.register("conformance.fail") { (params: JSONValue) async throws -> JSONValue in
            let members = try objectMembers(params, allowed: ["code", "message", "data"])
            guard let code = int32(members["code"]) else {
                throw invalidParams("code must be a 32-bit integer")
            }
            guard case .string(let message)? = members["message"] else {
                throw invalidParams("message must be a string")
            }
            // `.some(.null)` keeps an explicit `"data": null`; `nil` sends no
            // `data` member.
            throw BridgeError(code: code, message: message, data: members["data"])
        }

        try bridge.register("conformance.emit") { [weak bridge] (params: JSONValue) async throws -> JSONValue in
            let members = try objectMembers(params, allowed: ["event", "data"])
            guard case .string(let event)? = members["event"],
                  ProtocolRules.isValidName(event),
                  !event.hasPrefix(ProtocolRules.reservedPrefix) else {
                throw invalidParams("event must be a valid name")
            }
            guard let bridge else { throw notConnected() }
            // The event is queued (or handed to WebKit) before the handler
            // returns, so it reaches the page before the response.
            try await bridge.emit(event, data: members["data"])
            return .null
        }

        try bridge.register("conformance.callJs") { [weak bridge] (params: JSONValue) async throws -> JSONValue in
            let members = try objectMembers(params, allowed: ["method", "params", "timeoutMs"])
            guard case .string(let method)? = members["method"], ProtocolRules.isValidName(method) else {
                throw invalidParams("method must be a valid name")
            }
            let callParams = members["params"]
            if let callParams {
                guard case .object = callParams else {
                    throw invalidParams("params must be an object")
                }
            }
            var timeoutMs = defaultCallTimeoutMs
            if let value = members["timeoutMs"] {
                guard let timeout = int32(value), timeout > 0 else {
                    throw invalidParams("timeoutMs must be a positive integer")
                }
                timeoutMs = Int(timeout)
            }
            guard let bridge else { throw notConnected() }
            do {
                let result: JSONValue = try await bridge.call(method, params: callParams, timeout: .milliseconds(timeoutMs))
                return ["result": result]
            } catch let error as BridgeError {
                // The call's failure is the result, so that the case sees
                // what the native side received.
                var object: [JSONValue.Key: JSONValue] = [
                    "code": .number(String(error.code)),
                    "message": .string(error.message),
                ]
                if let data = error.data {
                    object["data"] = data
                }
                return ["error": .object(object)]
            } catch is BridgeValidationError {
                // The adapter refuses a name the page could not register
                // either, such as one in the reserved `slimbridge` module.
                throw invalidParams("method must be a name the adapter can call")
            }
        }

        try bridge.register("conformance.slowReply") { (params: JSONValue) async throws -> JSONValue in
            let members = try objectMembers(params, allowed: ["delayMs", "result"])
            guard let delayMs = int32(members["delayMs"]), delayMs >= 0 else {
                throw invalidParams("delayMs must be a non-negative integer")
            }
            // Sleeping suspends only this handler: other messages are
            // handled meanwhile.
            try await Task.sleep(for: .milliseconds(Int(delayMs)))
            return members["result"] ?? .null
        }
    }

    /// The members of `params`, which may only have the `allowed` names.
    private static func objectMembers(_ params: JSONValue, allowed: Set<String>) throws -> [String: JSONValue] {
        guard case .object(let object) = params else {
            throw invalidParams("params must be an object")
        }
        var members: [String: JSONValue] = [:]
        for (key, value) in object {
            // Compare the exact code units: a name with a lone surrogate, or
            // one canonically equivalent to an allowed name, is unknown.
            guard allowed.contains(where: { JSONValue.Key($0) == key }) else {
                throw invalidParams("unknown parameter \(key.name)")
            }
            members[key.name] = value
        }
        return members
    }

    /// The value of a JSON number that is an integer in the `Int32` range,
    /// as `Number.isInteger` sees it (`1.0` is 1), or `nil`.
    private static func int32(_ value: JSONValue?) -> Int32? {
        guard case .number(let text)? = value else { return nil }
        return JSONValue.exactInt32(text)
    }

    private static func invalidParams(_ detail: String) -> BridgeError {
        BridgeError(code: ErrorCode.invalidParams, message: "Invalid params: \(detail)")
    }

    private static func notConnected() -> BridgeError {
        BridgeError(code: ErrorCode.notConnected, message: "Not connected: the bridge is gone")
    }
}
