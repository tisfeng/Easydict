# Commit/range 只读快照

仅在审查 commit 或 range 时读取。

## 收集

使用只读原生 Git 命令冻结端点并完整读取 diff（不静默选基线，遇缺失对象、parent 歧义或多重 merge-base 时停止）：

```bash
# 1. 冻结目标提交（commit 须用 git show -s --format=%P <sha> 核对 parent：merge commit 须明确指定 parent；root commit 对空树 4b825dc642cb6eb9a060e54bf8d69288fbee4904）
git rev-parse --verify --end-of-options <ref>^{commit}

# 2. 若为 A...B，必须解析出唯一 merge-base（多于 1 个或无共同祖先时停止，改用显式 A..B）
git merge-base --all <A> <B>

# 3. 完整变更文件清单与完整文本 raw patch（按需加 -- <paths> 限定字面相对路径；不含 --binary 避免大资产污染上下文）
git --literal-pathspecs diff --name-status --find-renames <base-sha> <target-sha> [-- <paths>]
git --literal-pathspecs diff --full-index --unified=5 --no-ext-diff --no-textconv <base-sha> <target-sha> [-- <paths>]

# 4. 历史提交空白检查（不可用裸 git diff --check）
git diff --check <base-sha> <target-sha>
```

删除、rename、mode 变化与二进制资产均属证据：文本文件读完整 patch。

二进制文件核对路径、增删/重命名状态与对象大小/SHA，图片按需直接查看原图，仅在明确要求检查二进制补丁时追加 `--binary`，语义/视觉受限时明确说明。

超大自动生成文件或 lockfile 可先按 `--stat` 识别，核心源码与手写配置读完整 patch，大生成物按关键变更抽检并在报告说明覆盖范围。

## 复验与验证归属

结论前重新解析原分支/ref 是否移动（固定 SHA 不随 `HEAD` 移动；补读历史源码用 `git show <frozen-sha>:<path>`）。

运行当前 checkout 测试前须证明相关源码、测试及配置匹配所审查提交，否则不得归属给该提交。
