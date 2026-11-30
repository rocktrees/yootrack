import Foundation

enum AntigravityUsage {
    private struct Hub: Decodable {
        let pid: Int32
        let httpPort: UInt16
        let csrfToken: String
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: CredentialNetwork.delegate, delegateQueue: nil)
    }()

    static func load(home: URL) async -> Result<Data, ProviderFetchError> {
        let directory = home.appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
        let manager = FileManager.default
        guard isPrivate(directory, type: .typeDirectory),
              let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return .failure(ProviderFetchError(status: 0, message: "Open Antigravity and sign in to see its quota here."))
        }
        let candidates = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted { modified($0) > modified($1) }
        let executables = [URL(fileURLWithPath: "/Applications", isDirectory: true), home.appendingPathComponent("Applications", isDirectory: true)]
            .map { $0.appendingPathComponent("Antigravity.app/Contents/Resources/bin/language_server").resolvingSymlinksInPath().path }
        for file in candidates.prefix(12) {
            guard isPrivate(file, type: .typeRegular),
                  let data = try? Data(contentsOf: file),
                  let hub = try? JSONDecoder().decode(Hub.self, from: data),
                  hub.pid > 1, hub.httpPort > 1024, !hub.csrfToken.isEmpty,
                  file.lastPathComponent == "hub_\(hub.httpPort).json",
                  ownsListener(hub, executables: executables) else { continue }
            return await fetch(hub)
        }
        return .failure(ProviderFetchError(status: 0, message: "Open Antigravity and sign in to see its quota here."))
    }

    private static func isPrivate(_ url: URL, type: FileAttributeType) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == type,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
              permissions & 0o077 == 0 else { return false }
        return type == .typeDirectory || ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 16_384
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    // Verify the same-user Antigravity language server owns the loopback listener before sending its token.
    private static func ownsListener(_ hub: Hub, executables: [String]) -> Bool {
        guard let command = output("/bin/ps", ["-p", String(hub.pid), "-o", "uid=,comm="])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, whereSeparator: \.isWhitespace),
              command.count == 2, UInt32(command[0]) == getuid(),
              executables.contains(String(command[1])) else { return false }
        let listeners = output("/usr/sbin/lsof", ["-a", "-p", String(hub.pid), "-nP", "-iTCP:\(hub.httpPort)", "-sTCP:LISTEN", "-Fn"])
        return listeners?.split(separator: "\n").contains("n127.0.0.1:\(hub.httpPort)") == true
    }

    private static func output(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func fetch(_ hub: Hub) async -> Result<Data, ProviderFetchError> {
        let url = URL(string: "http://127.0.0.1:\(hub.httpPort)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                return .failure(ProviderFetchError(status: code, message: "Antigravity could not report quota. Check that you’re signed in."))
            }
            return .success(data)
        } catch {
            return .failure(ProviderFetchError(status: 0, message: "Could not reach the local Antigravity app."))
        }
    }
}
