import Bridge
import Foundation

if CommandLine.arguments.dropFirst() == ["--version"] {
    print(Installation.version)
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "config",
   let kind = Installation.Setting(rawValue: CommandLine.arguments[2]) {
    do {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw Failure("同梱 CLI から実行してください。")
        }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let installation = try Installation(app: app, home: Paths().directory)
        print(try installation.settings(kind))
        exit(EXIT_SUCCESS)
    } catch {
        let message = (error as? Failure)?.message ?? "連携設定を生成できませんでした。"
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(EX_CONFIG)
    }
}
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "hook" {
    PromptHook.run()
    exit(EXIT_SUCCESS)
}
guard CommandLine.arguments.count == 1 else { exit(EX_USAGE) }

var server = Server()
while let line = readLine() {
    let data = line.utf8.count <= 1_048_576 ? Data(line.utf8) : Data()
    let exchange = Exchange()
    if let result = server.process(data, exchange: exchange), var encoded = try? JSONSerialization.data(withJSONObject: result) {
        encoded.append(10)
        do { try FileHandle.standardOutput.write(contentsOf: encoded) }
        catch { break }
        exchange.didWriteOutput()
    }
}
