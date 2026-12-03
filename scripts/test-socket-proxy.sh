#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
PROJECT=socket-test-$$
COMPOSE=(docker compose --project-directory "$ROOT_DIR" -p "$PROJECT" -f "$WORK/compose.json")
cleanup() {
  "${COMPOSE[@]}" down --volumes >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
printf 'synthetic-socket-test-secret\n' >"$WORK/fixture-secret"

# Reuse the deployed images and permissions, but never production names or ports.
DOMAIN=https://vault.example.invalid \
  docker compose --project-directory "$ROOT_DIR" config --no-env-resolution --format json |
  python3 -c '
import copy, json, sys
config = json.load(sys.stdin)
names = ["docker-socket-proxy", "glances", "dozzle"]
services = {name: config["services"][name] for name in names}
for service in services.values():
    service.pop("container_name", None)
    service.pop("ports", None)
    service["restart"] = "no"
node_image = config["services"]["homepage"]["image"]
services["probe"] = {"image": node_image, "networks": ["docker-api"]}
services["probe"]["environment"] = {"TEST_PROJECT": sys.argv[1]}
services["fixture"] = {
    "image": node_image,
    "command": ["node", "-e", "console.log(\"socket-proxy-fixture\"); setInterval(() => {}, 1000)"],
    "volumes": [{"type": "bind", "source": sys.argv[2] + "/fixture-secret", "target": "/synthetic-secret", "read_only": True}],
    "networks": ["docker-api"],
    "healthcheck": {"disable": True},
}
services["upstream"] = copy.deepcopy(services["docker-socket-proxy"])
services["upstream"]["volumes"] = [v for v in services["upstream"]["volumes"] if v["target"] == "/var/run/docker.sock"]
services["outsider"] = {"image": node_image, "networks": ["default"]}
networks = config["networks"]
for network in networks.values():
    network.pop("name", None)
json.dump({"services": services, "networks": networks}, sys.stdout)
' "$PROJECT" "$WORK" >"$WORK/compose.json"

"${COMPOSE[@]}" up -d --wait --wait-timeout 120 docker-socket-proxy glances dozzle fixture upstream
# shellcheck disable=SC2016
"${COMPOSE[@]}" run --rm --no-deps --entrypoint node probe -e '
const base = "http://docker-socket-proxy:2375";
async function main() {
  const cases = [
    ["GET", "/_ping", 200],
    ["GET", "/version", 200],
    ["GET", "/info", 200],
    ["GET", "/containers/json", 200],
    ["GET", "/images/json", 403],
    ["POST", "/containers/create", 403],
    ["POST", "/containers/nonexistent-socket-test/stop", 403],
    ["POST", "/containers/nonexistent-socket-test/exec", 403],
    ["DELETE", "/containers/nonexistent-socket-test", 403],
  ];
  for (const [method, path, expected] of cases) {
    const response = await fetch(base + path, { method });
    await response.text();
    if (response.status !== expected) throw Error(`${method} ${path}: ${response.status}`);
    console.log(`${method} ${path}: ${response.status}`);
  }
  const containers = await fetch(base + "/containers/json").then(r => r.json());
  const fixture = containers.find(c => c.Labels["com.docker.compose.project"] === process.env.TEST_PROJECT && c.Labels["com.docker.compose.service"] === "fixture");
  if (!fixture) throw Error("Synthetic secret fixture missing");
  const version = await fetch(base + "/version").then(r => r.json());
  for (const endpoint of ["archive?path=/synthetic-secret", "export"]) {
    const upstream = await fetch(`http://upstream:2375/containers/${fixture.Id}/${endpoint}`);
    if (upstream.status !== 200) throw Error(`Upstream ${endpoint}: ${upstream.status}`);
    if (endpoint.startsWith("archive")) {
      const body = Buffer.from(await upstream.arrayBuffer());
      if (!body.includes(Buffer.from("synthetic-socket-test-secret"))) throw Error("Fixture secret was not readable upstream");
    } else {
      await upstream.body.cancel();
    }
    for (const prefix of ["", `/v${version.ApiVersion}`]) {
      for (const method of ["GET", "HEAD"]) {
        const path = `${prefix}/containers/${fixture.Id}/${endpoint}`;
        const response = await fetch(base + path, { method });
        await response.text();
        if (response.status !== 403) throw Error(`${method} ${path}: ${response.status}`);
        console.log(`${method} ${path}: 403`);
      }
    }
  }
  for (const endpoint of ["attach/ws", "changes", "%61rchive?path=/synthetic-secret", "%65xport"]) {
    const response = await fetch(`${base}/containers/${fixture.Id}/${endpoint}`);
    await response.text();
    if (response.status !== 403) throw Error(`Container ${endpoint}: ${response.status}`);
  }
  for (const endpoint of ["json", "logs?stdout=1", "stats?stream=false", "top"]) {
    const response = await fetch(`${base}/containers/${fixture.Id}/${endpoint}`);
    await response.arrayBuffer();
    if (response.status !== 200) throw Error(`Container ${endpoint}: ${response.status}`);
  }
  const events = await fetch(base + "/events?since=1&until=2");
  await events.text();
  if (events.status !== 200) throw Error(`Events: ${events.status}`);
  for (let attempt = 0; attempt < 30; attempt++) {
    try {
      const fs = await fetch("http://glances:61208/api/4/fs", { signal: AbortSignal.timeout(5000) }).then(r => r.json());
      const containers = await fetch("http://glances:61208/api/4/containers", { signal: AbortSignal.timeout(5000) }).then(r => r.json());
      if (!fs.some(p => p.mnt_point === "/host" && p.size > 0) || !containers.length) {
        throw Error(`Glances disk or container metrics missing: ${JSON.stringify(fs.map(p => [p.mnt_point, p.size]))}, containers=${containers.length}`);
      }
      console.log("Glances host disk and container metrics available");
      return;
    } catch (error) {
      if (attempt === 29) throw error;
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
'
"${COMPOSE[@]}" run --rm --no-deps --entrypoint node outsider -e '
require("node:dns").promises.lookup("docker-socket-proxy").then(
  () => { console.error("Proxy is reachable from the default network"); process.exitCode = 1; },
  error => { if (error.code !== "ENOTFOUND" && error.code !== "EAI_AGAIN") throw error; }
).catch(error => { console.error(error); process.exitCode = 1; });
'
"${COMPOSE[@]}" exec -T dozzle /dozzle healthcheck
printf 'Socket proxy permissions, monitoring, and network isolation passed.\n'
