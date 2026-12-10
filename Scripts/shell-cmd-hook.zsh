#!/usr/bin/env zsh
# Zero-polling zsh hook for TouchBarCockpit long-running command / build completion flashes.
# Source this file from ~/.zshrc:
#   source "/path/to/touchbar-cockpit/Scripts/shell-cmd-hook.zsh"
#
# Flashes TouchBarCockpit emerald (success) or coral (failure) whenever any non-interactive
# terminal command takes >= TOUCHBAR_CMD_MIN_SECS (default 10s).

typeset -g TOUCHBAR_CMD_MIN_SECS="${TOUCHBAR_CMD_MIN_SECS:-10}"
typeset -g _TBC_CMD_START=0
typeset -g _TBC_CMD_NAME=""
typeset -g _TBC_HOOK_DIR="${0:A:h}"
typeset -g _TBC_APP_BIN="${_TBC_HOOK_DIR:h}/build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit"

# Interactive TUIs / pagers / coding agents that shouldn't fire a build-done flash on exit
typeset -ga _TBC_IGNORE_CMDS=(
    vim nvim vi nano less more man top htop btop asitop
    ssh mosh tmux screen fzf lazygit tig
    agy antigravity claude codex
    python python3 node irb psql mysql sqlite3 mongosh
    watch tail clear reset exit fg bg
)

_tbc_preexec() {
    local raw="$1"
    # Trim leading whitespace and extract first word + optional subcommand
    local trimmed="${raw#"${raw%%[![:space:]]*}"}"
    local first="${trimmed%%[[:space:]]*}"
    # Strip sudo/env prefixes
    if [[ "$first" == "sudo" || "$first" == "env" || "$first" == "time" ]]; then
        trimmed="${trimmed#*[[:space:]]}"
        trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
        first="${trimmed%%[[:space:]]*}"
    fi
    local base="${first:t}"

    # Skip ignored interactive programs
    if (( ${_TBC_IGNORE_CMDS[(Ie)$base]} )); then
        _TBC_CMD_START=0
        _TBC_CMD_NAME=""
        return
    fi

    # Build a crisp 1-2 token display label (e.g. "swift build", "cargo test", "docker compose")
    local rest="${trimmed#"$first"}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    local second="${rest%%[[:space:]]*}"
    if [[ -n "$second" && "$second" != -* && "$second" != /* && "$second" != .* ]]; then
        _TBC_CMD_NAME="${base} ${second}"
    else
        _TBC_CMD_NAME="${base}"
    fi
    _TBC_CMD_START="$EPOCHSECONDS"
}

_tbc_precmd() {
    local exit_code=$?
    if (( _TBC_CMD_START > 0 )) && [[ -n "$_TBC_CMD_NAME" && -x "$_TBC_APP_BIN" ]]; then
        local elapsed=$(( EPOCHSECONDS - _TBC_CMD_START ))
        if (( elapsed >= TOUCHBAR_CMD_MIN_SECS )); then
            local dur_str
            if (( elapsed >= 3600 )); then
                dur_str="$((elapsed / 3600))h$(((elapsed % 3600) / 60))m"
            elif (( elapsed >= 60 )); then
                dur_str="$((elapsed / 60))m$((elapsed % 60))s"
            else
                dur_str="${elapsed}s"
            fi
            local status_flag="ok"
            (( exit_code != 0 )) && status_flag="fail"
            ("$_TBC_APP_BIN" --cmd-done "$status_flag" "$dur_str" "$_TBC_CMD_NAME" >/dev/null 2>&1 &)
        fi
    fi
    _TBC_CMD_START=0
    _TBC_CMD_NAME=""
    return $exit_code
}

autoload -Uz add-zsh-hook
zmodload zsh/datetime 2>/dev/null || true
add-zsh-hook preexec _tbc_preexec
add-zsh-hook precmd _tbc_precmd
