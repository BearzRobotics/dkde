% DKDE-CALC(1) Version 0.3.9-rc33 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-calc - calculator with exact arithmetic, equations, formulas, units, currencies, matrices, statistics, dates and graphs

# SYNOPSIS
dkde-calc [-h | --help] [-V | --version]

dkde-calc

dkde-calc eval [-v] [--decimals N] [--rad | --grad] [--solve] [--programmer [--base N] [--bits N]] EXPR...

dkde-calc steps EXPR

dkde-calc render LESSON.toml [--step N | --each] [--size WxH] -o OUT.png|OUT.svg

dkde-calc check-lessons [DIR...]

# DESCRIPTION
dkde-calc is the DKDE calculator. You type an expression (or press its keys) and press **Enter** to work it out. The calculator is on the lines of the Windows 7 calculator, GNOME Calculator, KCalc and Qalculate.

In a number an underscore between two digits only groups them: **1_000** is 1000 and **1_234_567.5** is 1234567.5 (as in Qalculate); anywhere else an underscore is part of a name. Converting to a product of units keeps the product as written: **1 N to kg m/s^2** is 1 kg·m/s², while **5 kg m/s^2** by itself is shown as 5 N. Arithmetic is exact: numbers are fractions of integers of any size, so 0.1 + 0.2 is 0.3, 1/3 × 3 is 1 and 2^100 shows all 31 digits. Results that cannot be exact (sines, logarithms, square roots of numbers that are not squares, π and e) are worked out to about 70 digits, shown to the number of decimal places chosen (up to 30) and marked **≈** instead of **=**. Gamma, error, zeta and the other special functions are worked out to about 15 digits.

Besides numbers, an entry can be:

