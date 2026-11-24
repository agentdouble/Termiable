import Foundation

public enum BrowserTools {
    public static let instructions = "Use these tools for this Mimpli agent's browser tabs. In a local workspace these are the same Chrome tabs shown inside Mimpli. Other agents' tabs are inaccessible through this connection. Read a page to get fresh element refs before interacting. Prefer click and fill by ref to keyboard traversal. A browser_key acknowledgement confirms dispatch only. Read the page to verify the focused element or other expected change. If a keyboard sequence makes no progress, use a page element or report the blocker instead of repeating it. Calls work in the background. Cookies are shared within the dedicated agent profile. Use browser_accounts and browser_login for explicitly authorized Password for Agents accounts in the embedded browser; credentials never appear in tool results. Protected clicks and fills mark their tab for a one-use user decision in Mimpli. A navigation_approval_required result means the user must open the tab and choose Ouvrir ce site. Do not resubmit login. Read the tab before retrying a timed-out action. Handle other sign-ins and sensitive fields with the user."

    public static var definitions: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], _ required: [String] = [], readOnly: Bool = false) -> [String: Any] {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
             "annotations": ["readOnlyHint": readOnly, "openWorldHint": true]]
        }
        let tab: [String: Any] = ["type": "string", "description": "Tab id returned by browser_tabs or browser_open."]
        let ref: [String: Any] = ["type": "string", "description": "Element ref from the latest browser_read for this tab."]
        let url: [String: Any] = ["type": "string", "description": "An http or https URL, or about:blank."]
        return [
            tool("browser_accounts", "List opaque references for accounts explicitly authorized in the native Password for Agents panel.", readOnly: true),
            tool("browser_login", "Submit an authorized account in this owned tab at its exact saved origin. Never returns credentials. First call browser_accounts, then open the account origin and call this tool. A submitted form is not proof of successful login.", ["tab": tab, "account": ["type": "string"]], ["tab", "account"]),
            tool("browser_tabs", "List only this agent's tabs.", readOnly: true),
            tool("browser_open", "Open a Chrome tab attached to this agent, in the background.", ["url": url], ["url"]),
            tool("browser_read", "Read visible text and interactive elements, including which element is focused. References expire after navigation or another read. Cross-origin frame contents are not included.", ["tab": tab], ["tab"], readOnly: true),
            tool("browser_click", "Click an element using Chrome's page input, without moving the Mac mouse. Read the page again afterwards.", ["tab": tab, "ref": ref], ["tab", "ref"]),
            tool("browser_fill", "Fill an input, textarea, select or editable element. Read the page again afterwards.", ["tab": tab, "ref": ref, "value": ["type": "string"]], ["tab", "ref", "value"]),
            tool("browser_key", "Send a key to the page. Read the tab to verify the effect and use element refs when available. Repeating keys without a change will not help.", ["tab": tab, "key": ["type": "string", "enum": ["Enter", "Tab", "Escape", "Backspace", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown"]]], ["tab", "key"]),
            tool("browser_scroll", "Scroll the page without using the Mac mouse.", ["tab": tab, "direction": ["type": "string", "enum": ["up", "down", "left", "right"]]], ["tab", "direction"]),
            tool("browser_screenshot", "Capture this tab's viewport without activating Chrome.", ["tab": tab], ["tab"], readOnly: true),
            tool("browser_navigate", "Navigate this agent's tab to a URL.", ["tab": tab, "url": url], ["tab", "url"]),
            tool("browser_close", "Close only this agent's tab.", ["tab": tab], ["tab"]),
            tool("browser_dialog", "Accept or dismiss a JavaScript dialog in this agent's tab.", ["tab": tab, "accept": ["type": "boolean"]], ["tab", "accept"]),
        ]
    }

    public static func validate(tool: String, arguments: [String: Any]) throws {
        guard let definition = definitions.first(where: { $0["name"] as? String == tool }),
              let schema = definition["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: [String: Any]] else { throw BrowserFailure("Unknown browser tool.") }
        for required in schema["required"] as? [String] ?? [] where arguments[required] == nil { throw BrowserFailure("Missing \(required).") }
        for (key, value) in arguments {
            guard let property = properties[key] else { throw BrowserFailure("Unexpected browser argument: \(key).") }
            if property["type"] as? String == "string", !(value is String) { throw BrowserFailure("\(key) must be a string.") }
            if property["type"] as? String == "boolean", !(value is Bool) { throw BrowserFailure("\(key) must be a boolean.") }
            if let choices = property["enum"] as? [String], !choices.contains(value as? String ?? "") { throw BrowserFailure("Unsupported \(key).") }
        }
    }

    public static func validateURL(_ value: String) throws {
        if value == "about:blank" { return }
        guard value.count <= 8192, let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            throw BrowserFailure("Use an http or https URL, or about:blank.")
        }
    }

    public static func text(_ value: Any) throws -> [String: Any] {
        ["content": [["type": "text", "text": try BrowserJSON.string(value)]]]
    }

    public static func failure(_ error: Error) -> [String: Any] {
        ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]]
    }
}
