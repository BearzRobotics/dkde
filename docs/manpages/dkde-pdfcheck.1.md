% DKDE-PDFCHECK(1) Version 0.3.9-rc31 | DKDE Manual
% dkde
% 2026

# NAME
dkde-pdfcheck - draw many PDF files without a display and report what the renderer could not draw (PDF rendering test, corpus check)

# SYNOPSIS
dkde-pdfcheck [-h | --help] [-V | --version]

dkde-pdfcheck [OPTIONS] PATH...

dkde-pdfcheck [--pages N] [--scale S] [--max-mb N] [--out DIR] [--report FILE] [--trail FILE [--resume]] [--shard I/N] [-v] PATH...

# DESCRIPTION
dkde-pdfcheck is a developer tool for finding gaps in DKDE's PDF renderer (the pdfrender library that dkde-pdf and dkde-view use). It opens each PDF named by the operands, or found in the folders named, draws the first pages onto an off-screen picture and counts the **events** the renderer noted for features it left out or only approximated: unsupported shadings, undecodable images, soft masks, fonts without Unicode mapping and so on. It writes one JSON line per file and, when it ends, a summary and a table that ranks the events by the number of files affected, so that a large collection can be used to decide what to implement next.

It needs no display, no window system and no GTK. It is not a validator: a file with no events can still be wrong and one with events may look fine, and only whether the **renderer** reports a gap is measured. Nothing is changed in the PDFs.

The renderer runs inside this process (not in the sandboxed page helper that dkde-pdf uses). A renderer crash therefore kills dkde-pdfcheck. To make a long run survivable, each file is recorded in a **trail** file before it is drawn: after a crash the last **BEGIN** line without an **END** names the file responsible, and **--resume** continues past it.

```text
  PATH... --> walk (sorted) --> shard filter --> resume filter --> size filter
                                                                       |
        +--------- trail: BEGIN path -------------------------------<--+
        v
  open -> draw pages 1..N -> notes (events) --> report: 1 JSON line per file
        |                                          trail: END path
        +--> --out DIR/<n>-<file>-p<k>.png         summary + table -> stderr
```

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
Operands are file names and are never interpreted as shell text.
Options that take a value take it from the **next** argument.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

--pages N
: Draw at most the first N pages of each file. **0** draws all pages. N is a non-negative decimal integer. Default: 3.

--scale S
: Points-to-pixels factor, a decimal number. 1.0 is 72 pixels per inch (a US Letter page becomes 612 by 792 pixels). Each page is additionally limited to 3000 pixels on its longer side, so a large scale is lowered per page. Values of zero or below are not validated and their behaviour is not verified. Default: 1.0.

--max-mb N
: Skip files larger than N MiB (N times 1048576 bytes), measured without reading the file. 0 means no limit. Skipped files are counted in the summary but have no report line. Default: 0.

--out DIR
: Also save every drawn page as a PNG. Files are named **DIR/NUMBER-FILENAME-pPAGE.png**, where NUMBER is the file's position in this run (1 for the first file checked, so equal file names in different folders do not collide), FILENAME is the PDF's base name and PAGE counts from 1. DIR is created (with parents) if missing; a failure to create it is not reported. A path that already exists as a symbolic link is never written through. Existing files are overwritten. Default: no pictures.

--report FILE
: Write the JSON lines to FILE instead of standard output. FILE is **appended to** (created if missing, mode 0644), never truncated: remove it first for a fresh report. If it cannot be opened, **cannot write FILE** is printed and the program ends without processing anything (status 1).

--trail FILE
: Record progress in FILE (appended, created mode 0644): **BEGIN TAB PATH** before a file is drawn and **END TAB PATH** after its report line is written.

--resume
: With **--trail**, first read the trail and skip every file that already has a **BEGIN** line, including one that never got an **END** (the file that crashed the previous run). Paths are compared as the exact strings given and found, so use the same operands as before. For each unfinished file it prints **previous run did not finish: PATH** to standard error. Without **--trail** it has no effect.

