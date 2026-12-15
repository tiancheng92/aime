import Foundation

@main
struct BrowserFocusCheck {
    static func main() {
        precondition(InputFocus.pollInterval(idle: 0, browser: false, confirmed: true) == 0.45)
        precondition(InputFocus.pollInterval(idle: 20, browser: true, confirmed: true) == 0.45)
        precondition(InputFocus.pollInterval(idle: 20, browser: false, confirmed: false) == 0.45)
        let idleRate = InputFocus.pollInterval(idle: 20, browser: false, confirmed: true)
        precondition(idleRate > 0.45 && idleRate < 0.85)
        let viewer: [String: Any] = ["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.html"]]
        let editor: [String: Any] = ["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["html"]]
        precondition(InputFocus.browserCandidate(http: true, https: true, documents: []))
        precondition(InputFocus.browserCandidate(http: false, https: true, documents: [viewer]))
        precondition(!InputFocus.browserCandidate(http: false, https: false, documents: [viewer]))
        precondition(!InputFocus.browserCandidate(http: true, https: false, documents: [editor]))
        precondition(!InputFocus.browserCandidate(http: false, https: true, documents: []))
        var documentReads = 0
        func documents() -> [[String: Any]] { documentReads += 1; return [viewer] }
        precondition(InputFocus.browserCandidate(http: true, https: true, documents: documents()) && documentReads == 0)
        precondition(InputFocus.browserCandidate(http: true, https: false, documents: documents()) && documentReads == 1)
        let toolbar = ["AXTextField", "AXToolbar", "AXWindow"]
        let safari = "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", chrome = ["OmniboxViewViews"]
        precondition(InputFocus.isAddressBar(identifier: safari, classes: [], roles: toolbar))
        precondition(InputFocus.isAddressBar(identifier: nil, classes: chrome, roles: toolbar))
        precondition(InputFocus.isAddressBar(identifier: nil, domID: "urlbar-input", classes: [],
                                               roles: ["AXComboBox", "AXToolbar", "AXWindow"]))
        precondition(InputFocus.isAddressBar(identifier: "urlbar-input", classes: [], roles: toolbar))
        precondition(!InputFocus.isAddressBar(identifier: nil, classes: [], roles: toolbar))
        precondition(!InputFocus.isAddressBar(identifier: "findbar-textbox", classes: ["searchbar-textbox"], roles: toolbar))
        precondition(!InputFocus.isAddressBar(identifier: nil, domID: "urlbar-input", classes: ["urlbar-input"],
                                                roles: ["AXTextField", "AXToolbar", "AXWebArea", "AXWindow"]))
        precondition(!InputFocus.isAddressBar(identifier: nil, classes: chrome, roles: ["AXButton", "AXToolbar", "AXWindow"]))
        precondition(!InputFocus.isAddressBar(identifier: safari, classes: chrome, roles: ["AXTextField", "AXWebArea"] + toolbar))

        // In production each of these metadata reads is a synchronous AX message.
        var reads: [String] = []
        func metadata<T>(_ name: String, _ result: T) -> T { reads.append(name); return result }
        func addressBar(_ id: String?, _ classes: [String], _ roles: [String]) -> Bool {
            reads.removeAll()
            return InputFocus.isAddressBar(identifier: metadata("id", id), domID: metadata("dom", "urlbar-input"),
                                           classes: metadata("classes", classes), roles: roles)
        }
        precondition(!addressBar(safari, chrome, ["AXButton", "AXToolbar", "AXWindow"]) && reads.isEmpty)
        precondition(!addressBar(safari, chrome, toolbar + ["AXWebArea"]) && reads.isEmpty)
        precondition(addressBar(safari, [], toolbar) && reads == ["id"])
        precondition(addressBar(nil, chrome, toolbar) && reads == ["id", "classes"])
        precondition(addressBar(nil, [], toolbar) && reads == ["id", "classes", "dom"])

        let embedded = "https://frame.example/inside"
        precondition(InputFocus.pageContext(windowDocument: "HTTPS://DOCS.Example:8443/account?q=private#fragment",
                                             reachedWindow: true, webAreaURL: embedded) == .page("docs.example"))
        precondition(InputFocus.pageContext(windowDocument: nil, reachedWindow: false, webAreaURL: embedded) == .unknown)
        precondition(InputFocus.pageContext(windowDocument: nil, reachedWindow: true, webAreaURL: "https://page.example/") == .page("page.example"))
        for local in ["chrome://settings", "about:blank", "file:///tmp/test", "text being typed"] {
            precondition(InputFocus.pageContext(windowDocument: local, reachedWindow: true, webAreaURL: embedded) == .unknown)
        }
        print("浏览器支持范围、原生地址栏、网页输入框、HTTP 域名、嵌套页面和内部网址过滤通过。")
    }
}
