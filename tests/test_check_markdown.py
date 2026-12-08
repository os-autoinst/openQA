# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

"""Tests for tools/check-markdown.py."""

import re
import runpy
import shutil
import subprocess
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
from types import ModuleType

import pytest
import typer
from pytest_mock import MockerFixture
from typer.testing import CliRunner

ROOT = Path(__file__).parents[1]


def _load_check_markdown() -> ModuleType:
    loader = SourceFileLoader("check_markdown", "tools/check-markdown.py")
    spec = spec_from_loader(loader.name, loader)
    assert spec is not None
    module = module_from_spec(spec)
    loader.exec_module(module)
    return module


check_markdown = _load_check_markdown()
runner = CliRunner()


def test_get_anchors_from_file_selects_id_and_name_attributes(tmp_path: Path) -> None:
    markdown_file = tmp_path / "file.md"
    markdown_file.write_text('<a id="first"></a>\n<a name="second"></a>\n<a href="ignored"></a>\n', encoding="utf-8")
    assert check_markdown._get_anchors_from_file(markdown_file) == ["first", "second"]


def test_get_markdown_links_from_file_returns_link_targets(tmp_path: Path) -> None:
    markdown_file = tmp_path / "file.md"
    markdown_file.write_text("[relative](other.md#anchor) and [absolute](https://example.com)\n", encoding="utf-8")
    assert check_markdown._get_markdown_links_from_file(markdown_file) == ["other.md#anchor", "https://example.com"]


def test_get_anchor_keys_from_markdown_keys_by_file_name_and_anchor(tmp_path: Path) -> None:
    first = tmp_path / "first.md"
    first.write_text('<a id="one"></a>\n', encoding="utf-8")
    second = tmp_path / "second.md"
    second.write_text('<a id="two"></a><a id="three"></a>\n', encoding="utf-8")
    assert check_markdown._get_anchor_keys_from_markdown([first, second]) == {
        "first.md#one": ("first.md", "one"),
        "second.md#two": ("second.md", "two"),
        "second.md#three": ("second.md", "three"),
    }


@pytest.mark.parametrize(
    ("description", "link_target", "expected"),
    [
        ("http link is not an anchor reference", "http://example.com/page#anchor", None),
        ("https link is not an anchor reference", "https://example.com/page#anchor", None),
        ("link without fragment is not an anchor reference", "other.md", None),
        ("empty file part refers to the source file", "#anchor", "source.md#anchor"),
        ("relative file with anchor", "other.md#anchor", "other.md#anchor"),
    ],
)
def test_resolve_target_anchor_key(description: str, link_target: str, expected: str | None) -> None:
    assert check_markdown._resolve_target_anchor_key("source.md", link_target) == expected, description


def test_get_referenced_keys_from_markdown_resolves_only_anchor_links(tmp_path: Path) -> None:
    markdown_file = tmp_path / "file.md"
    markdown_file.write_text(
        "[a](other.md#anchor) [b](#local) [c](https://example.com/page#anchor)\n", encoding="utf-8"
    )
    assert check_markdown._get_referenced_keys_from_markdown([markdown_file]) == {
        "other.md#anchor",
        "file.md#local",
    }


