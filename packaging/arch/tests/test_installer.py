from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[3]


class InstallerTest(unittest.TestCase):
    def run_installer(self, *arguments):
        return subprocess.run(["bash", str(ROOT / "install.sh"), *arguments], text=True, capture_output=True)

    def test_help_does_not_install(self):
        result = self.run_installer("--help")
        self.assertEqual(result.returncode, 0)
        self.assertIn("normal user", result.stdout)

    def test_dry_run_uses_only_selected_packages(self):
        result = self.run_installer("--dry-run", "nvim", "tmux")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pacman -Syu --needed aco-arch-dotfiles-nvim aco-arch-dotfiles-tmux", result.stdout)
        self.assertIn("Signing fingerprint:", result.stdout)
        self.assertNotIn("aco-arch-dotfiles-hypr", result.stdout)

    def test_default_is_desktop_and_browser(self):
        result = self.run_installer("--dry-run")
        self.assertEqual(result.returncode, 0)
        self.assertIn("pacman -Syu --needed aco-arch-dotfiles firefox\n", result.stdout)

    def test_minimal_full_and_with_groups(self):
        cases = {
            ("--minimal",): "aco-arch-dotfiles\n",
            ("--full",): "aco-arch-dotfiles-full\n",
            ("--minimal", "--with", "code"): "aco-arch-dotfiles aco-arch-dotfiles-aco-code\n",
            ("--with=obsidian,code",): "aco-arch-dotfiles firefox "
                                       "aco-arch-dotfiles-aco-obsidian aco-arch-dotfiles-aco-code\n",
            ("nvim", "--with", "media"): "aco-arch-dotfiles-nvim aco-arch-dotfiles-media-tools\n",
        }
        for arguments, expected in cases.items():
            with self.subTest(arguments=arguments):
                result = self.run_installer("--dry-run", *arguments)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("pacman -Syu --needed " + expected, result.stdout)

    def test_unknown_or_missing_groups_are_rejected(self):
        for arguments in (("--with", "nvim;exit"), ("--with",), ("--with=",), ("--with", "unknown")):
            with self.subTest(arguments=arguments):
                self.assertEqual(self.run_installer("--dry-run", *arguments).returncode, 2)

    def test_mirror_needs_https_or_file_and_a_full_fingerprint(self):
        good = ("--repo-server", "file:///srv/aco-repo", "--fingerprint", "ab" * 20)
        result = self.run_installer("--dry-run", *good)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Repository: file:///srv/aco-repo\n", result.stdout)
        self.assertIn("Signing fingerprint: " + "AB" * 20, result.stdout)
        for arguments in (("--repo-server", "http://mirror.example/repo", "--fingerprint", "ab" * 20),
                          ("--repo-server", "file:///srv/aco-repo"),
                          ("--fingerprint", "ab" * 20),
                          ("--repo-server", "file:///srv/aco-repo", "--fingerprint", "abcd")):
            with self.subTest(arguments=arguments):
                self.assertEqual(self.run_installer("--dry-run", *arguments).returncode, 2)

    def test_desktop_services_only_for_desktop_installs(self):
        services = "Desktop services (login screen, Bluetooth, power profiles, network): "
        self.assertIn(services + "true", self.run_installer("--dry-run").stdout)
        self.assertIn(services + "true", self.run_installer("--dry-run", "--full").stdout)
        self.assertIn(services + "false", self.run_installer("--dry-run", "--no-services").stdout)
        self.assertIn(services + "false", self.run_installer("--dry-run", "nvim").stdout)

    def test_group_table_is_identical_in_installer_and_cli(self):
        def table(path):
            text = path.read_text()
            start = text.index("group_packages() {")
            return text[start:text.index("\n}\n", start)]
        self.assertEqual(table(ROOT / "install.sh"), table(ROOT / "packages/aco-arch-dotfiles-core/aco"))

    def test_shell_metacharacters_and_unknown_flags_are_rejected(self):
        for argument in ("nvim;exit", "--unknown", "../nvim"):
            self.assertEqual(self.run_installer("--dry-run", argument).returncode, 2)
