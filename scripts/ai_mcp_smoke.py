"""
官方 MCP 冒煙測試：啟動 `rustdesk.exe --mcp`，送 initialize 與 tools/list，列出工具名稱。

用法（PowerShell 7）：
  python scripts/ai_mcp_smoke.py "D:\\RustDeskAI\\build-xxx\\rustdesk.exe"
前提：同一個 rustdesk.exe 的主視窗已開啟，且設定中已啟用 MCP Server。
"""
import json
import subprocess
import sys
import threading
import queue


def main(exe: str) -> int:
    """依序送出 JSON-RPC 請求，逐一等待回覆；任何一步逾時或出錯就以非 0 結束"""
    proc = subprocess.Popen([exe, "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, bufsize=0)
    replies: "queue.Queue[bytes]" = queue.Queue()  # 背景執行緒讀到的每一行回覆
    threading.Thread(target=lambda: [replies.put(l) for l in iter(proc.stdout.readline, b"")],
                     daemon=True).start()

    def call(rid, method, params=None):
        """送出一個請求並等待同 id 的回覆"""
        msg = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}}
        proc.stdin.write((json.dumps(msg) + "\n").encode())
        proc.stdin.flush()
        while True:
            reply = json.loads(replies.get(timeout=15))
            if reply.get("id") == rid:
                return reply

    try:
        init = call(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                      "clientInfo": {"name": "smoke", "version": "0"}})
        print("initialize:", json.dumps(init.get("result") or init.get("error"), ensure_ascii=False)[:300])
        if "error" in init:
            return 1
        proc.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        tools = call(2, "tools/list")
        names = [t["name"] for t in tools.get("result", {}).get("tools", [])]
        print(f"tools ({len(names)}):", ", ".join(names))
        return 0 if names else 1
    except queue.Empty:
        print("逾時：RustDesk 沒有回覆")
        return 1
    finally:
        proc.kill()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
