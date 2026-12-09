import Foundation

/// Antigravity CLI（`agy`）の利用上限を、アプリへ渡すためのファイル形式。
///
/// Antigravity CLI は利用上限をローカルのファイルに残さず、`agy usage --json` を実行したときだけ
/// 自身のログイン情報で取得して出力する。Antigravity のフック（`~/.gemini/config/hooks.json`）で
/// その出力を中継コマンド `usagebar-bridge antigravity` に渡し、中継コマンドはグループ名・枠の名前・
/// 残りの割合・リセット時刻だけを取り出してこのファイルに書く。アプリはこのファイルを読むだけにする。
public struct AntigravityQuotaSnapshot: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        /// モデルのグループ（"Gemini Models" など）。同じグループのモデルは枠を共有する。
        public var group: String
        /// 枠の名前（"Weekly Limit Remaining" など）。
        public var name: String
        /// 枠の長さ（"weekly" など）。わからなければ nil。
        public var window: String?
        public var used_percentage: Double
        public var resets_at: Double?

        public init(group: String, name: String, window: String?, used_percentage: Double, resets_at: Double?) {
            self.group = group
            self.name = name
            self.window = window
            self.used_percentage = used_percentage
            self.resets_at = resets_at
        }

        var key: String { group + "\u{0}" + name }
    }

    public static let currentVersion = 1
    public static let maxWindows = 8
    public static let maxNameLength = 32
    /// 想定より大きいファイルは読まない。正しい内容なら 2KB に満たない。
    public static let maxFileBytes = 64 * 1024

    public var version: Int
    public var observed_at: Double
    public var windows: [Window]

    public init(version: Int = AntigravityQuotaSnapshot.currentVersion, observed_at: Double, windows: [Window]) {
        self.version = version
        self.observed_at = observed_at
        self.windows = windows
    }

    /// 名前は画面にそのまま出るため、英数字と一部の記号だけを残す。空になれば nil。
    public static func cleanName(_ raw: String) -> String? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 .-_")
        let kept = String(String.UnicodeScalarView(raw.unicodeScalars.filter { allowed.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        let name = String(kept.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// 枠の長さを分に直す。知らない値なら nil（画面では枠の名前を出す）。
    public static func windowMinutes(_ window: String?) -> Int? {
        switch window?.lowercased() {
        case "weekly"?: return 10080
        case "daily"?: return 1440
        case "hourly"?: return 60
        default: return nil
        }
    }

    /// `agy usage --json` の出力から、利用上限の数値だけを取り出す。
    /// 出力の形が想定と違う、または枠が 1 つも無いときは nil。
    public static func fromUsageOutput(_ data: Data, now: Date) -> AntigravityQuotaSnapshot? {
        struct Output: Decodable {
            var status: String?
            var command: Command?
        }
        struct Command: Decodable {
            var name: String?
            var data: CommandData?
        }
        struct CommandData: Decodable {
            var groups: [Group]?
        }
        struct Group: Decodable {
            var name: String?
            var buckets: [Bucket]?
        }
        struct Bucket: Decodable {
            var id: String?
            var name: String?
            var window: String?
            var remaining_fraction: Double?
            var reset_time: String?
        }
        guard let output = try? JSONDecoder().decode(Output.self, from: data),
              output.status == nil || output.status == "SUCCESS",
              output.command?.name == nil || output.command?.name == "usage",
              let groups = output.command?.data?.groups else { return nil }
        var windows: [Window] = []
        for group in groups {
            let groupName = group.name ?? ""
            for bucket in group.buckets ?? [] {
                guard let remaining = bucket.remaining_fraction, remaining.isFinite else { continue }
                let reset = bucket.reset_time.flatMap { LogTimestamp.parse($0) }?.timeIntervalSince1970
                windows.append(Window(
                    group: groupName,
                    name: bucket.name ?? bucket.id ?? "",
                    window: bucket.window,
                    used_percentage: (1 - remaining) * 100,
                    resets_at: reset
                ))
            }
        }
        let snapshot = AntigravityQuotaSnapshot(observed_at: now.timeIntervalSince1970, windows: windows).sanitized()
        return snapshot.windows.isEmpty ? nil : snapshot
    }

    /// 範囲外の値や非有限値を落とす。ファイルは他のプロセスでも書けるため、読む側でも必ず通す。
    public func sanitized() -> AntigravityQuotaSnapshot {
        var seen = Set<String>()
        let cleaned: [Window] = windows.compactMap { window in
            guard window.used_percentage.isFinite,
                  let name = Self.cleanName(window.name) else { return nil }
            let group = Self.cleanName(window.group) ?? ""
            let kind = window.window.flatMap(Self.cleanName)
            let cleaned = Window(
                group: group,
                name: name,
                window: kind,
                used_percentage: min(max(window.used_percentage, 0), 100),
                resets_at: window.resets_at.flatMap { EpochRange.isPlausible($0) ? $0 : nil }
            )
            guard seen.insert(cleaned.key).inserted else { return nil }
            return cleaned
        }
        return AntigravityQuotaSnapshot(
            version: version,
            observed_at: EpochRange.isPlausible(observed_at) ? observed_at : EpochRange.min,
            windows: Array(cleaned.prefix(Self.maxWindows))
        )
    }

    /// 前回書いた値と合わせる。
    ///
    /// フックは応答のたびに `agy usage` を裏で走らせるため、取得が重なると、先に始めた古い取得が
    /// 後から書き込むことがある。同じ枠（リセット時刻が同じ）の使用率は減らないので、
    /// リセット時刻が同じなら使用率が大きい方を、違えばリセット時刻が後の方を採る。
    /// 今回届かなかった枠は、前回の値がまだリセット前なら残す。
    public func merged(onto previous: AntigravityQuotaSnapshot?, now: Date) -> AntigravityQuotaSnapshot {
        guard let previous else { return self }
        let nowSeconds = now.timeIntervalSince1970
        func pick(_ new: Window?, _ old: Window?) -> Window? {
            guard let old else { return new }
            let oldAlive = (old.resets_at ?? .infinity) > nowSeconds
            guard let new else { return oldAlive ? old : nil }
            guard oldAlive, let oldReset = old.resets_at, let newReset = new.resets_at else { return new }
            if abs(newReset - oldReset) <= 60 {
                return new.used_percentage >= old.used_percentage ? new : old
            }
            return newReset > oldReset ? new : old
        }
        var keys = windows.map(\.key)
        for key in previous.windows.map(\.key) where !keys.contains(key) { keys.append(key) }
        let picked = keys.compactMap { key in
            pick(windows.first { $0.key == key }, previous.windows.first { $0.key == key })
        }
        return AntigravityQuotaSnapshot(version: version, observed_at: observed_at, windows: Array(picked.prefix(Self.maxWindows)))
    }

    public var rateLimitSnapshot: RateLimitSnapshot {
        let windows = windows.map { window in
            RateWindow(
                id: "antigravity:" + window.group + ":" + window.name,
                usedPercent: window.used_percentage,
                windowMinutes: Self.windowMinutes(window.window),
                resetsAt: window.resets_at.map(Date.init(timeIntervalSince1970:)),
                scope: window.group.isEmpty ? nil : window.group,
                name: window.name
            )
        }
        return RateLimitSnapshot(observedAt: Date(timeIntervalSince1970: observed_at), windows: windows)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// シンボリックリンクをたどらず、サイズの上限を守って読む。
    public static func load(path: String) -> AntigravityQuotaSnapshot? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= off_t(maxFileBytes) else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(st.st_size))
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == Int(st.st_size) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: Data(buffer)),
              snapshot.version == currentVersion else { return nil }
        return snapshot.sanitized()
    }
}
