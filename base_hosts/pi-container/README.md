# Pi containers

Run Pi with hosted providers or use the offline image for local inference. The
images include shell tools and start `pi-yolo` with Git metadata read-only and
`tmux` for interactive sessions. Pull or rebuild the image to update Pi.

## Quick start

Set your provider keys in the host environment, then run it. For example, with
Anthropic:

```bash
env -u SSH_AUTH_SOCK container run -it --rm \
  --read-only \
  --tmpfs /tmp:mode=1777 \
  --tmpfs /var/tmp:mode=1777 \
  --tmpfs /home/aldur:uid=501,gid=100,mode=0700 \
  --masked-path NONE \
  --masked-path /sys/firmware --masked-path /sys/devices/virtual/powercap \
  --read-only-path NONE \
  --cap-drop ALL \
  --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add SYS_CHROOT \
  --env ANTHROPIC_API_KEY \
  --volume "$PWD:/workspace" \
  ghcr.io/aldur/aldur-pi:latest \
  --env ANTHROPIC_API_KEY
```

The online image includes [web search](../../packages/pi/README.md#web-search).
Search works without a search API key.

Before the image name, `--env` passes a variable into the container. After it,
`--env NAME` grants that variable to the inner sandbox. Use both for each
required key or endpoint, such as `OPENAI_API_KEY` or `PI_OPENAI_BASE_URL`. Put
sandbox options before Pi arguments.

For either image:

- Browser support is disabled. The browser installer requires Nix, which these
  images exclude.
- Use `fish --login` after the image name to open a shell.
- Mount extra folders with `--volume`, then grant them with `--ro` or `--rw`
  after the image name. Git metadata stays read-only in writable grants.
- The tmpfs home discards settings and sessions on exit. To keep them, replace
  it with a writable home volume owned by UID 501 and GID 100.
- Add `--cpus 2` or `--memory 2G` to limit resources.

Build and load the default image from the dotfiles root:

```bash
nix build --override-input aldur-dotfiles . ./base_hosts/pi-container
container image load --input result
```

Use `aldur-pi:latest` to run the local build. The explicit build target
is `./base_hosts/pi-container#container-image-online`.

## Select packages and skills

Use the Pi container flake as the input `piContainer`. The builder returns an
OCI archive. For example, set this package in the consumer flake for a Linux
`targetSystem` such as `aarch64-linux`.

```nix
packages.${targetSystem}.pi = piContainer.lib.${targetSystem}.mkImage {
  offline = true;
  extraPackages = pkgs: [ pkgs.sqlite ];
  skills = [
    "reading-pdfs"
    "writing-well"
  ];
};
```

The builder uses the online image by default. The `extraPackages` function
receives the Linux package set for the image. Pi and the shell can use the
extra commands in `/bin`. Omit `extraPackages` to keep the default tools.

Omit `skills` to include all
[shared skills](../../skills/default.nix) and [reading-pdfs](./reading-pdfs/SKILL.md).

An explicit list includes only the named skills, even when the defaults change.
Use `skills = [ ];` to include none. Evaluation fails for unknown names.
Pi still discovers project-local skills.

## Offline inference on macOS

The offline image omits `pi-web-access` and adds a Unix-to-TCP inference relay.
Use an HTTPS endpoint or start [sandboxed inference][0] on macOS.
The default socket path is
`~/.local/state/sandboxed-ai/sockets/llama-server.sock`.

### Run with extra packages

Install [pi-offline](./pi-offline) from the dotfiles root. The package
includes `argc` and shell completions. It requires Nix and Apple `container`.

```bash
nix profile install .#pi-offline
cd /path/to/project
pi-offline sqlite ffmpeg
pi-offline --socket /tmp/llama.sock sqlite -- -p "List the tables in data.db"
```

For a single run, use `nix run /path/to/dotfiles#pi-offline -- sqlite`.

The launcher mounts the current directory read-only at `/workspace` and
disables networking. To allow edits, use `pi-offline --rw sqlite`.
The launcher reuses the loaded image for the same source and package list.
The first build can require network access and a Linux builder.

Omit the package names for the default tools. Use `-s` or `--socket` to select
an existing inference socket. Put Pi arguments after `--`.

### Use an HTTPS model

Use `-e` or `--endpoint` instead of `--socket`. Include `/v1` in the URL.
For example, run this command from the wiki root.

```bash
pi-offline --endpoint https://llm.example.com/v1 lychee libwebp imagemagick pandoc
```

The launcher uses the bundled Caddy server on the Mac. It forwards model
discovery and chat completions through a temporary Unix socket. When Pi
exits, the launcher stops Caddy and removes the socket.
The container has no general network access. If the server requires a bearer
token, set `PI_OPENAI_API_KEY` on the Mac before you run the command.

### Run the published image

Pull the image before you go offline:

```bash
container image pull ghcr.io/aldur/aldur-pi-offline:latest
```

Run it with the inference socket mounted and networking disabled:

```bash
env -u SSH_AUTH_SOCK container run -it --rm \
  --network none --no-dns \
  --read-only \
  --tmpfs /tmp:mode=1777 \
  --tmpfs /var/tmp:mode=1777 \
  --tmpfs /home/aldur:uid=501,gid=100,mode=0700 \
  --masked-path NONE \
  --masked-path /sys/firmware --masked-path /sys/devices/virtual/powercap \
  --read-only-path NONE \
  --cap-drop ALL \
  --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add SYS_CHROOT \
  --volume "$HOME/.local/state/sandboxed-ai/sockets/llama-server.sock:/var/host-services/llama.sock" \
  --volume "$PWD:/workspace" \
  ghcr.io/aldur/aldur-pi-offline:latest --models 'openai-compatible/*'
```

The relay sets `PI_OPENAI_BASE_URL=http://127.0.0.1:8080/v1` inside the container.
Pi reads the model list and the active context size (`meta.n_ctx`) from the server.
The launch flags enforce network isolation; the image itself does not.

To build locally, run these commands from the dotfiles root:

```bash
nix build --override-input aldur-dotfiles . ./base_hosts/pi-container#container-image-offline
container image load --input result
```

In the offline run command, replace `ghcr.io/aldur/aldur-pi-offline:latest`
with `aldur-pi-offline:latest` to use the local build.

[0]: https://github.com/aldur/sandboxed-ai
