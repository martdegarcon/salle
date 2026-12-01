"""Fetch and verify the exact source archives and model weights used by Salle."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import subprocess
import sys

ASSETS = {
    "whisper-source.tar.gz": (
        "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.9.5",
        "ff1a9053feb509ff9d7729703355541ae9690073a6b1c40eb692c962e0dc1720",
    ),
    "llama-locked.tar.gz": (
        "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/cd959bae99ff4bed22bef2604f45241c09bbb8c8",
        "fbe74146a3cdc00f706773eb233bc4aedb7d8c3c7e2122440e492a99c1ec5a76",
    ),
    "ggml-small-q5_1.bin": (
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin",
        "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
    ),
    "qwen2.5-1.5b-instruct-q4_k_m.gguf": (
        "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf",
        "6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e",
    ),
}


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(2**20), b""):
            sha.update(chunk)
    return sha.hexdigest()


def fetch(directory, item):
    name, (url, expected) = item
    destination = directory / name
    if destination.is_file() and digest(destination) == expected:
        return
    temporary = destination.with_suffix(destination.suffix + ".part")
    try:
        subprocess.run(
            ["curl", "--fail", "--location", "--silent", "--show-error", "--retry", "2",
             "--connect-timeout", "15", "--max-time", "600", "--proto", "=https", "-o", str(temporary), url],
            check=True,
        )
        if digest(temporary) != expected:
            raise RuntimeError(f"SHA-256 mismatch: {name}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def main():
    directory = Path(sys.argv[1])
    directory.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(lambda item: fetch(directory, item), ASSETS.items()))


if __name__ == "__main__":
    main()
