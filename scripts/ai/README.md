# Agent Box

[agent-box.zsh](agent-box.zsh) runs Codex, Claude Code and Pi in disposable Docker containers. The current directory is writable at its original absolute path. Changes persist on the host. Each agent keeps its own settings in a named volume.

## Setup

Use Zsh and a local Docker daemon on Linux. From the repository root, load the functions in your current shell.

```zsh
source "$PWD/scripts/ai/agent-box.zsh"
```

For future sessions, add a `source` line with the absolute path to the script to `~/.zshrc`.

Create an internal network once. Choose an unused subnet. If you already have an internal network, set `AGENT_BOX_NETWORK` to its name.

```zsh
docker network create --internal --subnet 172.30.0.0/24 --gateway 172.30.0.1 ai-network
agent-box-build
```

For online access, run an HTTP proxy on the host that accepts connections from this network. The default URL is `http://172.30.0.1:8080`. Set `AGENT_BOX_PROXY` to match your proxy. An empty value skips the proxy variables and leaves the internal network in place.

## Run and update agents

Run these commands from a project directory. The script refuses to mount your entire home directory or the filesystem root.

```zsh
codex-box
claude-box
pi-box
codex-docker --version  # alias for codex-box --version

agent-box-build all --no-cache --pull
agent-box-build codex --no-cache
agent-box-build claude --no-cache
agent-box-build pi --no-cache
```

The build target defaults to `all`. Specify the target before Docker build flags. Use `--no-cache` to reinstall packages and `--pull` to refresh the base image. Restart open sessions to use the rebuilt images.

### Additional directories and clipboard

Put wrapper flags before arguments for the agent.

```zsh
codex-box --add-dir ../library --add-dir ../docs --sandbox workspace-write
claude-box --add-dir="../shared files"
pi-box --add-dir ../library
codex-box --clipboard --add-dir ../library
```

Each additional directory must exist. Docker mounts it read-write. Codex and Claude also receive the resolved paths via `--add-dir`. For a linked Git worktree, include the main checkout if its Git metadata is outside the mounted paths.

Use `--clipboard` only with trusted sessions. It grants access to the local X11 display, including other windows and input. It requires X11 or XWayland, a local `DISPLAY`, and `xauth` on the host. The wrapper mounts one display socket and a temporary copy of its authentication cookie. The client must support X11 paste. In Codex, copy an image and press Ctrl+V.

### Skills and plugins

The wrapper mounts `~/.agents` read-only when present. Put shared skills in `~/.agents/skills/<name>/SKILL.md`. Claude also loads `~/.claude/skills` and Codex loads `~/.codex/skills`. Claude-specific directories take precedence over shared directories of the same name. Existing skills in the agent volume are preserved. Restart the session after adding or removing skills.

Plugin commands work from home without mounting your entire home directory. Install only trusted plugins. Replace the example repository and plugin names with the values from the publisher.

```zsh
claude-box plugin marketplace add owner/repository
claude-box plugin install plugin-name@marketplace
claude-box plugin list

codex-box plugin marketplace add owner/repository
codex-box plugin add plugin-name@marketplace
codex-box plugin list
```

### Configuration and storage

Set variables in `~/.zshrc` before or after sourcing the script.

| Variable | Default | Purpose |
| --- | --- | --- |
| `AGENT_BOX_NETWORK` | `ai-network` | Internal Docker network |
| `AGENT_BOX_PROXY` | `http://172.30.0.1:8080` | HTTP and HTTPS proxy |
| `AGENT_BOX_SCROLLBACK` | `1` | Set to `0` to leave the Codex alternate screen setting unchanged |
| `AGENT_BOX_K8S_IMAGE` | `ghcr.io/containers/kubernetes-mcp-server:latest` | Kubernetes MCP image |

Optional environment files use Docker's `KEY=value` format. Keep credentials outside the repository.

| Agent | Host environment file | Docker volume | Container path |
| --- | --- | --- | --- |
| Codex | `~/.config/codex-docker/env` | `codex-agent-home` | `/home/node` |
| Claude | `~/.config/claude-docker/env` | `claude-agent-home` | `/home/node` |
| Pi | `~/.config/pi-docker/env` | `pi-agent-home` | `/home/node/.pi/agent` |

## Kubernetes MCP

The host needs Python 3, kubectl, curl and network access to the MCP container IP. Start servers before launching agents so their names are included in the proxy bypass list. Run registration from a project directory.

```zsh
kubectl --kubeconfig ~/.kube/config config get-contexts -o name
mcp-start ~/.kube/config context-a
mcp-start --name secondary ~/.kube/config context-b
mcp-list
mcp-register codex
mcp-register claude
mcp-register pi
```

Replace the example contexts with real names. You can omit the context if the file contains only one. The name defaults to `example`. Choose up to 59 lowercase letters, digits or internal hyphens. The name `all` is reserved. Each server runs as `k8s-<name>`. Registration adds all running Agent Box servers on the configured network to the selected client. The client must support the corresponding MCP command.

The default mode is read-only and blocks Kubernetes Secrets. Each server has its own outbound network and shares the agent network. Other containers on that shared network can reach it. A successful readiness check confirms the MCP handshake only. Verify cluster access separately.

- Use `--resolve-auth` only with trusted kubeconfigs. It can execute a local authentication plugin or read a token file. Restart the server when temporary credentials expire.
- **`--insecure` enables writes and Secret access** within the kubeconfig permissions. The destructive-operation filter remains enabled.
- **`--full-access` disables both the read-only and destructive-operation filters.** All clients on the shared network can use the server to modify and delete resources, execute commands in pods and access Secrets within the permissions of the selected Kubernetes identity.

Choose only one access flag. For a temporary test, use a dedicated context with limited permissions. Stop the test server afterwards and reconnect your client to refresh its tool list.

```zsh
mcp-start --name test ~/.kube/config test-context --full-access
mcp-stop test
```

```zsh
mcp-stop secondary    # stop one named server
mcp-stop              # stop the default server
mcp-stop all          # stop all Agent Box MCP servers on this network
```

Stopping a server preserves its client registration. Stop and restart it to change its context or access mode.
