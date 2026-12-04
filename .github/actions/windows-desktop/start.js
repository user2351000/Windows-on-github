const http = require("node:http");
const fs = require("node:fs");
const net = require("node:net");
const { spawn } = require("node:child_process");

const port = 8090;
const tunnelUrlFile = process.argv[4];
const desktopReadyFile = process.argv[5];
const tunnelStatusFile = process.argv[6];
const knownHostsFile = process.argv[7];
const tunnelDiagnosticFile = process.argv[8];
let stoppingNormally = false;
const autoStopAt = Number(process.argv[3]);
if (!Number.isSafeInteger(autoStopAt)) {
  throw new Error("The desktop auto-stop deadline is missing or invalid.");
}
if (!tunnelUrlFile || !desktopReadyFile || !tunnelStatusFile || !knownHostsFile || !tunnelDiagnosticFile) {
  throw new Error("The tunnel URL, desktop readiness, tunnel status, SSH known-hosts, and tunnel diagnostic paths are required.");
}

let tunnelStdout = "";
let tunnelStderr = "";
let tunnelDiagnostic = "";
let tunnelUrlCandidate = "";
let tunnelForwardReady = false;
let tunnelUrlWritten = false;
const publishTunnelUrl = () => {
  if (tunnelUrlCandidate && tunnelForwardReady && !tunnelUrlWritten) {
    fs.writeFileSync(tunnelUrlFile, tunnelUrlCandidate, { flag: "wx" });
    tunnelUrlWritten = true;
  }
};
const ssh = spawn(process.argv[2], [
  "-T",
  "-v",
  "-o",
  "BatchMode=yes",
  "-o",
  "ConnectTimeout=15",
  "-o",
  "ExitOnForwardFailure=yes",
  "-o",
  "ServerAliveInterval=30",
  "-o",
  "ServerAliveCountMax=3",
  "-o",
  "StrictHostKeyChecking=yes",
  "-o",
  `UserKnownHostsFile=${knownHostsFile.replaceAll("\\", "/")}`,
  "-R",
  `80:127.0.0.1:${port}`,
  "nokey@localhost.run",
], {
  stdio: ["ignore", "pipe", "pipe"],
});
for (const stream of [ssh.stdout, ssh.stderr]) {
  stream.on("data", (chunk) => {
    const text = chunk.toString()
      .replace(/\x1B\[[0-?]*[ -/]*[@-~]/g, "")
      .replace(/\x1B\][^\x07]*(?:\x07|\x1B\\)/g, "")
      .replace(/\r/g, "\n")
      .replace(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/g, "");
    if (stream === ssh.stdout) {
      tunnelStdout = (tunnelStdout + text).slice(-4096);
    } else {
      tunnelStderr = (tunnelStderr + text).slice(-4096);
      if (/remote forward success for:/i.test(tunnelStderr)) {
        tunnelForwardReady = true;
      }
    }
    const streamOutput = stream === ssh.stdout ? tunnelStdout : tunnelStderr;
    const match = streamOutput.match(/https:\/\/(?:[a-z0-9-]+\.)+lhr\.life\b/i);
    if (match && !tunnelUrlCandidate) {
      tunnelUrlCandidate = match[0];
    }
    publishTunnelUrl();
    tunnelDiagnostic = (tunnelDiagnostic + text).slice(-4096);
    fs.writeFileSync(tunnelDiagnosticFile, tunnelDiagnostic);
  });
}
const autoStopTimer = setTimeout(() => {
  stoppingNormally = true;
  ssh.kill();
}, Math.max(0, autoStopAt - Date.now()));

const server = http.createServer((request, response) => {
  if (request.url === "/x" || request.url === "/x/") {
    response.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
    response.end("Stopping the Windows desktop session.");
    stoppingNormally = true;
    ssh.kill();
    return;
  }

  if (!fs.existsSync(desktopReadyFile)) {
    response.writeHead(503, { "content-type": "text/plain; charset=utf-8", "retry-after": "10" });
    response.end("The desktop is restoring its previous state. Please retry in a few minutes.");
    return;
  }

  const upstream = http.request(
    { host: "127.0.0.1", port: 6901, path: request.url, method: request.method, headers: request.headers },
    (upstreamResponse) => {
      response.writeHead(upstreamResponse.statusCode, upstreamResponse.headers);
      upstreamResponse.pipe(response);
    },
  );
  upstream.on("error", (error) => {
    response.writeHead(502, { "content-type": "text/plain; charset=utf-8" });
    response.end(`Desktop proxy failed: ${error.message}`);
  });
  request.pipe(upstream);
});

server.on("upgrade", (request, client, head) => {
  if (!fs.existsSync(desktopReadyFile)) {
    client.end("HTTP/1.1 503 Service Unavailable\r\nRetry-After: 10\r\nConnection: close\r\n\r\n");
    return;
  }

  const upstream = net.connect(6901, "127.0.0.1", () => {
    const headers = Object.entries(request.headers)
      .map(([name, value]) => `${name}: ${value}`)
      .join("\r\n");
    upstream.write(`${request.method} ${request.url} HTTP/${request.httpVersion}\r\n${headers}\r\n\r\n`);
    if (head.length) upstream.write(head);
    client.pipe(upstream);
    upstream.pipe(client);
  });
  upstream.on("error", () => client.destroy());
  client.on("error", () => upstream.destroy());
});

server.listen(port, "127.0.0.1");

let tunnelExitHandled = false;
const finishTunnel = (exitCode) => {
  if (tunnelExitHandled) {
    return;
  }
  tunnelExitHandled = true;
  clearTimeout(autoStopTimer);
  fs.writeFileSync(tunnelStatusFile, String(exitCode));
  server.close(() => process.exit(exitCode));
};

ssh.on("error", (error) => {
  console.error(`Could not start the localhost.run SSH tunnel: ${error.message}`);
  finishTunnel(1);
});
ssh.on("exit", (code) => {
  const exitCode = stoppingNormally ? 0 : (code ?? 1);
  finishTunnel(exitCode);
});

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => ssh.kill());
}
