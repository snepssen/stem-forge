"""Stem Forge's page, as content.

The chrome — head, rail, header, jump navigation, ecosystem grid, footer —
is build.py's, shared with every other page in the workshop (its source is
github.com/snepssen/site-core). What is here belongs to this page alone.

Each section names an HTML partial under `sections/`. Build with

    python3 docs/build.py           # writes docs/index.html
    python3 docs/build.py --check   # fails if index.html is out of date

The Markdown files beside it (DECISIONS.md, PHASE*.md, LINUX.md) are the
project's own documentation; the page links to them on GitHub.
"""

PAGE = {
    "meta": {
        "slug": "stem-forge",
        "name": "Stem&nbsp;Forge",
        "title": "Stem Forge",
        "license": "MIT",
        "fonts": "fonts.css",
        "description": "Splits a finished Suno song into stems, measures how they fight each other, and mixes and masters it again for phones, laptops, cars and YouTube, explaining every decision.",
        "og_description": None,
        "contact_note": "There is no updater and no crash reporter, so a failure has no way of reaching me on its own. If a mix comes out wrong, the export’s project file says exactly what was done to it, with the reasons; attach it, and say what you heard.",
        "subhead": "Takes a finished Suno song, splits it into stems, works out where they fight each other, and mixes and masters it again for the speakers people actually use: phones, laptops, Bluetooth boxes, cars and YouTube. Every decision comes with its reason.",
        "stats": [
            "<b>5 stems</b> and a residual, so they still sum to the song",
            "<b>−174.6 dBFS</b> separation null test",
            "<b>Bit-identical</b> preview and export",
            "<b>One request</b> at start, which you can turn off",
        ],
        "scripts": ["site.js"],
        "header_extra": "header.html",
    },
    "sections": [
    {
        "eyebrow": "Why it exists",
        "heading": "A finished song, mastered for the wrong speakers",
        "body": "why.html",
    },
    {
        "id": "screenshots",
        "jump": "Screenshots",
        "eyebrow": "The app",
        "heading": "Five steps, one window",
        "body": "screenshots.html",
    },
    {
        "id": "get",
        "jump": "Get it",
        "eyebrow": "Get it",
        "heading": "Build it from source",
        "body": "get.html",
    },
    {
        "eyebrow": "Separation",
        "heading": "Stems that still add up to the song",
        "id": "separation",
        "fold": True,
        "teaser": "Two passes with open models you choose, a residual for what no stem holds, and a null test that has to pass.",
        "body": "separation.html",
    },
    {
        "eyebrow": "The auto-mix",
        "heading": "Decisions you can read and overrule",
        "id": "automix",
        "fold": True,
        "teaser": "Measured on this song, never matched to another, and written down in plain words next to the control it set.",
        "body": "automix.html",
    },
    {
        "eyebrow": "Determinism",
        "heading": "The same project gives the same bytes",
        "id": "determinism",
        "fold": True,
        "teaser": "Preview and export are bit-identical, an export renders again to the same SHA-256, and Linux on two architectures agrees.",
        "body": "determinism.html",
    },
    {
        "eyebrow": "How it’s built",
        "heading": "A Swift core, a Python worker, a native window each",
        "id": "built",
        "fold": True,
        "teaser": "SwiftUI on the Mac, GTK 4 and libadwaita on Linux, PyTorch in a separate process, and no dependency under a copyleft licence.",
        "body": "built.html",
    },
    {"folds": True},
    {"grid": True},
    ],
    "footer": [
        "Stem Forge · MIT licensed · separation models are downloaded by you, from their authors, under their own licences ·\n  ffmpeg is only ever your own copy.",
    ],
}
