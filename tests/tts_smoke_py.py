"""Python 引擎的有声小说冒烟测试（与 Dart 侧 tool/tts_smoke.dart 对齐）。

不需要真云服务：本地假 /audio/speech 返回真实 mp3。
用法：python tests/tts_smoke_py.py
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent / ".tts-smoke-py"
if ROOT.exists():
    shutil.rmtree(ROOT)
(ROOT / "home").mkdir(parents=True)
(ROOT / "projects").mkdir(parents=True)

os.environ["SNEVOL_HOME"] = str(ROOT / "home")
os.environ["SNEVOL_PROJECTS_DIR"] = str(ROOT / "projects")
os.environ.setdefault(
    "SNEVOL_FFMPEG",
    "D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe",
)
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "engine"))

from snevol.llm.registry import registry  # noqa: E402
from snevol.paths import KEY_DIR, PROJECTS_DIR  # noqa: E402
from snevol.project import store  # noqa: E402
from snevol.tts import ffmpeg, service, voices  # noqa: E402

SAMPLE = """第一章 退潮

雨下了整整三天。林知夏站在窗前，看着院子里那口井。

“你还要等到什么时候？”沈砚把伞收起来，靠在门边。

林知夏没有回头。“等到水退下去。”

（她其实知道，水不会再退了。）

