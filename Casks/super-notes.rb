# Fórmula Homebrew Cask.
#
# Para publicar seu próprio tap:
#   1. Crie um repo chamado `homebrew-tap` na sua conta do GitHub
#   2. Copie este arquivo para `Casks/super-notes.rb` nele
#   3. Atualize version e sha256 a cada release
#
# Os usuários então instalam com:
#   brew tap OWNER/tap && brew install --cask super-notes

cask "super-notes" do
  version "1.0.0"
  sha256 :no_check # troque pelo sha256 do .dmg quando publicar uma versão estável

  url "https://github.com/lucaszrezende/super-notes/releases/download/v#{version}/SuperNotes-#{version}.dmg"
  name "Super Notes"
  desc "Lembretes por voz com Whisper e LLM local, 100% no seu Mac"
  homepage "https://github.com/lucaszrezende/super-notes"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "Super Notes.app"

  zap trash: [
    "~/Library/Application Support/SuperNotes",
    "~/Library/Preferences/com.lucasrezende.supernotes.plist",
    "~/Library/Caches/com.lucasrezende.supernotes",
  ]

  caveats <<~EOS
    O Super Notes funciona melhor com:
      brew install whisper-cpp
      brew install --cask ollama && ollama pull qwen3:4b

    Tudo roda localmente — nenhum áudio sai do seu Mac.
  EOS
end
