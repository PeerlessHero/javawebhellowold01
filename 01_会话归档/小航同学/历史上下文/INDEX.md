# 小航同学 会话导出

只读导出，未改 Cursor 原始数据，未提交 Git。密钥、密码、cookie、API key 已写成 `[REDACTED]`（核对过本机 `.env` 里的密码值，导出文件中未出现）。

## 会话

只找到 **1** 个标题为「小航同学」的 Cursor 会话。

| 项 | 值 |
|---|---|
| 标题 | 小航同学 |
| composerId | `9de01e3f-dd0d-4f26-bcf4-162d78519bd3` |
| 模式 | agent / edit |
| 副标题 | Edited 小区地址分布图.html |
| 工作区 | `D:\bigdataailab\Code\cursor3.3` |
| composer 创建 | 2026-11-25 13:55:15 UTC+8 |
| composer 最后更新 | 2026-11-30 17:55:08 UTC+8 |
| 转录里用户消息时间 | 2026-09-14 09:13（UTC+8）起，到 2026-11-30 17:55 |
| 来源转录 | `C:\Users\nefu_\.cursor\projects\d-bigdataailab-Code-cursor3-3\agent-transcripts\9de01e3f-dd0d-4f26-bcf4-162d78519bd3\9de01e3f-dd0d-4f26-bcf4-162d78519bd3.jsonl` |
| 对话索引 | `%APPDATA%\Cursor\User\globalStorage\conversation-search.db` 标题「小航同学」 |
| composer 头 | `%APPDATA%\Cursor\User\globalStorage\state.vscdb` 表 `composerHeaders` / `cursorDiskKV` 键 `composerData:9de01e3f-dd0d-4f26-bcf4-162d78519bd3` |

消息条数（jsonl，不含 `turn_ended`）：

- 主会话：用户 132，助手 289，另有 5 条 `turn_ended`
- 子代理 `afd90e95-f619-497b-8595-cecebb48726a`：用户 47，助手 122，另有 5 条 `turn_ended`。开头与主会话重叠，后半是子代理自己的回合
- sqlite 父气泡 104 条，正文很短；完整原文以 jsonl 转写的 `chats\小航同学.md` 为准
- compaction 逐字记录：segment 000 共 277 回合（2026-11-26 14:00:59 UTC+8），segment 001 共 216 回合（2026-11-30 12:06:21 UTC+8）。含系统提示和工具结果，与主 markdown 有重复

## 导出文件

路径均在 `D:\bigdataailab\Code\cursor3.3\_xiaohang_export\` 下。

| 相对路径 | 字节 | 行数 | 内容 |
|---|---:|---:|---|
| `chats\小航同学-compaction-INDEX.md` | 290 | 6 | |
| `chats\小航同学-subagent-afd90e95.md` | 181584 | 4246 | |
| `chats\小航同学-verbatim-segment_000.md` | 736823 | 14834 | |
| `chats\小航同学-verbatim-segment_001.md` | 801309 | 13408 | |
| `chats\小航同学.md` | 441775 | 8258 | |
| `context\files\C\Users\nefu_\.cursor\projects\d-bigdataailab-Code-cursor3-3\agent-tools\efa235a0-77e0-4b55-ae2f-19e5d8443f59.txt` | 146864 | 1333 | |
| `context\files\C\Users\nefu_\.cursor\skills-cursor\create-rule\SKILL.md` | 3557 | 164 | |
| `context\files\C\Users\nefu_\.cursor\skills-cursor\visualize\SKILL.md` | 10758 | 139 | |
| `context\files\D\bigdataailab\Code\cursor3.3\.cursor\rules\shengyi-zhangmen.mdc` | 1486 | 33 | |
| `context\files\D\bigdataailab\Code\cursor3.3\02_chat智能问答\.cursor\rules\shengyi-zhangmen.mdc` | 1486 | 33 | |
| `context\files\D\bigdataailab\Code\cursor3.3\02_chat智能问答\data-dev-agent\.venv\Scripts\Activate.ps1` | 28480 | 545 | |
| `context\files\D\bigdataailab\Code\cursor3.3\02_chat智能问答\上海三甲医院分布图.html` | 37903 | 680 | |
| `context\files\D\bigdataailab\Code\cursor3.3\02_chat智能问答\小区地址分布图.html` | 22157 | 506 | |
| `context\referenced-paths.md` | 6243 | 59 | |

主文件说明：

- `chats\小航同学.md`：主会话。用户消息、助手消息、工具调用参数，保留原文，时间写在用户消息上。
- `chats\小航同学-subagent-afd90e95.md`：子代理转录。
- `chats\小航同学-verbatim-segment_000.md`、`segment_001.md`：Cursor compaction 逐字历史。
- `chats\小航同学-compaction-INDEX.md`：compaction 分段索引原文。
- `context\files\...`：会话里出现且能读到的文本副本，按盘符后的原路径分子目录。未复制图片、密钥文件（`.cursor\secrets\`）、不存在的路径。
- `context\referenced-paths.md`：提到过的路径清单（含未复制项）。

已复制的上下文：生意掌门规则 `shengyi-zhangmen.mdc`（两处副本）、`小区地址分布图.html`、`上海三甲医院分布图.html`，以及转录里点名的一份 agent-tools 文本、两条 Cursor skill、一份 `Activate.ps1`。

未纳入：用户图片附件（png/jpg，只记路径）；`C:\Users\nefu_\Pictures\01-小航同学-个人身份证证件照正反面`（证件照目录，不是会话，不复制）。

## 不是这个会话、但文件名里有「小航」

- `C:\Users\nefu_\Documents\Navicat\MySQL\Servers\doris~172.50.0.8\dim\小航同学.sql`
- `C:\Users\nefu_\Documents\Navicat\MySQL\Servers\starrocks-6033-本地windows11-vmware虚拟机中doris集群\小航同学_260414.sql`
- `C:\Users\nefu_\Documents\Navicat\MySQL\Servers\starrocks-本地windows11-vmware虚拟机中doris集群\小航同学starrocks.sql`
- `C:\Users\nefu_\Documents\Navicat\MySQL\Servers\starrocks-本地windows11-vmware虚拟机中doris集群\dim\小航同学starrocks.sql`
- `C:\Users\nefu_\Pictures\01-小航同学-个人身份证证件照正反面\`
- Git 作者显示名缓存里也有「小航同学」（`state.vscdb` 的 `vscode.git`），不是聊天标题。

## 体积

完成导出、去掉 `_*.py` 和检索临时文件之后，本目录 **15 个文件，2,426,023 字节（2.31 MB）**。原始转录目录 2,189,048 字节。GitHub 单文件上限 100MB；这里最大单文件约 0.76MB，可以放进仓库。
