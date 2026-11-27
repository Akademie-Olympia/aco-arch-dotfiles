#!/usr/bin/env python3
"""Prepare one isolated makepkg source per package; never export private files."""
import argparse
import gzip
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PACKAGES = ROOT / "packages"
REGISTRY = json.loads((HERE / "packages.json").read_text())
REPOSITORIES = json.loads((ROOT / "repositories.json").read_text())
SOURCE_ROOT = Path(os.environ.get("ARCH_DOTFILES_SOURCE_ROOT", ROOT.parent))
PRIVATE = {"hypr/monitors.local.lua", "tmux/local.conf", "tmux/local-options.conf"}
CORE_FILES = ("aco", "aco-arch-dotfiles-config", "package-command", "aco-arch-dotfiles.install",
              "BUNDLE-LICENSE", "aco-arch-dotfiles-sync.service", "aco-arch-dotfiles-sync.timer",
              "aco-arch-dotfiles-registry-kick", "aco-arch-dotfiles-registry-kick.service",
              "aco-arch-dotfiles-registry-kick.timer", "aco-arch-dotfiles-keys")


def tracked_files(root=None):
    output = subprocess.check_output(["git", "-C", str(root or ROOT), "ls-files", "-z"])
    return {os.fsdecode(p) for p in output.split(b"\0") if p}


def component_root(module):
    return SOURCE_ROOT / REPOSITORIES[module].split("/")[1]


def origin_name(name):
    """Repository key of a package: a config module or a native (compiled) app; None for hub packages."""
    data = REGISTRY[name]
    return data.get("module") or data.get("native")


def package_recipe(name):
    origin = origin_name(name)
    return component_root(origin) / "packaging/arch/PKGBUILD" if origin else PACKAGES / name / "PKGBUILD"


def recipe_values(recipe_path, variable):
    """Values of one array in a component PKGBUILD (sourced by bash, never executed further)."""
    return subprocess.check_output([
        "bash", "-c", 'source "$1"; eval "printf \'%s\\n\' \"\\${$2[@]}\""', "bash", str(recipe_path), variable
    ], text=True).splitlines()


def is_package(item):
    return "module" in item or "native" in item


def build_dependencies():
    """Arch packages needed to compile the native apps (makepkg runs with --nodeps in CI)."""
    names = set()
    for name, data in REGISTRY.items():
        if "native" in data:
            for variable in ("depends", "makedepends"):
                for value in recipe_values(package_recipe(name), variable):
                    value = re.split(r"[<>=:]", value, maxsplit=1)[0]
                    if value and not value.startswith("aco-arch-dotfiles"):
                        names.add(value)
    return sorted(names)


