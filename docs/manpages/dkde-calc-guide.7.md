% DKDE-CALC-GUIDE(7) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-calc-guide - how to use the DKDE calculator: numbers, the order of operations, functions, equations, formulas, calculus, complex numbers, matrices, statistics, units, currencies and the programmer mode

# DESCRIPTION
This guide explains what you can type into dkde-calc(1) and how it is worked out. Everything here can also be done with the keys; the keys only type text into the entry. **Enter** (or the blue **⏎** key) works the entry out; **=** is something you type, for equations.

# NUMBERS
**12**, **3.75**, **.5**, **1.5e3** (1500), **2e-4** (0.0002; write the exponent's minus as a hyphen: with the true minus sign **−** the entry is read as 2e − 4)
: Decimal numbers. They are read exactly: **0.1** is one tenth, not the nearest binary fraction, so **0.1 + 0.2** is exactly **0.3**.

**0x1F**, **0b1011**, **0o17**
: Whole numbers in hexadecimal, binary and octal, in any mode.

Exact and approximate
: The calculator works with fractions of whole numbers of any size: **1/3** stays one third, **1/3 × 3** is **1**, **2^200** has all 61 digits. A result that cannot be a fraction (**√2**, **sin(1)**, **ln 5**, anything with π) is worked out to about 70 significant digits and shown after **≈**, to as many decimals as **View ▸ Decimal Places** allows (up to 30). The elementary functions (**sin**, **ln**, **exp**, **√**, **atan**, the hyperbolic ones and their inverses), π, e and powers all keep that precision through further arithmetic, so **√2 × √2** is 2 and **sin(1)² + cos(1)²** is 1. The special functions (**gamma**, **erf**, **zeta** and similar) have about 15 digits. A fraction that is shown as a decimal also shows as a fraction above the display: **0.1428571429** **(= 1/7)**.

Digit grouping
: Results group thousands with a narrow space (**1 234 567**). You can type such a result back in: the spaces are ignored.

# THE ORDER OF OPERATIONS
Operations are done in this order, from the first (binding most tightly) to the last. Operations on the same line are done from left to right, except powers, which are done from right to left.

| Order | Operations | Examples |
|---|---|---|
| 1 | brackets **( )**, absolute value **\|x\|** | (2 + 3) × 4 = 20 |
| 2 | functions **sin(…)**, **√**, **∛** | √9 + 1 = 4 |
| 3 | after a number: factorial **!**, percent **%**, squares and cubes **²** **³** | 3! = 6, 3² = 9 |
| 4 | powers **^** (right to left) | 2^3^2 = 2^9 = 512 |
| 5 | sign **−x**, bitwise **~**, logical **not** **!** | −2^2 = −4, (−2)^2 = 4, not 0 = 1 |
| 6 | multiplication **×** **·** **\***, division **÷** **/**, **mod**, and multiplication without a sign (**2π**, **3x**, **2(1 + 1)**) | 10 − 6 ÷ 2 = 7 |
| 7 | addition **+**, subtraction **−** | 10 − 2 − 1 = 7 |
| 8 | shifts **<<** **>>** | 1 << 2 + 1 = 8 |
| 9 | bitwise **&**, then **xor**, then **\|** | 6 & 3 = 2 |
| 10 | logical **or** **\|\|**, then logical **and** **&&** | 4 and 2 = 1, 2 or 0 = 1 |

Things to know:

- **−2^2** is **−4**: the power comes first, then the sign. Write **(−2)^2** for 4.
- **2^3^2** is **2^(3^2)** = 512, as in mathematics.
- **6 ÷ 2(1 + 2)** is **1**: as in Qalculate, multiplication without a sign binds tighter than division, so the divisor is 2(1 + 2) = 6. Write **6 ÷ 2 × (1 + 2)** (with a sign) for 9. A space before the bracket ends the divisor when the slash has no spaces around it: **1/2 (3)** is 1.5, but **1 / 2 (3)** is 1/6.
- **and**, **or** and **not** are logical, as in Qalculate: **not 0** is 1, **not 5** is 0, **4 and 2** is 1, **2 or 0** is 1; **&&**, **\|\|** and **!** mean the same, and **true** and **false** are 1 and 0. For the bits of whole numbers use **&**, **\|**, **~** and **xor** (**6 & 3** is 2); Programmer mode reads the words **and**, **or**, **not** as bitwise.
- A missing multiplication sign needs the two parts to touch: **2π** and **2(3)** multiply, but **2 3** is an error.
- **ab** is one name ("ab"), not a × b. Write **a·b** (or **a b** inside a formula's fields). Greek letters are always single letters: **πr** is π × r.

# PERCENT
**50%**
: 0.5: a number followed by % is divided by 100.

**200 × 15%**
: 30: fifteen percent of 200.

**50 + 10%**, **50 − 10%**
: 55 and 45: a percentage added to or taken from a number is that percentage of the number, as on a desk calculator.

**x % y**
: Not modulo. Use **mod** for the remainder: **17 mod 5** = 2.

# CONSTANTS
| Name | Value |
|---|---|
| **π**, **pi** | 3.14159265358979… |
| **e** | 2.71828182845904… (Euler's number) |
| **τ**, **tau** | 2π |
| **φ**, **phi** | 1.61803398874989… (the golden ratio) |
| **ans** | the last result |
| **i** | the imaginary unit (see COMPLEX NUMBERS AND MATRICES) |

**e** is a constant only on its own: **2e3** is 2000, but **2e** is 2 × e.

# FUNCTIONS
Arguments are separated by commas: **gcd(12, 18)**.

Trigonometry
: **sin**, **cos**, **tan**, **sec**, **csc**, **cot**, and the inverses **asin**, **acos**, **atan**, **atan2(y, x)**. Angles are in the unit chosen with **Deg**, **Rad** or **Grad** (or in **View**). In degrees, **sin**, **cos** and **tan** of multiples of 30° and 45° are exact: **sin(30)** is 0.5, **tan(45)** is 1.

Hyperbolic
: **sinh**, **cosh**, **tanh**, **asinh**, **acosh**, **atanh**.

Powers and roots
: **x^y**, **x²**, **x³**, **√x**, **sqrt(x)**, **∛x**, **cbrt(x)**, **root(x, n)**, **pow(x, y)**, **exp(x)**. Roots that come out whole stay exact: **√49** = 7, **8^(1/3)** = 2, **root(−27, 3)** = −3.

Logarithms
: **ln** (natural), **log** and **log10** (base 10), **log2**, **log(x, b)** (base b). **log(8, 2)** is exactly 3.

Rounding and parts
: **abs**, **floor**, **ceil**, **round** (halves away from zero), **trunc**, **frac** (the part after the point), **sign**.

Whole numbers
: **n!** and **fact(n)**, **gcd**, **lcm** (any number of arguments), **nCr(n, r)** (combinations), **nPr(n, r)** (arrangements), **mod(a, b)** or **a mod b** (the remainder, with the sign of b: −1 mod 3 = 2).

Lists
: **min**, **max**, **sum**, **mean** (or **avg**), **median**, **stdev** (sample standard deviation), **var** (sample variance): **mean(2, 4, 9)** = 5. See STATISTICS for the rest.

Special functions
: **gamma**, **beta**, **digamma**, **erf**, **erfc**, **erfinv**, **zeta**, **lambertw**, **igamma**, **betainc**, **sinc**, **sigmoid**, and the reciprocal and inverse hyperbolic functions (**sec**, **csch**, **asech** …).

Number theory
: **isprime**, **nextprime**, **prevprime**, **nthprime**, **primepi**, **totient**, **fibonacci**, **factorial2**, **hyperfactorial**, **superfactorial**, **derangements**, **bernoulli**, **numerator**, **denominator**.

Distributions
: Density or probability, cumulative distribution and inverse for about 20 distributions: **normdist**, **binomdist**, **poisson**, **expondist**, **chisqdist**, **tdist**, **fdist**, **gammadist**, **betadist**, **weibulldist**, **logistic**, **pareto**, **rayleigh** and others, with inverses such as **normdistinv**, **tdistinv** and **chisqdistinv**.

Money
: The functions of a spreadsheet: **pv**, **fv**, **pmt**, **nper**, **rate**, **ipmt**, **ppmt**, **effect**, **nominal**, **sln**, **syd**, **dollarfr**, **dollarde**.

Random
: **rand()**: a number between 0 and 1.

# COMPARISONS AND SEQUENCES
**<**, **>**, **<=**, **>=**, **!=** (also **≤**, **≥**, **≠**) compare two values and answer **true** or **false**; **and**, **or**, **xor** and **not** combine them: **5 > 3 and 2 ≠ 3** is true. Numbers that are exact are compared exactly (**0.1 + 0.2 = 0.3** is true), others to about 12 digits.

Entries can follow each other, separated by **;**: **x = 5; x × 2** is 10, **f(x) = x²; f(3)** is 9. The answer is the last one's. (Several equations in a row, **x + y = 5; x − y = 1**, are a system instead.)

**solve(x² = 4, x)** (or **solve(x² − 4)**) solves an equation, and **simplify(2x + 3x)** tidies an expression: the same as typing them without the word.

**round(x, n)** rounds to n decimals (**round(2.567, 2)** is 2.57; a negative n rounds tens, hundreds: **round(1234.5, −2)** is 1200). **n!!** is the double factorial (**7!!** is 105). **20% of 50** is 10.

# VARIABLES
**x = 5**
: Stores 5 in x. Variables keep their values between runs; the History pane lists them, with a button to forget each.

**x = x + 1**
: Sets x to 6 (x already has a value).

**ans**
: The last result: **ans × 2**. An entry that starts with an operator (**+**, **×**, **÷**, **^** and so on) goes on from it: **+ 3** is **ans + 3**, as on a TI. A leading **−** stays a minus sign.

Names start with a letter and go on with letters, digits and **_**: **x**, **total**, **v0**, **rate_2**. A Greek letter is a name by itself, with digits after it: **θ**, **θ1**.

Styled letters from mathematics (𝑥, 𝐅, 𝒜, 𝔸, 𝛼, ℝ …) and subscript digits (x₁) are read as plain letters and digits, so pasted formulas work: **𝐹 = 𝑚𝑎** is F = m·a.

# FUNCTIONS OF YOUR OWN
**f(x) = x² − 3x + 2**
: Defines f. Then **f(4)** is 6, and **f** can be used anywhere, plotted (type **f** in the Graph pane) and differentiated.

**area(w, h) = w·h**
: Several arguments.

A definition may use variables and other functions; it is kept between runs.

# EQUATIONS
An entry with **=** whose left side is not a plain name to store is an equation, solved for its one unknown.

**2x + 3 = 11**
: x = 4

**x² − 5x + 6 = 0**
: x = 2;  x = 3 (all real solutions between −10,000,000 and 10,000,000 are listed)

**x² = 2**
: x ≈ −1.4142135624;  x ≈ 1.4142135624

**cos(x) = x** (in radians)
: x ≈ 0.7390851332

**2 + 2 = 4**
: true

Solutions are found numerically, then checked: a solution that is a simple fraction is given exactly (**3x = 1** gives x = 1/3, shown as 0.3333333333 with **(= 1/3)**).

An equation without real solutions says so. When it is a polynomial in the unknown, its complex solutions are given instead (i is √−1): **x² = −1** gives x = i; x = −i, and **9² = a² + 6²×8** (where a² would be −207) gives a = ±14.3874945699i.

When the two sides are equal over a whole stretch, the stretches are given (**abs(x) = x** gives x ≥ 0, **floor(x) = 3** gives 3 ≤ x < 4), with the single solutions outside them; at most four, those nearest 0, then **(and there are more)**. The search looks closely between −200 and 200 and more coarsely out to a thousand million, so a narrow stretch far out can be missed.

When an equation has more than one unknown, it is simplified as far as it goes instead: **E = 4·v²/2** gives **E = 2v²**.

# SIMPLIFYING
An expression with letters that have no value is tidied rather than refused:

- numbers are worked out: **4·v²/2** is **2v²**;
- like terms are added: **2a + 3a** is **5a**, **x − x** is **0**;
- powers of the same thing are combined: **x²·x** is **x³**, **x/x** is **1**;
- a number times a bracket is multiplied out: **2(x + 1)** is **2x + 2**;
- π, e, τ and φ stay as letters: **π·3²** is **9π**.

Products of brackets are not multiplied out and nothing is factored: this is tidying, not computer algebra.

# FORMULAS
The Formulas pane (**Ctrl+Shift+F**) has about 140 formulas, grouped by subject and searchable. Pick one: it goes into the entry, and each of its letters gets a field, described ("radius", "rate (% a year)"). Constants such as g are filled in already.

- Fill in all but one letter and press **Enter**: the empty one is worked out. **A = π·r²** with r = 3 gives **A = 9π ≈ 28.2743338823**; with A = 50 instead, r ≈ ±3.9894228040.
- Leave several empty: the formula is simplified with the values you gave.
- Fill in all of them: the calculator says whether the formula holds (true or false).

A formula in the entry is always solved; it never stores a variable. **Save Entry as Formula** keeps the equation in the entry among My Formulas.

# CALCULUS
**diff(f, x)**
: The derivative of f by x, as a formula: **diff(x³ + 2x, x)** is **3x² + 2**; **diff(sin(x), x)** is **cos(x)**. Functions of your own are differentiated through their definitions.

**diff(f, x, n)**, **diff(f, x, n, a)**
: The n-th derivative, and its value at x = a (as in Qalculate): **diff(x³, x, 2)** is **6x**, **diff(x³, x, 1, 2)** is 12.

**integral(f, x, a, b)**
: The definite integral from a to b, worked out numerically to about 12 digits (exact when it is a simple fraction): **integral(x², x, 0, 3)** is 9; **integral(sin(x), x, 0, π)** is 2.

**limit(f, x, a)**
: The limit as x goes to a, from both sides: **limit(sin(x)/x, x, 0)** is 1. **a** may be **inf** (or **∞**) or **−inf**: **limit((1 + 1/n)^n, n, inf)** is e.

**integral(f, x)** (or **integrate(f)**) gives an antiderivative plus **C**: **integral(x², x)** is **x³/3 + C**, **integral(x·sin(x), x)** is **−x·cos(x) + sin(x) + C**. It knows powers, sums and constant multiples, **exp**, **sin**, **cos**, **tan**, **ln**, **sqrt**, **atan**, **asin**, **acos** of a linear argument, integration by parts for a polynomial times one of those, and rational functions with distinct rational roots (partial fractions) or of the form 1/(x² + c) and x/(x² + c). Every answer is checked by differentiating it; when no closed form is found the entry is refused. Show Work (**Ctrl+L**) writes the steps.

**taylor(f, x, a, n)**

: The Taylor series of f about x = a up to the power n (a defaults to 0, n to 5), with the **O(…)** remainder: **taylor(sin(x), x, 0, 3)** is **x − x³/6 + O(x⁴)**; **taylor(ln(x), x, 1, 3)** is **(x − 1) − (x − 1)²/2 + (x − 1)³/3 + O((x − 1)⁴)**. A quotient is expanded term by term, so a pole gives a Laurent series. **limit(f, x, a)** now tries the same series first and gives exact answers such as **limit((1 − cos(x))/x², x, 0)** = 1/2 before falling back to the numeric estimate.

**laplace(f, t)**, **ilaplace(F, s)**

: The Laplace transform and its inverse, exact. **laplace** takes sums of **c·tⁿ·e^(at)** times **1**, **sin(bt)**, **cos(bt)**, **sinh(bt)** or **cosh(bt)**: **laplace(t·exp(t), t)** is **1/(s − 1)²**, **laplace(exp(-t)·sin(2t), t)** is **2/(s² + 2s + 5)**. **ilaplace** takes a rational function of s whose denominator factors into **(s − a)^k** and quadratics, by partial fractions: **ilaplace(1/(s·(s+1)), s)** is **1 − e^(−t)**, **ilaplace((s+3)/(s²+2s+5), s)** is **e^(−t)·(cos(2t) + sin(2t))**. Anything else is refused.

**dsolve(equation, conditions…)**

: Solves an ordinary differential equation for y(x), exactly. Write primes as **y'** and **y''**. First order, **a·y' + b·y = f(x)** with f a polynomial: **dsolve(y' = 2y)** is **y = C·e^(2x)**, **dsolve(y' = y + x)** is **y = C·e^x − x − 1**; one condition such as **y(0) = 5** fixes C. Second order with constant coefficients and a constant right side: **dsolve(y'' + 2y' + 5y = 0)** is **y = e^(−x)·(C1·cos(2x) + C2·sin(2x))**; the conditions **y(0) = 1, y'(0) = 0** fix C1 and C2.

**sum(f, k, m, n)**, **prod(f, k, m, n)**
: f added up, or multiplied together, for k = m, m + 1, … n, exactly: **sum(k², k, 1, 10)** is 385; **prod(k, k, 1, 5)** is 120.

In degrees, derivatives of trigonometric functions carry the factor π/180 (the rate per degree). Use **Rad** for the usual textbook results.

# SYSTEMS OF EQUATIONS
Several equations at once, separated by **;**: **x + y = 5; x − y = 1** gives **x = 3;  y = 2**. Linear systems are solved exactly (fractions stay fractions). A nonlinear system is solved by Newton's method and shows **≈**; it gives one root even when there are several. **multisolve** takes the same equations as a list.

# COMPLEX NUMBERS AND MATRICES
**i** is the imaginary unit. Complex numbers stay exact while their parts are fractions: **i·i** is **−1**, **(1 + i)²** is **2i**. A result the real numbers refuse is tried among the complex ones: **sqrt(−4)** is **2i**. The principal branches are used, as in Qalculate. **re**, **im**, **conj**, **polar** and **cis** take them apart and put them together.

A matrix is written with commas between the entries of a row and **;** between rows: **[1, 2; 3, 4]**. A vector is one row or one column. They can be stored (**M = [1, 2; 3, 4]**) and are kept between runs.

| Typed | Result |
|---|---|
| **[1,2;3,4] × [5,6;7,8]** | [19, 22; 43, 50] |
| **[1,2;3,4]^2** | [7, 10; 15, 22] |
| **det(M)**, **inv(M)**, **adj(M)**, **transpose(M)** | determinant, inverse, adjugate, transpose |
| **rk(M)**, **rref(M)**, **trace(M)**, **permanent(M)** | rank, reduced row echelon form, trace, permanent |
| **dot(u, v)**, **cross(u, v)**, **norm(v)** | scalar product, vector product, length |
| **identity(n)**, **lsolve(A, b)** | the identity matrix, the solution of A·x = b |
| **charpoly(M)** | the coefficients of det(λI − M), highest power first |
| **eigenvalues(M)**, **eigenvectors(M)** | the eigenvalues (a column) and an eigenvector for each (the columns) |
| **nullspace(M)** | the vectors that M sends to zero, as columns |
| **luL(M)**, **luU(M)** | L and U with M = L·U (no row swaps) |
| **qrQ(M)**, **qrR(M)** | Q and R with M = Q·R |
| **cholesky(M)** | L with M = L·Lᵀ for a symmetric positive-definite M |

The characteristic polynomial is worked out exactly, so rational eigenvalues, square roots and complex pairs come out exactly (**eigenvalues([2,1;1,2])** is 1 and 3, **eigenvalues([0,−1;1,0])** is −i and i); the eigenvectors of a rational eigenvalue are exact too.

# STATISTICS
These take a list of numbers or a matrix: **mean**, **median**, **mode**, **geomean**, **harmmean**, **trimmean**, **winsormean**, **weighmean**, **rms**, **range**, **iqr**, **mad**, **meandev**, **stdev**, **var**, **poolvar**, **stderr**, **skew**, **sumsq**, **cumsum**, **sort**, **rank**, **zscore**, **decile**, **quartile**, **percentile** (nine methods), and for pairs of lists **cov**, **covar**, **pearson** and **spearman**.

Regressions, tests and intervals take lists (vectors) and give a row of results:

| Typed | Result |
|---|---|
| **linreg(x, y)** | [a, b, r²] for y = a·x + b |
| **quadreg(x, y)** | [a, b, c, r²] for y = a·x² + b·x + c |
| **expreg(x, y)** | [a, b, r²] for y = a·bˣ |
| **powreg(x, y)** | [a, b, r²] for y = a·xᵇ |
| **logreg(x, y)** | [a, b, r²] for y = a + b·ln x |
| **ttest(list, mean)** | [t, degrees of freedom, p] (two-sided), one sample against a mean |
| **ttest2(list1, list2)** | the same for two samples (Welch's test) |
| **tinterval(list, level)** | the confidence interval of the mean, **tinterval(data, 0.95)** |
| **zinterval(list, σ, level)** | the same when the standard deviation is known |
| **chisqtest(observed, expected)** | [χ², degrees of freedom, p] |
| **anova(list1, list2, …)** | [F, df between, df within, p] (one-way) |

The r² of the exponential, power and logarithmic fits is that of the straight line fitted to the transformed data, as on a graphing calculator.

# SHOWING AN ANSWER ANOTHER WAY
**EXPRESSION to KIND** works the expression out and writes the answer as KIND; the entry itself is not changed.

| KIND | Example | Shows |
|---|---|---|
| **fraction**, **mixed**, **decimal** | **0.75 to fraction** | 3/4 |
| **hex**, **bin**, **oct**, **dec**, **base N** | **255 to hex** | 0xFF |
| **roman** | **2024 to roman** | MMXXIV |
| **factors** | **360 to factors** | 2³ × 3² × 5 |
| **percent** | **0.25 to percent** | 25% |
| **sexagesimal** | **12.5 to sexagesimal** | 12°30′0″ |
| **time** (seconds) | **3725 to time** | 1:02:05 |
| **scientific**, **engineering** | **12345 to scientific** | the answer in scientific notation |

# EXACT FORMS
Results that are not fractions are also given in exact form, above the decimals: **√8** is **2√2**, **sin(45)** is **√2/2**, **tan(75)** is **2 + √3**, **π/4 × 4** is **π**, **(1 + √5)/2** is the golden ratio, **e²** stays **e²**. The entry shows the decimals (so you can go on calculating) and the line above shows **(= 2√2)**.

The exact forms are sums of terms like **c·πᵃ·eᵇ·√r** with a fraction c. They are kept through **+**, **−**, **×**, whole powers and division (by a single term, or by two terms such as **1 + √2**, which is rationalized). Sines, cosines and tangents are exact for multiples of 15° (π/12), in degrees, radians or gradians, and so are **asin**, **acos** and **atan** of those values: **asin(√3/2)** is **60**. Entries with other values (**sin(1)**, **ln 2**, **√** of a sum) are worked out as decimals.

# ALGEBRA
**expand((x + 1)³)** is **x³ + 3x² + 3x + 1**; **expand((x + y)²)** is **x² + 2xy + y²**.

**factor(x² − 5x + 6)** is **(x − 2)(x − 3)**. Polynomials in one letter are factored over the rationals by their rational roots (and **x⁴ + bx² + c**); **factor(x³ − 5x² + 3x + 9)** is **(x + 1)(x − 3)²**. With several letters the common number and powers are taken out: **2x²y + 2xy²** is **2xy(x + y)**.

**simplify((x² − 4)/(x − 2))** is **x + 2**: common factors of a fraction of polynomials cancel.

Equations that are polynomials in one letter are solved exactly: **x² = 2** gives **x = −√2 ≈ −1.4142135624; x = √2 ≈ 1.4142135624**, **x² − x − 1 = 0** gives **(1 − √5)/2** and **(1 + √5)/2**, **x² + x + 1 = 0** gives **−1/2 − (√3/2)i** and **−1/2 + (√3/2)i**. A cubic or higher polynomial with no rational roots is solved as decimals.

# SHOWING YOUR WORK
**View ▸ Show Work** (**Ctrl+L**) writes out how an answer is reached, as you would do it with pencil and paper. Work out an entry with the pane open, or press **Show steps for the entry**.

**2 + 3 × (4 − 1)²**: the brackets first (4 − 1 = 3), then the power (3² = 9, written as 3 × 3), then the multiplication, then the addition, one operation on each line. Fractions are put over a common denominator (**1/2 + 1/3** becomes **3/6 + 2/6**, then **5/6**); dividing by a fraction is multiplying by its reciprocal.

**2x + 3 = 11**: subtract 3 from both sides, then divide both sides by 2. Letters on both sides are collected on the left and constants on the right, and a result such as **0 = 2** says that no value works.

**6x² − 7x − 3 = 0**: multiply a and c, find the two numbers that multiply to ac and add to b, split the middle term, group in pairs, take out what each pair shares, take out the common bracket, and set each factor to zero. A square (**x² = 72**) takes the square root with the root simplified (√72 = √(36 × 2) = 6√2); anything else uses the quadratic formula, with the discriminant worked out and, when it is negative, the complex roots.

**(x + 2)(x + 3)**, **(x + y)²**: every term of one bracket times every term of the other, then each product, then like terms. **factor(x³ − 5x² + 3x + 9)**: try the possible roots, divide, then factor what is left (a pattern, or two numbers). **diff(x³ − 4x, x)**: the sum rule, then the rule for each term, then the terms put together. **x + y = 5; x − y = 1**: add or subtract the equations to remove a letter, divide, put the value back, and check in the other equation.

# UNCERTAINTY
**5 ± 0.1** (or **5 +/- 0.1**) is a measured value with an error. The error is carried through the arithmetic as a lab report does it, for independent errors: errors add in quadrature for **+** and **−**, relative errors for **×** and **÷**, and a function f(x) has the error |f′(x)|·σ. **(5 ± 0.1) × (3 ± 0.2)** is **15.0 ± 1.0**, **sqrt(4 ± 0.2)** is **2.00 ± 0.05**, **circle(2 ± 0.1)** is **12.6 ± 1.3**. A result is written with its error to one significant figure (two when it starts with 1) and the value rounded to the same place. The entry shows the whole **12.3 ± 0.4**, so you can go on from it; **ans** is the value alone. **midpoint(u)**, **errorPart(u)**, **lowerEndpoint(u)** and **upperEndpoint(u)** take a value apart.

# MORE FUNCTIONS
Areas, volumes and surface areas: **circle(r)** (area), **circumference(r)**, **sphere(r)**, **sphere_sa(r)**, **cylinder(r, h)**, **cylinder_sa(r, h)**, **cone(r, h)**, **cone_sa(r, h)**, **cube(s)**, **cube_sa(s)**, **square(s)**, **square_perimeter(s)**, **rect(l, w)**, **rect_perimeter(l, w)**, **rectprism(l, w, h)**, **rectprism_sa(l, w, h)**, **triangle(base, height)**, **triangle_perimeter(a, b, c)**, **triangleprism**, **pyramid**, **tetrahedron**, **tetrahedron_sa**, **tetrahedron_height**, **sqpyramid**, **sqpyramid_sa**, **sqpyramid_height**, **parallelogram**, **parallelogram_perimeter**, **trapezoid(a, b, h)**; **g_duration** and **level_coupon** in finance.

**if(condition, a, b)** gives a when the condition holds (**if(x > 3, 1, 0)**); **xor(a, b)**; **shift(x, n)** (bits); **parallel(a, b, …)** (resistors in parallel); **multifactorial(n, k)** (7 ×× 2 is 105); **divisors(n)** and **primes(n)** (lists); **week(date)** and **yearday(date)**. Random numbers: **randuniform(a, b)**, **randbetween(a, b)**, **randnorm(mean, sd)**, **randexp(rate)**, **randrayleigh(σ)**, **randpoisson(λ)**.

# LESS COMMON FUNCTIONS AND ALIASES
Worked out in this version (each was tried): **hypot(a, b)**, **exp2(x)**, **exp10(x)**, **sqrtpi(x)**, **sgn(x)** (same as **sign**), **odd(n)**; the aliases **arcsin**, **arccos**, **arctan**, **arccot** (and **acot**), **avg**, **comb** and **binomial** (same as **nCr**), **perm** (same as **nPr**), **modinverse**; **modinv(a, m)** and **powmod(b, e, m)**; **stdevp** and **varp** (population standard deviation and variance); **heaviside**, **ramp**, **rectangular**, **kronecker**, **logit**, **probit**, **wblinv**, **gammainc** (lower incomplete gamma); bits: **popcount** (also **bitcount**), **bitlen**, **parity**, **nand**, **xnor**, **tobcd**, **frombcd**; matrices: **cofactor**, **hadamard** (element-wise product), **horzcat**, **elements**, **triple_product**; angle: **deftorad** and **radtodef** (default angle unit to and from radians); money: **compound**, **continuous**, **ispmt**, **zero_coupon**. The Functions pane (**Ctrl+Shift+Y**) is the full list, with the arguments of each; it follows Qalculate's names, and the engine knows them all (**average**, **variations**, **psi** and **productlog** are other names for **avg**, **perm**, **digamma** and **lambertw**).

# FROM THE COMMAND LINE
**dkde-calc eval** works entries out without a window, with the same language as this guide: **dkde-calc eval 'x = 3' 'x^2 + 1'** prints 3 and 10. Entries share one session (**ans**, variables, functions), so each one is a separate argument and must be quoted for the shell. **dkde-calc steps** prints the Show Work lines of one entry. See dkde-calc(1) for the options (**--rad**, **--grad**, **--decimals**, **--programmer**, **--base**, **--bits**, **--solve**) and the exit status. Date entries work: **today** is the date on this machine. Currency entries use the rates cached by the window.

# GEOMETRY AND LEARN
The Geometry pane (**Ctrl+Shift+G**) draws points, segments, lines, circles, polygons and angles; dragging a point updates every length, angle and area that depends on it, and a click on a measurement puts its number in the entry. The Learn view (**Ctrl+Shift+L**) steps through lessons that draw on it; dkde-calc(1) describes both.

# UNITS
An amount may carry units anywhere in an entry, not only in a conversion. Units combine with exact dimensional arithmetic: **5 ft + 3 in** is **5.25 ft**; **5 kg × 2 m/s²** is **10 N**; **10 m / 2 s** is **5 m/s**; **60 km/h × 2 h** is **120 km**. Adding amounts of different kinds (**5 m + 3 s**) is an error: "These units do not match". About 120 units are known, with SI and binary prefixes (**km**, **mA**, **GiB**) and some physical constants. Amounts are kept between runs like any other value.

**AMOUNT UNIT in UNIT**, **AMOUNT UNIT to UNIT**
: **5 km in mi**, **(2 + 3) kg to lb**, **100 °F to °C**, **3 nautical miles in km**, **8 GiB in GB**, **90° to rad**. Temperatures and angles convert correctly (a temperature is not a plain factor).

The Unit Conversion pane (**Ctrl+U**) lists the units by kind: length, area, volume, mass, temperature, time, speed, pressure, energy, power, data (decimal and binary prefixes), angle and fuel economy (including litres per 100 km).

# CURRENCIES
Money is one more kind of unit: **100 USD to EUR**, **0.5 BTC in USD**, **3 goldback to USD**. The codes of about 30 national currencies (the European Central Bank's list and the dollar), 20 crypto coins (BTC, ETH, XRP, SOL, LTC, XMR and others, and PAXG, one troy ounce of gold) and **GBK**, the Goldback, are known; names such as **dollars**, **euro**, **yen**, **bitcoin** and **goldbacks** work too.

The program never uses the network by itself. Choose **View ▸ Update Exchange Rates** (or **Update exchange rates** in the Currency pane, **Ctrl+K**) to fetch new rates: fiat from the European Central Bank (one rate each working day), crypto from CoinGecko, Goldbacks from goldback.com. The last rates are kept in a cache file and used offline, and an answer that used them shows where they came from and when. Before the first update, a currency conversion says that there are no rates yet. If goldback.com's page feed ever changes, the Goldback keeps its last rate and the other sources keep working.

A rate can also be set by hand. In the Currency pane choose the two currencies, type how many of the second one of the first is worth in **Manual rate**, and press **Set**: **1 EUR = 1.2 USD**. The manual rate is used instead of the fetched one, survives updates, and is marked **manual** under answers that use it. **Clear** removes the manual rate of the first currency. The dollar itself cannot be set; every other rate is stated in dollars.

# THE ENTRY
The entry is coloured as you type: numbers, functions, constants, variables, units and currencies, and operators each have their own colour; the bracket next to the cursor and its partner are bold, and a bracket without a partner is red and underlined. When an entry cannot be worked out, the part where the problem is gets selected.

**View ▸ Expanded Tape** (**Ctrl+T**) shows a scrollable tape of recent entries and answers above the entry. Click a line to use its result (it is inserted at the cursor if the entry is not empty).

**File ▸ Save Session…** and **Open Session…** write and read a **.dkcalc** file with the history, variables, functions, matrices, amounts, last result and memory. **Export Session…** writes the history, variables and functions as plain text or an HTML page, to share or print.

# DATES
A date can be typed in an entry as **yyyy-mm-dd** (four-digit year, two-digit month and day, Gregorian): **2026-12-25**. **today**, **tomorrow** and **yesterday** are dates too. A date is shown with its weekday: **2026-12-25 (Friday)**.

| Typed | Result |
|---|---|
| **today + 30 days**, **today − 2 weeks** | a date |
| **2026-11-14 + 3 months**, **today + 1 year** | a date; whole months and years are calendar months and years |
| **2026-12-25 − today** | a number of days (**41 d**) |
| **weekday(d)** | 1 (Monday) to 7 (Sunday) |
| **dayofyear(d)**, **weeknumber(d)** | day of the year; ISO 8601 week |
| **year(d)**, **month(d)**, **day(d)** | the parts of a date |
| **date(y, m, d)** | the date, or an error if it does not exist |
| **addmonths(d, n)**, **addyears(d, n)**, **adddays(d, n)** | a date moved by n |
| **days(a, b)** | the days from a to b |
| **daysinmonth(y, m)**, **isleapyear(y)** | the length of a month; 1 or 0 |

A day past the end of the month reached becomes its last day: **2026-01-31 + 1 month** is **2026-02-28** (Qalculate carries over into March instead). Two dates cannot be added, and a date cannot be multiplied. Dates in entries are Gregorian; the Date Calculation pane works in every calendar.

The Date Calculation pane (**Ctrl+E**) gives the time between two dates in years, months and days (and in days and weeks), or the date a number of years, months and days before or after another.

It works in any calendar dkde-calendar(1) shows: Julian, Gregorian, Fixed (13 months of 28 days), Rosquin (as 28 weeks, as 7 months of 4 weeks, or as 4 quarters of 7 weeks), Chinese, Hebrew, Coptic and Ethiopian. Choose the calendar at the top of the pane; dates are then written year-month-day in its own numbering (**5787-3-1** is Kislev 1, 5787 in the Hebrew calendar), and each date is described under its field, with its Gregorian date. The calendar button picks a Gregorian day and writes it in the chosen calendar. Changing the calendar rewrites the dates in it, keeping the same days.

Years and months are counted in the chosen calendar, so "one year later" in the Hebrew or Chinese calendar is the same month and day of the next year there, whatever the number of days. A day that does not exist in the month reached (31 February, a Leap Day in a common year) becomes the month's last day. In the Rosquin calendar, the inter-calendar days, which belong to no month, count from the page they are shown with.

# PROGRAMMER MODE
**Alt+3** works with whole numbers of 8, 16, 32 or 64 bits (byte, word, dword, qword), negative numbers in two's complement. The base buttons choose how numbers are typed and shown; all four bases are shown under the display, and the bits under them (click a bit to flip it).

| Typed | Meaning |
|---|---|
| **and**, **&** | bitwise and |
| **or**, **\|** | bitwise or |
| **xor** | bitwise exclusive or |
| **not**, **~** | bitwise not |
| **&&**, **\|\|**, **!** | logical and, or, not (1 or 0) |
| **<<**, **>>** | shift left, right |
| **rol(x)**, **ror(x)**, **rol(x, n)** | rotate within the word |
| **/** | whole-number division (towards zero) |
| **mod** | remainder |

In hexadecimal, **A**–**F** are digits: **FF + 1** is 100. Results that do not fit the word wrap around, as in a processor: in a byte, **255** is −1.

# THE GRAPH
A row of the graph may also be a polar or a parametric curve, drawn for t from 0 to 2π (with the angle unit radians). **r = 1 + cos(t)** is a polar curve (the angle may be called **t**, **θ** or **theta**; **r(θ) = θ** works too); **(cos(3t), sin(2t))** is a parametric one, x and y each a function of **t**. The view is fitted to the curve with the same scale on both axes, so circles look round. They can be typed into the entry while the Graph pane is open, like functions of x.

With the Graph pane open, an entry that is a function of x is drawn instead of worked out: **sin(x)**, **y = 2x + 1**, **f** (a function of your own with one argument), or several separated by **;**: **sin(x); cos(x); x²/10**. Each goes in the next free row (six at most); one already drawn is not added twice.

Each row of the Graph pane is a function of x: **x²/4 − 1**, **sin(x)**, **f** (a function of your own), **diff(x³, x)** (a derivative). Up to six are drawn together. Points where a curve crosses zero, and where two curves cross, are marked; point at one to read it. Graphs use radians.

**Plot** (scientific keypad) draws the entry; a formula's **Graph** button draws it with the formula's letters on the axes. Either fits the view to the curve. **Scale…** sets the ranges by hand (x from, to; y from, to), fits the vertical range to all the curves, or puts both axes on the same scale so that circles look round.

# SEE ALSO
dkde-calc(1), calc.toml(5), dkde-calendar(1), dkde-help(1)

# VERSION
This guide describes dkde-calc 0.3.9-rc32.
