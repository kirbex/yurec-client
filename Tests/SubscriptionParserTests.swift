import Foundation

@main
private enum SubscriptionParserTests {
    static func main() throws {
        // These names collide with the selector and the two built-in outbounds.
        let labels = ["proxy", "direct", "block", "direct", "proxy 2", "east", "west", "north", "south", "Тест"]
        let lines = labels.map { "hy2://change-me@vpn.example:443/#\($0)" }.joined(separator: "\n")
        let bytes = Data(lines.utf8)
        let encoded = bytes.base64EncodedString(options: [.lineLength64Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let urlSafe = encoded.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let plain = try SubscriptionParser.buildSingboxConfig(from: bytes)
        let json = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
        let outbounds = json["outbounds"] as! [[String: Any]]
        let tags = outbounds.compactMap { $0["tag"] as? String }
        precondition(tags.count == labels.count + 3 && Set(tags).count == tags.count, "duplicate outbound tags")
        let choices = outbounds[0]["outbounds"] as! [String]
        precondition(choices == Array(tags[1...labels.count]) + ["direct"], "selector order changed")
        precondition(choices.first == "proxy 2" && choices[9] == "Тест", "unexpected labels")
        precondition(outbounds[0]["default"] as? String == choices.first, "first route must remain the default")
        for text in [encoded, urlSafe, "\n  " + encoded + "\t\n"] {
            let config = try SubscriptionParser.buildSingboxConfig(from: Data(text.utf8))
            precondition(config == plain, "wrapped Base64 must decode like plain text")
        }
        let untouched = try SubscriptionParser.buildSingboxConfig(from: plain)
        precondition(untouched == plain, "native JSON must not be rewritten")
        let proxy = try SubscriptionParser.buildSingboxConfig(from: Data("hy2://change-me@vpn.example:443/#Label%20A".utf8))
        let one = try JSONSerialization.jsonObject(with: proxy) as! [String: Any]
        let items = one["outbounds"] as! [[String: Any]]
        precondition(items[1]["tag"] as? String == "Label A")
        if CommandLine.arguments.contains("--emit-fixture") {
            FileHandle.standardOutput.write(plain)
        } else {
            print("Subscription parser tests passed (10 routes, wrapped Base64, reserved tags and JSON)")
        }
    }
}
