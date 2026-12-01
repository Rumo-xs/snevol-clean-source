"""压力测试框架：每个用例有明确断言，跑完出报告。

设计参照 agent 评估的通用维度：
    任务完成 / 工具选择 / 多步稳定 / 长程一致 / 鲁棒性 / 可恢复 / 成本延迟

约定：
- 每个 t*.py 暴露 CASES = [(name, fn), ...]
- fn(ctx) 抛 AssertionError 表示失败，返回 str 表示附注
- 不依赖模型的用例是 ROUND 1，秒级可重复，用作每轮回归
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import time
import traceback
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent

# 压测必须跑在隔离的运行态里。
# 之前 SNEVOL_HOME 直接指向仓库根的 .runtime —— 那是**真实**运行态：里面有用户的
# 用量库、密钥（.runtime/data/config/key/*.json）、以及一个活着的 JetHub 网关。
# 后果有两层：① 压测会往用户的账本里记假账；② 记忆回落会真的发起网络请求，
# 单章回落卡在 600s 读超时上，整轮压测看着像「死锁」。
# 现在每轮开一个干净的 home，密钥与厂商体系都不继承；需要真模型的轮次
# 显式设 SNEVOL_STRESS_REAL=1 才会复用真实运行态。
_REAL_HOME = ROOT / ".runtime"
if os.environ.get("SNEVOL_STRESS_REAL") == "1":
    HOME = _REAL_HOME
else:
    HOME = _REAL_HOME / "stress-home"

os.environ["SNEVOL_HOME"] = str(HOME)
os.environ.setdefault("SNEVOL_PROJECTS_DIR", str(HOME / "projects"))
os.environ.setdefault("SNEVOL_JETHUB", "0")
os.environ.setdefault("SNEVOL_VENDOR_DIRECT", "0")
sys.path.insert(0, str(ROOT / "engine"))

REPORT_DIR = ROOT / ".runtime" / "stress"


def assert_isolated() -> None:
    """防线：隔离失效时立刻炸，别等污染完用户数据才发现。"""
    from snevol.paths import HOME_DIR, KEY_DIR

    if os.environ.get("SNEVOL_STRESS_REAL") == "1":
        return
    if Path(HOME_DIR).resolve() == _REAL_HOME.resolve():
        raise AssertionError("压测正在使用真实运行态（SNEVOL_HOME 未隔离）")
    if (KEY_DIR / "JETHUB_API_KEY.json").exists():
        raise AssertionError(f"隔离环境里出现了真实密钥：{KEY_DIR}")



@dataclass
class Result:
    name: str
    ok: bool
    ms: int
    note: str = ""
    error: str = ""


@dataclass
class Report:
    round_name: str
    results: list[Result] = field(default_factory=list)

    @property
    def passed(self) -> int:
        return sum(1 for r in self.results if r.ok)

    @property
    def failed(self) -> int:
        return sum(1 for r in self.results if not r.ok)

    def add(self, r: Result) -> None:
        self.results.append(r)

    def to_dict(self) -> dict:
        return {
            "round": self.round_name,
            "at": time.strftime("%Y-%m-%d %H:%M:%S"),
            "total": len(self.results),
            "passed": self.passed,
            "failed": self.failed,
            "cases": [r.__dict__ for r in self.results],
        }

    def save(self) -> Path:
        REPORT_DIR.mkdir(parents=True, exist_ok=True)
        stamp = time.strftime("%m%d-%H%M%S")
        path = REPORT_DIR / f"{stamp}-{self.round_name}.json"
        path.write_text(json.dumps(self.to_dict(), ensure_ascii=False, indent=2),
                        encoding="utf-8")
        return path


TEST_PREFIX = "st-"


def fresh_project(name: str) -> str:
    """建一个干净的测试项目。用固定前缀，便于每次跑前整体清空。

    不用 store.create 是因为它按中文标题生成时间戳 id，事后认不出来。
    """
    import hashlib

    from snevol.project import store

    pid = TEST_PREFIX + hashlib.md5(f"{name}{time.time()}".encode()).hexdigest()[:8]
    project = store.Project(id=pid, title=name, created=time.time(), updated=time.time())
    store.save(project)
    (store.PROJECTS_DIR / pid / "chapters").mkdir(parents=True, exist_ok=True)
    return pid


def purge_stale() -> int:
    """清掉上一轮可能残留的测试项目。"""
    from snevol.project import store

    if not store.PROJECTS_DIR.exists():
        return 0
    n = 0
    for d in store.PROJECTS_DIR.iterdir():
        if d.is_dir() and d.name.startswith(TEST_PREFIX):
            shutil.rmtree(d, ignore_errors=True)
            if not d.exists():
                n += 1
    return n


def reset_home() -> int:
    """隔离环境下整棵书库清空。

    只清本轮的隔离 home —— 真实书库一行都不碰（assert_isolated 已经把关）。
    为什么连非 st- 前缀的也清：上一轮崩在半路留下的项目名可能不是 st- 开头
    （用户改过书名、迁移过来的书），留着会让「整库扫描」这类用例的数字
    每跑一次都不一样。
    """
    from snevol.project import store

    if Path(HOME).resolve() == _REAL_HOME.resolve() or not store.PROJECTS_DIR.exists():
        return 0
    n = 0
    for d in store.PROJECTS_DIR.iterdir():
        if not d.is_dir():
            continue
        for _ in range(3):
            shutil.rmtree(d, ignore_errors=True)
            if not d.exists():
                break
            time.sleep(0.05)
        if not d.exists():
            n += 1
    return n


def cleanup(pid: str) -> None:
    """Windows 上句柄没释放时 rmtree 会静默失败，重试几次。"""
    from snevol.project import store

    path = store.PROJECTS_DIR / pid
    for _ in range(4):
        shutil.rmtree(path, ignore_errors=True)
        if not path.exists():
            return
        time.sleep(0.08)
    # 还删不掉就逐个文件删
    if path.exists():
        for f in path.rglob("*"):
            try:
                f.unlink(missing_ok=True)
            except OSError:
                pass
        shutil.rmtree(path, ignore_errors=True)


def _project_ids() -> set[str]:
    """按目录扫，不用 list_projects —— 被写坏的项目会被 list 跳过，漏清理。"""
    from snevol.project import store

    if not store.PROJECTS_DIR.exists():
        return set()
    return {d.name for d in store.PROJECTS_DIR.iterdir() if d.is_dir()}


def run_round(name: str, modules: list[str], verbose: bool = True) -> Report:
    assert_isolated()
    from snevol.paths import ensure_dirs

    ensure_dirs()
    report = Report(round_name=name)
    reset_home()
    before = _project_ids()
    for mod_name in modules:
        mod = __import__(f"tests.stress.{mod_name}", fromlist=["CASES"])
        for case_name, fn in getattr(mod, "CASES", []):
            t0 = time.perf_counter()
            try:
                note = fn() or ""
                ok, err = True, ""
            except AssertionError as exc:
                ok, err, note = False, str(exc), ""
            except Exception as exc:  # noqa: BLE001
                ok, err, note = False, f"{type(exc).__name__}: {exc}", ""
                if verbose:
                    traceback.print_exc()
            ms = int((time.perf_counter() - t0) * 1000)
            report.add(Result(f"{mod_name}.{case_name}", ok, ms, str(note)[:200], err[:400]))
            if verbose:
                mark = "PASS" if ok else "FAIL"
                print(f"  [{mark}] {case_name:34s} {ms:5d}ms  {note if ok else err}", flush=True)

    for pid in _project_ids() - before:
        cleanup(pid)

    path = report.save()
    print(f"\n{'='*66}")
    print(f"轮次 {name}: {report.passed}/{len(report.results)} 通过，"
          f"{report.failed} 失败")
    print(f"报告 {path}")
    return report
