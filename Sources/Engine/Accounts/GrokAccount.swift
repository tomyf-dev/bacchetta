import Bridge
import CryptoKit
import Darwin
import Foundation

/// Read only the signed-in xAI OIDC entry. The key lives for one billing
/// request and is never encoded in a registration, prompt or task.
struct GrokAccount {
    let email: String
    let identifier: String
    private let user: String
    private let team: String
    private let token: String
    static let path = NSHomeDirectory() + "/.grok/auth.json"
    static let invalid = Failure("Grok Build 1.0.122 の xAI ログインが必要です。期限とファイルの権限を確認してください。")

    static func read() throws -> Self {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 524_288,
              let data = try? handle.read(upToCount: 524_289), data.count == info.st_size,
              let auth = try? JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
        return try Self(auth)
    }

    init(_ entries: Object, now: Date = Date()) throws {
        let issuer = "https://auth.x.ai"
        let rows = entries.filter { $0.key.hasPrefix(issuer + "::") }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard rows.count == 1, let (source, value) = rows.first, let row = value as? Object,
              let client = row["oidc_client_id"] as? String, !client.isEmpty,
              source == issuer + "::" + client, row["oidc_issuer"] as? String == issuer,
              row["auth_mode"] as? String == "oidc", let raw = row["expires_at"] as? String,
              let expiry = fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw),
              expiry.timeIntervalSince(now) > 300,
              let key = row["key"] as? String, key.utf8.count <= 32_768,
              key.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let user = row["user_id"] as? String, Call.validID(user),
              let team = row["team_id"] as? String, Call.validID(team),
              let address = row["email"] as? String, address.utf8.count <= 320,
              address.range(of: #"^[^\s@<>]+@[^\s@<>]+$"#, options: .regularExpression) != nil
        else { throw Self.invalid }
        try Material.validateText(address)
        self.user = user
        self.team = team
        email = address
        token = key
        identifier = "grok-" + Data(SHA256.hash(data: Data((user + "\0" + team).utf8))).base64EncodedString()
    }

    func matches(_ login: Login) -> Bool {
        identifier == login.organization && email == login.email
    }

    func login(_ meta: Object, binary: String) throws -> Login {
        guard meta["email"] as? String == email, meta["team_id"] as? String == team,
              meta["auth_mode"] as? String == "Oidc", flag(meta["backend_billed"], is: false),
              flag(meta["is_team_principal"], is: false), flag(meta["is_organization_principal"], is: false),
              meta["gate"] == nil || meta["gate"] is NSNull,
              let plan = meta["subscription_tier"] as? String,
              ["SuperGrok Lite", "SuperGrok", "SuperGrok Heavy"].contains(plan)
        else { throw GrokCLI.changed }
        return Login(binary: binary, email: email, organization: identifier, plan: plan)
    }

    func usage() throws -> Usage {
        guard let url = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits") else { throw Failure.invalid }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("xai-grok-cli", forHTTPHeaderField: "X-XAI-Token-Auth")
        request.setValue(user, forHTTPHeaderField: "x-userid")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try Usage(grok: RestrictedGET.request(request))
    }
}
