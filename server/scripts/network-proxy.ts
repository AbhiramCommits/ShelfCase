/**
 * Stands between the app and the API in the UI tests, so a test can take the network away.
 *
 *   PUT /__mode/online        pass everything through
 *   PUT /__mode/offline       close every connection
 *   PUT /__mode/lose-replies  let the server do the work, then close the connection instead of answering (writes only)
 */
import http from "node:http";

const target = new URL(process.env.TARGET ?? "http://127.0.0.1:4000");
const port = Number(process.env.PROXY_PORT ?? 4001);
let mode = "online";

http
  .createServer((req, res) => {
    const requested = /^\/__mode\/(online|offline|lose-replies)$/.exec(req.url ?? "")?.[1];
    if (requested && req.method === "PUT") {
      mode = requested;
      res.end(mode);
      return;
    }
    if (mode === "offline") {
      req.socket.destroy();
      return;
    }
    const loseReply = mode === "lose-replies" && req.method !== "GET";
    const upstream = http.request(
      { host: target.hostname, port: target.port, method: req.method, path: req.url, headers: req.headers },
      (answer) => {
        if (loseReply) {
          answer.resume();
          answer.on("end", () => req.socket.destroy());
          return;
        }
        res.writeHead(answer.statusCode ?? 502, answer.headers);
        answer.pipe(res);
      },
    );
    upstream.on("error", () => req.socket.destroy());
    req.pipe(upstream);
  })
  .listen(port, () => console.log(`proxy on ${port} -> ${target.href}`));
