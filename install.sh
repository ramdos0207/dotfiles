#!/usr/bin/env bash
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="$HOME/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)"

info() {
  printf '==> %s\n' "$*"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1
}

install_mise() {
  export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"

  if need_cmd mise; then
    info "mise is already installed"
    return
  fi

  if ! need_cmd curl; then
    printf 'curl is required to install mise.\n' >&2
    exit 1
  fi

  info "Installing mise"
  curl https://mise.run | sh
  export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
}

clone_or_update() {
  local repo="$1"
  local dest="$2"

  if [[ -d "$dest/.git" ]]; then
    info "Updating ${dest#$HOME/}"
    git -C "$dest" pull --ff-only
  elif [[ -e "$dest" ]]; then
    info "Skipping ${dest#$HOME/}: path exists and is not a git repo"
  else
    info "Cloning ${repo}"
    git clone --depth=1 "$repo" "$dest"
  fi
}

link_file() {
  local source="$1"
  local target="$2"

  if [[ -L "$target" && "$(readlink "$target")" == "$source" ]]; then
    info "Already linked ${target#$HOME/}"
    return
  fi

  if [[ -e "$target" || -L "$target" ]]; then
    mkdir -p "$BACKUP_DIR"
    info "Backing up ${target#$HOME/}"
    mv "$target" "$BACKUP_DIR/"
  fi

  info "Linking ${target#$HOME/}"
  mkdir -p "$(dirname "$target")"
  ln -s "$source" "$target"
}

print_gpg_public_key() {
  local signing_key="$1"

  if ! gpg --list-secret-keys "$signing_key" >/dev/null 2>&1; then
    info "GPG key $signing_key is configured, but no local secret key was found"
    return
  fi

  info "Register this GPG public key on GitHub"
  gpg --armor --export "$signing_key"
}

gpg_fingerprint_for_key() {
  local signing_key="$1"

  gpg --batch --with-colons --fingerprint "$signing_key" 2>/dev/null | awk -F: '$1 == "fpr" { print toupper($10); exit }'
}

github_has_gpg_key() {
  local signing_key="$1"
  local fingerprint
  local key_id
  local registered_key_ids

  fingerprint="$(gpg_fingerprint_for_key "$signing_key")"
  if [[ -z "$fingerprint" ]]; then
    return 1
  fi

  key_id="${fingerprint: -16}"
  registered_key_ids="$(gh api user/gpg_keys --jq '.[].key_id' 2>/dev/null | tr '[:lower:]' '[:upper:]' || true)"

  printf '%s\n' "$registered_key_ids" | awk -v key_id="$key_id" '$0 == key_id { found = 1 } END { exit !found }'
}

register_gpg_key_with_github() {
  local signing_key="$1"
  local public_key_file
  local title

  if ! gpg --list-secret-keys "$signing_key" >/dev/null 2>&1; then
    info "GPG key $signing_key is configured, but no local secret key was found"
    return
  fi

  if ! need_cmd gh; then
    info "GitHub CLI is not available"
    print_gpg_public_key "$signing_key"
    return
  fi

  if ! gh auth status >/dev/null 2>&1; then
    info "Logging in to GitHub with gh"
    gh auth login
  fi

  if github_has_gpg_key "$signing_key"; then
    info "GPG public key is already registered on GitHub"
    return
  fi

  public_key_file="$(mktemp)"
  gpg --armor --export "$signing_key" >"$public_key_file"
  title="$(hostname)-$(date +%Y%m%d)"

  if gh gpg-key add "$public_key_file" --title "$title"; then
    info "Registered GPG public key on GitHub"
  else
    info "Could not register GPG public key with gh. It may already be registered."
    print_gpg_public_key "$signing_key"
  fi

  rm -f "$public_key_file"
}

