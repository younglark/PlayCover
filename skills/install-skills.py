#!/usr/bin/env python3
"""Install, update, or uninstall PlayCover companion skills across AI coding agents.

Modeled after ~/dotagents/install.py:
- Symlinks each skill individually (never replaces an entire skills/ directory).
- Preserves existing third-party skill symlinks (dotagents, MuMuPlayer, etc.).
- Defaults to Antigravity (~/.gemini/config/skills), Universal (~/.agents/skills,
  read by Codex/Grok/OpenCode/Cursor), and Claude Code (~/.claude/skills when ~/.claude exists).
- Optional per-client targets can be requested via --agents all or --agents codex,cursor,...
"""
from __future__ import annotations

import argparse
import os
import sys
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Callable, Iterable


@dataclass(frozen=True)
class AgentTarget:
    key: str
    label: str
    skills_dir: Callable[[Path, Path], Path]
    default_always: bool = False
    detect_dir: Callable[[Path], Path] | None = None


AGENT_TARGETS: tuple[AgentTarget, ...] = (
    AgentTarget(
        key="agents",
        label="Universal (~/.agents/skills)",
        skills_dir=lambda _home, agents_home: agents_home / "skills",
        default_always=True,
    ),
    AgentTarget(
        key="antigravity",
        label="Antigravity (~/.gemini/config/skills)",
        skills_dir=lambda home, _ah: home / ".gemini" / "config" / "skills",
        default_always=True,
    ),
    AgentTarget(
        key="claude",
        label="Claude Code (~/.claude/skills)",
        skills_dir=lambda home, _ah: home / ".claude" / "skills",
        detect_dir=lambda home: home / ".claude",
    ),
    AgentTarget(
        key="codex",
        label="Codex CLI (~/.codex/skills)",
        skills_dir=lambda home, _ah: home / ".codex" / "skills",
    ),
    AgentTarget(
        key="cursor",
        label="Cursor (~/.cursor/skills)",
        skills_dir=lambda home, _ah: home / ".cursor" / "skills",
    ),
    AgentTarget(
        key="grok",
        label="Grok CLI (~/.grok/skills)",
        skills_dir=lambda home, _ah: home / ".grok" / "skills",
    ),
    AgentTarget(
        key="opencode",
        label="OpenCode (~/.config/opencode/skills)",
        skills_dir=lambda home, _ah: home / ".config" / "opencode" / "skills",
    ),
    AgentTarget(
        key="antigravity-legacy",
        label="Antigravity Legacy (~/.gemini/antigravity/skills)",
        skills_dir=lambda home, _ah: home / ".gemini" / "antigravity" / "skills",
    ),
)

TARGET_BY_KEY: dict[str, AgentTarget] = {t.key: t for t in AGENT_TARGETS}


@dataclass
class Counters:
    linked: int = 0
    updated: int = 0
    skipped: int = 0
    backed_up: int = 0
    cleaned: int = 0
    unlinked: int = 0


def eprint(*args: object) -> None:
    print(*args, file=sys.stderr)


def abs_path(p: Path) -> Path:
    p = Path(p)
    if p.is_dir():
        return Path(os.path.abspath(str(p)))
    return Path(os.path.abspath(str(p.parent))) / p.name


def resolve_link_target(link: Path) -> Path:
    raw = os.readlink(link)
    if raw.startswith("/"):
        return abs_path(Path(raw))
    return abs_path(link.parent / raw)


def timestamp() -> str:
    return datetime.now().strftime("%Y%m%d%H%M%S")


def discover_skills(source_root: Path) -> list[Path]:
    if not source_root.is_dir():
        return []
    skills: list[Path] = []
    for entry in sorted(source_root.iterdir()):
        if entry.name.startswith("."):
            continue
        if entry.is_dir() and (entry / "SKILL.md").is_file():
            skills.append(entry)
    return skills


def is_playcover_skill_link(link: Path, source_root: Path, skill_name: str) -> bool:
    if not link.is_symlink():
        return False
    target = resolve_link_target(link)
    src_abs = abs_path(source_root)
    if target == (src_abs / skill_name) or str(target).startswith(str(src_abs) + os.sep):
        return True
    parts = target.parts
    if len(parts) >= 2 and parts[-1] == skill_name and parts[-2] == "skills":
        return any("PlayCover" in part for part in parts[:-2])
    return False


def backup_path(dest: Path, counters: Counters, *, dry_run: bool) -> None:
    backup = Path(f"{dest}.bak.{timestamp()}")
    if backup.exists() or backup.is_symlink():
        suffix = 1
        while Path(f"{backup}.{suffix}").exists() or Path(f"{backup}.{suffix}").is_symlink():
            suffix += 1
        backup = Path(f"{backup}.{suffix}")
    print(f"backup {dest} -> {backup}")
    if not dry_run:
        dest.rename(backup)
    counters.backed_up += 1


def prepare_skills_dir(dest_dir: Path, counters: Counters, *, dry_run: bool) -> None:
    if dest_dir.is_symlink():
        backup_path(dest_dir, counters, dry_run=dry_run)
        if not dry_run:
            dest_dir.mkdir(parents=True, exist_ok=True)
    elif dest_dir.is_dir():
        return
    elif dest_dir.exists():
        backup_path(dest_dir, counters, dry_run=dry_run)
        if not dry_run:
            dest_dir.mkdir(parents=True, exist_ok=True)
    else:
        if not dry_run:
            dest_dir.mkdir(parents=True, exist_ok=True)


