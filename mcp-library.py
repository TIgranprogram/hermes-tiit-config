"""List local MCP configuration names and inert portable packages only."""
import argparse
import json
from pathlib import Path
import runpy
import sys


def library(profile):
    rules = runpy.run_path(str(Path(__file__).resolve().with_name("experience-data.py")))
    profile = Path(profile).absolute()
    config = rules["ensure_path"](profile, profile / "config.yaml")
    skills = rules["ensure_path"](profile, profile / "skills")
    if not profile.is_dir():
        raise ValueError
    configured = set()
    if config.exists():
        if not config.is_file() or config.stat().st_size > 2_000_000:
            raise ValueError
        try:
            import hermes_yaml as yaml
        except ImportError:
            import yaml
        data = yaml.safe_load(config.read_text(encoding="utf-8-sig")) or {}
        servers = data.get("mcp_servers") or {}
        for slug, record in servers.items():
            if (isinstance(slug, str) and rules["MCP_ID"].fullmatch(slug)
                    and not rules["has_secret"](slug) and isinstance(record, dict)):
                configured.add(slug)
    kinds = dict.fromkeys(configured, "configured")
    if skills.is_dir():
        for folder in skills.iterdir():
            if not folder.name.startswith("tiit-mcp-"):
                continue
            slug = folder.name.removeprefix("tiit-mcp-")
            if not rules["MCP_ID"].fullmatch(slug):
                continue
            try:
                files = rules["read_mcp"](folder)
            except OSError:
                continue
            if files:
                kinds[slug] = rules["mcp_kind"](folder.name, files)
    return {"items": [{"id": slug, "kind": kinds[slug], "configured": slug in configured}
                      for slug in sorted(kinds)]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["list"])
    parser.add_argument("--profile", required=True)
    args = parser.parse_args()
    try:
        response = library(args.profile)
    except Exception:
        # YAML diagnostics can contain complete lines from the user's private config.
        print('{"items":[]}')
        return 1
    print(json.dumps(response))
    return 0


if __name__ == "__main__":
    sys.exit(main())
