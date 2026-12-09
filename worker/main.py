#!/usr/bin/env python3
# Stem Forge worker entry point. Started by the app as
#   <python> -E -s worker/main.py
# The script's own folder is first on sys.path, so the package beside it is
# what gets imported, never one from the environment.
from stemforge_worker.server import main

if __name__ == "__main__":
    main()