--shard I/N
: Take only every Nth file, starting at the Ith (0-based, I less than N), counted over the sorted list of all candidate files, to run N copies side by side with the same operands (for example **--shard 0/4** to **--shard 3/4**). Give each copy its own **--report** and **--trail** files. N of 0, or I not less than N, is a usage error.

-v
: Log every renderer event as it happens, at warning level, together with the page number. Same as the environment variable **DKDE_PDF_LOG**.

# OPERANDS
PATH...
: One or more PDF files or folders. A **file** is checked whatever its name (it must be a regular file; a path that does not exist is ignored silently). A **folder** is searched recursively, in sorted order, so a run is repeatable and sharding splits the same way each time; only names ending in **.pdf** (any case) are checked; names beginning with a dot are skipped; symbolic links to folders found inside a folder are not followed (links to files are). A folder given as an operand is followed even if it is itself a link. Nesting deeper than 64 folders is not searched. At least one PATH is required.

The format **--option=value** is refused: **--pages=5** prints "unknown option '--pages=5'" and exits with status 2. Write **--pages 5**.

# OUTPUT
**Standard output** receives the report (unless **--report** is given): one JSON object per line, written after each file:

```text
{"path":"a/b.pdf","bytes":120345,"pages":12,"drawn":3,"ms":84,
 "error":null,"notes":{"omit-soft_mask":2}}
```

(Shown wrapped here; the real line has no line break inside.)

| Field | Type | Meaning |
|---|---|---|
| path | string | The path as found (operand joined with the folder entries) |
| bytes | number | File size; 0 if it could not be opened |
| pages | number | Page count of the document; 0 if it could not be opened |
| drawn | number | Pages drawn without the renderer returning an error |
| ms | number | Wall-clock milliseconds for the file |
| error | string or null | The name of the first error (for example an open error name, or **NoPages**), else null |
| notes | object | Event name to count, for this file |

Strings are JSON-escaped for quotes, backslashes and control characters; other bytes are written as they are, so a non-UTF-8 file name gives a line that is not valid UTF-8. Line order is the sorted walk order. The fields above are the current format and have no version number.

Event names starting with **omit-** are what the PDF library says a page uses that the renderer leaves out (**omit-shading**, **omit-undecodable**, **omit-bad_function**, **omit-too_deep**, **omit-work-limit**) or only approximates (for example **omit-soft_mask** or **omit-no_unicode**, text that cannot be searched). **encrypted-opened** means an encrypted file opened with the empty password and was drawn. **page-size-bad** means a page's size was not a usable positive number below 100000 points and the page was skipped. Other names come from the renderer and may change with it.

**Standard error** receives, at the end, a summary line and two tables:

```text
N files (S skipped), P pages drawn, F failed, W with unsupported features, T s

what was not drawn, by number of files:
  event                                 files    events
  omit-soft_mask                           17        40

errors:
  <error name>                              2
```

The event table is sorted by the number of files affected; the second table lists open or draw errors by name with the number of files. The **previous run did not finish** and **unknown option** messages and, with **-v**, the event log (through the DKDE logger) also go to standard error. Nothing is written to standard output other than the report.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | The program ran to the end. This includes runs in which some or all files failed to draw and runs that found no files. |
| 2 | A bad command line: an unknown option (for example **--bogus** or **--pages=5**), a missing value, a missing PATH, or a bad number or **--shard** value. The usage text is printed to standard error. **-h**, **-V** exit 0. |
| 1 | The **--report** file could not be written. |

Because failures do not change the status, scripts must read the report (**error** not null) or the **errors:** table instead. A crash of the renderer ends the process with the signal's status (for example 139 from a shell for SIGSEGV); use the trail to find the file.

# ENVIRONMENT
DKDE_PDF_LOG
: When set (any value) renderer events are logged as warnings with page numbers. Same as **-v**.

DKDE_LOG, DKDE_LOG_FILE
: Logging level (**debug**, **info**, **warn**, **error**; default **warn**) and an additional log file. With **DKDE_LOG=debug** every event is logged at debug level.

