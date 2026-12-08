import json
import sys
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit


@dataclass
class Node:
    tag: str
    attrs: dict = field(default_factory=dict)
    children: list = field(default_factory=list)

    def find(self, predicate):
        for child in self.children:
            if predicate(child):
                yield child
            yield from child.find(predicate)


class Tree(HTMLParser):
    void_tags = set("area base br col embed hr img input link meta param source track wbr".split())

    def __init__(self, text):
        super().__init__()
        self.root = Node("")
        self.stack = [self.root]
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attrs):
        node = Node(tag, dict(attrs))
        self.stack[-1].children.append(node)
        if tag not in self.void_tags:
            self.stack.append(node)

    def handle_endtag(self, tag):
        for index in range(len(self.stack) - 1, 0, -1):
            if self.stack[index].tag == tag:
                del self.stack[index:]
                break


def local_asset(board, value):
    parts = urlsplit(value or "")
    relative = Path(unquote(parts.path))
    if parts.scheme or parts.netloc or not parts.path or relative.is_absolute():
        raise ValueError(f"expected relative local asset, got {value!r}")
    asset = (board.parent / relative).resolve()
    if not asset.is_relative_to(board.parent) or not asset.is_file():
        raise ValueError(f"missing or outside board directory: {value}")
    return asset


def check_form(block, kind, board):
    def nodes(tag):
        return list(block.find(lambda node: node.tag == tag))

    if kind == "theses" and not (nodes("ul") or nodes("ol")):
        raise ValueError("use a list for theses")
    if kind == "table" and not (nodes("table") and nodes("th")):
        raise ValueError("use a table with headers")
    if kind == "evidence" and not (nodes("details") and nodes("summary")):
        raise ValueError("place evidence in a disclosure")
    if kind == "choice":
        forms = list(block.find(lambda node: node.tag == "form" and node.attrs.get("data-lavish-question")))
        if len(forms) != 1:
            raise ValueError("use one keyed Lavish form")
    if kind == "excalidraw":
        figures = nodes("figure")
        images = list(figures[0].find(lambda node: node.tag == "img")) if len(figures) == 1 else []
        if len(images) != 1 or not (images[0].attrs.get("alt") or "").strip():
            raise ValueError("use one diagram preview in a figure, with alt text")
        local_asset(board, images[0].attrs.get("src"))
        links = list(figures[0].find(lambda node: node.tag == "a" and (node.attrs.get("href") or "").endswith(".excalidraw")))
        if len(links) != 1:
            raise ValueError("link the editable .excalidraw file in the figure")
        scene = json.loads(local_asset(board, links[0].attrs["href"]).read_text(encoding="utf-8"))
        if scene.get("type") != "excalidraw" or not any(
            element.get("type") not in {"image", "text"} and not element.get("isDeleted")
            for element in scene.get("elements", [])
        ):
            raise ValueError("the scene needs editable shapes, not only an image or text")


def check_report(report, board, presets):
    name = report.attrs["data-report-type"]
    if name not in presets:
        raise ValueError(f"unknown report type: {name}")
    preset = presets[name]
    relationship = report.attrs.get("data-relationship")
    if any(len(section) == 3 for section in preset) and relationship not in {"yes", "no"}:
        raise ValueError("declare data-relationship=yes or no for this report type")
    expected = [(row[0], row[1]) for row in preset if len(row) == 2 or relationship == "yes"]
    if report.attrs.get("data-captain-choice") == "yes" and name != "decision":
        expected.insert(-1, ("ask", "choice"))
    blocks = [node for node in report.children if node.tag == "section"]
    actual = [(node.attrs.get("data-section"), node.attrs.get("data-form")) for node in blocks]
    if actual != expected:
        raise ValueError(f"expected {expected}; found {actual}")
    for block, (section, kind) in zip(blocks, expected):
        try:
            check_form(block, kind, board)
        except ValueError as error:
            raise ValueError(f"{section}: {error}") from error
    return len(actual)


def main():
    board = Path(sys.argv[1]).resolve()
    preset_file = Path(__file__).with_name("presets.json")
    presets = json.loads(preset_file.read_text(encoding="utf-8"))
    root = Tree(board.read_text(encoding="utf-8")).root
    reports = list(root.find(lambda node: "data-report-type" in node.attrs))
    if not reports:
        raise ValueError("no report type declared")
    for report in reports:
        try:
            count = check_report(report, board, presets)
        except ValueError as error:
            raise ValueError(f"{report.attrs['data-report-type']}: {error}") from error
        print(f"{report.attrs['data-report-type']}: {count} sections OK")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, AttributeError, TypeError) as error:
        sys.exit(str(error))
