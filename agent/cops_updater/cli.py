"""cops-updater CLI entry point."""

import argparse
import sys

from . import __version__


def main(argv=None):
    try:
        from cops_agent.cli import _harden_stdio
        _harden_stdio()
    except Exception:
        pass
    parser = argparse.ArgumentParser(
        prog="cops-updater",
        description="COPS update controller + privileged operations broker")
    parser.add_argument("--config", help="agent.yml path")
    sub = parser.add_subparsers(dest="cmd")

    p = sub.add_parser("serve", help="run the updater API")
    p.add_argument("--port", type=int, help="listen port (default 3837)")
    p.add_argument("--address", help="listen address")
    # SUPPRESS so a top-level --config isn't clobbered by the default.
    p.add_argument("--config", default=argparse.SUPPRESS,
                   help="agent.yml path")

    sub.add_parser("version", help="print version")

    args = parser.parse_args(argv)
    cmd = args.cmd or "serve"

    if cmd == "version":
        print("cops-updater %s" % __version__)
        return 0
    if cmd == "serve":
        from .server import main
        return main(config_path=getattr(args, "config", None),
                    address=getattr(args, "address", "") or "",
                    port=getattr(args, "port", None))
    return 2
