% DKDE-RUN(1)
% dkde
% 2026

# NAME

dkde-run - run one graphical program on a console, without a desktop

# SYNOPSIS

**dkde-run** [**--**] *PROGRAM* [*ARGUMENT*...]

**dkde-run** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION

**dkde-run** starts **dkde-compositor** on the console it is run from, with only *PROGRAM* in it. Its
windows are full screen; dialogs are ordinary windows. Wayland and X11 programs both work. When
*PROGRAM* exits, the console returns.

Alt+Tab changes window, Alt+F4 closes one, and Ctrl+Alt+F1 to F12 change console.

It needs a login session on the console (logind or seatd), so it does not work from a shell inside
another program that is drawing on that console.

A program that starts another process and exits at once ends the session with it.

# EXIT STATUS

That of *PROGRAM*. 2 for a usage error, 127 when *PROGRAM* or the compositor is not found.

# SEE ALSO

**dkde-compositor**(1)
