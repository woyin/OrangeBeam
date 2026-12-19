import CoreGraphics
import Darwin
import Foundation
import OrangeBeamCore

/// Hides the system pointer while a remote effect stands in for it.
///
/// A background (accessory) app may only hide the cursor after setting the
/// private WindowServer connection property "SetsCursorInBackground", which
/// presentation and cursor utilities commonly use. The SkyLight symbols are
/// resolved with `dlsym` (CoreGraphics re-exports them) so a future OS that
/// drops them only degrades to a visible pointer instead of failing to link.
final class CursorHider {
    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFn = @convention(c) (
        Int32, Int32, UnsafeRawPointer?, UnsafeRawPointer?
    ) -> Int32

    private static let connectionFunctions: (CGSMainConnectionIDFn, CGSSetConnectionPropertyFn)? = {
        let paths = [
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        ]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY) else { continue }
            if let mainSymbol = dlsym(handle, "CGSMainConnectionID"),
               let propertySymbol = dlsym(handle, "CGSSetConnectionProperty") {
                let mainConnectionID = unsafeBitCast(mainSymbol, to: CGSMainConnectionIDFn.self)
                let setConnectionProperty = unsafeBitCast(
                    propertySymbol, to: CGSSetConnectionPropertyFn.self
                )
                return (mainConnectionID, setConnectionProperty)
            }
        }
        return nil
    }()

    /// None until first needed; then whether background hiding is allowed.
    private var allowed: Bool?
    private var hidden = false

    private func backgroundHidingAllowed() -> Bool {
        if let allowed { return allowed }
        var result = false
        if let (mainConnectionID, setConnectionProperty) = Self.connectionFunctions {
            let connection = mainConnectionID()
            let key = NSString(string: "SetsCursorInBackground")
            let value = NSNumber(value: true)
            let status = setConnectionProperty(
                connection,
                connection,
                Unmanaged.passUnretained(key).toOpaque(),
                Unmanaged.passUnretained(value).toOpaque()
            )
            if status == 0 {
                result = true
            } else {
                logStandardError(
                    "CURSOR background hiding unavailable (CGSSetConnectionProperty=\(status)); pointer stays visible"
                )
            }
        } else {
            logStandardError(
                "CURSOR background hiding unavailable (CGS symbols not found); pointer stays visible"
            )
        }
        allowed = result
        return result
    }

    /// Hide or show; calls are balanced so the system hide count never drifts.
    func setHidden(_ hide: Bool) {
        if hide == hidden || (hide && !backgroundHidingAllowed()) {
            return
        }
        let display = CGMainDisplayID()
        let status = hide ? CGDisplayHideCursor(display) : CGDisplayShowCursor(display)
        if status == .success {
            hidden = hide
        } else {
            logStandardError(
                "CURSOR \(hide ? "hide" : "show") failed: \(status.rawValue)"
            )
        }
    }

    deinit {
        setHidden(false)
    }
}