def test_get_source_files_skips_ignored_directories_and_extensions(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for ignored_dir in ("node_modules", ".git", "local", "cover_db", "external"):
        (tmp_path / ignored_dir).mkdir()
        (tmp_path / ignored_dir / "ignored.pm").write_text("", encoding="utf-8")
    (tmp_path / "nested").mkdir()
    (tmp_path / "nested" / "kept.pm").write_text("", encoding="utf-8")
    (tmp_path / "ignored.txt").write_text("", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    assert check_markdown._get_source_files() == [Path("nested/kept.pm")]


def test_get_source_file_contents_skips_vanished_files(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    existing = tmp_path / "existing.pm"
    existing.write_text("file.md#anchor", encoding="utf-8")
    monkeypatch.setattr(check_markdown, "_get_source_files", lambda: [existing, tmp_path / "vanished.pm"])
    assert check_markdown._get_source_file_contents() == ["file.md#anchor"]


def test_get_referenced_keys_from_source_selects_referenced_keys() -> None:
    defined_anchors = {"file.md#used": ("file.md", "used"), "file.md#unused": ("file.md", "unused")}
    assert check_markdown._get_referenced_keys_from_source(defined_anchors, ["see file.md#used"]) == {"file.md#used"}


def test_check_anchors_fails_for_missing_directory(tmp_path: Path) -> None:
    result = runner.invoke(check_markdown.app, ["check-source", "--docs-dir", str(tmp_path / "missing")])
    assert result.exit_code == 1
    assert "does not exist" in result.output


def test_check_anchors_fails_for_file_instead_of_directory(tmp_path: Path) -> None:
    docs_file = tmp_path / "docs"
    docs_file.write_text("", encoding="utf-8")
    result = runner.invoke(check_markdown.app, ["check-source", "--docs-dir", str(docs_file)])
    assert result.exit_code == 1
    assert "does not exist" in result.output


def test_check_anchors_fails_for_unused_anchor(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    docs_dir = tmp_path / "docs"
    docs_dir.mkdir()
    (docs_dir / "index.md").write_text("include::file.md[]\n", encoding="utf-8")
    (docs_dir / "file.md").write_text('<a id="unused"></a>\n', encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    result = runner.invoke(check_markdown.app, ["check-source", "--docs-dir", "docs"])
    assert result.exit_code == 1
    assert "unused anchor 'unused' in file.md" in result.output


def test_check_anchors_passes_for_anchor_referenced_from_source(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    docs_dir = tmp_path / "docs"
    docs_dir.mkdir()
    (docs_dir / "index.md").write_text("include::file.md[]\n", encoding="utf-8")
    (docs_dir / "file.md").write_text('<a id="anchor"></a>\n', encoding="utf-8")
    lib_dir = tmp_path / "lib"
    lib_dir.mkdir()
    (lib_dir / "x.pm").write_text("# see file.md#anchor\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    result = runner.invoke(check_markdown.app, ["check-source", "--docs-dir", "docs"])
    assert result.exit_code == 0
    assert "All explicit markdown anchors are used and all documents are included." in result.output


def test_module_runs_app_when_executed_as_script(mocker: MockerFixture) -> None:
    app_call = mocker.patch.object(typer.Typer, "__call__")
    runpy.run_path("tools/check-markdown.py", run_name="__main__")
    app_call.assert_called_once()


def _write_docs(docs_dir: Path, files: dict[str, str]) -> None:
    for name, content in files.items():
        path = docs_dir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")


@pytest.mark.skipif(not shutil.which("perl"), reason="perl is not available")
def test_process_docs_reemits_the_parent_marker_after_a_nested_include(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"index.md": "include::Child.md[]\n\n# Tail\n", "Child.md": "# Child\n"})
    monkeypatch.chdir(docs_dir)
    output = subprocess.run(
        [shutil.which("perl") or "perl", str(ROOT / "tools" / "process-docs")],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    assert re.findall(r"docs-source: (\S+)", output) == ["index.md", "Child.md", "index.md"]


def test_link_not_rewritten_by_process_docs_is_reported(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Guide.md": "[Relative](./Guide.md#anchor)\n"})
    assert check_markdown.find_link_problems(list(docs_dir.glob("**/*.md")), {}) == [
        "link './Guide.md#anchor' in Guide.md is not in a form tools/process-docs rewrites"
    ]


def test_unreachable_documents_follow_nested_includes(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(
        docs_dir,
        {"index.md": "include::Guide.md[]\n", "Guide.md": "include::Details.md[]\n", "Details.md": "# Details\n"},
    )
    assert check_markdown.find_unreachable_documents(docs_dir) == []


def test_unreachable_document_is_reported(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"index.md": "include::Guide.md[]\n", "Guide.md": "# Guide\n", "Orphan.md": "# Orphan\n"})
    assert check_markdown.find_unreachable_documents(docs_dir) == [
        "document 'Orphan.md' is not included from docs/index.md and never rendered"
    ]


def test_include_graph_tolerates_cycles_and_missing_includes(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(
        docs_dir,
        {"index.md": "include::Guide.md[]\ninclude::Missing.md[]\n", "Guide.md": "include::index.md[]\n"},
    )
    assert check_markdown.find_unreachable_documents(docs_dir) == []


def test_missing_link_files_are_reported_from_the_linking_document(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(
        docs_dir,
        {
            "index.md": "[Up](https://example.com/README.md)\n[Missing](Missing.md)\n",
            "images/README.md": "[Guide](../Guide.md)\n",
        },
    )
    assert check_markdown.find_missing_link_files(docs_dir) == [
        "link '../Guide.md' in README.md points at a missing file",
        "link 'Missing.md' in index.md points at a missing file",
    ]
    _write_docs(docs_dir, {"Guide.md": "# Guide\n"})
    assert check_markdown.find_missing_link_files(docs_dir) == [
        "link 'Missing.md' in index.md points at a missing file"
    ]


def test_images_must_exist_or_be_generated_from_gitignored_files(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(
        docs_dir,
        {
            "index.md": "![](images/present.png)\n![](images/generated.webm)\n![](https://example.com/remote.png)\n",
            ".gitignore": "**/generated.webm\n",
            "images/present.png": "",
        },
    )
    subprocess.run([shutil.which("git") or "git", "init", "-q"], cwd=docs_dir, check=True)
    assert check_markdown.find_missing_images(docs_dir) == []


def test_missing_image_is_reported_without_git_on_path(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"index.md": "![](images/absent.png)\n"})
    monkeypatch.setattr(check_markdown.shutil, "which", lambda _: None)
    assert check_markdown.find_missing_images(docs_dir) == ["image 'images/absent.png' in index.md does not exist"]


def test_rendered_ids_are_attributed_to_their_document(tmp_path: Path) -> None:
    html = tmp_path / "index.html"
    html.write_text(
        'toc id="toc-alpha"\n<!-- docs-source: Alpha.md -->\n<h1 id="alpha"></h1>\n'
        '<!-- docs-source: Beta.md -->\n<h1 id="alpha-1"></h1>\n',
        encoding="utf-8",
    )
    assert check_markdown.load_rendered_ids(html) == {"Alpha.md": {"alpha"}, "Beta.md": {"alpha-1"}}


@pytest.mark.parametrize(
    ("link_target", "expected"),
    [
        ("UsersGuide.md#asset-handling", ("UsersGuide.md", "asset-handling")),
        ("UsersGuide.md", ("UsersGuide.md", "usersguide")),
        ("#local-anchor", ("source.md", "local-anchor")),
        ("https://open.qa/docs/", None),
        ("images/screenshot.png", None),
    ],
)
def test_resolve_link_target(link_target: str, expected: tuple[str, str] | None) -> None:
    assert check_markdown.resolve_link_target("source.md", link_target) == expected


def test_link_naming_the_wrong_document_is_reported(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Installing.md": "[Clean](UsersGuide.md#cleanup) [Up](https://example.com/x.md)\n"})
    ids = {"GettingStarted.md": {"cleanup"}, "UsersGuide.md": {"cleanup-of-assets-results-and-other-data"}}
    assert check_markdown.find_link_problems(list(docs_dir.glob("**/*.md")), ids) == [
        "link 'UsersGuide.md#cleanup' in Installing.md points at id 'cleanup' missing from UsersGuide.md"
    ]


def test_repeated_heading_renamed_by_pandoc_is_not_resolved(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Pitfalls.md": "[Pitfalls](Pitfalls.md#pitfalls)\n"})
    ids = {"GettingStarted.md": {"pitfalls"}, "Pitfalls.md": {"pitfalls-1"}}
    assert check_markdown.find_link_problems(list(docs_dir.glob("**/*.md")), ids) == [
        "link 'Pitfalls.md#pitfalls' in Pitfalls.md points at id 'pitfalls' missing from Pitfalls.md"
    ]


def test_anchor_defined_in_two_documents_is_reported(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Guide.md": "[Top](Guide.md#top)\n"})
    ids = {"Guide.md": {"top"}, "Other.md": {"top"}}
    assert check_markdown.find_link_problems(list(docs_dir.glob("**/*.md")), ids) == [
        "link 'Guide.md#top' in Guide.md points at id 'top' also defined in Other.md"
    ]


def test_resolving_link_inside_its_document_is_accepted(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Guide.md": "[Asset](UsersGuide.md#asset-handling) [Local](#guide-local)\n"})
    ids = {"Guide.md": {"guide-local"}, "UsersGuide.md": {"asset-handling"}}
    assert check_markdown.find_link_problems(list(docs_dir.glob("**/*.md")), ids) == []


def test_check_rendered_accepts_resolving_links(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Guide.md": "[Asset](UsersGuide.md#asset-handling)\n"})
    html = tmp_path / "index.html"
    html.write_text('<!-- docs-source: UsersGuide.md -->\n<h1 id="asset-handling"></h1>\n', encoding="utf-8")
    result = runner.invoke(check_markdown.app, ["check-rendered", "--docs-dir", str(docs_dir), "--html", str(html)])
    assert result.exit_code == 0
    assert "All documentation links resolve inside the documents they name." in result.output


def test_check_rendered_fails_for_missing_id(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"Guide.md": "[Asset](UsersGuide.md#asset_handling)\n"})
    html = tmp_path / "index.html"
    html.write_text('<!-- docs-source: UsersGuide.md -->\n<h1 id="asset-handling"></h1>\n', encoding="utf-8")
    result = runner.invoke(check_markdown.app, ["check-rendered", "--docs-dir", str(docs_dir), "--html", str(html)])
    assert result.exit_code == 1
    assert "asset_handling" in result.output


def test_check_rendered_fails_for_missing_html(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    docs_dir.mkdir()
    result = runner.invoke(
        check_markdown.app, ["check-rendered", "--docs-dir", str(docs_dir), "--html", str(docs_dir / "absent.html")]
    )
    assert result.exit_code == 1
    assert "does not exist" in result.output


def test_missing_image_in_nonexistent_directory_is_reported(tmp_path: Path) -> None:
    docs_dir = tmp_path / "docs"
    _write_docs(docs_dir, {"index.md": "![](images/absent.png)\n"})
    subprocess.run([shutil.which("git") or "git", "init", "-q"], cwd=docs_dir, check=True)
    assert check_markdown.find_missing_images(docs_dir) == ["image 'images/absent.png' in index.md does not exist"]
