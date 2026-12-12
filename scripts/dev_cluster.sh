#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

COOKIE="${RELEASE_COOKIE:-freechat_dev_cookie}"
SMOKE_TEST=false

if [[ "${1:-}" == "--smoke-test" ]]; then
  SMOKE_TEST=true
fi

mkdir -p tmp/ssh_node1 tmp/ssh_node2 tmp/cluster

if [ ! -f freechat_dev.db ]; then
  mix ecto.create --quiet
  mix ecto.migrate --quiet
fi

mix compile --warnings-as-errors

NODE1_PID=""
NODE2_PID=""

cleanup() {
  for pid in "${NODE2_PID}" "${NODE1_PID}"; do
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
    fi
  done
}
trap cleanup EXIT INT TERM

echo "Starting primary node1@127.0.0.1 (Web :4000, SSH :2222)..."
FREECHAT_CLUSTER_MODE=rpc \
FREECHAT_DB_ROLE=primary \
CLUSTER_NODES="node1@127.0.0.1,node2@127.0.0.1" \
PORT=4000 \
SSH_PORT=2222 \
SSH_SYSTEM_DIR="${ROOT_DIR}/tmp/ssh_node1" \
PHX_SERVER=true \
elixir --name node1@127.0.0.1 --cookie "${COOKIE}" -S mix phx.server --no-compile \
  > "${ROOT_DIR}/tmp/cluster/node1.log" 2>&1 &
NODE1_PID=$!

echo "Starting worker node2@127.0.0.1 (Web :4001, SSH :2223)..."
FREECHAT_CLUSTER_MODE=rpc \
FREECHAT_DB_ROLE=worker \
FREECHAT_PRIMARY_NODE="node1@127.0.0.1" \
CLUSTER_NODES="node1@127.0.0.1,node2@127.0.0.1" \
PORT=4001 \
SSH_PORT=2223 \
SSH_SYSTEM_DIR="${ROOT_DIR}/tmp/ssh_node2" \
PHX_SERVER=true \
elixir --name node2@127.0.0.1 --cookie "${COOKIE}" -S mix phx.server --no-compile \
  > "${ROOT_DIR}/tmp/cluster/node2.log" 2>&1 &
NODE2_PID=$!

if [ "${SMOKE_TEST}" = true ]; then
  echo "Waiting for both BEAM nodes to become healthy..."
  HEALTHY=false
  for _ in $(seq 1 45); do
    if ! kill -0 "${NODE1_PID}" 2>/dev/null || ! kill -0 "${NODE2_PID}" 2>/dev/null; then
      echo "A cluster node exited prematurely!"
      cat "${ROOT_DIR}/tmp/cluster/node1.log" || true
      cat "${ROOT_DIR}/tmp/cluster/node2.log" || true
      exit 1
    fi
    if curl -fsS http://127.0.0.1:4000/healthz >/dev/null 2>&1 && \
       curl -fsS http://127.0.0.1:4001/healthz >/dev/null 2>&1; then
      HEALTHY=true
      break
    fi
    sleep 1
  done
  if [ "${HEALTHY}" != true ]; then
    echo "Timed out waiting for cluster nodes to become healthy!"
    exit 1
  fi

  echo "=== node1 /healthz ==="
  curl -fsS http://127.0.0.1:4000/healthz
  echo ""
  echo "=== node2 /healthz ==="
  curl -fsS http://127.0.0.1:4001/healthz
  echo ""

  echo "=== Verifying BEAM cluster peer mesh & :erpc DB routing from node2 -> node1 ==="
  elixir --name "probe_$$@127.0.0.1" --cookie "${COOKIE}" -e '
    true = Node.connect(:"node2@127.0.0.1")
    peers = :erpc.call(:"node2@127.0.0.1", Node, :list, [])
    IO.inspect(peers, label: "node2 peers")
    unless :"node1@127.0.0.1" in peers do
      raise "Expected node1@127.0.0.1 in node2 peers, got: #{inspect(peers)}"
    end
    local_repo? = :erpc.call(:"node2@127.0.0.1", Freechat.DB, :local_repo?, [])
    if local_repo?, do: raise("Expected node2 local_repo? == false")
    rooms = :erpc.call(:"node2@127.0.0.1", Freechat.DB, :read, [Freechat.Chat.Queries, :ensure_default_rooms!, []])
    IO.inspect(Enum.map(rooms, & &1.name), label: "rooms via node2 :erpc")
    unless Enum.any?(rooms, &(&1.name == "general")) do
      raise "Expected #general via :erpc"
    end
  '

  echo "=== Verifying SSH daemon banners on ports 2222 and 2223 ==="
  elixir -e '
    for port <- [2222, 2223] do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 3_000)
      {:ok, banner} = :gen_tcp.recv(sock, 0, 3_000)
      IO.puts("Port #{port}: #{String.trim(banner)}")
      unless String.starts_with?(banner, "SSH-2.0-"), do: raise("Bad SSH banner on #{port}")
      :gen_tcp.close(sock)
    end
  '

  echo "2-node cluster smoke test PASSED."
  exit 0
fi

echo "Cluster running! Logs: tmp/cluster/node1.log & tmp/cluster/node2.log"
echo "  Node 1 (primary): http://127.0.0.1:4000 | ssh <user>@127.0.0.1 -p 2222"
echo "  Node 2 (worker) : http://127.0.0.1:4001 | ssh <user>@127.0.0.1 -p 2223"
echo "Press Ctrl+C to stop both nodes."
wait
