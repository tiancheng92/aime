/// Shared deterministic fixtures for the engine regression and performance probes.
enum TypoCases {
    static func generate() -> (pairs: [(String, String)], errors: [(String, String)]) {
        let pairs = [
            ("nihao", "你好"), ("zhongguo", "中国"), ("shurufa", "输入法"), ("shijie", "世界"),
            ("pengyou", "朋友"), ("mingtian", "明天"), ("gengxin", "更新"), ("fuwuqi", "服务器"),
            ("shujuku", "数据库"), ("peizhi", "配置"), ("kaifa", "开发"), ("wangluo", "网络"),
            ("xiazai", "下载"), ("denglu", "登录"), ("zhanghao", "账号"), ("yingyong", "应用"),
            ("jiankong", "监控"), ("gongneng", "功能"), ("banben", "版本"), ("jintian", "今天")
        ]
        var adjacent = [Character: [Character]]()
        for row in ["qwertyuiop", "asdfghjkl", "zxcvbnm"] {
            for (a, b) in zip(row, row.dropFirst()) {
                adjacent[a, default: []].append(b)
                adjacent[b, default: []].append(a)
            }
        }
        var errors = [(String, String)]()
        for (code, term) in pairs {
            let chars = Array(code)
            var variants = Set<String>()
            for i in chars.indices {
                let left = String(chars[..<i]), right = String(chars[(i + 1)...])
                variants.insert(left + right)
                variants.insert(left + String(repeating: String(chars[i]), count: 2) + right)
                for key in adjacent[chars[i]] ?? [] { variants.insert(left + String(key) + right) }
                if i + 1 < chars.count, chars[i] != chars[i + 1] {
                    var swapped = chars
                    swapped.swapAt(i, i + 1)
                    variants.insert(String(swapped))
                }
            }
            errors += variants.sorted().map { ($0, term) }
        }
        precondition(errors.count == 634)
        return (pairs, errors)
    }
}
