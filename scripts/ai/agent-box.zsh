# Add to ~/.zshrc: source "$HOME/.config/agent-box/agent-box.zsh"
# Create the internal network once (choose an unused subnet):
#   docker network create --internal --subnet 172.30.0.0/24 --gateway 172.30.0.1 ai-network
# Run an HTTP proxy on the host gateway, or set AGENT_BOX_PROXY="" to disable it.
: ${AGENT_BOX_NETWORK:=ai-network}
: ${AGENT_BOX_PROXY=http://172.30.0.1:8080}
_agent_box_mcp_name=k8s-example

_agent_box_check_network() {
  if [[ $(docker network inspect -f '{{.Internal}}' "$1") != true ]]; then
    print -u2 "Expected an internal Docker network named $1. See the setup example in agent-box.zsh."
    return 1
  fi
}

# Build all images with agent-box-build or rebuild one with agent-box-build codex --no-cache.
agent-box-build() {
  emulate -L zsh
  local target=${1:-all} tool
  (( $# )) && shift
  local -a targets
  case $target in
    all) targets=(pi codex claude) ;;
    pi|codex|claude) targets=("$target") ;;
    *) print -u2 'agent-box-build [all|pi|codex|claude] [docker build options]'; return 2 ;;
  esac
  for tool in "${targets[@]}"; do
    # Send only the Dockerfile to Docker, excluding project files.
    docker build "$@" -t "agent-box-${tool}:local" --build-arg "AGENT=$tool" - <<'DOCKERFILE' || return 1
FROM node:24-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl git jq ripgrep fd-find \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /home/node/.pi/agent /workspace \
    && chown -R node:node /home/node/.pi /workspace
ARG AGENT
RUN case "$AGENT" in \
    pi) npm install -g --ignore-scripts @earendil-works/pi-coding-agent ;; \
    codex) npm install -g @openai/codex ;; \
    claude) npm install -g @anthropic-ai/claude-code ;; \
    *) exit 2 ;; esac
USER node
WORKDIR /workspace
RUN "$AGENT" --version
DOCKERFILE
  done
}

_agent_box_run() {
  emulate -L zsh
  local tool=$1
  shift
  local network=$AGENT_BOX_NETWORK
  local proxy=${AGENT_BOX_PROXY:-}
  local bypass="localhost,127.0.0.1,::1,$_agent_box_mcp_name"
  local envfile="$HOME/.config/$tool-docker/env"
  local state="$tool-agent-home:/home/node"
  local project=${PWD:A}
  local -a flags=(-i)
  [[ -t 0 && -t 1 ]] && flags+=(-t)
  if [[ $project == / || $project == ${HOME:A} ]]; then
    print -u2 'Run from a project directory. Mounting the root or home directory is disabled.'
    return 2
  fi
  _agent_box_check_network "$network" || return 1
  if [[ $tool == pi ]]; then
    state='pi-agent-home:/home/node/.pi/agent'
  fi
  # Keep the project path identical inside and outside the container.
  flags+=(-v "${project}:${project}" -w "$project")
  [[ -f $envfile ]] && flags+=(--env-file "$envfile")
  [[ -d $HOME/.agents ]] && flags+=(-v "$HOME/.agents:/home/node/.agents:ro")
  if [[ -n $proxy ]]; then
    flags+=(
      -e HTTP_PROXY="$proxy" -e HTTPS_PROXY="$proxy"
      -e http_proxy="$proxy" -e https_proxy="$proxy"
      -e NODE_USE_ENV_PROXY=1
    )
  fi

  docker run --rm --init "${flags[@]}" \
    --network "$network" --cap-drop=ALL --security-opt=no-new-privileges:true \
    --memory=4g --pids-limit=256 \
    -v "$state" -e TERM="${TERM:-xterm-256color}" \
    -e NO_PROXY="$bypass" -e no_proxy="$bypass" \
    "agent-box-${tool}:local" "$tool" "$@"
}

pi-box()     { _agent_box_run pi "$@" }
codex-box() {
  emulate -L zsh
  # Keep terminal scrollback available for mouse selection.
  if [[ -t 0 && -t 1 && ${AGENT_BOX_SCROLLBACK:-1} == 1 ]]; then
    set -- -c 'tui.alternate_screen="never"' "$@"
  fi
  _agent_box_run codex "$@"
}
claude-box() { _agent_box_run claude "$@" }
codex-docker() { codex-box "$@" }

# Kubernetes MCP example (run on the host):
#   mcp-start ~/.kube/config [context]
#   mcp-register codex
#   mcp-list
#   mcp-stop

_agent_box_mcp_id() {
  docker ps -q --filter "name=^/$_agent_box_mcp_name$" --filter "label=agent-box.mcp=$_agent_box_mcp_name"
}

