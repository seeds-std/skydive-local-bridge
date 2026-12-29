import AppKit
import ApplicationServices
import Security

struct Mac: Desktop {
    typealias Item = AXUIElement
    static let bundle = "com.openai.sky.dive"
    static let requirement = """
        anchor apple generic and identifier "\(bundle)" and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = "2DC432GLL2"
        """
    var trusted: Bool { AXIsProcessTrusted() }

    func signedPID() throws -> pid_t {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle)
        guard let app = running.first else { throw Failure.not_running }
        guard running.count == 1 else { throw Failure.multiple_instances }
        let pid = app.processIdentifier
        var requirement: SecRequirement?
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard pid > 0, app.bundleIdentifier == Self.bundle,
              SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement) == 0,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == 0, let code,
              SecCodeCheckValidity(code, .noNetworkAccess, requirement) == 0,
              !app.isTerminated else { throw Failure.unverified_app }
        return pid
    }

    func frontmost(_ pid: pid_t) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == pid && front.bundleIdentifier == Self.bundle
            && !front.isHidden && !front.isTerminated
    }

    func application(_ pid: pid_t) -> Item { AXUIElementCreateApplication(pid) }
    func owns(_ pid: pid_t, _ item: Item) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(item, &owner) == .success && owner == pid
    }

    private func attribute(_ item: Item, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success
        else { return nil }
        return value
    }

    func element(_ item: Item, _ name: String) -> Item? {
        guard let value = attribute(item, name), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }
    func text(_ item: Item, _ name: String) -> String? {
        attribute(item, name) as? String
    }
    func flag(_ item: Item, _ name: String) -> Bool? {
        guard let value = attribute(item, name), CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return nil }
        return value as? Bool
    }
    func writable(_ item: Item) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(item, kAXValueAttribute as CFString, &result) == .success
            && result.boolValue
    }
    func characterCount(_ item: Item) -> Int? {
        guard let n = attribute(item, kAXNumberOfCharactersAttribute),
              CFGetTypeID(n) == CFNumberGetTypeID() else { return nil }
        return n as? Int
    }
    func setValue(_ item: Item, _ value: String) -> Bool {
        AXUIElementSetAttributeValue(item, kAXValueAttribute as CFString, value as CFString) == .success
    }
}

// No lock file or saved state. Keep this descriptor until this one-shot process exits.
func lockExecutable() throws {
    guard let path = Bundle.main.executableURL?.path,
          open(path, O_RDONLY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC) >= 0 else { throw Failure.busy }
}
