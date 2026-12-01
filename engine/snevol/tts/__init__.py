"""有声小说：切句、音色、云合成、ffmpeg 拼接。

对位 `engine_dart/lib/src/tts*.dart`。两边产物目录与 json 字段一致。
"""

from . import cloud, ffmpeg, script, service, voices

__all__ = ["cloud", "ffmpeg", "script", "service", "voices"]
