function __dotfiles_pi_yolo_wrapper --inherit-variable flags --inherit-variable options
    set -l skip 0
    set -l words (commandline -opc)
    for word in $words[2..-1]
        if test $skip = 1
            set skip 0
            continue
        end
        switch $word
            case $flags $options'=*'
            case $options
                set skip 1
            case '*'
                return 1
        end
    end
    return 0
end
complete -c pi-yolo -e
complete -c pi-yolo -w pi
complete -c pi-yolo -x -n __dotfiles_pi_yolo_wrapper -a '(_argc_completer)'
complete -c pi-yolo -n __dotfiles_pi_yolo_wrapper -l auth-provider -x -a 'gemini claude codex copilot bedrock none all' -d 'Expose only this Pi provider credentials'
