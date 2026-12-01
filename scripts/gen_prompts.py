"""生成 12 段可直接复制的出图提示词（姿势版）。

三个固定块：画风 / 角色 / 机位（技术约束，只管能不能对齐，不管姿势）。
每张单独给「姿势 + 表情」——姿势是情绪的一半，不能全站成一个样。

一条硬约束写进机位块：**双脚原地不动、站距一致**。
否则切表情时下半身会跳，看起来像换了个模型，不像她在动。

路径一律正斜杠：Windows 认，且能绕开转义层吃掉反斜杠的问题（踩过）。
"""

import io

STYLE = (
    "Soft painterly illustration in the manner of Chinese ink-wash with light "
    "colour wash. Delicate ink contour lines, visible warm rice-paper grain in "
    "the flat areas, muted vermilion and ink tones with restrained saturation, "
    "soft diffused daylight, no hard rim light, no gloss, no 3D render look, "
    "no anime cel shading."
)

CHAR = (
    "A young Chinese woman, early twenties, long straight black hair in a loose "
    "high bun secured with a jade-green tassel hairpin, a few fine strands "
    "framing her face, small face, warm dark-brown eyes, soft brows. "
    "Outfit: deep vermilion hanfu, crossed collar, gold thread embroidery along "
    "the cuffs and hem, wide sash tied at the waist, long translucent red outer "
    "robe with a high front slit, white thigh-high stockings, red embroidered "
    "flat shoes."
)

# 只管"能不能对齐"，不管姿势。姿势在每张的 POSE 里。
FRAME = (
    "One single full-body figure, standing, centred in the frame, head near the "
    "top edge, the soles of both shoes resting on one horizontal line near the "
    "bottom edge, the entire body head-to-toe fully visible and never cropped. "
    "Her two feet stay planted on exactly the same spot with the same stance "
    "width as the reference — the feet must not step, shift or cross, only the "
    "upper body, arms and head change. Same camera height, straight-on "
    "eye-level, same lens. Plain empty off-white background, no floor line, no "
    "cast shadow, no frame, no border, no text, no watermark, no props, no "
    "other characters."
)

# name, 用途, 姿势, 表情
ITEMS = [
    ("calm", "平静·默认",
     "She stands upright and relaxed, shoulders level and slightly lowered, "
     "both arms hanging naturally at her sides, head straight, weight even on "
     "both feet.",
     "Face calm and composed, a faint closed-lip smile, eyes softly focused "
     "forward."),
    ("happy", "开心·得意",
     "Her shoulders are lifted a little and drawn back, one hand raised to her "
     "chest in a small proud gesture, the other arm relaxed, chin lifted, head "
     "tipped slightly back, weight shifted a touch forward onto the balls of "
     "her feet without moving them.",
     "Face delighted, eyes curved into crescents, a real smile showing a little "
     "teeth."),
    ("sad", "委屈·被骂",
     "Her shoulders are drawn in and hunched, chest slightly collapsed, head "
     "hanging low, both hands clasped together in front of her waist twisting "
     "the edge of her sleeve, weight shifted back, knees very slightly bent.",
     "Face aggrieved and pouting, inner brows raised and drawn together, eyes "
     "glistening with unshed tears, lower lip pushed out, cheeks faintly "
     "flushed."),
    ("sleepy", "无聊·犯困",
     "Her shoulders sag, head lolls to one side, one hand raised to cover a "
     "yawn at her mouth, the other arm hanging limp, weight resting on one leg "
     "with the other knee slightly bent.",
     "Face sleepy and bored, eyes half-lidded and drooping, mouth open in a "
     "small yawn."),
    ("panic", "慌张·出错",
     "Her upper body leans back, both hands lifted and held close to her chest "
     "as if startled, shoulders raised high, chin pulled in, toes turned "
     "slightly outward while the feet stay in place.",
     "Face startled and anxious, eyes wide open, brows raised high, mouth in a "
     "small \"o\"."),
    ("content", "满足·写完",
     "She stands very steady with her shoulders sunk and relaxed, both hands "
     "folded one over the other in front of her lower belly, chin dipped a "
     "little, back straight.",
     "Face quietly satisfied, a gentle closed-mouth smile, eyes warm and "
     "half-closed."),
    ("reading", "专注·看稿",
     "Her upper body tips slightly forward, head lowered as if reading a page "
     "just below her eye level, one hand raised in front of her chest as if "
     "steadying a sheet of paper, the other arm hanging down.",
     "Face attentive, brows faintly drawn, lips together, eyes focused "
     "downward."),
    ("surprise", "惊喜·被叫",
     "Both hands come up in front of her chest, shoulders lifted, head tipped "
     "forward a little, weight rising slightly onto her toes without the feet "
     "moving.",
     "Face full of delighted surprise, brows up, eyes bright and wide, mouth "
     "open in a small smile."),
    ("glance", "侧头·看你",
     "Her torso stays almost still while her head turns toward the right side "
     "of the frame, one hand resting lightly at her waist, weight settled on "
     "one leg with the hip slightly cocked.",
     "Face curious and a little shy, lips slightly parted, eyes glancing to the "
     "side."),
    ("blink_closed", "眨眼·全闭",
     "Same relaxed upright stance as the calm image: shoulders level, both arms "
     "hanging naturally at her sides.",
     "Eyes fully closed in a calm blink, face otherwise neutral and relaxed."),
    ("blink_half", "眨眼·半闭",
     "Same relaxed upright stance as the calm image: shoulders level, both arms "
     "hanging naturally at her sides.",
     "Eyes half closed, mid-blink, face otherwise neutral."),
    ("blink_smile", "眨眼·笑眼",
     "Same relaxed upright stance as the calm image, shoulders level, both arms "
     "hanging naturally at her sides.",
     "Eyes closed in a smiling squint, corners of the mouth lifted."),
]