- a variable: **x = 5**, used later as **x**; **ans** is always the last result;
- a function of your own: **f(x) = x² − 3x + 2**, used as **f(4)**;
- an equation with one unknown: **2y + 3 = 11** gives **y = 4**; **x² = 2** gives both roots, exactly (**x = −√2**, **x = √2**);
- algebra: **expand((x + 1)³)**, **factor(x² − 1)**, **simplify((x² − 1)/(x − 1))**;
- an exact form beside the decimals: **√8** is **2√2**, **sin(45)** is **√2/2**, **π/4**;
- an expression with letters that have no value: **2a + 3a** is simplified to **5a**;
- an amount with units: **5 ft + 3 in**, **5 kg × 2 m/s²** (= 10 N), **100 °F to °C**, **5 km in mi**;
- a date: **today + 30 days**, **2026-12-25 − today** (41 d), **weekday(2026-12-25)**;
- an amount of money: **100 USD to EUR**, **0.5 BTC in USD**, **3 goldback to USD**;
- a complex number or matrix: **(1 + i)²**, **[1, 2; 3, 4]^2**, **det([1, 2; 3, 4])**;
- a list statistic: **mean(3, 5, 10)**, **stdev(…)**, **percentile(…)**;
- a system of equations: **x + y = 5; x − y = 1** gives **x = 3; y = 2**;
- the answer shown another way: **255 to hex**, **0.75 to fraction**, **2024 to roman**, **360 to factors**;
- calculus: **diff(x³, x)** is **3x²**, **integral(x², x, 0, 3)** is **9**, **limit(sin(x)/x, x, 0)** is **1**, **sum(k², k, 1, 10)** is **385**, **taylor(sin(x), x, 0, 3)** is **x − x³/6 + O(x⁴)**, **dsolve(y' = 2y)** is **y = C·e^(2x)**, **laplace(sin(3t), t)** is **3/(s² + 9)**.

An entry that starts with an operator goes on from the last answer, as on a TI: **+ 3** is **ans + 3**. (A leading **−** stays a minus sign.)

**=** is part of what you type (for equations, variables and functions); **Enter**, or the blue **⏎** key, works the entry out.

Without a subcommand dkde-calc opens its window. The four subcommands (**eval**, **steps**, **render**, **check-lessons**) use the same calculating engine and the same figure drawing but open no window: they are for scripts, for quick answers in a terminal, and for checking the lessons of the Learn view (see COMMANDS). A subcommand is recognised only as the first argument.

dkde-calc-guide(7) explains the language in full: the order of operations, every function, percentages, equations and systems, complex numbers and matrices, statistics, units and currencies, formulas, calculus and the programmer mode.

# CONVENTIONS
Bold represents literal commands, options, keys and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.

# COMMANDS
All four subcommands write results to standard output and problems to standard error, and none of them reads or writes the session, the history or the settings. **--help**, **-h**, **--version** and **-V** anywhere after a subcommand name print the help or version instead of evaluating. **dkde-calc --help** gives a summary.

**eval** [OPTIONS] EXPR...
: Works out each EXPR, in order, in one fresh session: **ans**, variables (**x = 5**) and functions (**f(x) = x²**) made by one entry are there for the next. Each EXPR is one command-line argument, so quote it for the shell. The entry has the same syntax as in the window, including conversions (**255 to hex**, **5 km in mi**), units, dates (**today** is the date on this machine), equations, matrices and algebra; see dkde-calc-guide(7). One answer is printed per line. Options (**-v**, **--rad** …) may be placed between entries and apply to the entries after them. An entry that cannot be worked out prints its name and an error word on standard error (**2+: Syntax**, **foo(1): UnknownName**, **1/0: DivideByZero**-style names, for example **WrongArguments**, **Domain**) and makes the exit status 1, but the later entries are still worked out. When an equation has more roots than are listed, **EXPR: these are the solutions nearest 0; there are more** is added on standard error. Exchange rates are not fetched: a currency entry uses the last rates the window cached, or fails if there are none. Nothing is sent over the network.

**steps** EXPR
: Prints the written-out solution (the Show Work pane) of one entry, as numbered lines: the note, then the working indented under it. Only the first operand is used. Entries that the Show Work pane cannot explain print **no written-out steps for that entry** and exit 1.

**render** LESSON.toml [OPTIONS] **-o** OUT
: Reads a lesson (or figure) file and draws its figure with the Geometry canvas engine to a **.png** picture or, when OUT ends in **.svg**, a scalable drawing. The figure is shown as it is after the chosen step. Prints the file name written. The file is read as TOML, at most 1 MiB; problems in it are reported on standard error and a file that cannot be read exits 1. With **--each** one file per step is written (**fig.png** gives **fig-1.png**, **fig-2.png** …). An existing OUT is overwritten without asking.

**check-lessons** [DIR...]
: Loads every lesson file in the given folders (default: the installed lessons and your own, see FILES, or only **$DKDE_LEARN_DIR** when it is set) and checks each one: it reads, every point a step uses is drawn before, every construction has its crossing, every **work**, **graph** and **calc** line works out, the **mode**, **base** and **bits** a step asks for are valid, and every exercise answer is a single number. Each problem is listed on standard error. The last line, on standard output, is **N lessons, M problems**. Exit status 0 when there are no problems, otherwise 1.

# MODES
Standard (**Alt+1**)
: The number keys, the four operations, brackets, square root, square, percent, sign change, **=** and **⏎**.

Scientific (**Alt+2**)
: Adds trigonometric, hyperbolic and logarithmic functions, powers, roots, factorial, modulo, the absolute value, π and e, the letter x, **ans**, the comma between arguments, **Plot** (draws the entry as a graph) and the angle unit: **Deg**, **Rad** or **Grad**.

Programmer (**Alt+3**)
: Whole numbers in a word of 8, 16, 32 or 64 bits (two's complement), typed and shown in hexadecimal, decimal, octal or binary. The keys **A**–**F**, **And**, **Or**, **Xor**, **Not**, **Lsh**, **Rsh**, **RoL**, **RoR** and **Mod**. The result is shown in all four bases at once, and its bits below; click a bit to flip it. Division is whole-number division.

# PANES
A pane opens on the right of the keypad; choosing it again closes it.

History (**Ctrl+H**)
: Every calculation, newest first. Click one to use its result. **Clear History** (also in **Edit**) forgets the calculations but keeps variables and functions. Below are the variables and functions you have made, with a button to forget each. The history, variables, functions, last result and memory are kept between runs.

Unit Conversion (**Ctrl+U**)
: Converts between units of length, area, volume, mass, temperature, time, speed, pressure, energy, power, data, angle and fuel economy. The amount may be an expression.

Currency (**Ctrl+K**)
: Converts an amount between about 30 national currencies, 20 crypto coins and Goldbacks, with the date of the rates under it. **Update exchange rates** fetches new ones (see CURRENCIES); **Manual rate** with **Set** and **Clear** replaces the rate of a currency by one you type. Entries such as **100 USD to EUR** use the same rates.

Date Calculation (**Ctrl+E**)
: The time between two dates (in years, months and days, and in days and weeks), or a date plus or minus a number of years, months and days. It works in every calendar dkde-calendar(1) shows: Julian, Gregorian, the International Fixed calendar, the Rosquin calendar in its three layouts, Chinese, Hebrew, Coptic and Ethiopian. Dates are typed year-month-day in the chosen calendar's own numbering (or picked on a Gregorian calendar and converted), each is described under its field with its Gregorian date, and changing the calendar keeps the same days. Years and months are counted in the chosen calendar: a Hebrew year from Kislev 1 is Kislev 1 the next year.

Functions (**Ctrl+Shift+Y**)
: Every function with a short description, searchable by name or by what it does and filterable by category (trigonometry, statistics, geometry, economics, number theory …). Click one to put it in the entry; its arguments are listed under its name and any other names it goes by are shown below the list.

Show Work (**Ctrl+L**)
: The steps to the answer, written out as you would on paper, each line with a short note about what was done. While the pane is open, every calculation also writes out its steps; **Show steps for the entry** does it for the entry (or the last answer) without calculating. Steps are written for arithmetic (brackets, powers, multiplication and division, addition and subtraction, one operation a line, fractions over a common denominator), linear equations (expand, collect, move terms across, divide), quadratic equations (factoring, with the grouping method when the first coefficient is not 1, square roots, or the quadratic formula with the discriminant and simplified roots), expanding brackets, factoring (common factor, difference of squares, perfect squares, rational roots), derivatives (the sum, power, product, quotient and chain rules) and two linear equations in two unknowns (eliminate, substitute back, check). Other entries say that they have no steps yet. In Programmer mode the steps are written for whole numbers: bitwise AND, OR and XOR lined up bit by bit, NOT and shifts, a negative answer as its two's complement (invert the bits, add one), decimal to binary by repeated division, and the answer in hex and octal by grouping bits.

Geometry (**Ctrl+Shift+G**)
: A drawing canvas for constructions. The tools are **Move** (drag a point and everything built on it follows; drag the background to pan; scroll to zoom), **Point**, **Segment** (shows its length), **Line** (through two points, with its slope), **Circle** (centre, then a point on it), **Polygon** (click the corners, then the first one again), **Angle** (a point on one arm, the corner, a point on the other arm), **Cross** (a point where two lines or circles meet), **Colour** (gives a shape the chosen colour and optional **Shade**) and **Erase** (removes a point or line and what depends on it). **Snap** puts points on the grid, **Numbers** writes lengths and angles on the figure, **3D** shows it in three dimensions (drag to turn it), **Reset** restores the view and **Clear** empties the canvas. The measurements are listed under the canvas; click one to put its number in the calculator's entry. **File ▸ Save Figure…** writes the canvas to a lesson-format **.toml** file (".toml" is added if the name lacks it) and **File ▸ Open Figure…** reads one back, replacing the canvas.

Learn (**Ctrl+Shift+L**)
: Lessons from the courses in the shipped lesson folder (Euclid's Elements, algebra, arithmetic, calculus, differential equations, linear algebra, finance, electronics, computing and more). Choose a course or book from the list, then a lesson: each states the problem, and you step through it with Back and Next while each step is drawn on the Geometry canvas, with its working in the calculator, a graph or a mode change where the lesson asks for one. Lessons may end with exercises. Opening it for the first time reads every lesson file; an index is kept in the cache so the next start is quick, and a refresh button re-reads the files. The view can be moved into a window of its own. It never starts open unless the environment variable **DKDE_LEARN_LESSON** is set.

Graph (**Ctrl+G**)
: Draws up to six functions of x, each in its own colour. Drag to move, scroll or pinch to zoom. Where a curve crosses zero, and where two curves cross, a point is marked; point at it for its coordinates. Point near a curve to read its value. **Scale…** sets the ranges shown on the axes (numbers or expressions such as 2π), fits the vertical range to the curves, or gives both axes the same scale. **Save…** writes the graph as a PNG picture, a scalable SVG drawing, or a CSV table, chosen by the file name (.png, .svg, .csv) or the file type list. The CSV has a header row (x, then each function as typed) and 401 rows across the x range on screen; a value that is not defined at a point (a pole, a square root of a negative) is left empty. Graphs are drawn in radians. **Plot** on the scientific keypad, and **Graph** in the Formulas pane, draw what is in the entry and fit the view to it. While the Graph pane is open, a function of x typed into the entry is drawn when you press **Enter**: **sin(x)**, **y = x² / 10**, the name of a function of your own (**f**), or several at once, **sin(x); cos(x)**. Each takes the next free row, up to six.

Formulas (**Ctrl+Shift+F**)
: About 140 formulas in geometry, trigonometry, algebra, physics, electricity, chemistry, statistics, money, health and everyday life, with a search box. Picking one puts it in the entry and gives each of its letters a field. Fill in what you know: the values are put into the entry as you type. **Enter** works out the one letter left empty; with several left empty, the formula is simplified as far as it goes. **Graph** draws the formula when the letter on its own on one side is left empty and exactly one other letter is too: the first goes up, the second along, and the axes are labelled with them (**A = π·r²** draws A against r). **Save Entry as Formula** keeps the equation in the entry among **My Formulas**.

# THE ENTRY
The entry is coloured as you type: numbers, functions, constants, variables, units and currencies, and operators each have their own colour. The bracket next to the cursor and its partner are shown in bold; a bracket with no partner is red and underlined.

**View ▸ Expanded Tape** (**Ctrl+T**) shows a scrollable tape above the entry with your recent entries and their answers, the newest at the bottom. Click a line to use its result. The choice is remembered.

# CURRENCIES
Money is one more kind of unit: **100 USD to EUR**, **0.5 BTC in USD**, **3 goldback to USD**. The rates are fetched only when you choose **View ▸ Update Exchange Rates** (or press **Update exchange rates** in the Currency pane); the calculator never uses the network otherwise. Between updates, and offline, the last rates are used. Under an answer that used rates the calculator shows where they came from and their date.

Fiat currencies come from the European Central Bank's daily reference rates (about 30 currencies; one rate per working day, not a live price). Crypto comes from CoinGecko's public price list (20 coins, in US dollars). Goldbacks come from goldback.com's daily exchange rate; that address is the web site's own feed, not a documented interface, so if it changes Goldbacks keep their last rate and the other sources go on working. If one source cannot be reached the others are still updated, and the status line says so.

# KEYS
**Enter**, keypad **Enter**
: Work the entry out (wherever the keyboard focus is).

**Esc**
: Clear the entry.

**Up**, **Down**
: Go back and forth through earlier entries.

**Ctrl+Shift+C**
: Copy the result (without the digit grouping).

**Alt+1**, **Alt+2**, **Alt+3**
: Standard, Scientific and Programmer modes.

**Ctrl+H**, **Ctrl+U**, **Ctrl+K**, **Ctrl+E**, **Ctrl+G**, **Ctrl+Shift+F**, **Ctrl+L**
: The History, Unit Conversion, Currency, Date Calculation, Graph, Formulas and Show Work panes.

**Ctrl+T**
: Show or hide the tape of recent entries.

**Ctrl+S**, **Ctrl+O**
: Save the session to a file; open one.

**Ctrl+W**
: Close the window.

Typing anywhere in the window goes into the entry.

# SESSIONS
**File ▸ Save Session…** writes the history, variables, functions, matrices, amounts with units, last result and memory to a **.dkcalc** file; **File ▸ Open Session…** replaces the current session with one. **File ▸ Export Session…** writes the history, variables and functions for reading, as plain text (**.txt**) or as a self-contained HTML page (**.html**), chosen by the file name; an exported file cannot be opened again. Without doing any of these, the session is kept between runs (see FILES).

# RPN
**View ▸ RPN Mode** shows a stack above the entry and works as on an HP calculator. **Enter** puts the entry on the stack (with nothing typed, it copies the top). **+**, **−**, **×**, **÷** and **^**, from the keypad or the keyboard, work on the top two numbers; **x²**, **√**, **1/x**, **±**, **%**, **n!** and the function keys work on the top one; **π** and **e** are put on the stack. **Backspace** with nothing typed drops the top. **Edit ▸ RPN** has Swap, Drop, Duplicate and Clear the Stack. Each calculation goes into the history. The mode is remembered.

# MEMORY
**MS** stores the result (or what the entry works out to), **MR** puts it into the entry, **M+** and **M−** add to it and subtract from it, **MC** clears it. An **M** beside the display shows that something is stored.

# OPTIONS
-h, --help
: Print help to standard output and exit 0. It summarises the subcommands and their options. Must come before any subcommand name.

-V, --version
: Print **dkde-calc VERSION** to standard output and exit 0.

Any other option starting with **-** is reported on standard error and the program exits 2 (toolkit options such as **--gtk-…** and **--gapplication-…** are passed on to the toolkit). **--** ends option processing.

Options of **eval**
: **-v** prints each answer as **EXPR**, a tab, **= ANSWER**. **--decimals N** is the greatest number of digits after the point (default 10; a value that is not a whole number from 0 to 255 is refused: "--decimals: N is not a number from 0 to 255" on standard error and status 2). **--rad** and **--grad** choose radians or gradians for the entries after them (the default is degrees; there is no option to go back, but **eval** is a new session each time). **--solve** makes an entry of the form **A = expression** an equation to solve for its unknown rather than a variable to store, as the Formulas pane does; it turns off systems of equations and simplification of unknown letters for the entries after it. **--programmer** works in whole numbers in a fixed-size word, as the Programmer mode; **--base N** (2, 8, 10 or 16; any other number is refused with status 2, and the default is 10) and **--bits N** (8, 16, 32 or 64; any other number is refused with status 2; the default is 64) choose the base numbers are typed in and the word size. A value that is not a whole number from 0 to 255 is refused with status 2 for **--base**, **--bits** and **--decimals** alike. **--base** and **--bits** have an effect only with **--programmer**. In programmer mode digits are read in the base chosen, so **--base 2 5+3** is a syntax error. **--decimals**, **--base** or **--bits** as the last argument, with no value, is refused (**--base needs a number**, status 2).

Options of **render**
: **-o FILE** (required) names the output: **.svg** gives SVG, anything else a PNG. **--step N** draws the figure as of step N (default: all steps; N larger than the number of steps means all). **--each** writes one file per step. **--size WxH** sets the picture in pixels (default 640x480; text that is not two numbers with an **x**, or a side below 1 or above 16384, is ignored). **-o**, **--step** and **--size** as the last argument, with no value, are taken as the lesson file name; a **--step** value that is not a whole number is ignored. Without **-o** the status is 2.

# OPERANDS
The window takes no operands. See COMMANDS for the operands of the subcommands: **eval** takes one or more expressions, **steps** one expression, **render** one lesson file, **check-lessons** zero or more folders. An operand of a subcommand that starts with **-** is read as an option or, if it is not one, as an expression; there is no **--** for the subcommands, so a negative number is best written in brackets, **(-5)**.

# OUTPUT
Results are shown in the display, rounded to the number of decimal places chosen in **View ▸ Decimal Places** (10 by default, trailing zeros dropped). Thousands are grouped with a narrow space (**View ▸ Digit Grouping**), which is never mistaken for the comma between a function's arguments. A non-whole exact result also shows as a fraction above the display: **0.3333333333** **(= 1/3)**. Very large and very small numbers are written as d.ddd×10^n; **View** offers scientific and engineering notation for every result.

# EXIT STATUS
Window
: 0 on a normal exit, and for **--help** and **--version**. 2 when an option is not recognised (the message goes to standard error). Other nonzero values mean the program could not start; the reason is written to standard error.

eval
: 0 when every entry was worked out; 1 when at least one failed (the others are still printed); 2 when no entry was given (**usage: dkde-calc eval …** on standard error).

steps
: 0 when steps were written; 1 when the entry is invalid or has no steps; 2 without an entry.

render
: 0 when every file was written; 1 when the lesson cannot be read or parsed, or a picture cannot be written; 2 without a lesson file or without **-o**.

check-lessons
: 0 when there are no problems; 1 otherwise.

# ENVIRONMENT
XDG_CONFIG_HOME, XDG_STATE_HOME, XDG_CACHE_HOME, XDG_DATA_HOME, XDG_DATA_DIRS
: Where the settings, the remembered history, the cached rates and lesson index, your own lessons and the shipped defaults are found (see FILES). The usual fallbacks are **~/.config**, **~/.local/state**, **~/.cache**, **~/.local/share**.

DKDE_DATA_DIR
: When set, the shipped defaults (**calc.toml**, **style.css**, **learn/**) are read from this folder instead of from beside the program or **$XDG_DATA_DIRS/dkde**.

DKDE_LEARN_DIR
: A folder of lesson files read instead of the installed lessons and your own. When set, the lesson index cache is not used. Used by the Learn view and by **check-lessons** without operands.

DKDE_LEARN_LESSON
: When set to anything, the Learn view opens at start; with a lesson id such as **I.1** it selects that lesson (a developer aid, used for screenshots).

# FILES
$XDG_DATA_DIRS/dkde/calc.toml
: The shipped defaults (also found beside the program, in **../share/dkde/**, or in **$DKDE_DATA_DIR**). The user's file is read on top of it; a key missing from both has the default listed under CONFIGURATION.

$XDG_DATA_DIRS/dkde/learn/
: The shipped lessons (about 650 **.toml** files in course folders).

~/.local/share/dkde/learn/
: Your own lessons, in the same format. Always read as well, unless **DKDE_LEARN_DIR** is set.

~/.cache/dkde/calc-learn-index
: The index of lessons, so that Learn opens quickly. It is rewritten when the version changes or when the refresh button is used. Delete it to force a re-read.

~/.local/state/dkde/calc-state-before-open.dkcalc
: What **Open Session…** replaced: written just before a session is opened so that nothing is lost. Overwritten the next time.

*.dkcalc
: Sessions saved with **File ▸ Save Session…**; **.toml** figures saved with **Save Figure…**; **.txt** or **.html** exports.

~/.config/dkde/calc.toml
: Your settings. The calculator writes the ones changed from its menus.

~/.local/state/dkde/calc-state
: The history, variables, functions, matrices, amounts with units, last result, memory and your own formulas: one tab-separated record per line. Delete it to start afresh. At most 64 MiB is kept: past that the oldest history goes first, then the largest values, and the window says so. A file that cannot be read is left as it is, and nothing is saved over it.

~/.local/state/dkde/calc-rates-manual
: The exchange rates set by hand, in the same format.

~/.cache/dkde/calc-rates
: The last exchange rates, one currency a line: code, kind, dollars per unit, date, source. Delete it to forget them.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# CONFIGURATION
All keys are in the **[calc]** group of **calc.toml**; calc.toml(5) lists them with the same detail. The settings are read once, when the program starts: editing the file while the calculator runs has no effect until the next start, and the calculator writes back the ones changed from its menus (so an edit made while it runs can be overwritten). A value that is not valid for its key (an unknown mode, a base of 3) is replaced by the default for that key without a message; a number outside its range is clamped. If the file is not valid TOML a warning is logged, the defaults are used and settings are not saved until it is fixed.

| Key | Type | Default | Meaning |
|---|---|---|---|
| mode | text | standard | standard, scientific or programmer |
| pane | text | none | none, history, units, currency, dates, graph, geometry, formulas, steps or functions |
| stacked-fractions | true/false | true | draw fractions, powers and roots typeset (a stacked fraction with a bar) |
| fraction-results | true/false | false | show exact results as fractions (1/2) instead of decimals (0.5) |
| rpn | true/false | false | RPN mode (a stack) |
| expanded | true/false | false | show the tape of recent entries |
| angle | text | degrees | degrees, radians or gradians |
| base | number | 10 | programmer mode: 2, 8, 10 or 16 |
| word-bits | number | 64 | programmer mode: 8, 16, 32 or 64 |
| decimals | number | 10 | decimal places at most (0 to 30; others are clamped) |
| grouping | true/false | true | group thousands |
| notation | text | auto | auto, scientific or engineering |
| date-calendar | text | gregorian | the Date Calculation calendar: gregorian, julian, fixed, rosquin_weeks, rosquin_months, rosquin_quarters, chinese, hebrew, coptic or ethiopian |
| history-size | number | 200 | calculations kept in the history (0 to 10000) |

# EXAMPLES
**(2 + 3) × 4**
: 20.

**50 + 10%**
: 55: a percentage added to a number is that percentage of it, as on a desk calculator.

**2πr** after **r = 3**
: 18.8495559215 (implicit multiplication: 2πr means 2 × π × r).

**sin(30)** in degrees
: 0.5, exactly.

**x² − 5x + 6 = 0**
: x = 2;  x = 3.

**9² = a² + 6²×8**
: No real solution (a² would be −207); the complex ones are given: a = 14.3874945699i;  a = −14.3874945699i.

**E = m·v²/2** with **m = 4**
: E = 2v² (simplified: v has no value).

**gcd(84, 36)**, **nCr(52, 5)**, **mean(3, 5, 10)**
: 12, 2598960, 6.

**5 ft + 3 in**
: 5.25 ft; **5 kg × 2 m/s²** is 10 N.

**100 USD to EUR**
: 100 US dollars in euros at the last updated rate.

**x + y = 5; x − y = 1**
: x = 3;  y = 2.

**(1 + i)²**
: 2i, exactly.

**det([1, 2; 3, 4])**
: −2.

**255 to hex**
: 0xFF.

**5 ft in m**
: 1.524 m.

**diff(x²·sin(x), x)**
: 2x·sin(x) + x²·cos(x) (in radians).

In programmer mode, hexadecimal: **FF and 0F**
: F.

Terminal, no window
: **dkde-calc eval '2+2' 'ans*3' 'sqrt(8)'** prints 4, 12 and 2√2 ~ 2.8284271247, one per line.

: **dkde-calc eval -v --decimals 3 '5 km in mi' '255 to hex'** prints each entry, a tab and **= 3.107 mi**, **= 0xFF**.

: **dkde-calc eval --programmer --base 16 --bits 8 'FF+1'** prints 0: a byte wraps around.

: **dkde-calc eval 'f(x) = x^2 - 3x + 2' 'f(4)'** defines a function and uses it (6).

: **dkde-calc steps '2x+3=11'** writes the solution as numbered lines (subtract 3, divide by 2).

: **dkde-calc render lesson.toml --each --size 800x600 -o /tmp/fig.png** (replace **lesson.toml**) writes **/tmp/fig-1.png**, **/tmp/fig-2.png** …, replacing files of those names.

: **dkde-calc check-lessons ~/.local/share/dkde/learn** checks your own lessons and prints **N lessons, M problems**.

# DIAGNOSTICS
Errors are shown under the display, and the part of the entry where the problem is gets selected.

Something is missing or out of place here
: The entry is not a valid expression from the selected place on.

Unknown name: NAME
: A function that does not exist (letters without values are simplified instead).

Cannot divide by zero; The result is undefined
: Division by zero; a function outside its domain, such as the square root or logarithm of a negative number.

The number is too large
: A result over about 40,000 digits, or a factorial over 3000!.

No real solution was found
: The equation has no real solution (between −10,000,000 and 10,000,000).

Programmer mode works with whole numbers
: A fraction in programmer mode.

Syntax, UnknownName, WrongArguments, Domain, DivideByZero (**eval** only)
: The error name of **eval**, printed after the entry on standard error: the entry is not a valid expression, uses a name that does not exist, gives a function the wrong number of arguments, is outside a function's domain, or divides by zero. The window shows the same causes as sentences. Other names come from the engine's error set; they are printed as they are. The exit status is 1.

Session opened. What was here before is saved as calc-state-before-open.dkcalc …
: Not an error: **Open Session…** replaced the current session after backing it up (see FILES).

The figure could not be saved. / The figure could not be read.
: **Save Figure…** could not write the file (folder not writable), or **Open Figure…** met a file that is not a figure in lesson format.

# LIMITATIONS
Equations are solved numerically for one unknown. Linear systems are solved exactly; nonlinear systems by Newton's method, which returns one root even when there are several. Complex solutions are given only for polynomial equations without real ones. Simplification combines numbers, like terms and powers; it does not expand products of sums or factor. **integral(f, x)** gives an antiderivative; **dsolve**, **taylor**, **laplace** and **ilaplace** cover the first differential equations, series and transforms (see dkde-calc-guide(7)). **log** is base 10 (Qalculate's is natural); use **ln** for natural logarithms. Exchange rates are as old as the last update, and the ECB's are daily, not live. Graphs are drawn in radians.

# DEFECTS
Noted for the maintainers. The Functions pane follows Qalculate's names, and the engine knows them all, including **average**, **variations**, **psi** and **productlog**.

# SECURITY AND PRIVACY
The calculator reads and writes only its own settings, state and cache files, and files you choose in dialogs or name on the command line. The network is used only when you ask for new exchange rates (see CURRENCIES), and only to the three sources named there. Session files (**.dkcalc**), the state file and exports contain every calculation in the history; do not share them if the entries are private. The files are written by replacing them whole (a temporary file is renamed over the old one), so a crash does not leave half a file. Whether the state file is private to its owner was not verified; it is not made so explicitly, and calc.toml is not specially protected.

# SEE ALSO
calc.toml(5), dkde-calc-guide(7), dkde-calendar(1), dkde-help(1)

# AUTHOR
DKDE contributors.

# LICENSE
GPL-2.0-or-later. The version 2 text is in the LICENSE file of the source code.

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-calc 0.3.9-rc33.
