## 2026-12-05 | 任务：修复 PR #1431 第四、五轮 Codex 审查发现

<!-- 文件名：2026-12-05-mdict-review-fixes-round4.md -->

**Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

修复 Codex 审查提出的 finding：第四轮三条、第五轮一条。前者是同一处资源解析层的三个面：
sidecar 读取缺少文件类型限制（P1，安全）、MDD 分支未使用目录、以及两个 history 文件
不符合模板。

### 变更

**P1：sidecar 扩展名白名单**

- 新增 `allowedSidecarExtensions`（图片 / 音频 / 视频 / 字体 / `css` / `js`），并在
  `sidecarURL` 中校验路径扩展名，不在集合内直接返回 `nil`。
- 理由：MDX 所在目录由用户控制。此前 `shouldResolveResource` 只挡协议前缀，不限扩展名，
  而 `EZWordResultView.m:1261` 对普通 URL 直接 `Allow`，`replaceScriptLinks` 又保留内联
  `<script nonce>`。因此一部恶意词典可以在自己的词条里写 `url(secret.txt)`，把同目录的
  任意文件内联成 data URI，再用脚本读出来外发。白名单与 `AppleDictionary.swift:403`
  的既有做法对齐，且不需要迁移已导入的 record 路径。

**P2：目录来自引用，而非来源**

- 抽出 `resourceBytes(for:relativeTo:)`，返回 `(data, fromSidecar)`。此前
  `stylesheetText` 用「同目录是否存在同名 sidecar」推断来源，而 MDD 记录会遮蔽同名文件，
  于是猜错来源就会错误地关闭 base-name 回退，让同一个查询在缓存预热后渲染不同。
- 新增 `directoryPath(ofKey:)` 直接从 key 推导目录，替代原先依赖 sidecar 命中结果的
  `directoryPath(of:relativeTo:)`（已删除）。目录是引用的属性：`css/theme.css` 里的
  `url(icon.png)` 指向 `css/`，无论字节来自 MDD 还是磁盘。
- `resourceBytes` 的归档查找按「目录限定、裸 key」两个候选依次尝试。子目录样式表的资源
  两种打包方式都常见（`\css\icon.png` 与压平的 `\icon.png`），只查一种会漏。
- 样式表**自身**的 key 已是 MDX 相对路径，解析时不传 `baseDirectory`，否则会去找
  `css/css/theme.css`；目录只作用于样式表内部的 `url(...)` 目标。

**文档**

- `2026-12-03-mdict-compact-stylesheet.md` 头部改为模板要求的
  `## YYYY-MM-DD | 任务：...` + `**Links:**`，二级标题降为 `###`。
- 两个 history 的计划引用由代码字面量改为相对链接 `../../exec-plans/...`。

### 设计意图

三条 finding 共享一个根因：把「文件在哪」和「字节从哪来」混为一谈。宁可多探一次
文件系统，也不要让来源判断退化成猜测——`resourceBytes` 把两者一起返回，调用方无需推断。

样式表自身不套目录这一条是同一原则的反面：目录属于被引用的目标，不属于引用者的身份。
把这条写反会得到 `css/css/theme.css`，而测试里正是这一条先失败才暴露出问题。

### 验证

- `MDictReaderTests`：50/50 通过（新增 4 个：sidecar 拒绝非资源扩展名、sidecar 仍允许
  图片与音频、MDD 资源按样式表目录解析、MDD 样式表无磁盘副本也能拿到目录）。
- 8 部词典 `resolveLinks` 输出与第三轮逐字节比对，全部 `SAME`。
- 6 词典汇总表（长度 / link / script / style / data URI 计数）与第三轮完全一致。
- 构建：`BUILD SUCCEEDED`；遗留 `file_length` 1037/900 与 `type_body_length` 526/500
  两条既有 warning，未触及 error 阈值。

### 追加：带点号段的资源路径（第五轮 finding）

`css/theme.css` 写 `url(../images/icon.png)` 或 `url(./icon.png)` 时，目录限定拼接会把
仍含 `..` / `.` 的键交给 `lookupResource`。`matchingEntries` 逐字符比较键，归档里存的是
规范化的 `\images\icon.png`，因此永远匹配不上，资源保持相对 URL，在无 base URL 且只允许
`data:` / `blob:` 的 CSP 页面上无法加载。

修复放在 `resourceKeyCandidates`——所有归档查找的唯一入口，而不是只处理带 `baseDirectory`
的调用。新增 `standardizedResourcePath(_:)` 消解 `.` 与 `..`；向上越过归档根的路径返回
`nil`，因此归一化不会变成新的越界途径。

顺带修正一处编辑失误：插入该方法时漏掉了 `for` 循环的闭合括号，整个类被套进方法体内，
编译器报 `Unexpected end of file at 1063:1`。用逐行大括号累计定位到具体行后补回。

### 验证（第五轮追加）

- `MDictReaderTests`：52/52 通过（新增 `testDottedSegmentsResolveInMDD` 覆盖 `../` 与
  `./` 两种写法、`testDottedPathCannotEscapeArchiveRoot` 覆盖越过根的路径）。
- 8 部词典改动前后输出逐字节比对，全部 `SAME`。
- 构建：`BUILD SUCCEEDED`；`file_length` 1063/900、`type_body_length` 544/500 两条既有
  warning，未触及 error 阈值。

### 未做

- 未重新打包任何 MDX，未改动用户词典文件。
- 未修复 NOPD 音频链接被 24px 图标裁剪的问题（用户此前明确暂不处理，已在 #1424 附录记录）。
