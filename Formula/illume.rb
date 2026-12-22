class Illume < Formula
  desc "Edit and review video locally with Swift and a stdio MCP server"
  homepage "https://github.com/andrea-sdl/illume"
  url "https://github.com/andrea-sdl/illume.git",
      tag:      "v0.3.2",
      revision: "5a082741061bf91beb16bb1ec8d1d2545c8c2354"
  license "GPL-2.0-only"

  bottle do
    root_url "https://github.com/andrea-sdl/illume/releases/download/v0.3.2"
    sha256 cellar: :any_skip_relocation, arm64_tahoe: "5a55c50f996d233328c252663739b896c6baa17c44548b0f5f3dbc23f34c6e40"
  end

  depends_on xcode: ["26.0", :build]
  depends_on arch: :arm64
  depends_on macos: :tahoe

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin.install ".build/release/illume", ".build/release/illume-focus", ".build/release/illume-stabilize"
    pkgshare.install "Examples"
    doc.install "README.it.md", "SECURITY.md"
  end

  test do
    assert_equal "illume #{version}", shell_output("#{bin}/illume --version").strip
    assert_path_exists bin/"illume-focus"
    assert_path_exists bin/"illume-stabilize"
    assert_path_exists pkgshare/"Examples/TalkingHead/reel.json"
    request = { jsonrpc: "2.0", method: "initialize", id: 1,
                params: { protocolVersion: "2025-11-25", capabilities: {},
                          clientInfo: { name: "brew", version: "1" } } }
    reply = JSON.parse(pipe_output("#{bin}/illume mcp --root .", request.to_json + "\n", 0))
    assert_equal "illume", reply.dig("result", "serverInfo", "name")
    assert_equal version.to_s, reply.dig("result", "serverInfo", "version")
  end
end
