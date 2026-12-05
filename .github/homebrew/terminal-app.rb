# Written by terminal-app's release workflow (.github/workflows/release.yml in frkcn/terminal-app)
# from .github/homebrew/terminal-app.rb there: edit that one, not the copy in the tap.
class TerminalApp < Formula
  desc "Run native macOS apps inside a terminal pane (Rex, Ghostty, kitty)"
  homepage "https://github.com/frkcn/terminal-app"
  license "MIT"
  url "https://github.com/frkcn/terminal-app/releases/download/v@VERSION@/terminal-app-darwin-universal.tar.gz"
  version "@VERSION@"
  sha256 "@SHA256@"

  depends_on macos: :sequoia

  def install
    bin.install "terminal-app"
  end

  def caveats
    <<~EOS
      Add "Open App in a Pane" to Rex's command palette:
        terminal-app rex install
      Teach your coding agents to use terminal-app:
        terminal-app skill setup
      Programs in Rex panes run as Rex Server: allow it Screen Recording and
      Accessibility in System Settings > Privacy & Security.
    EOS
  end

  test do
    assert_match "terminal-app #{version}", shell_output("#{bin}/terminal-app --version")
  end
end