沈砚沉默了一会儿，忽然笑了：“那就等。”"""


def make_clip(path: Path) -> bytes:
    tools = ffmpeg.locate()
    if not tools["ready"]:
        raise SystemExit("需要 ffmpeg 生成测试音频")
    ok, msg = ffmpeg.run(["-y", "-f", "lavfi", "-i",
                          "sine=frequency=440:duration=1.2", "-q:a", "9", str(path)])
    if not ok:
        raise SystemExit(f"生成测试音频失败：{msg}")
    return path.read_bytes()


CLIP = b""
REQUESTS = {"n": 0}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802
        length = int(self.headers.get("content-length") or 0)
        _ = self.rfile.read(length)
        if self.path.endswith("/audio/speech"):
            REQUESTS["n"] += 1
            time.sleep(0.02)
            self.send_response(200)
            self.send_header("content-type", "audio/mpeg")
            self.send_header("content-length", str(len(CLIP)))
            self.end_headers()
            self.wfile.write(CLIP)
            return
        self.send_response(404)
        self.end_headers()

    def log_message(self, *args):  # 静音
        return


async def wait_done(pid: str, cid: str) -> dict:
    for _ in range(200):
        prog = service.read_progress(pid, cid)
        state = service.chapter_state(pid, cid)
        if not prog.get("running") and not state.get("running"):
            if prog.get("phase") == "error":
                raise SystemExit(f"合成失败：{prog.get('message')}")
            return state
        await asyncio.sleep(0.1)
    raise SystemExit("合成超时")


def expect(ok: bool, what: str) -> None:
    if not ok:
        raise SystemExit(f"断言失败：{what}")
    print(f"  ✓ {what}")


async def main() -> None:
    global CLIP
    fixture = ROOT / "clip.mp3"
    CLIP = make_clip(fixture)
    print(f"ffmpeg = {ffmpeg.locate()['ffmpeg']}")

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]

    (ROOT / "home" / "providers").mkdir(parents=True, exist_ok=True)
    (ROOT / "home" / "providers" / "fake.json").write_text(json.dumps({
        "id": "fake", "label": "假 TTS", "protocol": "openai",
        "base_url": f"http://127.0.0.1:{port}/v1",
        "auth": {"type": "bearer", "key_ref": "FAKE_API_KEY"},
        "models": [{"id": "fake-tts", "caps": ["tts"]}],
        "tts_default_model": "fake-tts",
    }, ensure_ascii=False), encoding="utf-8")
    KEY_DIR.mkdir(parents=True, exist_ok=True)
    (KEY_DIR / "FAKE_API_KEY.json").write_text(
        json.dumps({"ref": "FAKE_API_KEY", "key": "test"}), encoding="utf-8")
    (ROOT / "home" / "tts").mkdir(parents=True, exist_ok=True)
    (ROOT / "home" / "tts" / "voices.json").write_text(json.dumps([
        {"provider": "fake", "model": "fake-tts", "voice": "v1", "label": "测试女声", "gender": "female"},
        {"provider": "fake", "model": "fake-tts", "voice": "v2", "label": "测试男声", "gender": "male"},
        {"provider": "fake", "model": "fake-tts", "voice": "v3", "label": "测试女声二", "gender": "female"},
    ], ensure_ascii=False), encoding="utf-8")
    registry.reload()

    project = store.create("冒烟测试书")
    chapter = store.add_chapter(project.id, "第一章 退潮")
    store.write_chapter(project.id, chapter.id, SAMPLE)
    project = store.get(project.id)
    project.characters.append(store.Character(id="c1", name="林知夏", gender="女"))
    project.characters.append(store.Character(id="c2", name="沈砚", gender="男"))
    store.save(project)

    script = service.script(project.id, chapter.id)
    print("\n== 切句 ==")
    for seg in script["segments"]:
        print(f"{seg['index']} [{seg['kind']}] {seg['speaker']}: {seg['text']}")
    expect(bool(script["segments"]), "切句不为空")
    expect(any(s["speaker"] == "林知夏" for s in script["segments"]), "认出林知夏")
    expect(any(s["speaker"] == "沈砚" for s in script["segments"]), "认出沈砚（含说话人后置）")
    expect(any(s["kind"] == "inner" for s in script["segments"]), "识别内心独白")

    started = service.start_chapter(project.id, chapter.id)
    expect(bool(started.get("ok")), "合成已启动")
    state = await wait_done(project.id, chapter.id)
    rows = state["segments"]
    print("\n== 合成结果 ==")
    for s in rows:
        print(f"{s['index']} {s['status']} {s['speaker']} {s['dur']}s")
    expect(len(rows) == len(script["segments"]), f"段数一致 {len(rows)}/{len(script['segments'])}")
    expect(all(s["status"] == "ok" for s in rows), "全部合成成功")
    expect(all(s["path"] for s in rows), "每段都有文件")
    expect(REQUESTS["n"] == len(rows), f"请求数 = 段数（{REQUESTS['n']}）")
    expect(bool(state["audio"]) and Path(state["audio"]).exists(), "整章 mp3 已生成")
    expect(state["duration"] > 0, "整章时长可探测")

    before = REQUESTS["n"]
    service.start_chapter(project.id, chapter.id)
    await wait_done(project.id, chapter.id)
    expect(REQUESTS["n"] == before, "二次合成全部命中缓存")

    retry = await service.run_segment(project.id, chapter.id, 0)
    expect(bool(retry.get("ok")), "单段重试成功")
    expect(REQUESTS["n"] == before + 1, "单段重试只打一次上游")

    chapter_export = await service.export_chapter(project.id, chapter.id)
    expect(bool(chapter_export.get("ok")), f"导出本章：{chapter_export.get('path')}")
    book_export = await service.export_book(project.id)
    expect(bool(book_export.get("ok")), f"导出整本：{book_export.get('path')}")

    cast = service.ensure_cast(project.id)
    print("\n配音表：", cast["narrator"]["voice"], cast["characters"])
    expect(bool(cast["narrator"]["voice"]), "旁白有音色")
    expect("林知夏" in cast["characters"], "林知夏被自动分配音色")
    expect(cast["characters"]["林知夏"]["voice"] != cast["narrator"]["voice"],
           "角色没有和旁白撞音")

    server.shutdown()
    print(f"\n产物目录：{PROJECTS_DIR}")
    print("SMOKE OK")


if __name__ == "__main__":
    asyncio.run(main())
