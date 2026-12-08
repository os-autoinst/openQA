#!/usr/bin/env python3

# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Check Markdown documentation sources and the page rendered from them."""

import re
import shutil
import subprocess
from pathlib import Path
from typing import Annotated

import typer

app = typer.Typer()

anchor_pattern = re.compile(r'<a\s+(?:id|name)="([^"]+)"')
markdown_link_pattern = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
markdown_image_pattern = re.compile(r"!\[[^\]]*\]\(([^)\s]+)")
include_pattern = re.compile(r"^include::([^\]]+)\[\]", re.MULTILINE)
html_id_pattern = re.compile(r'id="([^"]+)"')
source_marker_pattern = re.compile(r"^<!-- docs-source: (\S+) -->$")
document_link_pattern = re.compile(r"^([\w-]+\.md)(?:#([\w-]+))?$")
MIN_PARTS_FOR_ANCHOR = 2
EXTERNAL_PREFIXES = ("http://", "https://", "mailto:", "data:")


def _get_anchors_from_file(file_path: Path) -> list[str]:
    content = file_path.read_text(encoding="utf-8")
    return [match.group(1) for match in anchor_pattern.finditer(content)]


def _get_markdown_links_from_file(file_path: Path) -> list[str]:
    content = file_path.read_text(encoding="utf-8")
    return [match.group(1) for match in markdown_link_pattern.finditer(content)]


def _get_anchor_keys_from_markdown(markdown_files: list[Path]) -> dict[str, tuple[str, str]]:
    return {f"{f.name}#{anchor}": (f.name, anchor) for f in markdown_files for anchor in _get_anchors_from_file(f)}


def _resolve_target_anchor_key(source_file_name: str, link_target: str) -> str | None:
    if link_target.lower().startswith("http"):
        return None
    link_parts = link_target.split("#")
    if len(link_parts) < MIN_PARTS_FOR_ANCHOR:
        return None
    file_part, anchor_part = link_parts[0], link_parts[1]
    resolved_file_name = file_part or source_file_name
    return f"{resolved_file_name}#{anchor_part}"


def _get_referenced_keys_from_markdown(markdown_files: list[Path]) -> set[str]:
    return {
        resolved_key
        for f in markdown_files
        for link in _get_markdown_links_from_file(f)
        if (resolved_key := _resolve_target_anchor_key(f.name, link)) is not None
    }


def _get_source_files() -> list[Path]:
    extensions = ("*.pm", "*.ep", "*.js", "*.pl", "*.t", "*.sh")
    return [
        f
        for ext in extensions
        for f in Path().glob(f"**/{ext}")
        if "node_modules" not in f.parts
        and ".git" not in f.parts
        and "local" not in f.parts
        and "cover_db" not in f.parts
        and "external" not in f.parts
        and "cache" not in f.parts
    ]


def _get_source_file_contents() -> list[str]:
    return [f.read_text(encoding="utf-8") for f in _get_source_files() if f.is_file()]


def _get_referenced_keys_from_source(defined_anchors: dict[str, tuple[str, str]], file_contents: list[str]) -> set[str]:
    return {
        key
        for key, (file_name, anchor) in defined_anchors.items()
        if any(f"{file_name}#{anchor}" in content for content in file_contents)
    }


def find_unused_anchors(markdown_files: list[Path]) -> list[str]:
    """Report explicit anchors that neither Markdown nor source code references."""
    defined_anchors = _get_anchor_keys_from_markdown(markdown_files)
    referenced_in_markdown = _get_referenced_keys_from_markdown(markdown_files)
    referenced_in_source = _get_referenced_keys_from_source(defined_anchors, _get_source_file_contents())
    used_anchors = referenced_in_markdown.union(referenced_in_source)
    return [
        f"unused anchor {anchor!r} in {file_name}"
        for key, (file_name, anchor) in defined_anchors.items()
        if key not in used_anchors
    ]


def _included_documents(docs_dir_path: Path) -> set[Path]:
    pending = [docs_dir_path / "index.md"]
    included: set[Path] = set()
    while pending:
        current = pending.pop().resolve()
        if current in included or not current.is_file():
            continue
        included.add(current)
        pending.extend(docs_dir_path / name for name in include_pattern.findall(current.read_text(encoding="utf-8")))
    return included


def find_unreachable_documents(docs_dir_path: Path) -> list[str]:
    """Report Markdown files that tools/process-docs never includes from index.md."""
    included = _included_documents(docs_dir_path)
    return [
        f"document {f.name!r} is not included from docs/index.md and never rendered"
        for f in sorted(docs_dir_path.glob("*.md"))
        if f.resolve() not in included
    ]


def find_missing_link_files(docs_dir_path: Path) -> list[str]:
    """Report links to Markdown files that do not exist in the documentation directory."""
    problems = []
    for f in sorted(docs_dir_path.glob("**/*.md")):
        for link in _get_markdown_links_from_file(f):
            name = link.split("#")[0]
            if not name.endswith(".md") or link.startswith(EXTERNAL_PREFIXES):
                continue
            if not (f.parent / name).is_file():
                problems.append(f"link {link!r} in {f.name} points at a missing file")
    return problems


