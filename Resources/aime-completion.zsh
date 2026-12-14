# Compatibility for existing .zshrc files. New setups can source aime-terminal.zsh once.
source "${${(%):-%x}:A:h}/aime-terminal.zsh" --aime-completion-only
