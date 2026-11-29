# dkde-term's shell integration for zsh (see .zshrc here): zsh found this
# folder through ZDOTDIR; read the user's own .zshenv as zsh would have.
# Their file runs at the top level, as zsh would have run it, with ZDOTDIR as
# they would see it. What it leaves there is theirs, and is kept for .zshrc;
# then ZDOTDIR points here again.
__dkde_ours=$ZDOTDIR
__dkde_theirs=${DKDE_USER_ZDOTDIR:-$HOME}
if [[ -f $__dkde_theirs/.zshenv ]]; then
    ZDOTDIR=$__dkde_theirs
    source $__dkde_theirs/.zshenv
    if [[ ${ZDOTDIR:-$HOME} != $__dkde_theirs ]]; then
        export DKDE_USER_ZDOTDIR=$ZDOTDIR
    fi
    ZDOTDIR=$__dkde_ours
fi
unset __dkde_ours __dkde_theirs
