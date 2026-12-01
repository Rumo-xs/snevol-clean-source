"""临时验证代理：转发到真网关，但在「模型已经写过正文之后」注入一次门响应。

用途：端到端复现 run 20261115-175748 的形态 —— 真模型真改了章节，
最后一步被通道掐成空（无 usage），看 agent 的 final 会不会用台账兜底。

跑法：python scripts/_e2e_proxy.py 8792 8472
"""
import json
import sys
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = "http://127.0.0.1:8472"
EMPTY = (
    'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
    'data: [DONE]\n\n'
)
armed = {"done": False}
calls = {"n": 0}
FIRST = (
    'data: ' + json.dumps({"choices":[{"delta":{"tool_calls":[{
        "index":0,"id":"call_e2e","type":"function",
        "function":{"name":"write_chapter","arguments":json.dumps({
            "chapter_id":"ch002","mode":"append",
            "content":"雨顺着檐角砸下来，把他的肩头砸出一片深色。",
        },ensure_ascii=False)}}]}}]}) + '\n\n'
    'data: ' + json.dumps({"choices":[{"delta":{},"finish_reason":"tool_calls"}]}) + '\n\n'
    'data: [DONE]\n\n'
).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        # 引擎的 HttpClient 用 chunked，没有 Content-Length —— 按长度读会得到空 body，
        # 转发过去就是 400 "request body must be valid JSON"。
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            parts = []
            while True:
                line = self.rfile.readline().strip()
                try:
                    size = int(line.split(b";")[0], 16)
                except ValueError:
                    break
                if size == 0:
                    self.rfile.readline()
                    break
                parts.append(self.rfile.read(size))
                self.rfile.read(2)
            raw = b"".join(parts)
        else:
            raw = self.rfile.read(int(self.headers.get("content-length", 0)))
        wrote = False
        try:
            body = json.loads(raw)
            for m in body.get("messages", []):
                c = str(m.get("content", ""))
                if "已写入" in c or "全章现有" in c:
                    wrote = True
                    break
        except Exception:
            pass

        calls["n"] += 1
        if calls["n"] == 1:
            print("[proxy] 第 1 轮：强制下发 write_chapter，让引擎真的写一次正文", flush=True)
            payload = FIRST
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if wrote:
            armed["done"] = True
        if armed["done"]:
            print("[proxy] 正文已写入 → 本次及之后都注入空门响应", flush=True)
            payload = EMPTY.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        # 转发到真网关
        req = urllib.request.Request(
            UPSTREAM + self.path, data=raw, method="POST",
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(raw)),
                "Authorization": self.headers.get("Authorization", ""),
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=180) as r:
                data = r.read()
                code = r.status
        except urllib.error.HTTPError as e:
            data = e.read()
            print(f"[proxy] 上游 {e.code}: {data[:400]!r}", flush=True)
            print(f"[proxy] 请求体前 300: {raw[:300]!r}", flush=True)
            code = e.code
        except Exception as e:
            data = json.dumps({"error": str(e)}).encode()
            code = 500
        print(f"[proxy] 转发 {self.path} → {code}, {len(data)} bytes", flush=True)
        self.send_response(code)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8792
    print(f"[proxy] listening {port} → {UPSTREAM}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
