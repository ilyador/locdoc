import Foundation

func recentAge(_ time: Int64, _ now: Date) -> String {
    let date = Date(timeIntervalSince1970: Double(time))
    let seconds = Int(now.timeIntervalSince(date))
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86400 { return "\(seconds / 3600)h" }
    if seconds < 14 * 86400 { return "\(seconds / 86400)d" }
    if seconds < 63 * 86400 { return "\(seconds / 604800)w" }
    let months = Calendar.current.dateComponents([.month], from: date, to: now).month ?? 0
    return months < 24 ? "\(months)mo" : "\(months / 12)y"
}

func documentSuffix(_ path: String) -> String {
    let suffix = (path as NSString).pathExtension
    return suffix.isEmpty ? "" : "." + suffix
}
