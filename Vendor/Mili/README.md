# mili-tts macOS 原生库

应用链接预编译的通用静态库，普通 Xcode 构建无需 Rust。C 入口由应用内的
`OfflineSpeech` 串行调用。每个请求独立持有读音和 PCM，Swift 复制当前句后才读取下一句。
销毁模型前必须结束所有读取。底座和音色按上游要求对齐，由模型持有，不能调用上游仅在进程退出时释放的 `leak_aligned`。

Xcode 从 `Native` 链接静态库，构建时只将 `Models` 内的五个权重和 `Notices.txt` 复制到应用资源的 `Mili` 目录。增减模型时同步更新 Copy Mili Resources 的输入与输出。

## 更新步骤

1. 核对 [mili-tts v0.3.1](https://github.com/kevinzhow/mili-tts/releases/tag/v0.3.1)
   的提交、依赖和授权。构建脚本固定上游提交，使用其 `web/wasm` crate 的原生 Rust 接口。
   `Cargo.toml` 中的 `upstream` 路径由脚本在临时目录内建立。
2. 在 macOS 上准备 Xcode 和 Rust 1.101.0，执行
   `rustup target add aarch64-apple-darwin x86_64-apple-darwin`，然后在仓库根运行
   `Vendor/Mili/Scripts/build.sh`。可用 `MILI_SOURCE` 指向同版本 Git 镜像。锁文件随桥接源码维护。
3. 从上述 Release 的附件下载 Q8 底座及三份 Q8 FiLM 音色，分别重命名为
   `trunk.gguf`、`suqing.gguf`、`linxi.gguf`、`luchuan.gguf`。
   注意陆川的修复版权重仍带 v0.3.0 文件名，须按 v0.3.1 的校验值确认。
   从[同版本模型仓库](https://huggingface.co/kevinzhow/mili-tts/tree/v0.3.1/mili-yomi-zh)
   下载 `mili-yomi-zh-q4_1.gguf` 并重命名为 `yomi.gguf`。
4. 将权重置于 `Vendor/Mili/Models`，核对发布方 `checksums.sha256`，
   用 `shasum -a 256 -c Vendor/Mili/Scripts/weights.sha256` 验证本地文件。
   升级版本须同步更新校验值与随包分发的许可证、第三方声明。
5. 执行 OfflineSpeechTests，在 Debug 应用试听三种音色、英美音回退、快速取消和长句。
