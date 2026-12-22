# Add to ~/.zshrc: source "$HOME/.config/agent-box/agent-box.zsh"
# Create the internal network once (choose an unused subnet):
#   docker network create --internal --subnet 172.30.0.0/24 --gateway 172.30.0.1 ai-network
# Run an HTTP proxy on the host gateway, or set AGENT_BOX_PROXY="" to disable it.
: ${AGENT_BOX_NETWORK:=ai-network}
: ${AGENT_BOX_PROXY=http://172.30.0.1:8080}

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

_agent_box_xauth() {
  emulate -L zsh
  setopt PIPE_FAIL
  # Only the temporary copy uses FamilyWild to match the container hostname.
  : > "$1" || return 1
  xauth nlist "$DISPLAY" | sed 's/^..../ffff/' | xauth -f "$1" nmerge - || return 1
  [[ -s $1 ]]
}

_agent_box_run() {
  emulate -L zsh
  local tool=$1
  shift
  local network=${AGENT_BOX_NETWORK:-ai-network}
  local proxy=${AGENT_BOX_PROXY:-}
  local envfile="$HOME/.config/$tool-docker/env"
  local state="$tool-agent-home:/home/node"
  local project=${PWD:A}
  local -a flags=(-i)
  [[ -t 0 && -t 1 ]] && flags+=(-t)
  # Plugin commands can run from home without mounting the entire directory.
  if [[ $tool != pi && $1 == plugin && ( $project == / || $project == ${HOME:A} ) ]]; then
    project=''
  elif [[ $project == / || $project == ${HOME:A} ]]; then
    print -u2 'Run from a project directory. Mounting the root or home directory is disabled.'
    return 2
  fi
  local dir clipboard=0
  local -a dirs agent_args
  dirs=("$project")
  while [[ $1 == --clipboard || $1 == --add-dir || $1 == --add-dir=* ]]; do
    if [[ $1 == --clipboard ]]; then
      clipboard=1
      shift
      continue
    fi
    if [[ $1 == --add-dir ]]; then
      shift
      dir=$1
    else
      dir=${1#--add-dir=}
    fi
    if [[ ! -d $dir ]]; then
      print -u2 -- "Expected an existing directory after --add-dir: $dir"
      return 2
    fi
    shift
    dir=${dir:A}
    if [[ $dir == / || $dir == ${HOME:A} || $dir == *:* ]]; then
      print -u2 -- "Cannot mount directory: $dir"
      return 2
    fi
    (( ${dirs[(Ie)$dir]} )) && continue
    dirs+=("$dir")
    flags+=(-v "$dir:$dir")
    if [[ $tool == codex || $tool == claude ]]; then
      agent_args+=(--add-dir "$dir")
    fi
  done
  if [[ $tool == codex && $1 != plugin && -t 0 && -t 1 && ${AGENT_BOX_SCROLLBACK:-1} == 1 ]]; then
    # Keep terminal scrollback available for mouse selection.
    agent_args+=(-c 'tui.alternate_screen="never"')
  fi
  _agent_box_check_network "$network" || return 1
  if [[ $tool == pi ]]; then
    state='pi-agent-home:/home/node/.pi/agent'
  fi
  [[ -n $project ]] && flags+=(-v "${project}:${project}" -w "$project")
  [[ -f $envfile ]] && flags+=(--env-file "$envfile")
  [[ -d $HOME/.agents ]] && flags+=(-v "$HOME/.agents:/home/node/.agents:ro")
  local -a command_args=("$tool")
  if [[ $tool == claude || $tool == codex ]]; then
    # Link read-only skills without hiding settings or plugins in the persistent volume.
    local skill source_dir
    local -a sources=("$HOME/.$tool/skills")
    [[ $tool == claude ]] && sources+=("$HOME/.agents/skills")
    local -A mounted
    for source_dir in "${sources[@]}"; do
      for skill in "$source_dir"/*(N-/); do
        [[ -f $skill/SKILL.md && -z ${mounted[${skill:t}]} ]] || continue
        mounted[${skill:t}]=1
        flags+=(-v "${skill:A}:/opt/agent-box-skills/${skill:t}:ro")
      done
    done
    command_args=(sh -ec '
      dest="$HOME/.$1/skills"
      mkdir -p "$dest"
      for link in "$dest"/*; do
        [ -L "$link" ] || continue
        if [ "$(readlink "$link")" = "/opt/agent-box-skills/${link##*/}" ] && [ ! -e "$link" ]; then
          rm -f "$link"
        fi
      done
      for skill in /opt/agent-box-skills/*; do
        [ -f "$skill/SKILL.md" ] || continue
        link="$dest/${skill##*/}"
        [ -e "$link" ] || [ -L "$link" ] || ln -s "$skill" "$link"
      done
      exec "$@"
    ' agent-box "$tool")
  fi
  local bypass="localhost,127.0.0.1,::1" servers
  if [[ -n $proxy ]]; then
    servers=$(_agent_box_servers) || return 1
    [[ -z $servers ]] || bypass+=",${servers//$'\n'/,}"
    flags+=(
      -e HTTP_PROXY="$proxy" -e HTTPS_PROXY="$proxy"
      -e http_proxy="$proxy" -e https_proxy="$proxy"
      -e NODE_USE_ENV_PROXY=1
    )
  fi

  local auth_dir='' display_num socket
  {
    if (( clipboard )); then
      if [[ ${DISPLAY#unix} != (:<->|:<->.<->) ]]; then
        print -u2 'A local X11 or XWayland DISPLAY is required for --clipboard.'
        return 2
      fi
      display_num=${DISPLAY#*:}
      display_num=${display_num%%.*}
      socket="/tmp/.X11-unix/X$display_num"
      [[ -S $socket ]] || { print -u2 "Missing X11 socket: $socket"; return 1; }
      command -v xauth >/dev/null || { print -u2 'Install xauth on the host.'; return 1; }
      auth_dir=$(mktemp -d /tmp/agent-box-x11.XXXXXXXX) || return 1
      _agent_box_xauth "$auth_dir/auth" || {
        print -u2 "No X11 cookie for $DISPLAY. Check XAUTHORITY on the host."
        return 1
      }
      # The host directory is private (0700). The container UID may differ.
      chmod 644 "$auth_dir/auth" || return 1
      flags+=(-e "DISPLAY=:${DISPLAY#*:}" -e XAUTHORITY=/run/agent-box.xauth
        --mount "type=bind,src=$socket,dst=$socket,readonly"
        --mount "type=bind,src=$auth_dir/auth,dst=/run/agent-box.xauth,readonly")
    fi
    docker run --rm --init "${flags[@]}" \
      --network "$network" --cap-drop=ALL --security-opt=no-new-privileges:true \
      --memory=4g --pids-limit=256 \
      -v "$state" -e TERM="${TERM:-xterm-256color}" \
      -e NO_PROXY="$bypass" -e no_proxy="$bypass" \
      "agent-box-${tool}:local" "${command_args[@]}" "${agent_args[@]}" "$@"
  } always {
    [[ -z $auth_dir ]] || rm -rf -- "$auth_dir"
  }
}

pi-box()     { _agent_box_run pi "$@" }
codex-box()  { _agent_box_run codex "$@" }
claude-box() { _agent_box_run claude "$@" }
codex-docker() { codex-box "$@" }

# Kubernetes MCP example (run on the host):
#   mcp-start ~/.kube/config [context]
#   mcp-register codex
#   mcp-list
#   mcp-stop

_agent_box_valid_name() {
  emulate -L zsh
  setopt EXTENDED_GLOB
  [[ $1 == [a-z0-9][a-z0-9-]# && $1 != *- && $1 != all && ${#1} -le 59 ]]
}

_agent_box_servers() {
  emulate -L zsh
  local rows name label
  rows=$(docker ps --filter "network=$AGENT_BOX_NETWORK" --filter label=agent-box.mcp \
    --format '{{.Names}} {{.Label "agent-box.mcp"}}') || return 1
  while read -r name label; do
    [[ $name == k8s-* && $label == "$name" ]] || continue
    _agent_box_valid_name "${name#k8s-}" || continue
    print -r -- "$name"
  done <<< "$rows"
  return 0
}

_agent_box_register_one() {
  local tool=$1 name=$2
  local url="http://${name}:8080/mcp"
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

mcp-register() {
  emulate -L zsh
  local servers name failed=0
  [[ $1 == (codex|claude|pi) ]] || { print -u2 'Usage: mcp-register codex|claude|pi'; return 2; }
  servers=$(_agent_box_servers) || return 1
  [[ -n $servers ]] || { print -u2 'Start an MCP server first.'; return 1; }
  for name in "${(@f)servers}"; do
    _agent_box_register_one "$1" "$name" || failed=1
  done
  return "$failed"
}

mcp-list() {
  docker ps -a --filter "network=$AGENT_BOX_NETWORK" --filter label=agent-box.mcp \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Networks}}'
}

mcp-stop() {
  emulate -L zsh
  local target=${1-example} servers name id failed=0
  if (( $# > 1 )) || { [[ $target != all ]] && ! _agent_box_valid_name "$target"; }; then
    print -u2 'Usage: mcp-stop [name|all]'
    return 2
  fi
  servers=$(_agent_box_servers) || return 1
  for name in "${(@f)servers}"; do
    [[ -n $name && ( $target == all || $name == "k8s-$target" ) ]] || continue
    id=$(docker ps -q --filter "network=$AGENT_BOX_NETWORK" --filter "name=^/$name$" \
      --filter "label=agent-box.mcp=$name") || return 1
    [[ -z $id ]] || docker stop "$id" || failed=1
  done
  return "$failed"
}

mcp-start() (
  emulate -L zsh
  setopt ERR_EXIT PIPE_FAIL
  umask 077
  local mode=readonly resolve=no arg instance=example
  local -a positional=()
  while (( $# )); do
    arg=$1
    shift
    case $arg in
      --name)
        _agent_box_valid_name "$1" || { print -u2 'Invalid MCP name. See README.md.'; return 2; }
        instance=$1
        shift ;;
      --insecure|--full-access)
        if [[ $mode != readonly && $mode != ${arg#--} ]]; then
          print -u2 'Choose either --insecure or --full-access.'
          return 2
        fi
        mode=${arg#--} ;;
      --resolve-auth) resolve=yes ;;
      --*) print -u2 "Unknown option: $arg"; return 2 ;;
      *) positional+=("$arg") ;;
    esac
  done
  set -- "${positional[@]}"
  if (( $# < 1 || $# > 2 )) || [[ -z $1 ]]; then
    print -u2 'Usage: mcp-start [--name NAME] <kubeconfig> [context] [--insecure|--full-access] [--resolve-auth]'
    return 2
  fi
  local name="k8s-$instance" network=$AGENT_BOX_NETWORK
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
  if [[ $mode == full-access ]]; then
    print -u2 "Warning! All clients on $network can use $name to delete resources, execute commands in pods and access Secrets within kubeconfig permissions."
  elif [[ $mode == insecure ]]; then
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
TOML
  if [[ $mode == full-access ]]; then
    print -r -- 'disable_destructive = false' >> "$tmp/override.toml"
  else
    print -r -- 'disable_destructive = true' >> "$tmp/override.toml"
  fi
  if [[ $mode == insecure || $mode == full-access ]]; then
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