mcp-register() {
  emulate -L zsh
  local tool=$1 name=$_agent_box_mcp_name id
  local url="http://${name}:8080/mcp"
  case $tool in
    codex|claude|pi) ;;
    *) print -u2 'Usage: mcp-register codex|claude|pi'; return 2 ;;
  esac

  id=$(_agent_box_mcp_id) || return 1
  if [[ -z $id ]]; then
    print -u2 "Start $name with mcp-start first."
    return 1
  fi

  case $tool in
    codex) codex-box mcp add "$name" --url "$url" ;;
    pi) pi-box mcp add "$name" --url "$url" ;;
    claude)
      if claude-box mcp get "$name" >/dev/null 2>&1; then
        print "$name is already registered."
      else
        claude-box mcp add --scope user --transport http "$name" "$url"
      fi
      ;;
  esac
}

mcp-list() {
  docker ps -a --filter "label=agent-box.mcp=$_agent_box_mcp_name" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Networks}}'
}

mcp-stop() {
  emulate -L zsh
  (( $# == 0 )) || { print -u2 'Usage: mcp-stop'; return 2; }
  local id
  id=$(_agent_box_mcp_id) || return 1
  if [[ -n $id ]]; then
    docker stop "$id"
  else
    print "$_agent_box_mcp_name is already stopped."
  fi
}

mcp-start() (
  emulate -L zsh
  setopt ERR_EXIT PIPE_FAIL
  umask 077
  local mode=readonly resolve=no arg
  local -a positional=()
  for arg in "$@"; do
    case $arg in
      --insecure) mode=insecure ;;
      --resolve-auth) resolve=yes ;;
      --*) print -u2 "Unknown option: $arg"; return 2 ;;
      *) positional+=("$arg") ;;
    esac
  done
  set -- "${positional[@]}"
  if (( $# < 1 || $# > 2 )) || [[ -z $1 ]]; then
    print -u2 'Usage: mcp-start <kubeconfig> [context] [--insecure] [--resolve-auth]'
    return 2
  fi
  local name=$_agent_box_mcp_name network=$AGENT_BOX_NETWORK
  local image=${AGENT_BOX_K8S_IMAGE:-ghcr.io/containers/kubernetes-mcp-server:latest}
  local egress="agent-box-${name}-egress" tmp id='' ready=no
  local kubeconfig=${1:a}
  [[ -f $kubeconfig && -r $kubeconfig && -s $kubeconfig ]] || {
    print -u2 "Missing, unreadable or empty file: $kubeconfig"; return 1
  }
  _agent_box_check_network "$network" || return 1
  if docker container inspect "$name" >/dev/null 2>&1; then
    print -u2 "Container name $name is in use. Check mcp-list."; return 1
  fi
  tmp=$(mktemp -d /tmp/agent-box-mcp.XXXXXXXX) || return 1
  trap '
    if [[ -n $id && $ready != yes ]]; then
      docker stop "$id" >/dev/null 2>&1 || true
    fi
    rm -f -- "$tmp/kube" "$tmp/override.toml"
    rmdir -- "$tmp"
  ' EXIT
  if [[ $mode == insecure ]]; then
    print -u2 "Warning: $name allows writes and Secret access within kubeconfig permissions."
  fi
  # Export one context with embedded certificates.
  # Keep credentials out of terminal output and Docker arguments.
  python3 - "$kubeconfig" "$tmp" "${2:-}" "$resolve" <<'PY' || return 1
import json, pathlib, shutil, subprocess, sys
p, out, ctx, resolve = sys.argv[1:]
if not shutil.which("kubectl"):
    sys.exit("Install kubectl on the host.")
cmd = ["kubectl", "--kubeconfig", str(p), "config"]
names = subprocess.check_output(cmd + ["get-contexts", "-o", "name"], text=True).splitlines()
if not ctx and len(names) == 1:
    ctx = names[0]
if not ctx or ctx not in names:
    sys.exit("Specify a context after the kubeconfig path. Available: " + ", ".join(names))
k = json.loads(subprocess.check_output(cmd + ["view", "--context", ctx, "--minify",
                                               "--flatten", "--raw", "-o", "json"]))
if k.get("current-context") != ctx or any(len(k.get(key) or []) != 1 for key in ("contexts","clusters","users")):
    sys.exit("Expected exactly one context, cluster and user.")
user = k["users"][0]["user"]
cluster = k["clusters"][0]["cluster"]
if not cluster["server"].startswith("https://"):
    sys.exit("The Kubernetes API must use HTTPS.")
methods = [key for key in ("exec", "auth-provider", "tokenFile") if user.get(key)]
if len(methods) > 1:
    sys.exit("Multiple external authentication methods: " + ", ".join(methods))
if methods:
    method = methods[0]
    if resolve != "yes":
        sys.exit(f"Authentication uses {method}. Add --resolve-auth only for a trusted kubeconfig. "
                 "This may run a plugin or read a token file on the host.")
    auth = user.pop(method)
    if method == "tokenFile":
        path = pathlib.Path(p).parent / auth
        if not path.is_file():
            sys.exit("Token file not found.")
        user["token"] = path.read_text().strip()
        if not user["token"]:
            sys.exit("Token file is empty.")
    elif method == "auth-provider":
        if auth.get("name") != "oidc" or not auth.get("config", {}).get("id-token"):
            sys.exit("No cached OIDC ID token for provider: " + str(auth.get("name")))
        user["token"] = auth["config"]["id-token"]
    else:
        import os, base64
        version = auth["apiVersion"]
        spec = {"interactive": False}
        if auth.get("provideClusterInfo"):
            info = {key: cluster[key] for key in ("server", "certificate-authority-data",
                    "tls-server-name", "insecure-skip-tls-verify", "proxy-url",
                    "disable-compression") if key in cluster}
            for ext in cluster.get("extensions") or []:
                if ext["name"] == "client.authentication.k8s.io/exec":
                    info["config"] = ext["extension"]
            spec["cluster"] = info
        env = os.environ.copy()
        env.update({entry["name"]: entry["value"] for entry in auth.get("env") or []})
        env["KUBERNETES_EXEC_INFO"] = json.dumps(
            {"apiVersion": version, "kind": "ExecCredential", "spec": spec})
        command = auth["command"]
        if "/" in command:
            command = str(pathlib.Path(p).parent / command)
        try:
            result = json.loads(subprocess.check_output(
                [command, *(auth.get("args") or [])], env=env, stdin=subprocess.DEVNULL))
        except (OSError, ValueError, subprocess.CalledProcessError):
            sys.exit("Exec plugin failed. Check kubectl authentication on the host.")
        if result.get("kind") != "ExecCredential" or result.get("apiVersion") != version:
            sys.exit("Invalid exec plugin response.")
        status = result.get("status") or {}
        if status.get("token"):
            user["token"] = status["token"]
        elif status.get("clientCertificateData") and status.get("clientKeyData"):
            for key, field in (("client-certificate-data","clientCertificateData"),
                               ("client-key-data","clientKeyData")):
                user[key] = base64.b64encode(status[field].encode()).decode()
        else:
            sys.exit("Expected a token or a certificate and key from the plugin.")
        if status.get("expirationTimestamp"):
            print("Credentials expire at", status["expirationTimestamp"])
    print("Restart MCP to refresh these credentials.")
pathlib.Path(out, "kube").write_text(json.dumps(k))
print("Kubernetes context:", ctx)
PY

  cat > "$tmp/override.toml" <<'TOML'
port = "8080"
bind_address = "0.0.0.0"
kubeconfig = "/run/agent-box/kube"
cluster_provider_strategy = "kubeconfig"
toolsets = ["core"]
disable_destructive = true
TOML
  if [[ $mode == insecure ]]; then
    print -r -- 'read_only = false' >> "$tmp/override.toml"
  else
    cat >> "$tmp/override.toml" <<'TOML'
read_only = true

[[denied_resources]]
group = ""
version = "v1"
kind = "Secret"
TOML
  fi
  # Only MCP joins the egress network. No ports are published on the host.
  if ! docker network inspect "$egress" >/dev/null 2>&1; then
    docker network create --driver bridge --label "agent-box.mcp=$name" "$egress" >/dev/null
  fi
  [[ $(docker network inspect -f '{{index .Labels "agent-box.mcp"}}' "$egress") == $name ]] || {
    print -u2 "Network $egress is already in use."; return 1
  }
  id=$(docker run -d --rm --name "$name" --label "agent-box.mcp=$name" \
    --network "$egress" --user "$(id -u):$(id -g)" --cap-drop=ALL \
    --security-opt=no-new-privileges:true --pids-limit=128 --memory=512m \
    --mount "type=bind,src=$tmp/kube,dst=/run/agent-box/kube,readonly" \
    --mount "type=bind,src=$tmp/override.toml,dst=/run/agent-box/main.toml,readonly" \
    "$image" --config /run/agent-box/main.toml) || return 1
  docker network connect "$network" "$id" || return 1
  local ip attempt
  ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "$id")
  [[ -n $ip ]] || return 1
  for attempt in {1..15}; do
    if curl --noproxy '*' -fsS --max-time 2 -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"agent-box","version":"1"}}}' \
      "http://${ip}:8080/mcp" 2>/dev/null | grep -q '"serverInfo"'; then
      ready=yes
      print "MCP ready at http://${name}:8080/mcp (cluster API access untested)"
      return 0
    fi
    sleep 1
  done
  print -u2 "MCP did not respond. Check TOML settings, Docker connectivity and logs."
  docker logs --tail 12 "$id" >&2 || true
  return 1
)
