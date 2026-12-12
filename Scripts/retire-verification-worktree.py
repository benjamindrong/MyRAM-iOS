"""Retire only the known verification overlay, using Git's linked-worktree API."""
import subprocess
import sys
from pathlib import Path


def git(path, *args):
    return subprocess.check_output(["git", "-C", str(path), *args], stderr=subprocess.STDOUT)


def retire(work, run, candidate):
    source = work / "source"
    repository = work / "repository"
    registration = source / ".git"
    if not registration.is_file():
        if source.exists():
            raise ValueError("Unexpected source directory without a linked Git registration")
        return
    if source.is_symlink() or repository.is_symlink() or registration.is_symlink():
        raise ValueError("Unexpected verification worktree symlink")
    common = git(source, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if Path(common.decode().strip()).resolve(strict=True) != repository / ".git":
        raise ValueError("Refusing to remove a worktree registered outside the disposable repository")
    if git(source, "rev-parse", "HEAD").decode().strip() != candidate:
        raise ValueError("The disposable worktree candidate changed")
    if git(source, "diff", "--cached", "--name-only", "-z") or git(
        source, "ls-files", "--others", "-z"
    ):
        raise ValueError("The disposable worktree contains staged, ignored, or untracked changes")
    diff = git(source, "diff", "--no-ext-diff", "--binary")
    if diff:
        original = run / "raw/identity-overlay.patch"
        if not original.is_file() or original.read_bytes() != diff:
            raise ValueError("The worktree changes do not match the retained verification overlay")
        git(source, "restore", "--worktree", "--", ".")
    git(repository, "worktree", "remove", str(source))
    entries = git(repository, "worktree", "list", "--porcelain").decode().splitlines()
    if source.exists() or f"worktree {source}" in entries:
        raise ValueError("Git did not retire the verification source worktree")


if __name__ == "__main__":
    scratch, evidence, sha = sys.argv[1:]
    retire(Path(scratch), Path(evidence), sha)
