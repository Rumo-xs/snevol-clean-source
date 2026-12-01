"""拉力对照：同一场景、同一模型，只改「brief 里有没有欲望」。

A 事件流：告诉模型"发生哪几件事"—— 这就是现在写小说时的输入形态。
D 场景卡：告诉模型"这一场谁想要什么、谁挡着、不问的代价、结尾落在哪个物证上"。

判据不是字数，是四件可数的东西：
  1. 未解答问题（章末悬念）—— 有没有一个"下一章必须看"的钩子
  2. 解释性叙述（他知道/他明白/那不是/显然）—— 读者该自己推的地方，被叙述者代做了
  3. 物件锚（具体道具被反复触碰的数量）—— 情绪的外化
  4. 试问次数（人物是否真的试图改变局面）

用法：
    python scripts/pull_ab.py
产物：.runtime/ab/{A_flat,D_scene}.txt
"""

from __future__ import annotations

import json
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from scene_ab import OUT, _stream, system_prompt, tokens_from  # noqa: E402
from wb_chat_probe import DEFAULT_CRED  # noqa: E402

MODEL = "deepseek-v4.1-flash"

SETUP = """【人物】
陆春媛，45 岁，金鼎律所主任，法学院客座教授。说话短，话里不带情绪，越冷的时候越慢。
陈默，23 岁，她的儿子，在读大四。戴眼镜，说话轻，习惯把话咽回去。
【地点与时间】
今天傍晚六点，金鼎大厦十八层，律所办公区。刚散了一场会。
"""

# ---- A：事件流（现状输入形态）
A_BRIEF = """【要写什么】
陈默傍晚去金鼎大厦十八层给母亲陆春媛送粥。她在会议室训一个改错法条的年轻律师，
散会后出来，对他很温柔，让他坐十分钟。她签文件，他坐着看手机。后来她接了个电话，
走到窗边，说有事要先走。"""

A_HARD = """【硬要求】
1. 不少于 1500 字，不超过 1700 字。写满之前不要收尾，不要写"未完待续"或任何总结。
2. 开头紧接场景，不要重新交代场景、不要复述前情。
3. 对话占三成以上，每个人说话有自己的口癖，不要所有人一个腔调。
4. 每个段落推进一件事：动作、信息或关系变化，任选其一。
   不要写"他感到""她意识到"这类概述。
5. 只输出正文，不要标题、不要分节、不要任何说明。"""

# ---- D：场景卡（想要 / 阻碍 / 代价 / 落点）
D_BRIEF = """【这一场戏】
陈默下午六点上到十八层，名义上是送粥。上周三她一夜没回，他手机里有一张照片：
她上车的时候，副驾上有一只手，不是她的。

他想问。这一场里他会试着问两次：
第一次在她散会出来、对他温柔的时候，被她的温柔挡了回来；
第二次在快问出口的时候，被一个电话打断。

她想要的：让他早些回去，别看见桌上那份文件夹。
他要付的代价：这一次不问，下次就更问不出口。

结尾不许落在心理活动上。要落在一个具体的物证上 —— 他看见了一样不该看见的东西，
这一章就停在那里。"""

D_HARD = """【怎么写】
- 这一场只做一件事：他试了两次，都没问出来。不要写散会之后还发生别的剧情。
- 她是好人，也是挡他的人。不要把她写成反派，也不要写她心虚。
- 他问出口的方式要绕：问她累不累、问她上周三几点回的、问她要不要加点热水。
  不要让他直接问"你上周三去哪了"。
- 全篇不许出现"他知道""他明白""他不敢""那不是""显然"这类替读者下结论的句子。
- 「」内是台词，其余是白描。白描只写看得见、听得见、摸得着的东西。
- 1500 字左右。只输出正文。"""


def call(tok: str, user: str, tag: str) -> str:
    t0 = time.time()
    r = _stream(tok, system_prompt(), user, 16000)
    text = r["text"]
    (OUT / f"{tag}.txt").write_text(text, encoding="utf-8")
    n = len(re.sub(r"\s", "", text))
    print(f"  [{tag}] {n} 字 / {time.time()-t0:.1f}s / finish={r['finish']}", flush=True)
    meta = {"tag": tag, "chars": n, "finish": r["finish"], "usage": r["usage"]}
    (OUT / f"{tag}.json").write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")
    return text


# ---------------------------------------------------------------- 打分

SENT = re.compile(r"[。！？；…]+|\n\s*\n")
DIALOG = re.compile(r'^\s*[「“"]')

EXPLAIN = ["他知道", "她知道", "他明白", "她明白", "他不敢", "她不敢", "那不是", "这不是",
           "他感到", "她感到", "他意识到", "她意识到", "显然", "其实", "心里想", "他觉得",
           "她觉得", "他知道自己", "好像是", "像是在", "仿佛"]
OBJECTS = ["粥", "保温袋", "文件夹", "笔", "眼镜", "手机", "屏幕", "门", "椅子", "杯",
           "纸", "便签", "票", "车", "钥匙", "包", "鞋", "窗", "灯", "袖", "扣"]


def score(name: str, t: str) -> dict:
    paras = [p.strip() for p in re.split(r"\n\s*\n", t) if p.strip()]
    sents = [s.strip() for s in SENT.split(t) if len(s.strip()) >= 2]
    n = max(1, len(re.sub(r"\s", "", t)))
    ex = sum(t.count(w) for w in EXPLAIN)
    ob = sum(t.count(w) for w in OBJECTS)
    asks = len(re.findall(r"[？?]", t))
    dia = sum(1 for p in paras if DIALOG.match(p))
    tail = "".join(paras[-3:])
    # 章末钩子：末三节里有没有"物证 + 未解释"
    hook = any(w in tail for w in ["票", "便签", "号码", "名字", "照片", "日期", "上周三", "字迹"])
    return {
        "组": name,
        "字数": n,
        "段数": len(paras),
        "段长中位": sorted(len(p) for p in paras)[len(paras) // 2],
        "解释句": ex,
        "解释/千字": round(ex / n * 1000, 1),
        "物件锚": ob,
        "问号数": asks,
        "对话段%": round(dia / len(paras) * 100),
        "章末物证钩": "有" if hook else "无",
    }


def main() -> int:
    toks = tokens_from(DEFAULT_CRED)
    if not toks:
        print("没有凭据")
        return 1
    tok = toks[0]["token"]
    OUT.mkdir(parents=True, exist_ok=True)

    a = call(tok, f"{SETUP}\n{A_BRIEF}\n{A_HARD}", "A_flat")
    d = call(tok, f"{SETUP}\n{D_BRIEF}\n{D_HARD}", "D_scene")

    rows = [score("A 事件流（现状）", a), score("D 场景卡（拉力）", d)]
    cols = list(rows[0].keys())
    w = {k: max(len(k) * 2, *(len(str(r[k])) for r in rows)) for k in cols}
    print()
    print("  " + " | ".join(k.ljust(w[k]) for k in cols))
    for r in rows:
        print("  " + " | ".join(str(r[k]).ljust(w[k]) for k in cols))
    (OUT / "pull_scores.json").write_text(json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