POSE_ZH = {'calm': '站直、双手垂在身侧', 'happy': '抬肩、一手抚胸、下巴微抬', 'sad': '缩肩含胸、低头、双手绞袖', 'sleepy': '肩塌、歪头、一手掩口打哈欠', 'panic': '后仰、双手护胸、耸肩', 'content': '双手叠在小腹前、站得很稳', 'reading': '上身前倾、低头、一手托纸', 'surprise': '双手抬到胸前、耸肩', 'glance': '头转向右侧、一手搭腰', 'blink_closed': '沿用平静站姿', 'blink_half': '沿用平静站姿', 'blink_smile': '沿用平静站姿'}

OUT_DIR = "<APP_ROOT>/3d/pet"


def build() -> str:
    out = io.StringIO()

    def w(s: str) -> None:
        out.write(s)

    w("# <NICKNAME>桌宠 · 12 张单人单图（姿势随情绪变）\n\n")
    w("每段**整块复制**，粘进 Trae 发一次，一段 = 一次生成。不要合并。\n\n")
    w("- 三个固定块只管画风、角色、机位；**姿势和表情在每段自己的 POSE 里**\n")
    w("- 机位块写死了「双脚原地不动、站距一致」——这是切表情时下半身不跳的前提\n")
    w("- 尺寸：竖图 2:3（`image_size` 用 `portrait_2_3`，不认就 `portrait_3_4`）\n\n")
    w("| # | 文件 | 用途 | 姿势 |\n|---|---|---|---|\n")
    for i, (name, desc, pose, _) in enumerate(ITEMS, 1):
        w("| {} | `{}.png` | {} | {} |\n".format(i, name, desc, POSE_ZH[name]))
    w("\n---\n\n")

    for i, (name, desc, pose, face) in enumerate(ITEMS, 1):
        w("## {}. `{}.png` —— {}\n\n".format(i, name, desc))
        w("```\n")
        w("请调用你内置的 GenerateImage 工具生成一张图。\n")
        w("path 必须写成：{}/{}.png\n".format(OUT_DIR, name))
        w("image_size 用竖图 2:3（1024x1536）。\n\n")
        w("prompt（原样传给 GenerateImage，不要改写、不要精简、不要翻译）：\n\n")
        w(STYLE + "\n\n")
        w(CHAR + "\n\n")
        w(FRAME + "\n\n")
        w("Pose: " + pose + "\n\n")
        w(face + "\n")
        w("```\n\n")

    w("---\n\n")
    w("## 出完之后的处理（我来做）\n\n")
    w("去水印 → 抠图（白底转透明）→ 归一化（按脚底基线与身高对齐、色温统一）")
    w(" → 裁到统一画布 → 写 `atlas.json` 锚点 → 归位 `app/assets/pet/`。\n\n")
    w("**合格线**：全身不被切、双脚在同一条基线上、手指不畸形、")
    w("背景干净无投影无地平线、不是 CG/3D 渲染感。\n")
    return out.getvalue()


if __name__ == "__main__":
    text = build()
    path = OUT_DIR + "/PROMPTS_ALL.md"
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print("written", path, len(text), "chars,", text.count("Pose: "), "poses")