set_default_shell_zsh() {
  local zsh_path
  local current_shell

  zsh_path="$(command -v zsh)"
  current_shell="$(getent passwd "$USER" 2>/dev/null | cut -d: -f7 || true)"
  if [[ -z "$current_shell" && -r /etc/passwd ]]; then
    current_shell="$(awk -F: -v user="$USER" '$1 == user { print $7; exit }' /etc/passwd)"
  fi

  if [[ "$current_shell" == "$zsh_path" ]]; then
    info "Default shell is already zsh"
    return
  fi

  if [[ -f /etc/shells ]] && ! grep -qxF "$zsh_path" /etc/shells; then
    printf 'zsh (%s) is not listed in /etc/shells. Add it, then run: chsh -s %s\n' "$zsh_path" "$zsh_path" >&2
    return 1
  fi

  info "Setting default login shell to zsh"
  if chsh -s "$zsh_path"; then
    info "Default login shell updated to $zsh_path"
  else
    info "Could not change default shell. Run manually: chsh -s $zsh_path"
  fi
}

enable_git_signing() {
  local local_config="$1"

  git config --file "$local_config" commit.gpgsign true
  git config --file "$local_config" tag.gpgSign true
}

setup_git_gpg_key() {
  local local_config="$HOME/.gitconfig.local"
  local name="ramdos0207"
  local email="dev@ramdos.net"
  local identity="${name} <${email}>"
  local signing_key

  if ! need_cmd gpg; then
    printf 'gpg is required for signing. Install gnupg with your system package manager, then re-run.\n' >&2
    return
  fi

  signing_key="$(git config --file "$local_config" --get user.signingKey 2>/dev/null || true)"
  if [[ -n "$signing_key" ]]; then
    info "Git signing key is already configured"
    enable_git_signing "$local_config"
    register_gpg_key_with_github "$signing_key"
    return
  fi

  signing_key="$(gpg --batch --list-secret-keys --with-colons "$email" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }' || true)"
  if [[ -z "$signing_key" ]]; then
    info "Generating GPG key for ${identity}"
    gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key "$identity" ed25519 sign 0
    signing_key="$(gpg --batch --list-secret-keys --with-colons "$email" | awk -F: '$1 == "fpr" { print $10; exit }')"
  fi

  git config --file "$local_config" user.signingKey "$signing_key"
  enable_git_signing "$local_config"

  info "Configured Git signing key: $signing_key"
  register_gpg_key_with_github "$signing_key"
}

ask_yes_no() {
  local prompt="$1"
  local answer

  if ! read -r -p "$prompt [y/N] " answer; then
    printf '\n'
    return 1
  fi

  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

if ! need_cmd git; then
  printf 'git is required to install zsh dependencies.\n' >&2
  exit 1
fi

if ! need_cmd zsh; then
  printf 'zsh is required. Install zsh with your system package manager first.\n' >&2
  exit 1
fi

CONFIGURE_GPG=false
if ask_yes_no "Configure gpg signing keys?"; then
  CONFIGURE_GPG=true
fi

install_mise

clone_or_update "https://github.com/ohmyzsh/ohmyzsh.git" "$HOME/.oh-my-zsh"

ZSH_CUSTOM="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
mkdir -p "$ZSH_CUSTOM/plugins" "$ZSH_CUSTOM/themes"

clone_or_update "https://github.com/romkatv/powerlevel10k.git" "$ZSH_CUSTOM/themes/powerlevel10k"
clone_or_update "https://github.com/zsh-users/zsh-autosuggestions.git" "$ZSH_CUSTOM/plugins/zsh-autosuggestions"
clone_or_update "https://github.com/zsh-users/zsh-syntax-highlighting.git" "$ZSH_CUSTOM/plugins/zsh-syntax-highlighting"
clone_or_update "https://github.com/zsh-users/zsh-completions.git" "$ZSH_CUSTOM/plugins/zsh-completions"

link_file "$DOTFILES_DIR/.zshrc" "$HOME/.zshrc"
link_file "$DOTFILES_DIR/.zshenv" "$HOME/.zshenv"
link_file "$DOTFILES_DIR/.p10k.zsh" "$HOME/.p10k.zsh"
link_file "$DOTFILES_DIR/.gitconfig" "$HOME/.gitconfig"
link_file "$DOTFILES_DIR/.config/mise/config.toml" "$HOME/.config/mise/config.toml"

info "Installing mise tools"
mise install

if [[ "$CONFIGURE_GPG" == true ]]; then
  setup_git_gpg_key
else
  info "Skipping gpg signing setup"
fi

set_default_shell_zsh

info "Done. Restart your shell with: exec zsh"
