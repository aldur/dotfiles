# Shared tmux settings.
# Consumed by home-manager (programs.tmux) in modules/home/home.nix.
{ lib }:
let
  closePopup = name: ''
    if-shell -F '#{N/s:_${name}_#{s/^@//:hook_window}}' {
      run-shell -C 'kill-session -t =_${name}_#{s/^@//:hook_window}'
    }
  '';
in
{
  terminal = "tmux-256color";
  baseIndex = 1;
  clock24 = true;
  customPaneNavigationAndResize = true;
  # https://neovim.io/doc/user/faq.html#_esc-in-tmux-or-gnu-screen-is-delayed
  escapeTime = 10;
  historyLimit = 50000;
  secureSocket = lib.mkDefault true; # macOS disables it and overrides /tmp
  keyMode = "vi";
  newSession = true;

  extraConfig = ''
    # Only tmux can copy to the terminal. Ignore clipboard requests from panes.
    set -s set-clipboard external
    set -s get-clipboard off

    # enable RGB support and make nvim autoread work
    set -as terminal-features ',*-256color:RGB'

    # enable hyperlinks
    set -as terminal-features ",*:hyperlinks"

    # required by terminal UIs that distinguish modified Enter keys.
    set -g extended-keys on
    set -g extended-keys-format csi-u

    # enable undercurl and strikethrough
    set -as terminal-features ',*:usstyle'
    set -as terminal-features ',*:strikethrough'

    # mouse support
    set -g mouse on

    # Keep panels where a process fails
    set -g remain-on-exit failed

    # required by nvim
    set-option -g focus-events on

    # automatically re-number windows (do not leave gaps)
    set -g renumber-windows on

    # silence detection is opt-in per window (toggled via the binding below);
    # show the flag in the status line instead of popping a message
    set -g visual-silence off

    # Set the terminal window/tab title to: hostname - window - pane
    set -g set-titles on
    set -g set-titles-string "#H - #W - #{pane_title}"

    # c-a twice sends c-a to the terminal
    bind C-a send-prefix

    # session/window/pane picker
    bind S choose-tree

    # Center the window list
    set -g status-justify centre

    # split with vi keybindings opening to the current pane's path
    bind-key s split-window -v -c "#{pane_current_path}"
    bind-key v split-window -h -c "#{pane_current_path}"

    # Rectangle mode stays on after a yank.
    bind -T copy-mode-vi v {
      send-keys -X rectangle-off
      send-keys -X begin-selection
    }
    bind -T copy-mode-vi C-v if-shell -F '#{selection_active}' {
      send-keys -X rectangle-toggle
    } {
      send-keys -X begin-selection
      send-keys -X rectangle-on
    }
    bind-key -T copy-mode-vi E if-shell -F '#{selection_present}' {
      send-keys -X pipe-and-cancel 'tmux-palette edit-selection #{q:client_name}'
    } {
      send-keys -X next-space-end
    }
    # escape to exit copy mode
    bind -T copy-mode-vi Escape send-keys -X cancel

    # Jump to previous/next prompt with [ and ]
    bind-key -T copy-mode-vi [ send-keys -X previous-prompt
    bind-key -T copy-mode-vi ] send-keys -X next-prompt

    # Fuzzy command palette for seldom-used tmux actions
    bind-key / display-popup -E -w 60% -h 50% tmux-palette
    bind-key u run-shell 'tmux-palette hide'
    bind-key U display-popup -E -w 60% -h 50% 'tmux-palette restore'

    bind-key '`' if-shell -F '#{m:_scratch_*,#{session_name}}' {
      detach-client
    } {
      display-popup -E -w 80% -h 75% 'tmux-popup-session scratch'
    }

    # Press q to hide a persistent popup. Use :qa to exit LazyVim.
    bind-key e display-popup -E -w 95% -h 95% lazyvim-popup

    # Close all popups on the last unlink, even if LazyVim has unsaved edits.
    set-hook -g window-unlinked {
      # A move or unlink can leave the window in another session.
      if-shell -F '#{==:#{S:#{W:#{?#{==:#{window_id},#{hook_window}},1,}}},}' {
        ${closePopup "lazygit"}
        ${closePopup "lazyvim"}
        ${closePopup "lazyvim_capture"}
        ${closePopup "taskmd"}
        ${closePopup "scratch"}
      }
    }
    bind-key g display-popup -E -w 95% -h 95% lazygit-popup
    # Press Q to exit persistent Lazygit. Press q to exit plain Lazygit.
    bind-key G display-popup -E -w 95% -h 95% -d "#{pane_current_path}" lazygit

    # Press C-c to exit the task browser.
    bind-key t display-popup -E -w 95% -h 95% taskmd-ui-popup
    bind-key T clock-mode

    # Both keys stay in copy mode. Y removes whitespace at both ends.
    bind -T copy-mode-vi y send-keys -X copy-selection
    bind -T copy-mode-vi Y send-keys -X pipe 'jq -Rsj trim | tmux load-buffer -w -t #{q:client_name} -'

    # --- Theming ---
    set -g @tokyo-night-tmux_transparent 1

    # Stripped down version of https://github.com/janoamaral/tokyo-night-tmux
    # Night theme colors
    # BG supports transparent mode via @tokyo-night-tmux_transparent
    %hidden BG="#{?#{==:#{@tokyo-night-tmux_transparent},1},default,#1A1B26}"
    %hidden FG="#a9b1d6"
    %hidden BBLACK="#2A2F41"
    %hidden BLUE="#7aa2f7"
    %hidden LABEL_ACTIVE="#737aa2"
    %hidden GREEN="#73daca"
    %hidden BGREEN="#41a6b5"
    %hidden YELLOW="#e0af68"

    # Status bar
    set -g status-left-length 40
    set -g status-right-length 80
    set -g status-style "bg=#{BG}"

    # Highlight & messages
    set -g mode-style "fg=#{BBLACK},bg=#{BLUE},bold"
    set -g message-style "bg=#{BLUE},fg=#{BBLACK}"
    set -g message-command-style "fg=#{BLUE},bg=#{BBLACK}"

    # Panes: borders
    set -g pane-border-lines heavy
    set -g pane-border-style "fg=#{BBLACK}"
    set -g pane-active-border-style "fg=#{BLUE}"

    # Panes: status (set it to `top` when you need it)
    set -g pane-border-status off
    # A pinned name (@pane_name, set via the command palette) wins over
    # #{pane_title}: programs overwrite the title via the OSC escape sequence,
    # but not the @pane_name user option, so a renamed pane stays renamed.
    %hidden PANE_LABEL="#{?#{@pane_name},#{@pane_name},#{pane_title}}"
    # Push each pane's label to its outer edge: panes that touch the right edge
    # (and not also the left, i.e. not full-width) align right, the rest left.
    %hidden PANE_ALIGN="#{?#{&&:#{pane_at_right},#{?pane_at_left,0,1}},right,left}"
    set -g pane-border-format "#{?pane_active,#[align=#{E:PANE_ALIGN}]#[fg=#{LABEL_ACTIVE}]  #{E:PANE_LABEL} ,}"

    # Popup
    set -g popup-border-style "fg=#{BLUE}"

    # Status left (session)
    %hidden HIDDEN_WINDOWS="#{S:#{?#{==:#{session_name},_hidden}, 󰈉 #{session_windows},}}"
    set -g status-left "#[fg=#{BBLACK},bg=#{BLUE},bold] #{?client_prefix,󰠠 ,#[dim]󰤂 }#[bold,nodim]#S#{E:HIDDEN_WINDOWS} "

    # Windows
    %hidden SYNC_FLAG="#{?pane_synchronized,#[fg=#{YELLOW}] SYNC#[fg=#{FG}],}"
    %hidden LOG_FLAG="#{?#{P:#{?pane_pipe,#{@palette_logging},}}, ●,}"
    set -g window-status-current-format "#[fg=#{FG},bg=#{BG},nobold,noitalics,nounderscore,nodim]#[fg=#{GREEN},bg=#{BBLACK}] #{?#{==:#{pane_current_command},ssh},󰣀 , }#[fg=#{FG},bold,nodim]#I #W#{E:SYNC_FLAG}#{E:LOG_FLAG}#{?window_zoomed_flag, 󰍉 , }"
    set -g window-status-format "#[fg=#{FG},bg=#{BG},nobold,noitalics,nounderscore,nodim]#[fg=#{FG}] #{?#{==:#{pane_current_command},ssh},󰣀 , }#[fg=#{FG},bg=#{BG},nobold,noitalics,nounderscore,nodim]#I #W#{E:SYNC_FLAG}#{E:LOG_FLAG}#{?window_zoomed_flag, 󰍉 ,}#[fg=#{GREEN}]#{?window_silence_flag, 󰂞 , }"
    set -g window-status-separator ""

    # Status right (date/time)
    set -g status-right "#[fg=#{FG},bg=#{BG},nobold,noitalics,nounderscore,nodim]#[fg=#{FG},bg=#{BBLACK}] %Y-%m-%d ❬ %H:%M "
    # --- /Theming ---
  '';

  plugins = [ ];
}
