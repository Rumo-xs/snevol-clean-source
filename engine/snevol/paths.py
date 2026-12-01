"""全项目路径的唯一来源。禁止在其他模块用 dirname(__file__) 拼路径。"""

from __future__ import annotations

import os
from pathlib import Path

PKG_DIR = Path(__file__).resolve().parent
ENGINE_ROOT = PKG_DIR.parent
REPO_ROOT = ENGINE_ROOT.parent

PROVIDERS_DIR = ENGINE_ROOT / "providers"
PROMPTS_DIR = ENGINE_ROOT / "prompts"
CONTRACTS_DIR = ENGINE_ROOT / "contracts"

_OVERRIDE_HOME = "SNEVOL_HOME"


def runtime_home() -> Path:
    """运行态根目录。测试或隔离实例可用 SNEVOL_HOME 指向别处。"""
    env = os.environ.get(_OVERRIDE_HOME)
    if env:
        return Path(env).expanduser().resolve()
    base = os.environ.get("LOCALAPPDATA") or os.path.expanduser("~/.local/share")
    return Path(base) / "Snevol"


HOME_DIR = runtime_home()
DATA_DIR = HOME_DIR / "data"
# 统一配置目录：所有凭据/密钥都落这里，一个 ref 一个 JSON 文件。
# 为什么不再用一个 secrets.json：单个文件一旦写坏，所有厂商一起 401；
# 分文件后单条损坏只影响它自己，也方便单独备份/审计。
CONFIG_DIR = DATA_DIR / "config"
KEY_DIR = CONFIG_DIR / "key"
DB_PATH = DATA_DIR / "snevol.db"
SECRETS_PATH = HOME_DIR / "secrets.json"   # 旧的单文件存储，仅用于迁移
LOG_DIR = HOME_DIR / "logs"
CACHE_DIR = HOME_DIR / "cache"


def projects_root() -> Path:
    """小说库根目录。

    优先用 SNEVOL_PROJECTS_DIR —— 界面启动引擎时会把它指向 exe 同级的 project/，
    于是每本书就是一个肉眼可读的目录（`project/门后/`），拷走就能带走整本书。
    没设时退回运行态目录（测试、无界面场景）。
    """
    env = os.environ.get("SNEVOL_PROJECTS_DIR")
    if env:
        return Path(env).expanduser().resolve()
    return HOME_DIR / "projects"


PROJECTS_DIR = projects_root()


def ensure_dirs() -> None:
    for d in (DATA_DIR, LOG_DIR, CACHE_DIR, PROJECTS_DIR, KEY_DIR):
        d.mkdir(parents=True, exist_ok=True)


def user_provider_dirs() -> list[Path]:
    """用户自定义厂商目录，优先级高于内置。"""
    return [HOME_DIR / "providers", ENGINE_ROOT / "providers"]
