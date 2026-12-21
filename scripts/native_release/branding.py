"""Apply the Dayrill identity to an isolated native build source tree."""

import re
from pathlib import Path
import shutil
import sys

ASSETS = Path(__file__).with_name("brand")
PRODUCT_NAME = re.compile(r"(?<![\w./@:-])Tymeslot(?![\w/-]|\.[\w{])")
UPSTREAM_REFERENCES = (
    "Install the official Tymeslot plugin",
    "Support Tymeslot",
    "Tymeslot is free to self-host.",
)


def apply(source: Path) -> None:
    """Install the Dayrill artwork and update branded copy before compilation."""
    static = source / "priv/static"
    brand = static / "images/brand"
    for path in brand.iterdir():
        asset = ASSETS / path.name
        if path.name == "favicon.svg":
            asset = ASSETS / "logo.svg"
        shutil.copyfile(asset, path)
    shutil.copyfile(ASSETS / "favicon.ico", static / "favicon.ico")
    # These GIFs and logos illustrate the upstream README in the source repo.
    readme_assets = static / "images/readme"
    if readme_assets.is_dir():
        shutil.rmtree(readme_assets)

    for directory, patterns in (
        ("assets/js", ("*.js",)),
        ("config", ("*.exs",)),
        ("lib", ("*.ex", "*.heex")),
        ("priv/gettext", ("*.po", "*.pot")),
    ):
        for pattern in patterns:
            for path in (source / directory).rglob(pattern):
                # Preserve the OTP namespace and upstream references. Keep
                # each upstream message and its translations together.
                if path.name in {"tymeslot.ex", "support_box.ex"}:
                    continue
                contents = path.read_text(encoding="utf-8")
                if path.suffix in {".po", ".pot"}:
                    updated = "\n\n".join(
                        entry if any(ref in entry for ref in UPSTREAM_REFERENCES)
                        else PRODUCT_NAME.sub("Dayrill", entry)
                        for entry in contents.split("\n\n")
                    )
                else:
                    updated = "\n".join(
                        line if any(ref in line for ref in UPSTREAM_REFERENCES)
                        else PRODUCT_NAME.sub("Dayrill", line)
                        for line in contents.split("\n")
                    )
                if updated != contents:
                    path.write_text(updated, encoding="utf-8")

    # The source link in the site footer should resolve to the fork that
    # supplied the installed binary. The admin support links credit upstream.
    footer = source / "lib/tymeslot_web/components/site_components.ex"
    contents = footer.read_text(encoding="utf-8")
    footer.write_text(
        contents.replace('href="https://github.com/tymeslot/tymeslot"',
                         'href="https://github.com/pavelsg/tymeslot"'),
        encoding="utf-8",
    )


if __name__ == "__main__":
    apply(Path(sys.argv[1]))
