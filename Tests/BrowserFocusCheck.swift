import Foundation

@main
struct BrowserFocusCheck {
    static func main() {
        let viewer: [String: Any] = ["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.html"]]
        let editor: [String: Any] = ["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["html"]]
        precondition(BrowserFocus.browserCandidate(http: true, https: true, documents: []))
        precondition(BrowserFocus.browserCandidate(http: false, https: true, documents: [viewer]))
        precondition(!BrowserFocus.browserCandidate(http: false, https: false, documents: [viewer]))
        precondition(!BrowserFocus.browserCandidate(http: true, https: false, documents: [editor]))
        precondition(!BrowserFocus.browserCandidate(http: false, https: true, documents: []))
        let toolbar = ["AXTextField", "AXToolbar", "AXWindow"]
        let safari = "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", chrome = ["OmniboxViewViews"]
        precondition(BrowserFocus.isAddressBar(identifier: safari, classes: [], roles: toolbar))
        precondition(BrowserFocus.isAddressBar(identifier: nil, classes: chrome, roles: toolbar))
        precondition(BrowserFocus.isAddressBar(identifier: nil, domID: "urlbar-input", classes: [],
                                               roles: ["AXComboBox", "AXToolbar", "AXWindow"]))
        precondition(BrowserFocus.isAddressBar(identifier: "urlbar-input", classes: [], roles: toolbar))
        precondition(!BrowserFocus.isAddressBar(identifier: nil, classes: [], roles: toolbar))
        precondition(!BrowserFocus.isAddressBar(identifier: "findbar-textbox", classes: ["searchbar-textbox"], roles: toolbar))
        precondition(!BrowserFocus.isAddressBar(identifier: nil, domID: "urlbar-input", classes: ["urlbar-input"],
                                                roles: ["AXTextField", "AXToolbar", "AXWebArea", "AXWindow"]))
        precondition(!BrowserFocus.isAddressBar(identifier: nil, classes: chrome, roles: ["AXButton", "AXToolbar", "AXWindow"]))
        precondition(!BrowserFocus.isAddressBar(identifier: safari, classes: chrome, roles: ["AXTextField", "AXWebArea"] + toolbar))

        let embedded = "https://frame.example/inside"
        precondition(BrowserFocus.pageContext(windowDocument: "HTTPS://DOCS.Example:8443/account?q=private#fragment",
                                             reachedWindow: true, webAreaURL: embedded) == .page("docs.example"))
        precondition(BrowserFocus.pageContext(windowDocument: nil, reachedWindow: false, webAreaURL: embedded) == .unknown)
        precondition(BrowserFocus.pageContext(windowDocument: nil, reachedWindow: true, webAreaURL: "https://page.example/") == .page("page.example"))
        for local in ["chrome://settings", "about:blank", "file:///tmp/test", "text being typed"] {
            precondition(BrowserFocus.pageContext(windowDocument: local, reachedWindow: true, webAreaURL: embedded) == .unknown)
        }
        print("浏览器支持范围、原生地址栏、网页输入框、HTTP 域名、嵌套页面和内部网址过滤通过。")
    }
}
