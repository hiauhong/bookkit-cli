import ArgumentParser

@main
struct Bookkit: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bookkit",
        abstract: "读取本机阅读库（Apple Books / 微信读书），导出统一的 library.json。",
        discussion: """
        读取本机 Apple Books 的书库、阅读进度与划线（以及微信读书账号），输出统一的
        library.json。每次导出一个来源，供其他工具合并或可视化。

        读 Apple Books 需要「完全磁盘访问权限」——先运行 `bookkit doctor` 检查。
        """,
        version: "0.1.0",
        subcommands: [Doctor.self, Dump.self]
    )
}