def link_one(
    src: Path,
    dest: Path,
    source_root: Path,
    counters: Counters,
    *,
    dry_run: bool,
) -> None:
    resolved_src = abs_path(src)

    if dest.is_symlink():
        resolved_dest = resolve_link_target(dest)
        if resolved_dest == resolved_src and dest.exists():
            print(f"skip   {dest} (already correct)")
            counters.skipped += 1
            return
        if is_playcover_skill_link(dest, source_root, src.name):
            print(f"update {dest} -> {resolved_src}")
            if not dry_run:
                dest.unlink()
                dest.symlink_to(resolved_src)
            counters.updated += 1
            return
        backup_path(dest, counters, dry_run=dry_run)
    elif dest.exists():
        backup_path(dest, counters, dry_run=dry_run)

    print(f"link   {dest} -> {resolved_src}")
    if not dry_run:
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.symlink_to(resolved_src)
    counters.linked += 1


def clean_stale_links(
    dest_dir: Path,
    source_root: Path,
    known_names: set[str],
    counters: Counters,
    *,
    dry_run: bool,
) -> None:
    if not dest_dir.is_dir():
        return
    src_abs = abs_path(source_root)
    for dest in sorted(dest_dir.iterdir()):
        if not dest.is_symlink():
            continue
        if dest.name in known_names:
            continue
        target = resolve_link_target(dest)
        if target == (src_abs / dest.name) or str(target).startswith(str(src_abs) + os.sep):
            print(f"clean  {dest} (stale link to removed skill)")
            if not dry_run:
                dest.unlink()
            counters.cleaned += 1


def select_targets(agents_arg: str, home: Path, *, for_uninstall: bool = False) -> list[AgentTarget]:
    if for_uninstall and agents_arg == "default":
        return list(AGENT_TARGETS)

    raw = agents_arg.strip()
    if raw == "all":
        return list(AGENT_TARGETS)
    if raw == "default":
        selected: list[AgentTarget] = []
        for target in AGENT_TARGETS:
            if target.default_always:
                selected.append(target)
            elif target.detect_dir is not None and target.detect_dir(home).exists():
                selected.append(target)
        return selected

    keys = [item.strip().lower() for item in raw.split(",") if item.strip()]
    unknown = [k for k in keys if k not in TARGET_BY_KEY]
    if unknown:
        valid = ", ".join(TARGET_BY_KEY.keys())
        raise ValueError(f"Unknown agent target(s): {', '.join(unknown)}. Valid: {valid}, default, all")

    seen: set[str] = set()
    ordered: list[AgentTarget] = []
    for k in keys:
        if k not in seen:
            seen.add(k)
            ordered.append(TARGET_BY_KEY[k])
    return ordered


def install_skills(
    source_root: Path,
    targets: Iterable[AgentTarget],
    home: Path,
    agents_home: Path,
    counters: Counters,
    *,
    dry_run: bool,
) -> int:
    skills = discover_skills(source_root)
    if not skills:
        eprint(f"error: no skill directories containing SKILL.md found under {source_root}")
        return 1

    known_names = {s.name for s in skills}
    for target in targets:
        dest_dir = target.skills_dir(home, agents_home)
        prepare_skills_dir(dest_dir, counters, dry_run=dry_run)
        for skill in skills:
            link_one(skill, dest_dir / skill.name, source_root, counters, dry_run=dry_run)
        clean_stale_links(dest_dir, source_root, known_names, counters, dry_run=dry_run)
    return 0


def uninstall_skills(
    source_root: Path,
    targets: Iterable[AgentTarget],
    home: Path,
    agents_home: Path,
    counters: Counters,
    *,
    dry_run: bool,
) -> int:
    skill_names = {s.name for s in discover_skills(source_root)}
    skill_names.add("playcover-ctl")

    for target in targets:
        dest_dir = target.skills_dir(home, agents_home)
        if not dest_dir.is_dir():
            continue
        for dest in sorted(dest_dir.iterdir()):
            if dest.name not in skill_names:
                continue
            if is_playcover_skill_link(dest, source_root, dest.name):
                print(f"unlink {dest}")
                if not dry_run:
                    dest.unlink()
                counters.unlinked += 1
    return 0


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    default_src = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description="Install PlayCover skills into AI coding agent skill directories."
    )
    parser.add_argument(
        "--source",
        default=str(default_src),
        help="Directory containing <skill>/SKILL.md folders (default: script directory).",
    )
    parser.add_argument(
        "--agents",
        default="default",
        help="Target agents: 'default' (agents, antigravity, claude-if-present), 'all', or comma-separated keys.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print planned actions without modifying the filesystem.",
    )
    parser.add_argument(
        "--uninstall",
        action="store_true",
        help="Remove PlayCover-owned skill symlinks without touching third-party skills.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    home = Path(os.environ.get("HOME") or Path.home()).expanduser()
    agents_home = Path(os.environ.get("DOTAGENTS_HOME") or (home / ".agents")).expanduser()
    source_root = Path(args.source).expanduser()
    counters = Counters()

    try:
        targets = select_targets(args.agents, home, for_uninstall=args.uninstall)
    except ValueError as exc:
        eprint(f"error: {exc}")
        return 2

    if args.uninstall:
        rc = uninstall_skills(
            source_root,
            targets,
            home,
            agents_home,
            counters,
            dry_run=args.dry_run,
        )
        print(f"Done. unlinked: {counters.unlinked}")
        return rc

    rc = install_skills(
        source_root,
        targets,
        home,
        agents_home,
        counters,
        dry_run=args.dry_run,
    )
    if rc != 0:
        return rc

    print(
        f"Done. linked: {counters.linked}  updated: {counters.updated}  "
        f"skipped: {counters.skipped}  backed_up: {counters.backed_up}  cleaned: {counters.cleaned}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
