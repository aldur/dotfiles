"""Exercise the packaged CLI, including its default config and both fix modes."""

import pathlib
import subprocess
import sys
import tempfile


command = sys.argv[1:]


def run(directory, *args, input=None):
    result = subprocess.run(
        [*command, *args], cwd=directory, input=input, capture_output=True, text=True
    )
    assert result.returncode in (0, 1), result.stdout + result.stderr
    return result


# These should still produce diagnostics, but neither fix mode may rewrite them.
diagnostic_only = {
    "MD004": "- First\n\n+ Second\n",
    "MD011": "(label)[https://example.com]\n",
    "MD018": "#Heading\n",
    "MD020": "#Heading#\n",
    "MD037": "Before * word * after.\n",
    "MD051": "# Heading\n\n[link](#Heading)\n",
}

preserve = {
    "heading punctuation": "# Stop!\n\n## Details:\n",
    "shell prompts and tabs": "# Code\n\n```sh\n$ printf hi\n```\n\n```make\nall:\n\techo hi\n```\n",
    "list numbering": "# Steps\n\n7. First\n8. Second\n",
    "inline code spaces": "# Code\n\nBefore `  padded  ` and `trailing ` after.\n",
    "references": "# Links\n\n[link][used]\n\n[used]: https://example.com\n[used]: https://example.org\n[unused]: https://example.net\n",
    "link labels and titles": '# Links\n\n[Descriptive label](https://example.com "A title")\n',
    "HTML and bare URLs": "# HTML\n\n<details>\n<summary>More</summary>\n\nhttps://example.com\n\n</details>\n",
    "hard line breaks": "# Breaks\n\nFirst line  \nSecond line\n",
    "code trailing spaces": "# Code\n\n```text\npadded   \n```\n",
    **diagnostic_only,
}

fix = {
    "heading spacing": ("# Stop!\n## Details:\n", "# Stop!\n\n## Details:\n"),
    "emphasis style": (
        "# Style\n\n*one* and _two_, **three** and __four__.\n",
        "# Style\n\n*one* and *two*, **three** and **four**.\n",
    ),
    "blockquote spacing": (
        "> Before\n> # Heading\n> After\n",
        "> Before\n>\n> # Heading\n>\n> After\n",
    ),
    "ordinary trailing spaces": (
        "# Spaces\n\nTrailing   \nNext\n",
        "# Spaces\n\nTrailing\nNext\n",
    ),
}

cases = {**{name: (text, text) for name, text in preserve.items()}, **fix}

with tempfile.TemporaryDirectory(prefix="markdownlint-formatting-") as directory:
    files = {}
    diagnostics = {}
    for extension in ("md", "mdx"):
        for index, (name, (before, expected)) in enumerate(cases.items()):
            path = pathlib.Path(directory, f"fixture-{index}.{extension}")
            path.write_text(before)
            files[path] = (name, expected)
            if name in diagnostic_only:
                diagnostics[path] = name

    result = run(directory, *diagnostics)
    for path, rule in diagnostics.items():
        assert any(
            line.startswith(path.name + ":") and f" error {rule}/" in line
            for line in result.stderr.splitlines()
        ), (path, rule, result.stderr)
        assert path.read_text() == diagnostic_only[rule], (path, rule)

    run(directory, "--fix", *files)
    for path, (name, expected) in files.items():
        actual = path.read_text()
        assert actual == expected, (path, name, actual, expected)

    for name, (before, expected) in cases.items():
        result = run(directory, "--format", input=before)
        assert result.stdout == expected, (name, result.stdout, expected)

print("Markdownlint preserves authored content, keeps diagnostics, and applies style fixes.")
