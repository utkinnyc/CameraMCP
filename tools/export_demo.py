"""Bundle only the public CameraMCP demo. Run from any directory with Python 3."""
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

ROOT = Path(__file__).resolve().parents[1]
WEB = ROOT / "web"
DEST = ROOT / "dist" / "cameramcp-demo.zip"
FILES = (
    "index.html", "mark.svg", "style.css", "studio.css", "icons.js",
    "app.js", "devices.js", "net.js", "studio.js", "lake.jpg",
)


def main():
    DEST.parent.mkdir(exist_ok=True)
    with ZipFile(DEST, "w", compression=ZIP_DEFLATED) as bundle:
        for name in FILES:
            path = WEB / name
            if path.suffix == ".html":
                html = path.read_text(encoding="utf-8")
                bundle.writestr(name, html.replace("<html ", "<html data-static ", 1))
            else:
                bundle.write(path, name)
    print(DEST)


if __name__ == "__main__":
    main()
