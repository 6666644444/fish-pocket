# 导出文件格式

「设置 → 导出 Bot」把选中的 Bot 写成一个文件，扩展名 `.fishpocket`，内容是 UTF-8 的 JSON。App 把它声明为 `com.wsw.fishpocket.export`（遵循 `public.json`），别的 App 可以登记打开这种文件，用户在分享面板或「文件」里就能直接交给它。代码在 `app/DshIOS/Models/DataExport.swift`。

## 版本

- `format` 固定为 `fish-pocket-export`，读的一方先看它。
- `version` 现在是 `1`。**只加字段不改版本**；某个已有字段的含义或形状变了才加 1。读的一方遇到比自己认识的更大的版本，应该拒绝并提示用户更新，而不是猜着读。
- 读的一方要忽略不认识的字段：以后的版本会往里加东西。

## 结构

```jsonc
{
  "format": "fish-pocket-export",
  "version": 1,
  "exportedAt": "2026-12-01T08:00:00.000Z",          // ISO 8601，UTC
  "notice": "内容由 AI 生成",                       // 可选的本地化说明，旧文件可以没有
  "app": { "name": "Fish Pocket", "version": "1.1.0", "build": "30" },

  "bots": [
    {
      "id": "session-…",                               // Bot 在这台设备上的 id，只用来区分，换个地方没有意义
      "name": "阿暖",
      "role": "朋友",                                   // 可以是空字符串
      "color": "rose",                                  // 可选；DS Bot 的颜色名
      "main": false,                                    // 是不是主 Bot
      "instructions": "…",                              // 人设（「性格和说话方式」）
      "avatar": { "shape": "kitty" },                   // 内置形象的名字；或者 { "image": "data:image/jpeg;base64,…" }；没有时不写
      "voices": { "call": "<音色 id>", "reading": "<声音 id>" },  // 可选；只有给这个 Bot 单独选过的才写；call 可能是用户自己加的火山音色（如复刻的 S_…），只有那个火山账号能用
      "memory": [                                       // 这个 Bot 自己的记忆，一条一个事实
        { "text": "用户叫小林", "topic": null, "added": "10/02/2026" },  // added：存进去的那天，照 DS Bot 自己的写法，可能没有
        { "text": "用户周末爱跑步", "topic": "运动" }    // topic 为空表示在 MEMORY.md 里
      ],
      "chat": [                                         // 它和用户的私聊：从最早的一段到现在这段连在一起，从早到晚
        { "role": "user", "text": "今天好累", "time": "2026-11-20T13:00:00.000Z" },
        { "role": "bot", "text": "怎么啦？", "time": "2026-11-20T13:00:04.000Z" },
        { "role": "user", "text": "[图片 ×2]", "time": "…", "images": 2 }
      ]
    }
  ],

  "teamMemory": [                                       // 所有 Bot 共享的记忆，去重后只出现一次
    { "text": "用户的生日是 3 月 14 日", "topic": "shared" }
  ]
}
```

## 带什么、不带什么

- 只导出 Bot，不导出普通会话。
- Bot 的私聊带上它所有的段：聊得太长时 DS Bot 会把私聊接到新的一段，旧的几段都在 `chat` 里，从最早的一段开始。DS Bot 0.4 以前，网页版里 Bot 正在干活时点「新会话」会另开一条线；升级后这些线成了私聊较早的段，也一起导出。
- 私聊只带双方说的话。工具调用、思考过程、子智能体不带；图片不带本身，只在文字里留一个 `[图片 ×n]` 的标记。
- 群聊不导出。
- 文字里认得出的密钥、令牌会被遮成圆点，和分享对话截图时一样。
- 记忆用的是记忆页本来的列表（`memory-view`），不跑模型。
- `exportedAt`、`time` 都是 ISO 8601 的 UTC 字符串；`time` 缺失时表示原记录里没有时间。记忆的 `added` 原样照抄 DS Bot 的记录，不保证格式，只作参考。
