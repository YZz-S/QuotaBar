import Foundation

/// 外部推送渠道配置（SMTP 邮件 + 企业微信群机器人）。
/// 与本地通知共用「警戒通知」总开关与阈值；凭据只存本机 App Group 容器（0600）。
struct PushChannelsConfig: Codable, Equatable {
    var smtpEnabled = false
    var smtpHost = ""
    var smtpPort = 465
    var smtpUsername = ""
    var smtpPassword = ""
    /// 发件人，留空 = 登录账号
    var smtpFrom = ""
    /// 收件人，逗号/分号/空白分隔，留空 = 登录账号
    var smtpTo = ""

    var wecomEnabled = false
    var wecomWebhook = ""
    var wecomMentionAll = false

    /// 发件地址：显式 from 优先，否则登录账号
    var effectiveFromAddress: String? {
        let from = smtpFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !from.isEmpty { return from }
        let user = smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        return user.isEmpty ? nil : user
    }

    var recipientAddresses: [String] {
        let raw = smtpTo.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = raw.isEmpty ? smtpUsername : raw
        return candidates
            .split(whereSeparator: { ",;，； \t\r\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.contains("@") }
    }
}

/// 推送渠道配置的持久化（App Group 容器，仅本用户可读）
enum PushChannelsStore {
    static var fileURL: URL { AppGroup.dataDirectory.appendingPathComponent("push-channels.json") }

    static func load() -> PushChannelsConfig {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(PushChannelsConfig.self, from: data) else {
            return PushChannelsConfig()
        }
        return saved
    }

    static func save(_ config: PushChannelsConfig) {
        do {
            let data = try JSONEncoder().encode(config)
            SecureFile.write(data, to: fileURL)
        } catch {
            NSLog("QuotaBar: 推送渠道配置编码失败，未保存: %@", error.localizedDescription)
        }
    }
}

// MARK: - SMTP

enum PushChannelError: LocalizedError {
    case incomplete(String)
    case curl(Int, String)
    case badWebhookURL
    case wecomAPI(Int, String)

    var errorDescription: String? {
        switch self {
        case .incomplete(let what): return "配置不完整：\(what)"
        case .curl(let code, let detail):
            let reason: String
            switch code {
            case 6: reason = "无法解析 SMTP 服务器地址"
            case 7: reason = "无法连接服务器（检查地址/端口或网络）"
            case 28: reason = "连接超时"
            case 35: reason = "TLS 握手失败（检查端口：465=SSL，587=STARTTLS）"
            case 55: reason = "邮件被服务器拒收（发件人通常必须与登录账号一致）"
            case 67: reason = "登录失败（QQ/163 等邮箱需使用授权码而非登录密码）"
            default: reason = "发送失败"
            }
            return detail.isEmpty ? "\(reason)（curl 退出码 \(code)）" : "\(reason)：\(detail)"
        case .badWebhookURL: return "Webhook 地址无效（应为 https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…）"
        case .wecomAPI(let code, let message): return "企业微信返回错误 \(code)：\(message)"
        }
    }
}

/// 通过系统自带 /usr/bin/curl 发 SMTP 邮件。
/// 账号密码只写入 0600 的临时 curl 配置文件（不进 argv、不落日志），发送后立即删除。
/// 端口约定：465 走 smtps（隐式 TLS）；其余端口（587 / 25 / 自定义）一律 ssl-reqd（强制 STARTTLS），
/// 不提供任何允许降级为明文的模式。
enum SMTPSender {
    static func send(subject: String, body: String, config: PushChannelsConfig) async throws {
        let host = config.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = config.smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw PushChannelError.incomplete("SMTP 服务器为空") }
        guard isValidHost(host) else {
            throw PushChannelError.incomplete("SMTP 服务器地址格式无效")
        }
        guard !username.isEmpty, !config.smtpPassword.isEmpty else {
            throw PushChannelError.incomplete("账号或密码/授权码为空")
        }
        guard let from = config.effectiveFromAddress else { throw PushChannelError.incomplete("发件人为空") }
        let recipients = config.recipientAddresses
        guard !recipients.isEmpty else { throw PushChannelError.incomplete("收件人为空") }
        // 这些值会写进 curl 配置文件或邮件头：禁止换行/控制字符，避免注入额外配置行或头字段
        guard [username, config.smtpPassword, from].allSatisfy(isSingleLine),
              recipients.allSatisfy(isSingleLine) else {
            throw PushChannelError.incomplete("账号/密码/发件人/收件人不能包含换行或控制字符")
        }
        let port = config.smtpPort > 0 ? config.smtpPort : 465
        guard (1...65535).contains(port) else {
            throw PushChannelError.incomplete("SMTP 端口无效（应为 1–65535）")
        }

        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotabar-smtp-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let configFile = temporary.appendingPathComponent("curl.conf")
        let messageFile = temporary.appendingPathComponent("message.eml")
        let configText = Self.configFileText(config: config, host: host, port: port, username: username,
                                             from: from, recipients: recipients, messagePath: messageFile.path)
        let messageText = Self.messageText(subject: subject, body: body, from: from, recipients: recipients)
        guard SecureFile.write(Data(configText.utf8), to: configFile),
              SecureFile.write(Data(messageText.utf8), to: messageFile) else {
            throw PushChannelError.incomplete("无法写入 0600 临时配置文件")
        }

        try await runCurl(configPath: configFile.path)
    }

    private static func runCurl(configPath: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["--config", configPath]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw PushChannelError.curl(-1, "无法启动 curl：\(error.localizedDescription)")
        }

        // waitUntilExit 会阻塞线程，放到全局队列再挂起当前任务
        let (code, stderrText): (Int32, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                process.waitUntilExit()
                let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (process.terminationStatus, text))
            }
        }

        if code != 0 {
            throw PushChannelError.curl(Int(code), stderrText)
        }
    }

    /// 主机名白名单字符集：RFC 主机名（字母/数字/连字符/点）或方括号 IPv6 字面量
    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let inner = host.dropFirst().dropLast()
            guard !inner.isEmpty else { return false }
            return inner.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70)
                    || ($0.value >= 97 && $0.value <= 102) || $0 == ":"
            }
        }
        return host.unicodeScalars.allSatisfy {
            let value = $0.value
            return (value >= 48 && value <= 57) || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122) || value == 45 || value == 46
        }
    }

    /// 单行字段检查：不允许换行/回车/任何 C0 控制字符
    static func isSingleLine(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func configFileText(config: PushChannelsConfig, host: String, port: Int,
                                       username: String, from: String,
                                       recipients: [String], messagePath: String) -> String {
        var lines: [String] = []
        let scheme = port == 465 ? "smtps" : "smtp"
        lines.append("silent")
        lines.append("show-error")
        lines.append("max-time = \"25\"")
        lines.append("url = \(quoted("\(scheme)://\(host):\(port)"))")
        // 非 465 端口一律强制 STARTTLS：裸 ssl 在服务端不支持 TLS 时会降级为明文继续，
        // 把下面的账号密码/授权码明文发出去。
        if port != 465 { lines.append("ssl-reqd") }
        // QQ / 163 等国内邮箱的 AUTH PLAIN 实现与 curl 构造的三段式不兼容，会返回 535/67；
        // 必须显式指定 LOGIN（服务端 EHLO 里同时宣告 LOGIN PLAIN XOAUTH2）。
        lines.append("login-options = AUTH=LOGIN")
        lines.append("mail-from = \(quoted(from))")
        for recipient in recipients {
            lines.append("mail-rcpt = \(quoted(recipient))")
        }
        // 密码放配置文件而非 --user 参数，避免出现在进程列表里
        lines.append("user = \(quoted("\(username):\(config.smtpPassword)"))")
        lines.append("upload-file = \(quoted(messagePath))")
        return lines.joined(separator: "\n")
    }

    private static func messageText(subject: String, body: String, from: String, recipients: [String]) -> String {
        let encodedWord: (String) -> String = {
            "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?="
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss ZZ"

        let wrappedBody = Data(body.utf8).base64EncodedString()
            .chunked(into: 76)
            .joined(separator: "\r\n")

        var lines: [String] = []
        lines.append("From: \(encodedWord("QuotaBar")) <\(from)>")
        lines.append("To: " + recipients.joined(separator: ", "))
        lines.append("Subject: \(encodedWord(subject))")
        lines.append("Date: \(dateFormatter.string(from: Date()))")
        lines.append("Message-ID: <\(UUID().uuidString)@quotabar.local>")
        lines.append("MIME-Version: 1.0")
        lines.append("Content-Type: text/plain; charset=utf-8")
        lines.append("Content-Transfer-Encoding: base64")
        lines.append("")
        lines.append(wrappedBody)
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    /// curl 配置文件的双引号字面量：转义反斜杠、双引号与换行/回车/制表符
    private static func quoted(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}

private extension String {
    func chunked(into size: Int) -> [String] {
        var chunks: [String] = []
        var start = startIndex
        while start < endIndex {
            let end = index(start, offsetBy: size, limitedBy: endIndex) ?? endIndex
            chunks.append(String(self[start..<end]))
            start = end
        }
        return chunks
    }
}

// MARK: - 企业微信

/// 企业微信群机器人：POST text 消息到 webhook，校验 errcode
enum WeComSender {
    static func send(text: String, config: PushChannelsConfig) async throws {
        let raw = config.wecomWebhook.trimmingCharacters(in: .whitespacesAndNewlines)
        // 仅接受官方 https webhook：key 在 query 里，http 或任意主机都可能把密钥与告警内容发出去
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https", let host = url.host?.lowercased(),
              host == "qyapi.weixin.qq.com" else {
            throw PushChannelError.badWebhookURL
        }

        var payload: [String: Any] = ["msgtype": "text"]
        var textPayload: [String: Any] = ["content": text]
        if config.wecomMentionAll { textPayload["mentioned_list"] = ["@all"] }
        payload["text"] = textPayload

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PushChannelError.wecomAPI(-1, "无 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PushChannelError.wecomAPI(http.statusCode, "HTTP 错误")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let errcode = JSONUtil.int(json, "errcode") else {
            throw PushChannelError.wecomAPI(-1, "响应无法解析")
        }
        if errcode != 0 {
            let errmsg = JSONUtil.string(json, "errmsg") ?? ""
            throw PushChannelError.wecomAPI(errcode, errmsg)
        }
    }
}
