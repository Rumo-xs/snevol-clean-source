"""生成「按视角」的出图提示词：走 / 跳 / 转。

为什么改成一图多格：走路要 8 个关键姿势，如果一张一张出，
AI 每次都会重新捏一个人，8 帧连起来会抖。放在同一张图里是同一次采样，
造型天然一致，切开来就能播。

为什么必须是侧视：正面看走路，两条腿是在视线方向前后摆的，
投影到画面就是"原地交叉"。这是视角问题，调参数救不回来。

输出：3d/pet/PROMPTS_VIEWS.md
"""
import io

OUT_DIR = "<APP_ROOT>/3d/pet"

STYLE = (
    "Soft painterly illustration in the manner of Chinese ink-wash with light "
    "colour wash. Delicate ink contour lines, visible warm rice-paper grain in "
    "the flat areas, muted vermilion and ink tones with restrained saturation, "
    "soft diffused daylight, no hard rim light, no gloss, no 3D render look, "
    "no anime cel shading."
)

CHAR = (
    "A young Chinese woman, early twenties, long straight black hair in a loose "
    "high bun secured with a jade-green tassel hairpin, small face, warm "
    "dark-brown eyes, soft brows. Outfit: deep vermilion hanfu, crossed collar, "
    "gold thread embroidery along the cuffs and hem, wide sash at the waist, "
    "long translucent red outer robe with a high front slit, white thigh-high "
    "stockings, red embroidered flat shoes."
)

SIDE_FRAME = (
    "Strict side view: every figure faces the right edge of the frame with the "
    "same profile, same scale and the same horizontal baseline under her soles, "
    "orthographic side elevation, camera exactly at her chest height, no "
    "perspective, no foreshortening. Full body head-to-toe, never cropped. "
    "Plain empty off-white background, no floor line, no cast shadow, no frame, "
    "no border, no text, no watermark, no props, no other characters."
)


