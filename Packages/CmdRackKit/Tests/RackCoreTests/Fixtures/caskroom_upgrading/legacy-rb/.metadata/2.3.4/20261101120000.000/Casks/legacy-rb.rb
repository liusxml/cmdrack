cask "legacy-rb" do
  version "2.3.4"
  auto_updates true
  depends_on formula: "ripgrep"
  app "LegacyRB.app"
end
