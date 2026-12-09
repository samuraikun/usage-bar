import Foundation

/// `~/.gemini/config/hooks.json` に登録する、Antigravity CLI のフック。
///
/// hooks.json はフックの名前をキーにしたオブジェクトで、このコマンドは `usagebar` の名前のフックだけを
/// 書き換え・削除する。ほかのフックには触れない。
public enum AntigravityHook {
    public static let name = "usagebar"
    /// フックが自分を呼び続けないための目印の環境変数。
    public static let guardVariable = "USAGEBAR_HOOK"

    /// フックで実行するコマンド。agy usage は 20 秒ほどかかることがあり、フックは終わるまで agy の応答を止めるため、
    /// 出力をすべて捨てて裏で走らせ、フック自体はすぐに終わらせる。
    /// agy usage はフックを動かさないが、万一動かしても自分を呼び続けないよう、環境変数で 2 度目を止める。
    public static func command(agy: String, bridge: String) -> String {
        let agyCommand = agy.contains("/") ? StatusLineCommand.quoted(agy) : agy
        return "[ -n \"${\(guardVariable):-}\" ] || ( \(guardVariable)=1 \(agyCommand) usage --json </dev/null 2>/dev/null | \(StatusLineCommand.quoted(bridge)) antigravity ) </dev/null >/dev/null 2>&1 &"
    }

    /// 新しい会話を始めたときと、応答を受け取り終えたときに取得する。
    public static func installing(into hooks: [String: Any], command: String) -> [String: Any] {
        let handler: [String: Any] = ["type": "command", "command": command, "timeout": 10]
        var result = hooks
        result[name] = ["SessionStart": [handler], "Stop": [handler]] as [String: Any]
        return result
    }

    /// 登録を外した結果。登録されていなければ nil。
    public static func removing(from hooks: [String: Any]) -> [String: Any]? {
        guard hooks[name] != nil else { return nil }
        var result = hooks
        result.removeValue(forKey: name)
        return result
    }

    /// PATH から agy の場所を探す。見つからなければ名前だけを返し、フックを動かす agy の PATH に任せる。
    /// 実行はしない（中継コマンドは別のプログラムを起動しない）。
    public static func findAgy(path: String) -> String {
        for directory in path.split(separator: ":") where directory.hasPrefix("/") {
            let candidate = String(directory) + "/agy"
            var st = stat()
            if stat(candidate, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(candidate, X_OK) == 0 {
                return candidate
            }
        }
        return "agy"
    }
}
