class Bacchetta < Formula
  desc "Coordinate reviews, X searches and edits from Codex"
  homepage "https://github.com/tomyf-dev/bacchetta"
  url "https://github.com/tomyf-dev/bacchetta/releases/download/v0.8.0/bacchetta-0.8.0.tar.gz"
  sha256 "17a873102cb7d8753e0a5632b055c8a24610659eb01e295a7f86b268fe3d15fc"
  license "MIT"

  depends_on macos: :sonoma

  def install
    system "/bin/sh", "scripts/bundle.sh", "#{opt_libexec}/Bacchetta.app"
    libexec.install ".build/Bacchetta.app"
    bin.install_symlink libexec/"Bacchetta.app/Contents/Helpers/bacchetta"
  end

  def caveats
    <<~EOS
      メニューバーアプリを開くには
        open "#{opt_libexec}/Bacchetta.app"

      「Codex 連携」から MCP 設定をコピーできます。
      更新後は作業が終わってからアプリを開き直してください。
    EOS
  end

  test do
    app = libexec/"Bacchetta.app"
    system "/usr/bin/codesign", "--verify", "--deep", "--strict", app
    assert_equal version.to_s, shell_output("#{bin}/bacchetta --version").strip
    assert_match "#{opt_libexec}/Bacchetta.app/Contents/Helpers/bacchetta",
                 shell_output("#{bin}/bacchetta config mcp")
  end
end
