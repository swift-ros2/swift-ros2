#!/usr/bin/env python3
"""Print every liveliness token of a domain as `token<TAB>…` rows (PyPI's eclipse-zenoh).

usage: tokens.py tcp/127.0.0.1:7447 123
"""

import json
import sys
import time

import zenoh


def main():
    locator, domain = sys.argv[1:]
    config = zenoh.Config()
    config.insert_json5("mode", json.dumps("client"))
    config.insert_json5("connect/endpoints", json.dumps([locator]))
    with zenoh.open(config) as session:
        time.sleep(1)
        replies = session.liveliness().get(f"@ros2_lv/{domain}/**", timeout=5)
        for token in sorted({str(reply.ok.key_expr) for reply in replies if reply.ok}):
            print(f"token\t{token}")


if __name__ == "__main__":
    main()
