% CALC.TOML(5) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
calc.toml - settings of dkde-calc, the calculator

# DESCRIPTION
**calc.toml** holds the settings of dkde-calc(1): the mode, the open pane, the angle unit, the number format and the window size. The format is TOML. Every key is optional and has a default, so a missing or empty file is valid. The calculator writes the settings that you change from its menus and keys back to your file; you can also edit it by hand. The history, variables, functions and exchange rates are not kept here (see dkde-calc(1), FILES).

# FILES AND PRECEDENCE
```text
  shipped defaults                      your file
  $DKDE_DATA_DIR/calc.toml              ~/.config/dkde/calc.toml
  or <program>/../share/dkde/           ($XDG_CONFIG_HOME/dkde/calc.toml)
  or $XDG_DATA_DIRS/dkde/
          |                                    |
          +------------> merged key by key <--+      (your key wins)
                               |
                               v
         value used  (invalid value: the default for that key)
```
The shipped file (**data/calc.toml** in the source) is read first and your file is laid over it key by key. Changes made in the calculator go to your file only. All keys are in the group **[calc]**. The file is read when the calculator starts; editing it while the calculator runs has no effect on the window, and the calculator may write over your edit the next time it saves a setting. A file that is not valid TOML is reported in the log (**using the defaults until the file is fixed; settings will not be saved**); the defaults are used and nothing is saved until the file is fixed. Unknown keys are kept and ignored.

Values that are not valid for their key are replaced by the default for that key without a message; numbers outside their range are clamped where stated below. Text values are case-sensitive and written in quotation marks.

# [calc]
**mode**
: Text, default **"standard"**. **"standard"**, **"scientific"** or **"programmer"**. Written when the mode is changed.

**pane**
: Text, default **"none"**. The pane open on the right: **"none"**, **"history"**, **"units"**, **"currency"**, **"dates"**, **"graph"**, **"geometry"**, **"formulas"**, **"steps"** or **"functions"**. (The shipped file's comment lists only the first seven; the others are accepted too.) The window's size is remembered only when no pane is open.

**rpn**
: true/false, default **false**. Reverse Polish notation: numbers go on a stack, then the operation.

**angle**
: Text, default **"degrees"**. **"degrees"**, **"radians"** or **"gradians"**. Anything else gives degrees.

**base**
: Number, default **10**. Programmer mode: the base numbers are typed and shown in, **2**, **8**, **10** or **16**; any other number gives 10.

**word-bits**
: Number, default **64**. Programmer mode: the word size in bits, **8**, **16**, **32** or **64**; any other number gives 64.

**decimals**
: Number, default **10**. The most digits after the point in a result, from 0 to 30 (values outside are clamped).

**grouping**
: true/false, default **true**. Group thousands with a narrow space.

**stacked-fractions**
: true/false, default **true**. Draw fractions, powers and roots typeset (a stacked fraction with a bar).

**fraction-results**
: true/false, default **false**. Show exact results as a fraction (1/2) instead of decimals (0.5).

**notation**
: Text, default **"auto"**. **"auto"**, **"scientific"** or **"engineering"**. Anything else gives auto.

**date-calendar**
: Text, default **"gregorian"**. The calendar of the Date Calculation pane: **gregorian**, **julian**, **fixed**, **rosquin_weeks**, **rosquin_months**, **rosquin_quarters**, **chinese**, **hebrew**, **coptic** or **ethiopian** (the calendars dkde-calendar(1) shows). An unknown name gives gregorian.

**history-size**
: Number, default **200**. Calculations kept in the history, from 0 to 10000 (values outside are clamped).

**width**, **height**
: Numbers, defaults **380** and **520**. The window's size in pixels, remembered when the window is closed (not when it is maximised or a pane is open). Whether very small or large values are limited was not verified.

**expanded**
: true/false, default **false**. Show the tape of recent entries above the entry (View ▸ Expanded Tape).

# EXAMPLES
A scientific calculator in radians with six decimals that opens the Graph pane:

```toml
[calc]
mode = "scientific"
angle = "radians"
decimals = 6
pane = "graph"
```

A programmer calculator in hexadecimal, 32-bit:

```toml
[calc]
mode = "programmer"
base = 16
word-bits = 32
```

# ENVIRONMENT
DKDE_DATA_DIR
: Where the shipped calc.toml is read from instead of beside the program or **$XDG_DATA_DIRS/dkde**.

XDG_CONFIG_HOME
: Where your **dkde/calc.toml** is (default **~/.config**).

# TROUBLESHOOTING
A setting I edited is ignored or reverts
: The file is read only at start and rewritten by the calculator. Close the calculator, edit, start it again.

Nothing I change in the calculator is saved
: The file has a syntax error. Fix or remove it (the log names it).

# SEE ALSO
dkde-calc(1), dkde-calc-guide(7), calendar.toml(5)

# VERSION
This manual describes the file as read by dkde-calc 0.3.9-rc13.