def _is_git_ignored(path: Path) -> bool:
    git = shutil.which("git")
    if git is None:
        return False
    resolved = path.resolve()
    cwd = resolved.parent
    while not cwd.is_dir() and cwd != cwd.parent:
        cwd = cwd.parent
    result = subprocess.run([git, "check-ignore", "-q", "--", str(resolved)], cwd=cwd, check=False)
    return result.returncode == 0


def find_missing_images(docs_dir_path: Path) -> list[str]:
    """Report images that neither exist nor are generated from a gitignored file."""
    problems = []
    for f in sorted(docs_dir_path.glob("**/*.md")):
        for image in markdown_image_pattern.findall(f.read_text(encoding="utf-8")):
            if image.startswith(EXTERNAL_PREFIXES):
                continue
            path = f.parent / image
            if path.exists() or _is_git_ignored(path):
                continue
            problems.append(f"image {image!r} in {f.name} does not exist")
    return problems


def load_rendered_ids(html_path: Path) -> dict[str, set[str]]:
    """Map each rendered id to the document that tools/process-docs embedded it from."""
    ids: dict[str, set[str]] = {}
    document = ""
    for line in html_path.read_text(encoding="utf-8").splitlines():
        if match := source_marker_pattern.match(line.strip()):
            document = match.group(1)
            ids.setdefault(document, set())
        elif document:
            ids[document].update(html_id_pattern.findall(line))
    return ids


def resolve_link_target(source_file_name: str, link_target: str) -> tuple[str, str] | None:
    """Resolve a documentation link to the document and anchor tools/process-docs uses."""
    if match := document_link_pattern.match(link_target):
        document, anchor = match.group(1), match.group(2)
        return document, anchor or document.removesuffix(".md").lower()
    if link_target.startswith("#"):
        return source_file_name, link_target[1:]
    return None


def find_link_problems(markdown_files: list[Path], ids_by_source: dict[str, set[str]]) -> list[str]:
    """Report links that do not resolve inside the document they name."""
    owners: dict[str, set[str]] = {}
    for source, anchors in ids_by_source.items():
        for anchor in anchors:
            owners.setdefault(anchor, set()).add(source)
    problems = []
    for f in markdown_files:
        for link in _get_markdown_links_from_file(f):
            target = resolve_link_target(f.name, link)
            if target is None:
                if ".md" in link and not link.startswith(EXTERNAL_PREFIXES):
                    problems.append(f"link {link!r} in {f.name} is not in a form tools/process-docs rewrites")
                continue
            document, anchor = target
            if anchor not in ids_by_source.get(document, set()):
                problems.append(f"link {link!r} in {f.name} points at id {anchor!r} missing from {document}")
            elif len(owners.get(anchor, set())) > 1:
                other = ", ".join(sorted(owners[anchor] - {document}))
                problems.append(f"link {link!r} in {f.name} points at id {anchor!r} also defined in {other}")
    return problems


def _report(problems: list[str], success: str) -> None:
    if problems:
        typer.echo("Error: found documentation problems:", err=True)
        for problem in sorted(problems):
            typer.echo(f"  - {problem}", err=True)
        raise typer.Exit(code=1)
    typer.echo(success)


@app.command()
def check_source(
    docs_dir_path: Annotated[
        Path, typer.Option("--docs-dir", "-d", help="Path to the documentation directory containing Markdown files.")
    ] = Path("docs"),
) -> None:
    """Check Markdown sources for unused anchors, unreachable files and missing images."""
    if not docs_dir_path.exists() or not docs_dir_path.is_dir():
        typer.echo(f"Error: Directory {docs_dir_path} does not exist.", err=True)
        raise typer.Exit(code=1)
    markdown_files = list(docs_dir_path.glob("**/*.md"))
    _report(
        find_unused_anchors(markdown_files)
        + find_missing_link_files(docs_dir_path)
        + find_unreachable_documents(docs_dir_path)
        + find_missing_images(docs_dir_path),
        "All explicit markdown anchors are used and all documents are included.",
    )


@app.command()
def check_rendered(
    html_path: Annotated[
        Path, typer.Option("--html", help="Path to the rendered documentation page, e.g. docs/build/index.html.")
    ] = Path("docs/build/index.html"),
    docs_dir_path: Annotated[
        Path, typer.Option("--docs-dir", "-d", help="Path to the documentation directory.")
    ] = Path("docs"),
) -> None:
    """Check that links in Markdown sources resolve in the rendered documentation page."""
    if not html_path.is_file():
        typer.echo(f"Error: Rendered documentation {html_path} does not exist.", err=True)
        raise typer.Exit(code=1)
    markdown_files = list(docs_dir_path.glob("**/*.md"))
    _report(
        find_link_problems(markdown_files, load_rendered_ids(html_path)),
        "All documentation links resolve inside the documents they name.",
    )


if __name__ == "__main__":
    app()