# FILES
The files named by **--report**, **--trail** and the folder named by **--out** are the only ones written. The trail has one **BEGIN** or **END** line per event, each **TAB**-separated from the path (paths containing a newline would corrupt it).

# EXAMPLES
Check the first three pages of every PDF below a folder and keep a report (the default is standard output, so this redirects it):
```text
dkde-pdfcheck ~/Documents > report.jsonl 2> summary.txt
```

Draw every page of one file at double resolution and save the pictures to look at (**/tmp/pages** is created):
```text
dkde-pdfcheck --pages 0 --scale 2 --out /tmp/pages sample.pdf
```
The first page is saved as **/tmp/pages/1-sample.pdf-p1.png**.

Run a long job that can be resumed after a crash (the same command is run again to continue):
```text
dkde-pdfcheck --trail run.trail --resume --report run.jsonl corpus/
```

Split a corpus over four processes (each gets its own report and trail):
```text
for i in 0 1 2 3; do
  dkde-pdfcheck --shard $i/4 --report r$i.jsonl --trail t$i.trail corpus/ &
done; wait
```

Find which files had a given gap, using a JSON tool such as jq:
```text
jq -r 'select(.notes["omit-shading"]) | .path' report.jsonl
```

List the files that could not be opened:
```text
jq -r 'select(.error != null) | "\(.path)\t\(.error)"' report.jsonl
```

A file whose name starts with a dash (give it a path, or end the options with **--**):
```text
dkde-pdfcheck ./-weird.pdf
dkde-pdfcheck -- -weird.pdf
```

# DIAGNOSTICS
**dkde-pdfcheck: unknown option 'X'** and **Try 'dkde-pdfcheck --help'.**
: Printed, with exit status 2, for an option that is not accepted, including an option given in **--opt=value** form.

**usage: dkde-pdfcheck [options] PATH...**
: Printed on standard error with status 2 for a missing PATH, a missing or non-numeric value, or an invalid **--shard**. Fix the command line.

**cannot write FILE**
: The **--report** file could not be opened (permission, missing folder). Nothing was checked.

**previous run did not finish: PATH**
: With **--resume**, the trail shows a **BEGIN** without **END**: that file probably crashed the renderer. It is skipped; report it as a renderer bug.

An **error** field such as **NoPages**, or an open or draw error name
: The file could not be opened, has no pages, or the renderer returned an error on a page; the pages drawn before it are still counted.

# SECURITY CONSIDERATIONS
The PDFs are untrusted input and are parsed and drawn **in this process** with no confinement (unlike the page helper in dkde-pdf(1)). A malicious file could crash it or exploit a renderer bug with your rights. Run it only on files you control, or inside a container or a throw-away account. Encrypted files are tried with the empty password only. The program reads PDFs and writes only the named report, trail and picture files; it makes no network access and starts no other program. A PNG is never written through a symbolic link already at its name, but the report and trail files are opened as given.

# RESOURCE USAGE
Each file is read fully into memory and one page at a time drawn into a picture of up to 3000 by 3000 pixels (about 36 MiB). There is no time limit per file; a pathological file can run for a long time or exhaust memory (the whole run is lost, the trail names the file). Use **--max-mb** and shards to bound a run, and run it under **ulimit** or a resource-limited container for unknown corpora.

# CONCURRENCY AND ATOMICITY
Report and trail lines are appended with single write calls, so several processes (shards) given different files do not corrupt each other; give each its own files regardless. Lines are written after each file, so an interrupted run leaves complete lines for finished files only. There is no locking.

# COMPATIBILITY
Linux and other systems where the renderer's cairo backend is available. The JSON line format and the trail format are used by developer scripts and are stable in practice, not formally. Event names are the renderer's and change with it.

# LIMITATIONS
Only the first **--pages** pages are drawn by default. Only pages drawn without error count. Differences in appearance are not detected: only the renderer's own notes are counted. Usage errors exit with status 2, a **--report** file that cannot be written exits with status 1, and a run in which some PDFs failed to draw still exits with status 0.

# SEE ALSO
dkde-pdf(1), dkde-view(1), dkde-help(1)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-pdfcheck 0.3.9-rc31.
