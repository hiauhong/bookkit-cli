# BookKit CLI

[![Vibe coded](https://img.shields.io/badge/vibe-coded-%23ff69b4?style=flat-square)](https://en.wikipedia.org/wiki/Vibe_coding)

在 Mac 上把 Apple Books 或微信读书的书架、阅读进度和笔记数量导出为 JSON，方便自己统计或做可视化。

## 怎么用

1. 按下方步骤构建工具。读取 Apple Books 前运行 `bookkit doctor` 检查权限。
2. 选择一个来源，在终端中运行下面对应的命令。
3. 用本地工具打开导出的文件。文件里有个人阅读记录，请保存在自己的目录中。

```sh
bookkit dump --pretty > apple.json
bookkit dump --source weread --pretty > weread.json
```

## 能导出什么

- 两种来源共用一份 [JSON 格式](docs/data-contract.md)，方便用同一段程序处理。
- 只读 Apple Books 的本地数据库，读取时会复制数据库和未合并的写入日志到临时目录。
- 微信读书进度缓存在本机，重复导出可以复用没有变化的记录。

## 已知限制

每次导出一个来源。Apple Books 需要完全磁盘访问权限，部分导入书籍缺少分类或进度，无法从这些数据计算真实阅读时长。微信读书需要联网、账号授权和逐本查询，书多时会花几分钟。

## 安装与授权

需要 macOS 14 或更新版本及 Swift 6。首次构建会下载 Swift Argument Parser。

```sh
git clone https://github.com/hiauhong/bookkit-cli.git
cd bookkit-cli
make build
export PATH="$PWD/.build/release:$PATH"
bookkit --help
```

**Apple Books**　运行 `bookkit doctor`，按提示在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中为实际运行程序授权。也可以用 `bookkit dump --library-dir 目录` 读取已有的数据库副本。

**微信读书**　在 [微信读书授权页面](https://weread.qq.com/r/weread-skills) 获取 API Key。将它存入 macOS 钥匙串，服务名为 `bookkit-weread`，账号为当前系统用户名。也支持环境变量 `WEREAD_API_KEY`。进度缓存保存在 `~/Library/Caches/bookkit/weread-progress.json`。

开发时可运行 `make smoke`，用合成书库与离线回包检查两种来源。详见 [Apple Books 数据结构](docs/apple-books-schema.md) 和 [MIT 许可](LICENSE)。
