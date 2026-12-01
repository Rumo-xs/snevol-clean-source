# 书封面与插图库

> 一本书就是一个能带走的目录。封面和插图都放在书目录里，
> 不引用外部路径 —— 拷走整本书，图和字一起走。

---

## 封面

- 位置：`<书>/cover.png`（也认 jpg / jpeg / webp / gif / bmp）。
- **不写进 `book.json`**：引擎扫目录决定有没有封面。用户手工丢一张 `cover.jpg` 进去也算数。
- 设置方式：
  - 书库里鼠标移到封面上 →「设封面 / 换一张」；
  - 卡片右上「⋮」→「换封面…」；
  - 知识库 → 图片库 → 某张图 →「设为封面」（复用那张图，不重复存两份）。
- 移除：卡片「⋮」→「移除封面」，或悬停时封面上那颗删除按钮。**只删副本，不动原图。**

没有封面时不留白框：用书名本身排一个占位封面（毛笔字 + 一条朱砂线 + 「暂无封面」）。
空白会让人以为图加载失败。

## 图片库

- 位置：`<书>/images/`，元数据在 `images/index.json`。
- 入口：知识库左侧顶部「图片库 插图 / 封面」。
- 能力：多选上传、预览（可缩放）、设为封面、插入当前章、删除。
- 索引坏了不会让图片库打不开：`index.json` 解析失败时按目录里的文件重建一份。

```json
{
  "images": [
    {"id": "img001", "file": "img001.png", "title": "插图一", "tags": ["场景"],
     "created": 1794559069838, "width": 0, "height": 0}
  ]
}
```

`width/height` 留着但暂不填：引擎侧不做图像解码（纯 Dart 没有解码器），
界面用 Flutter 自带解码器按需读，尺寸对布局不构成约束。

## 正文里怎么插

插入的是标准 Markdown：

```
![插图一](images/img001.png)
```

- **相对路径**（相对书目录），不是绝对路径。绝对路径换机器就全断。
- 插入时前后自动补空行，保证它单独成段。
- 编辑器不会把图铺在正文里（那需要重排文字、会毁掉撤销与选区），
  而是在**该行右侧**显示一个 30×30 缩略块，点开看大图。
- 图片文件被删后，缩略块显示"图片缺失"，正文里的标记仍在 —— 不悄悄改用户的稿子。

## 导出

EPUB 会带上封面和正文引用到的插图：

- 封面 → `OEBPS/images/cover.*` + `properties="cover-image"`（同时写 EPUB2 的 `<meta name="cover">`）。
- 插图 → `OEBPS/images/...`，xhtml 里是 `<p class="figure"><img .../></p>`，
  CSS 给了 `max-width:100%`。
- 只打包**正文真正引用到**的图，图片库里没被用到的不会塞进包里。
- TXT 导出不带图（纯文本格式使然）。

## 接口（Dart 引擎）

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/v1/projects/{pid}/cover` | 当前封面路径（空 = 没有） |
| PUT | `/v1/projects/{pid}/cover` | `{path}` 复制一张图当封面 |
| DELETE | `/v1/projects/{pid}/cover` | 移除封面 |
| GET | `/v1/projects/{pid}/images` | 图片列表（带绝对路径） |
| POST | `/v1/projects/{pid}/images` | `{path,title,tags}` 加入图片库 |
| PUT | `/v1/projects/{pid}/images/{id}` | 改标题/标签 |
| POST | `/v1/projects/{pid}/images/{id}/cover` | 用这张图当封面 |
| DELETE | `/v1/projects/{pid}/images/{id}` | 删除（只删书目录里的副本） |

`GET /v1/projects` 与 `GET /v1/projects/{pid}` 返回的 project 里多了 `cover` 字段（绝对路径）。

## 已知边界

| 项 | 现状 |
|---|---|
| Python 引擎 | 封面/图片库接口目前只在 Dart 引擎实现（默认跑的就是它）；切 Python 引擎时书库不显示封面 |
| 大图 | 直接读原图，不做缩略图缓存。几十张 4K 图的书，书库滚动会偏重 |
| 图片格式 | png / jpg / jpeg / webp / gif / bmp；单张上限 30 MB |
| 删除图片 | 不检查正文引用；已插入的标记会变成断链，需要手动删那一行 |

## 验证

```bash
cd engine_dart
dart run tool/assets_smoke.dart      # 封面与图片库的增删查、索引落盘
dart run tool/epub_asset_smoke.dart  # EPUB 是否真的把封面和插图打进包
cd ../app && flutter test integration_test/assets_showcase_test.dart -d windows
```
