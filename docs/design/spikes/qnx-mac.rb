# The Homebrew formula the install design proposes (docs/design/install.md). A draft: the tag, the
# checksum and the code changes it relies on (container/ under libexec, the prebuilt MCP server,
# install.conf, --version) don't exist yet. Checked with `ruby -c` only; Homebrew 7 refuses to load a
# formula outside a tap.
class QnxMac < Formula
  desc "Build QNX 8.0 programs natively on Apple Silicon Macs and run them in QEMU"
  homepage "https://github.com/aacruzgon/qnx-mac"
  url "https://github.com/aacruzgon/qnx-mac/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "Apache-2.0"
  head "https://github.com/aacruzgon/qnx-mac.git", branch: "main"

  depends_on "rust" => :build
  depends_on arch: :arm64
  depends_on "lld"
  depends_on "llvm"
  depends_on :macos
  depends_on "qemu"

  def install
    # The MCP server, built here so that users need no Rust; qnx-mac finds it next to its helpers.
    system "cargo", "build", "--release", "--locked", "--manifest-path", "mcp/Cargo.toml",
           "--target-dir", buildpath/"mcp-target"
    (libexec/"qnx-mac").install buildpath/"mcp-target/release/qnx-mac-mcp"

    # The same relative layout as a checkout: bin/qnx-clang -> ../libexec/qnx-mac/qnx-clang, and
    # share/qnx-mac/qnx-mac.toolchain.cmake finds ../../bin.
    (libexec/"qnx-mac").install Dir["libexec/qnx-mac/*"]
    (libexec/"qnx-mac").install "container"
    (share/"qnx-mac").install Dir["share/qnx-mac/*"], "skills"
    pkgshare.install "examples"
    bin.install Dir["bin/*"]

    # Paths that qnx-mac writes into editors' and MCP clients' files name opt_prefix, which survives
    # upgrades, rather than this version's Cellar directory, which brew cleanup deletes.
    (libexec/"qnx-mac/install.conf").write <<~EOS
      QNX_MAC_INSTALL=homebrew
      QNX_MAC_STABLE_ROOT=#{opt_prefix}
    EOS
  end

  def caveats
    <<~EOS
      qnx-mac also needs a Docker-compatible runtime that runs linux/amd64 images, such as
      OrbStack (brew install --cask orbstack) or Docker Desktop, and your own QNX SDP 8.0
      license. Then run:
        qnx-mac setup
        qnx-mac doctor
      brew uninstall leaves the SDP, the VM and your cores in place; qnx-mac uninstall lists
      and removes them.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/qnx-mac --version")
    assert_equal "aarch64-unknown-nto-qnx8.0.0", shell_output("#{bin}/qnx-clang -dumpmachine").strip
    ENV["QNX_MAC_HOME"] = testpath/"home"
    assert_match "\"ok\":false", shell_output("#{bin}/qnx-mac doctor --json", 1)
    assert_path_exists libexec/"qnx-mac/qnx-mac-mcp"
  end
end