def build() -> str:
    out = io.StringIO()

    def w(x):
        out.write(x)

    w("# <NICKNAME>桌宠 · 侧面动作与转身（一图多格）\n\n")
    w("前面那 12 张是**正面**表情，这套补**侧面**的走/跳和**背面**的转身。\n")
    w("每张图里放多个姿势，同一次采样 → 造型一致，切开来就是序列帧。\n\n")
    w("尺寸：横图 16:9（`landscape_16_9`）。**格子数必须完全对上**，多了少了都要重出。\n\n")
    w("| # | 文件 | 格子 | 用途 |\n|---|---|---|---|\n")
    w("| 1 | `walk_side.png` | 2 行 × 4 列 = 8 | 走路循环 8 个关键姿势 |\n")
    w("| 2 | `jump_side.png` | 2 行 × 3 列 = 6 | 跳跃 6 个关键姿势 |\n")
    w("| 3 | `turn_3q.png` | 1 行 × 3 格 | 转身：正 / 背四分之三 / 背 |\n")
    w("\n---\n\n")

    # ---------------- 走路
    w("## 1. `walk_side.png` —— 走路 8 帧\n\n```\n")
    w("请调用你内置的 GenerateImage 工具生成一张图。\n")
    w("path 必须写成：%s/walk_side.png\n" % OUT_DIR)
    w("image_size 用横图 16:9。\n\n")
    w("prompt（原样传给 GenerateImage，不要改写、不要精简、不要翻译）：\n\n")
    w(STYLE + "\n\n")
    w(CHAR + "\n\n")
    w(
        "A walk-cycle character sheet: EIGHT full-body figures of the SAME woman "
        "in ONE image, laid out in TWO rows of FOUR, reading left to right then "
        "top to bottom. All eight are in strict side view facing the right edge "
        "with the same profile, same scale, and both soles on one shared "
        "horizontal baseline in each row. Orthographic side elevation, camera at "
        "chest height, no perspective. Full body head-to-toe, never cropped. "
        "Each figure sits centred inside its own cell with a clear empty margin on "
        "all four sides — no figure may touch or cross a cell edge. Plain empty "
        "off-white background, no floor line, no cast shadow, no frame, no text, "
        "no watermark, no props.\n\n"
    )
    w("Poses, in order (this is one complete stride, left leg then right leg):\n"
      "(1) contact — front heel just striking the ground ahead, back leg extended "
      "behind with the toe still down, arms opposite, torso upright;\n"
      "(2) down — weight sinking onto the front leg, front knee bent, back foot "
      "lifting;\n"
      "(3) passing — back leg swinging through under the body, knee lifted, body "
      "at its lowest point of the rise;\n"
      "(4) up — support leg straight, body at its highest, swing leg reaching "
      "forward;\n"
      "(5) contact — mirrored, right heel striking ahead, left leg extended back;\n"
      "(6) down — mirrored, sinking onto the right leg;\n"
      "(7) passing — mirrored, left leg swinging through;\n"
      "(8) up — mirrored, right leg straight and left leg reaching forward.\n")
    w("```\n\n")

    # ---------------- 跳跃
    w("## 2. `jump_side.png` —— 跳跃 6 帧\n\n```\n")
    w("请调用你内置的 GenerateImage 工具生成一张图。\n")
    w("path 必须写成：%s/jump_side.png\n" % OUT_DIR)
    w("image_size 用横图 16:9。\n\n")
    w("prompt（原样传给 GenerateImage，不要改写、不要精简、不要翻译）：\n\n")
    w(STYLE + "\n\n")
    w(CHAR + "\n\n")
    w(
        "A jump animation sheet: SIX full-body figures of the SAME woman in ONE "
        "image, laid out in TWO rows of THREE, reading left to right then top to "
        "bottom. All six in strict side view facing the right edge with the same "
        "profile and same scale. Orthographic side elevation, camera at chest "
        "height, no perspective. Full body head-to-toe, never cropped. Plain "
        "empty off-white background, no floor line, no cast shadow, no frame, "
        "no text, no watermark. Each figure centred in its own cell with clear "
        "margins, never touching a cell edge.\n\n"
    )
    w("Poses, in order:\n"
      "(1) standing ready, arms at her sides;\n"
      "(2) deep crouch, knees bent hard, torso leaning forward, arms swung back;\n"
      "(3) launch — legs fully extended, body stretched upward, arms swung up "
      "overhead, feet just leaving the ground;\n"
      "(4) airborne apex — knees tucked up toward her chest, arms high, robe and "
      "hair trailing upward;\n"
      "(5) falling — legs reaching down for the ground, arms coming down, robe "
      "flaring;\n"
      "(6) landing — knees bent to absorb, torso folded forward, arms forward "
      "for balance, robe settling.\n")
    w("```\n\n")

    # ---------------- 转身
    w("## 3. `turn_3q.png` —— 转身 3 格\n\n```\n")
    w("请调用你内置的 GenerateImage 工具生成一张图。\n")
    w("path 必须写成：%s/turn_3q.png\n" % OUT_DIR)
    w("image_size 用横图 16:9。\n\n")
    w("prompt（原样传给 GenerateImage，不要改写、不要精简、不要翻译）：\n\n")
    w(STYLE + "\n\n")
    w(CHAR + "\n\n")
    w(
        "A turn reference sheet: THREE full-body figures of the SAME woman in ONE "
        "row of three, same scale, same standing pose, feet on one shared "
        "baseline, full body head-to-toe in each cell. Same camera, same lens, "
        "same lighting in all three. Each figure centred in its own cell with clear "
        "margins, never touching a cell edge. Plain empty off-white background, "
        "no floor line, no cast shadow, no frame, no text, no watermark.\n\n"
    )
    w("Views, left to right:\n"
      "(1) front view, facing the viewer, arms relaxed;\n"
      "(2) three-quarter view from behind — turned about 135 degrees away, we "
      "see mostly her back and the far side of her face, hair covering most of "
      "it;\n"
      "(3) full back view — the back of her head, the bun and tassel hairpin "
      "clearly visible, the robe's back and hem from behind.\n")
    w("```\n\n")

    w("---\n\n")
    w("## 出完之后（我来做）\n\n")
    w("1. 按格子切分（2×4 / 2×3 / 1×3），去水印、抠图\n")
    w("2. 按**脚底基线**对齐、统一身高，输出等距序列帧\n")
    w("3. 走路接进 `anim.py` 的序列帧播放器，跳跃按 6 帧做一次性动画\n")
    w("4. 转身用「正 → 背四分之三 → 背」做三段过渡，替代现在那个镜像假转身\n\n")
    w("**合格线**：每格是同一个人；每格的脚在同一条基线上；")
    w("侧面朝同一方向；格子数一个不多一个不少。\n")
    return out.getvalue()


if __name__ == "__main__":
    text = build()
    path = OUT_DIR + "/PROMPTS_VIEWS.md"
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print("written", path, len(text), "chars")
