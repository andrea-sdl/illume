class Illume < Formula
  desc "Edit and review video locally with Swift and a stdio MCP server"
  homepage "https://github.com/andrea-sdl/illume"
  url "https://github.com/andrea-sdl/illume.git",
      tag:      "v0.8.0",
      revision: "54f9008c2d308807d0fa938f18b12d7f630753aa"
  license "GPL-2.0-only"

  bottle do
    root_url "https://github.com/andrea-sdl/illume/releases/download/v0.8.0"
    sha256 arm64_golden_gate: "bd883ad8daf305aec51b51abff694b3d1bf51ff6c3abe859214bbce17083f36f"
    sha256 arm64_tahoe:       "b39a2baceb31263655c844451e60b9ed2b5ddafda86e31ac20c2d8f7b5b95e23"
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
