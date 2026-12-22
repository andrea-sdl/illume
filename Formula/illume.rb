class Illume < Formula
  desc "Edit and review video locally with Swift and a stdio MCP server"
  homepage "https://github.com/andrea-sdl/illume"
  url "https://github.com/andrea-sdl/illume.git",
      tag:      "v0.6.0",
      revision: "5b36e3eddd4ca896257201c0aa6c195cb5654373"
  license "GPL-2.0-only"

  bottle do
    root_url "https://github.com/andrea-sdl/illume/releases/download/v0.6.0"
    sha256 arm64_tahoe: "e8df211338d5728482f860c333ad9a6f59873b4fbee9e57f7e64eaa6d2ccda87"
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
