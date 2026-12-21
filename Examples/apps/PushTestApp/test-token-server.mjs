// Local QA only. This fixture has no user authentication. Never publish it or use a production key.
import { createPrivateKey, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";

const appId = process.env.QA_APP_ID?.toLowerCase();
const users = JSON.parse(process.env.QA_USERS ?? "[]");
if (!appId || !Array.isArray(users) || !users.length || !users.every(id => typeof id === "string" && id.trim())) {
  throw new Error("Set QA_APP_ID and QA_USERS (JSON array of test profile IDs)");
}
const key = createPrivateKey(readFileSync(process.env.QA_RSA_KEY_PATH));
if (key.asymmetricKeyType !== "rsa") throw new Error("Expected an RSA test key");

function encode(value) {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

createServer(async (req, res) => {
  res.setHeader("Cache-Control", "no-store");
  if (req.method !== "POST" || req.url !== "/push/jwt") return res.writeHead(404).end();
  if (req.headers["content-type"] !== "application/json" || req.headers.origin) {
    return res.writeHead(403).end();
  }
  try {
    let body = "";
    for await (const chunk of req.setEncoding("utf8")) {
      body += chunk;
      if (body.length > 16384) return res.writeHead(413).end();
    }
    const { userId: pkid, appId: requestedApp } = JSON.parse(body);
    if (requestedApp !== appId || !users.includes(pkid)) return res.writeHead(403).end();

    const iat = Math.floor(Date.now() / 1000);
    const header = encode({ alg: "RS256", typ: "JWT", kid: process.env.QA_KID });
    const payload = encode({ sub: pkid, aud: `hightouch:app:${appId}`, iat, exp: iat + 300 });
    const input = `${header}.${payload}`;
    const signature = sign("RSA-SHA256", Buffer.from(input), key).toString("base64url");
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ pkid, jwt: `${input}.${signature}` }));
  } catch {
    res.writeHead(400).end();
  }
}).listen(9098, "127.0.0.1");