def revision(root):
    shallow = subprocess.check_output(["git", "-C", str(root), "rev-parse", "--is-shallow-repository"], text=True).strip()
    if shallow == "true":
        raise RuntimeError(f"Full Git history required for monotonic package versions: {root}")
    count = subprocess.check_output(["git", "-C", str(root), "rev-list", "--count", "HEAD"], text=True).strip()
    commit = subprocess.check_output(["git", "-C", str(root), "rev-parse", "--short=12", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output(["git", "-C", str(root), "status", "--porcelain", "--untracked-files=no"]))
    return count, commit, dirty


def metadata(name):
    data = dict(REGISTRY[name])
    depends = list(data.get("depends", []))
    if is_package(data):
        # The component owns its recipe and dependencies; no duplicate hub edits.
        depends = recipe_values(package_recipe(name), "depends")
    if data.get("kind") == "meta":
        # The base desktop: every component except the optional add-ons (Obsidian and Code - OSS).
        # "optional" packages (alternatives such as the greetd login) are installed only on request.
        depends += [p for p, item in REGISTRY.items()
                    if is_package(item) and not item.get("addon") and not item.get("optional")]
    elif data.get("kind") == "full":
        # Base desktop plus every add-on, plus the extra Arch packages listed in packages.json.
        depends = ["aco-arch-dotfiles"] + [p for p, item in REGISTRY.items() if item.get("addon")] + depends
    data["depends"] = depends
    return data


def recipe(name):
    data = metadata(name)
    if is_package(data):
        raise RuntimeError("Component recipes are maintained in their own repository.")
    def array(values):
        return "(" + " ".join("'" + v + "'" for v in values) + ")"
    lines = ["# Package-local recipe. Stage checksummed sources with packaging/arch/build.sh.",
             f"pkgname={name}", "pkgver=0.3.0", "pkgrel=1",
             f"pkgdesc='{data['description']}'", "arch=('any')",
             "url='https://github.com/Akademie-Olympia/aco-arch-dotfiles'",
             "license=('LicenseRef-arch-dotfiles-bundle')",
             "depends=" + array(data["depends"]),
             "optdepends=" + array(data.get("optdepends", [])),
             f"replaces=('{name[4:]}')", f"conflicts=('{name[4:]}')", "options=('!strip')",
             "source=('payload.tar.gz')", "sha256sums=('__SOURCE_SHA256__')"]
    if data.get("kind") == "oh-my-zsh":
        lines += ["_omz_commit=17a2b4c3a5855524ad4772a17ada0dc474e2fdf3",
                  'source+=("ohmyzsh-${_omz_commit}.tar.gz::https://codeload.github.com/ohmyzsh/ohmyzsh/tar.gz/${_omz_commit}")',
                  "sha256sums+=('eb6f2788316ff75f9be60c00372da0da97d4bcab202d64a9229e1f6365166932')"]
    if data.get("kind") == "core":
        lines += ["install=aco-arch-dotfiles.install"]
    lines += ["", "package() {", '    cp -a "$srcdir/usr" "$pkgdir/"']
    if data.get("kind") == "oh-my-zsh":
        lines += ['    cp -a "$srcdir/ohmyzsh-$_omz_commit" "$pkgdir/usr/share/arch-dotfiles/oh-my-zsh"']
    lines += ["}", ""]
    return "\n".join(lines)


def copy(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination, follow_symlinks=False)


def stage_native(repository, destination, tracked=None):
    """Source tree of a native app: its tracked files below <repository>/, built by its own PKGBUILD."""
    origin = component_root(repository)
    for filename in sorted(tracked_files(origin) if tracked is None else tracked):
        source = origin / filename
        relative = Path(filename)
        if ".git" in relative.parts or relative.parts[0] == ".github":
            continue
        if source.is_file() or source.is_symlink():
            copy(source, destination / repository / relative)


def stage(name, destination, tracked=None):
    data = REGISTRY[name]
    if "native" in data:
        stage_native(data["native"], destination, tracked)
        return
    package = PACKAGES / name
    share = destination / "usr/share/arch-dotfiles"
    share.mkdir(parents=True)
    module = data.get("module")
    origin = component_root(module) if module else ROOT
    license_file = origin / "LICENSE" if (origin / "LICENSE").is_file() else ROOT / "LICENSE"
    copy(license_file, destination / f"usr/share/licenses/{name}/LICENSE")
    copy(PACKAGES / "aco-arch-dotfiles-core/BUNDLE-LICENSE",
         destination / f"usr/share/licenses/{name}/BUNDLE-LICENSE")
    if module:
        tracked = tracked_files(origin) if tracked is None else tracked
        for filename in sorted(tracked):
            source = origin / filename
            if not source.is_file() and not source.is_symlink():
                continue
            relative = source.relative_to(origin)
            old_name = f"{module}/{relative.as_posix()}"
            if old_name in PRIVATE or ".git" in relative.parts or relative.parts[0] in (".github", "packaging"):
                continue
            if old_name.startswith("nvim/pack/vendor/start/LuaSnip/tests/parsers/"):
                continue
            if relative.as_posix() not in tracked:
                continue
            if data.get("system") and relative.parts[0] == "system":
                # System modules ship root-owned files below /usr (commands, units, tmpfiles).
                target = destination / relative.relative_to("system")
                copy(source, target)
                if relative.parts[1:3] == ("usr", "bin"):
                    target.chmod(0o755)
                continue
            copy(source, share / module / relative)
        # System modules are not activated into ~/.config, so they get no inventory entry.
        if not data.get("system"):
            inventory = share / "modules.d" / module
            inventory.parent.mkdir(exist_ok=True)
            inventory.write_text(module + "\n")
        if module == "zsh":
            (share / module / "PACKAGED").write_text("pacman\n")
        commands = {"aco-theme": "aco-theme", "hypr": "screenshot", "rofi": "aco-menu", "wallpaper": "wallpaper"}
        if module in commands:
            command = commands[module]
            binary = destination / "usr/bin" / command
            binary.parent.mkdir(parents=True, exist_ok=True)
            binary.symlink_to("/usr/share/arch-dotfiles/package-command")
        if module == "hypr":
            copy(share / "hypr/screenshot.desktop",
                 destination / "usr/share/applications/dotfiles-screenshot.desktop")
        for script in (share / module).rglob("*.sh"):
            if not script.is_symlink():
                script.chmod(script.stat().st_mode | 0o111)
    elif data.get("kind") == "core":
        for filename in CORE_FILES:
            source = package / filename
            if filename in ("aco", "aco-arch-dotfiles-config", "aco-arch-dotfiles-registry-kick",
                            "aco-arch-dotfiles-keys"):
                target = destination / "usr/bin" / filename
            elif filename.endswith((".service", ".timer")):
                target = destination / "usr/lib/systemd/user" / filename
            elif filename == "aco-arch-dotfiles.install":
                continue
            else:
                target = share / filename
            copy(source, target)
            if filename in ("aco", "aco-arch-dotfiles-config", "package-command",
                            "aco-arch-dotfiles-registry-kick", "aco-arch-dotfiles-keys"):
                target.chmod(0o755)
        # Compatibility with the pre-ACO names, so existing users, shell history
        # and already enabled user timers keep working after the package rename.
        for alias in ("adot", "arch-dot", "arch-dotfiles", "aco-arch-dotfiles"):
            (destination / "usr/bin" / alias).symlink_to("aco")
        (destination / "usr/bin/arch-dotfiles-config").symlink_to("aco-arch-dotfiles-config")
        (destination / "usr/bin/arch-dotfiles-registry-kick").symlink_to("aco-arch-dotfiles-registry-kick")
        for unit in ("sync.service", "sync.timer", "registry-kick.service", "registry-kick.timer"):
            (destination / "usr/lib/systemd/user" / f"arch-dotfiles-{unit}").symlink_to(f"aco-arch-dotfiles-{unit}")
        copy(HERE / "README.md", destination / "usr/share/doc/arch-dotfiles/README.md")


def prepare(name, output=None):
    if name not in REGISTRY:
        raise ValueError(f"Unknown package: {name}")
    build = Path(output or HERE / "build") / name
    build.mkdir(parents=True, exist_ok=True)
    # Content fingerprint must not change when an unrelated package is committed.
    epoch = 0
    with tempfile.TemporaryDirectory(prefix="dotfiles-source-") as temporary:
        tree = Path(temporary)
        stage(name, tree)
        archive = build / "payload.tar.gz"
        with archive.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=epoch) as gz:
            with tarfile.open(fileobj=gz, mode="w") as tar:
                for source in sorted(tree.rglob("*")):
                    info = tar.gettarinfo(str(source), arcname=source.relative_to(tree).as_posix())
                    info.uid = info.gid = 0
                    info.uname = info.gname = "root"
                    info.mtime = epoch
                    if info.isfile():
                        with source.open("rb") as stream:
                            tar.addfile(info, stream)
                    else:
                        tar.addfile(info)
    text = package_recipe(name).read_text()
    origin = origin_name(name)
    count, commit, dirty = revision(component_root(origin) if origin else ROOT)
    if "native" in REGISTRY[name]:
        # Build exactly the checked-out commit, not whatever the Git URL points to at build time.
        text = re.sub(r"^source=\([^)]*\)", "source=('payload.tar.gz')", text, flags=re.M)
        text = re.sub(r"^sha256sums=\([^)]*\)", "sha256sums=('__SOURCE_SHA256__')", text, flags=re.M)
    hub_count, _, _ = revision(ROOT)
    text = re.sub(r"^pkgver=([^\n]+)$", lambda match: f"pkgver={match[1]}.r{count}.g{commit}" + (".dirty" if dirty else ""), text, flags=re.M)
    # A central packaging change must also produce a newer revision of unchanged components.
    text = re.sub(r"^pkgrel=.*$", f"pkgrel={hub_count}", text, flags=re.M)
    text = text.replace("__SOURCE_SHA256__", hashlib.sha256(archive.read_bytes()).hexdigest())
    (build / "PKGBUILD").write_text(text)
    if REGISTRY[name].get("kind") == "core":
        copy(PACKAGES / name / "aco-arch-dotfiles.install", build / "aco-arch-dotfiles.install")
    digest = hashlib.sha256()
    for filename in ("PKGBUILD", "payload.tar.gz", "aco-arch-dotfiles.install"):
        if (build / filename).exists():
            digest.update(filename.encode() + b"\0" + (build / filename).read_bytes())
    (build / "source.sha256").write_text(digest.hexdigest() + "\n")
    print(build)
    return build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", nargs="*", choices=[*REGISTRY, "all"])
    parser.add_argument("--init-recipes", action="store_true", help="Create missing package recipes only")
    parser.add_argument("--build-deps", action="store_true", help="Print the Arch packages needed to compile native apps")
    args = parser.parse_args()
    if args.build_deps:
        print("\n".join(build_dependencies()))
        return
    for name in REGISTRY if not args.packages or "all" in args.packages else args.packages:
        if args.init_recipes:
            if is_package(REGISTRY[name]):
                continue
            directory = PACKAGES / name
            directory.mkdir(exist_ok=True)
            target = directory / "PKGBUILD"
            if not target.exists():
                target.write_text(recipe(name))
        else:
            prepare(name)


if __name__ == "__main__":
    main()
