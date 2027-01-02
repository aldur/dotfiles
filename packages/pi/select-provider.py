"""Pi-specific credential scoping hook for pi-yolo."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

DEFAULT_FZF = "@fzf@"

PROVIDER_ALIASES = {
    "gemini": ("google", "google-ai-ultra", "google-vertex"),
    "claude": ("anthropic",),
    "codex": ("openai-codex",),
    "copilot": ("github-copilot",),
    "bedrock": ("amazon-bedrock",),
}

NON_AUTH_COMMANDS = {
    "mcp",
    "browser-prefetch",
    "install",
    "remove",
    "uninstall",
    "list",
    "config",
    "update",
}

PI_VALUE_FLAGS = {
    "--provider",
    "--model",
    "--models",
    "--api-key",
    "--system-prompt",
    "--append-system-prompt",
    "--mode",
    "--session",
    "--session-id",
    "--fork",
    "--session-dir",
    "--agent-dir",
    "-n",
    "--name",
    "-t",
    "--tools",
    "-xt",
    "--exclude-tools",
    "--thinking",
    "-e",
    "--extension",
    "--skill",
    "--prompt-template",
    "--theme",
    "--use-theme",
    "--export",
    "--tui-mode",
    "--agent",
}


def add_unique(items, value):
    if value and value not in items:
        items.append(value)


def resolve_auth_keys(values):
    """Expand provider names/aliases to '*', '', or comma-separated auth.json keys."""
    allowed = []
    has_all = False
    has_none = False
    for raw in values:
        name = raw.strip()
        if not name:
            raise ValueError("empty --auth-provider value")
        lower = name.lower()
        if lower == "all":
            has_all = True
        elif lower == "none":
            has_none = True
        elif lower in PROVIDER_ALIASES:
            for key in PROVIDER_ALIASES[lower]:
                add_unique(allowed, key)
        else:
            add_unique(allowed, name)
    if has_all and (has_none or allowed):
        raise ValueError("'all' cannot be combined with other providers")
    if has_none and allowed:
        raise ValueError("'none' cannot be combined with other providers")
    return "*" if has_all else ",".join(allowed)


def extract_prepare_providers(prepare_args):
    providers = []
    i = 0
    while i < len(prepare_args):
        arg = prepare_args[i]
        if arg == "--auth-provider" and i + 1 < len(prepare_args):
            providers.append(prepare_args[i + 1])
            i += 2
        elif arg.startswith("--auth-provider="):
            providers.append(arg.split("=", 1)[1])
            i += 1
        else:
            i += 1
    return providers


def provider_from_spec(spec):
    base = spec.split(":", 1)[0]
    if "/" not in base:
        return None
    provider = base.split("/", 1)[0].strip()
    if not provider or any(ch in provider for ch in "*?["):
        return None
    return provider


def infer_from_client_args(args):
    if args:
        if args[0] == "auth":
            return ["all"], None
        if args[0] in NON_AUTH_COMMANDS:
            return ["none"], None

    providers = []
    agent_dir = None
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            break
        if arg in ("-h", "--help", "-v", "--version"):
            return ["none"], agent_dir

        if "=" in arg and arg.startswith("-"):
            flag, value = arg.split("=", 1)
            if flag == "--provider":
                add_unique(providers, value.strip())
            elif flag == "--model":
                add_unique(providers, provider_from_spec(value))
            elif flag == "--models":
                for item in value.split(","):
                    add_unique(providers, provider_from_spec(item.strip()))
            elif flag == "--agent-dir":
                agent_dir = value
            i += 1
            continue

        if arg in PI_VALUE_FLAGS:
            if i + 1 < len(args):
                value = args[i + 1]
                if arg == "--provider":
                    add_unique(providers, value.strip())
                elif arg == "--model":
                    add_unique(providers, provider_from_spec(value))
                elif arg == "--models":
                    for item in value.split(","):
                        add_unique(providers, provider_from_spec(item.strip()))
                elif arg == "--agent-dir":
                    agent_dir = value
                i += 2
                continue
        i += 1

    return providers, agent_dir


def stored_providers(agent_dir_arg):
    raw = agent_dir_arg or os.environ.get("PI_CODING_AGENT_DIR") or "~/.pi/agent"
    path = Path(os.path.expanduser(raw)) / "auth.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    if not isinstance(data, dict):
        return []
    return sorted(key for key in data if isinstance(key, str) and key)


def parse_selection(line, stored):
    tokens = [part.strip() for part in line.split(",") if part.strip()]
    if not tokens:
        return None, "enter a number, provider name, alias, 'none', or 'all'"
    selected = []
    for token in tokens:
        lower = token.lower()
        if lower in ("0", "none"):
            add_unique(selected, "none")
        elif lower == "all":
            add_unique(selected, "all")
        elif token.isdigit():
            index = int(token)
            if 1 <= index <= len(stored):
                add_unique(selected, stored[index - 1])
            else:
                return None, f"number out of range: {token}"
        else:
            add_unique(selected, token)
    try:
        resolve_auth_keys(selected)
    except ValueError as error:
        return None, str(error)
    return selected, None


def find_fzf():
    override = os.environ.get("PI_SELECT_PROVIDER_FZF")
    if override is not None:
        return override or None
    if not DEFAULT_FZF.startswith("@") and os.path.isfile(DEFAULT_FZF):
        return DEFAULT_FZF
    return shutil.which("fzf")


def prompt_user_fzf(stored, fzf_bin):
    cmd = [
        fzf_bin,
        "--multi",
        "--layout=reverse",
        "--height=~50%",
        "--border=rounded",
        "--border-label= Pi provider credentials ",
        "--info=inline-right",
        "--cycle",
        "--prompt=provider> ",
        "--marker=✓ ",
        "--pointer=▸",
        "--footer=space toggle · ctrl-a all · ctrl-x none · enter checked or highlighted · esc cancel",
        "--expect=ctrl-x",
        "--bind=space:toggle,ctrl-a:toggle-all,enter:accept-non-empty",
    ]
    try:
        result = subprocess.run(
            cmd,
            input="\n".join(stored) + "\n",
            stdout=subprocess.PIPE,
            text=True,
        )
    except (OSError, KeyboardInterrupt):
        return None
    if result.returncode != 0:
        return None
    lines = result.stdout.splitlines()
    if not lines:
        return None
    key, *items = lines
    if key == "ctrl-x":
        return ["none"]
    selected = [item for item in items if item]
    return selected or None


def prompt_user_text(stored):
    print("Select Pi provider credentials for this session:", file=sys.stderr)
    for index, name in enumerate(stored, 1):
        print(f"  {index}) {name}", file=sys.stderr)
    print("  0) none (no credentials)", file=sys.stderr)
    while True:
        print(
            f"Provider [1-{len(stored)}, 0, alias, or comma-separated]: ",
            end="",
            flush=True,
            file=sys.stderr,
        )
        try:
            line = sys.stdin.readline()
        except KeyboardInterrupt:
            print(file=sys.stderr)
            return None
        if not line:
            print(file=sys.stderr)
            return None
        selected, error = parse_selection(line, stored)
        if selected is not None:
            return selected
        print(f"pi-yolo: {error}", file=sys.stderr)


def prompt_user(stored):
    fzf_bin = find_fzf()
    if fzf_bin:
        return prompt_user_fzf(stored, fzf_bin)
    return prompt_user_text(stored)


def pop_slice(argv, idx):
    count = int(argv[idx])
    return argv[idx + 1 : idx + 1 + count], idx + 1 + count


def main():
    prepare_args, idx = pop_slice(sys.argv, 1)
    profiles, idx = pop_slice(sys.argv, idx)
    client_args, idx = pop_slice(sys.argv, idx)
    cmd = sys.argv[idx:]
    if not cmd:
        print("usage: select-provider.py N_PREPARE ... N_PROFILES ... N_CLIENT ... CMD...", file=sys.stderr)
        return 2

    explicit_providers = extract_prepare_providers(prepare_args)
    if profiles and "pi" not in profiles:
        if explicit_providers:
            print("pi-yolo: --auth-provider requires the pi profile", file=sys.stderr)
            return 1
        os.environ.pop("AGENT_SANDBOX_AUTH_KEYS", None)
        os.execv(cmd[0], cmd)

    if explicit_providers:
        try:
            auth_keys = resolve_auth_keys(explicit_providers)
        except ValueError as error:
            print(f"pi-yolo: {error}", file=sys.stderr)
            return 1
    else:
        inferred, agent_dir = infer_from_client_args(client_args)
        if inferred:
            auth_keys = resolve_auth_keys(inferred)
        else:
            stored = stored_providers(agent_dir)
            if not stored:
                auth_keys = ""
            elif sys.stdin.isatty() and sys.stderr.isatty():
                selected = prompt_user(stored)
                if not selected:
                    return 130
                auth_keys = resolve_auth_keys(selected)
            else:
                print(
                    "pi-yolo: no Pi provider selected; pass --auth-provider <name> "
                    f"(stored: {', '.join(stored)}; aliases: {', '.join(PROVIDER_ALIASES)}; "
                    "or none/all) or --model <provider>/<id>",
                    file=sys.stderr,
                )
                return 1

    os.environ["AGENT_SANDBOX_AUTH_KEYS"] = auth_keys
    os.execv(cmd[0], cmd)


if __name__ == "__main__":
    raise SystemExit(main())
