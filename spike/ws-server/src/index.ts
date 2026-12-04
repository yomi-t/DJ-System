// 技術検証用の最小サーバー。ルームは1つだけ（固定名の Durable Object）。
//   GET  /ws   -> WebSocket にアップグレードして Room に参加
//   POST /add  -> {songId, addedBy} を受け取り、全ソケットへ {"type":"add",...} をブロードキャスト
//   GET  /     -> 曲追加テスト用の HTML フォーム

import { DurableObject } from "cloudflare:workers";

interface Env {
  ROOM: DurableObjectNamespace<Room>;
}

const FORM_HTML = `<!doctype html>
<html lang="ja"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>DJ spike: add song</title>
<style>body{font-family:system-ui;margin:1.5rem;max-width:30rem}input,button{font-size:1.1rem;width:100%;margin:.4rem 0;padding:.6rem;box-sizing:border-box}pre{background:#eee;padding:.5rem;white-space:pre-wrap}</style>
</head><body>
<h1>曲を追加（テスト）</h1>
<input id="songId" placeholder="Apple Music の曲ID（数字）" inputmode="numeric">
<input id="addedBy" placeholder="ニックネーム" value="guest">
<button id="go">追加</button>
<pre id="out"></pre>
<script>
document.getElementById("go").onclick = async () => {
  const body = JSON.stringify({
    songId: document.getElementById("songId").value.trim(),
    addedBy: document.getElementById("addedBy").value.trim() || "guest",
  });
  const res = await fetch("/add", { method: "POST", headers: { "content-type": "application/json" }, body });
  document.getElementById("out").textContent = res.status + " " + (await res.text());
};
</script></body></html>`;

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const room = env.ROOM.get(env.ROOM.idFromName("spike-room"));

    if (url.pathname === "/ws") {
      if (request.headers.get("Upgrade") !== "websocket") {
        return new Response("Expected WebSocket upgrade", { status: 426 });
      }
      return room.fetch(request);
    }
    if (url.pathname === "/add" && request.method === "POST") {
      return room.fetch(request);
    }
    if (url.pathname === "/" && request.method === "GET") {
      return new Response(FORM_HTML, { headers: { "content-type": "text/html; charset=utf-8" } });
    }
    return new Response("Not found", { status: 404 });
  },
} satisfies ExportedHandler<Env>;

// WebSocket Hibernation API を使う Durable Object。
// acceptWebSocket() で受け付けたソケットは DO が休止しても接続が維持される。
export class Room extends DurableObject<Env> {
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname === "/ws") {
      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      this.ctx.acceptWebSocket(server);
      // 接続直後に確認用メッセージを送る
      server.send(JSON.stringify({ type: "hello", clients: this.ctx.getWebSockets().length }));
      return new Response(null, { status: 101, webSocket: client });
    }

    if (url.pathname === "/add") {
      let body: { songId?: unknown; addedBy?: unknown };
      try {
        body = await request.json();
      } catch {
        return new Response("invalid json", { status: 400 });
      }
      if (typeof body.songId !== "string" || body.songId === "") {
        return new Response("songId (string) required", { status: 400 });
      }
      const msg = JSON.stringify({
        type: "add",
        songId: body.songId,
        addedBy: typeof body.addedBy === "string" ? body.addedBy : "guest",
        at: Date.now(),
      });
      const sockets = this.ctx.getWebSockets();
      for (const ws of sockets) {
        try {
          ws.send(msg);
        } catch {
          // 閉じかけのソケットは無視
        }
      }
      return new Response(`sent to ${sockets.length} client(s)`);
    }
    return new Response("Not found", { status: 404 });
  }

  // クライアントからの ping（"ping" 文字列 or {"type":"ping"}）に "pong" を返す。
  // 注: クライアントの URLSessionWebSocketTask.sendPing は WebSocket プロトコルの ping フレームで、
  // ランタイムが自動で pong を返す（DO は起こされない）。アプリ層の疎通確認用にテキストも対応。
  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string" && message.includes("ping")) {
      ws.send(JSON.stringify({ type: "pong", at: Date.now() }));
    }
  }

  async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    ws.close(code, reason);
  }
}
