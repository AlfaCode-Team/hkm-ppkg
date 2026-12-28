#!/usr/bin/env python3
"""Render ppkg_data.json to PPKG_MANUAL.pdf.

The command reference, the option tables and every transcript come from the
JSON the probe recorded. The connecting prose is written here, but each claim
it makes about behaviour is one the recorded notes or transcripts carry too.
"""
import json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "ppkg_data.json")
TEX = os.path.join(HERE, "PPKG_MANUAL.tex")

GROUP_BLURB = {
    "Commands": "The everyday set: read a manifest, resolve it, write a lock, "
                "build \\texttt{vendor/}, and ask what is in there.",
    "Manifest": "Commands that write \\texttt{composer.json} itself, rather "
                "than acting on what it already says.",
    "Reports": "Read-only questions about the project. None of these change "
               "the manifest, the lock or \\texttt{vendor/}.",
    "Tree": "Commands that act on the installed tree and the caches around it.",
    "Machine": "Commands about this machine, this installation of ppkg, or a "
               "project that does not exist yet.",
}


def esc(s):
    """Escape a plain string for LaTeX text."""
    if s is None:
        return ""
    s = str(s)
    s = s.replace("\\", "\\textbackslash{}")
    for a, b in (("&", r"\&"), ("%", r"\%"), ("$", r"\$"), ("#", r"\#"),
                 ("_", r"\_"), ("{", r"\{"), ("}", r"\}"),
                 ("~", r"\textasciitilde{}"), ("^", r"\textasciicircum{}")):
        s = s.replace(a, b)
    s = (s.replace("—", "---").replace("–", "--").replace("…", "\\ldots{}")
          .replace("“", "``").replace("”", "''").replace("’", "'")
          .replace("→", "$\\rightarrow$").replace("▲", "!").replace("■", "!")
          .replace("·", "$\\cdot$").replace("±", "$\\pm$"))
    return s


# Either a backtick span, or a bare flag such as -o / --no-dev / --foo=BAR.
SPAN = re.compile(r"`([^`]+)`|(?<![\w-])(--?[A-Za-z][\w-]*(?:=[A-Za-z]+)?)")


def code(s):
    """Escape prose, setting backtick spans AND bare flags as inline code.

    The flags matter: the body font applies the `tlig` feature, which turns a
    literal `--` into an en dash. Left as prose, `--apcu-autoloader` would be
    printed `-apcu-autoloader`, and a reader copying it out of the manual would
    get a flag that does not exist.
    """
    out, i = [], 0
    for m in SPAN.finditer(s):
        out.append(esc(s[i:m.start()]))
        out.append("\\Code{" + esc(m.group(1) or m.group(2)) + "}")
        i = m.end()
    out.append(esc(s[i:]))
    return "".join(out)


# ppkg marks its lines with box-drawing and status glyphs. listings' `literate`
# does not reliably replace them under LuaTeX, and a glyph the mono font lacks
# is reordered on the line rather than dropped -- which silently moves a warning
# marker from the start of a line to its end. They are normalised to ASCII here,
# where the mapping is visible, instead of being left to the font.
GLYPHS = {
    "\u25b2": "!", "\u25a0": "!", "\u2713": "+", "\u2714": "+",
    "\u2717": "x", "\u2718": "x", "\u25cf": "*", "\u25c6": "*",
    "\u2192": "->", "\u2190": "<-", "\u2026": "...", "\u2014": "--",
    "\u2502": "|", "\u2500": "-", "\u251c": "|", "\u2514": "`",
    "\u250c": ".", "\u2510": ".", "\u2518": "'", "\u252c": "|",
    "\u00b7": "*", "\u2018": "'", "\u2019": "'", "\u201c": chr(34),
    "\u201d": chr(34),
}


def ascii_art(text):
    for k, v in GLYPHS.items():
        text = text.replace(k, v)
    return text


def listing(text, lang=None):
    opts = "language=" + lang if lang else ""
    return ("\\begin{lstlisting}[" + opts + "]\n"
            + ascii_art(text.replace("\t", "    ")) + "\n\\end{lstlisting}\n")


def optrow(name, text):
    # Both cells are set at the SAME size. With \Code (\small) on the left and
    # body size on the right, the two p-columns take different first baselines
    # and every row reads as though its text belonged to the row above.
    return ("{\\ttfamily\\small\\strut " + esc(name) + "} & "
            + "{\\small\\strut " + code(text) + "} \\\\\n")


def table(rows, head_a, head_b, width_a="0.33"):
    if not rows:
        return ""
    out = ["{\\renewcommand{\\arraystretch}{1.3}",
           "\\begin{longtable}{@{}>{\\raggedright\\arraybackslash}p{" + width_a + "\\linewidth}@{\\hspace{8pt}}"
           "p{" + str(round(0.95 - float(width_a), 2)) + "\\linewidth}@{}}",
           "\\toprule \\textbf{" + head_a + "} & \\textbf{" + head_b
           + "} \\\\ \\midrule \\endhead"]
    for r in rows:
        out.append(optrow(r["name"], r["text"]))
    out.append("\\bottomrule\\end{longtable}}")
    return "\n".join(out) + "\n"


PREAMBLE = r"""
\documentclass[11pt,a4paper]{article}
\usepackage{fontspec}
\setmainfont{DejaVu Sans}[Scale=0.94]
\setmonofont{DejaVu Sans Mono}[Scale=0.80]
% Fira Code is the house mono elsewhere in the workspace, but it is not
% installed on every machine and fontspec SUBSTITUTES silently when it is
% missing -- a PDF still appears, with the code blocks set in a proportional
% face. DejaVu Sans Mono ships with the same family as the body font, so it is
% the dependable pairing; build_ppkg.py fails if either font is substituted.
\usepackage[margin=1.9cm,top=2.2cm,bottom=2.2cm]{geometry}
\usepackage{xcolor}\usepackage{listings}\usepackage{booktabs}\usepackage{enumitem}
\usepackage{longtable}\usepackage{array}
\usepackage{titlesec}\usepackage{fancyhdr}\usepackage[most]{tcolorbox}
\usepackage{tocloft}
\setlength{\cftsecnumwidth}{2.1em}\setlength{\cftsubsecnumwidth}{2.9em}
\setlength{\cftbeforesecskip}{4pt}
\usepackage{needspace}\usepackage[hidelinks]{hyperref}

\definecolor{ink}{HTML}{1A1D21}
\definecolor{accent}{HTML}{2563EB}
\definecolor{muted}{HTML}{6B7280}
\definecolor{codebg}{HTML}{F6F7F9}
\definecolor{codeframe}{HTML}{E1E4E8}
\definecolor{kw}{HTML}{7C3AED}
\definecolor{str}{HTML}{047857}
\definecolor{cmt}{HTML}{6B7280}
\definecolor{okc}{HTML}{047857}
\definecolor{noc}{HTML}{B91C1C}
\definecolor{trapc}{HTML}{B91C1C}
\definecolor{rulec}{HTML}{047857}
\definecolor{notec}{HTML}{2563EB}
\color{ink}

\titleformat{\section}{\Large\bfseries\color{accent}}{\thesection}{0.6em}{}
\titlespacing*{\section}{0pt}{16pt}{8pt}
\titleformat{\subsection}{\large\bfseries}{\thesubsection}{0.6em}{}
\titlespacing*{\subsection}{0pt}{13pt}{5pt}
\titleformat{\subsubsection}{\normalsize\bfseries\color{accent}}{\thesubsubsection}{0.6em}{}
\titlespacing*{\subsubsection}{0pt}{11pt}{4pt}

\pagestyle{fancy}\fancyhf{}
\renewcommand{\headrulewidth}{0.2pt}
\fancyhead[L]{\footnotesize\color{muted}ppkg --- the manual}
\fancyhead[R]{\footnotesize\color{muted}\leftmark}
\fancyfoot[C]{\footnotesize\color{muted}\thepage}

\lstset{
  basicstyle=\ttfamily\scriptsize, backgroundcolor=\color{codebg},
  frame=single, framesep=4pt, rulecolor=\color{codeframe},
  xleftmargin=2pt, xrightmargin=2pt,
  breaklines=true, showstringspaces=false, columns=fullflexible, keepspaces=true,
  keywordstyle=\color{kw}\bfseries, stringstyle=\color{str},
  commentstyle=\color{cmt}\itshape, aboveskip=6pt, belowskip=6pt,
  literate={→}{{$\rightarrow$}}1 {✓}{{\color{okc}\textbf{+}}}1 {✗}{{\color{noc}\textbf{!}}}1
    {✘}{{\color{noc}\textbf{!}}}1 {▲}{{\color{noc}\textbf{!}}}1 {■}{{\color{noc}\textbf{!}}}1
    {├}{{|}}1 {─}{{-}}1 {└}{{`}}1 {│}{{|}}1 {┌}{{|}}1 {┐}{{|}}1 {┘}{{|}}1 {┬}{{|}}1
    {…}{{...}}1 {—}{{---}}1 {·}{{$\cdot$}}1 {“}{{"}}1 {”}{{"}}1 {’}{{'}}1
    {←}{{$\leftarrow$}}1 {●}{{*}}1 {◆}{{*}}1 {▸}{{>}}1
}
\lstdefinelanguage{jsonc}{morestring=[b]", morecomment=[l]{//}, morekeywords={true,false,null}}

\newcommand{\Code}[1]{{\ttfamily\small\color{ink}#1}}
\newtcolorbox{trapbox}[1]{colback=trapc!4,colframe=trapc!55,fonttitle=\bfseries\small,
  title={#1},boxrule=0.5pt,arc=1.5pt,left=5pt,right=5pt,top=3pt,bottom=3pt,breakable}
\newtcolorbox{rulebox}[1]{colback=rulec!4,colframe=rulec!55,fonttitle=\bfseries\small,
  title={#1},boxrule=0.5pt,arc=1.5pt,left=5pt,right=5pt,top=3pt,bottom=3pt,breakable}
\newtcolorbox{notebox}[1]{colback=notec!4,colframe=notec!55,fonttitle=\bfseries\small,
  title={#1},boxrule=0.5pt,arc=1.5pt,left=5pt,right=5pt,top=3pt,bottom=3pt,breakable}

\setlength{\emergencystretch}{3em}
\begin{document}
"""


def titlepage(d, n_cmd, n_opt):
    return (r"""
\begin{titlepage}\centering\vspace*{3.0cm}
{\Huge\bfseries\color{accent} ppkg\par}
\vspace{0.5cm}
{\LARGE the manual\par}
\vspace{1.2cm}
{\large\color{muted} Every command, for PHP and for Zig ---
how it works, how to use it, and worked examples\par}
\vspace{2.2cm}
{\normalsize A Composer-compatible package manager written in Zig\par}
\vspace{0.4cm}
{\footnotesize\color{muted} """ + esc(d["version"]) + r"""\par}
\vfill
{\footnotesize\color{muted} """ + str(n_cmd) + r""" commands \quad\textbullet\quad """
            + str(n_opt) + r""" command options \quad\textbullet\quad
every page recorded from the binary by
\texttt{docs/generators/probe\_ppkg.py}\par}
\end{titlepage}
\tableofcontents
\clearpage
""")


HOW_IT_WORKS = r"""
\section{How it works}
\markboth{How it works}{}

ppkg is a package manager for PHP projects that reads and writes Composer's own
files, and a package manager for Zig projects that reads and writes its own.
It is a single native binary: it needs no PHP runtime to do its work, and it
never calls \texttt{composer}.

\subsection{Three files, and which command touches which}

Everything on the PHP side turns on the difference between the manifest and the
lock, and the whole tool is easier to hold once that is clear.

\begin{longtable}{@{}p{0.22\linewidth}@{\hspace{8pt}}p{0.70\linewidth}@{}}
\toprule \textbf{File} & \textbf{What it is} \\ \midrule \endhead
\Code{composer.json} & The manifest: the \emph{ranges} you are willing to accept,
  written by a human or by \Code{require} / \Code{remove} / \Code{config}. \\
\Code{composer.lock} & The answer: one exact version per package, plus a hash of
  the manifest it answers. Written only by a command that resolves. \\
\Code{vendor/} & The installed tree, built from the lock. Disposable --- it can
  be deleted and rebuilt at any time. \\
\bottomrule\end{longtable}

\begin{rulebox}{The rule worth memorising}
\textbf{\Code{install} resolves nothing.} It reads the lock and builds
\Code{vendor/} from it. \textbf{\Code{update} resolves} and writes a new lock.
That is why CI runs \Code{install}: two runs a month apart produce the same tree,
because nothing consults the network about what the versions should be.
\end{rulebox}

\subsection{So which one do I run?}

\begin{longtable}{@{}p{0.42\linewidth}@{\hspace{8pt}}p{0.50\linewidth}@{}}
\toprule \textbf{You want to} & \textbf{Run} \\ \midrule \endhead
Build the tree a colleague locked & \Code{ppkg install} \\
Add a dependency & \Code{ppkg require vendor/name} \\
Drop one & \Code{ppkg remove vendor/name} \\
Take newer versions within your ranges & \Code{ppkg update} \\
Take a newer version of \emph{one} package & \Code{ppkg update vendor/name} \\
Raise the ranges themselves & \Code{ppkg bump} \\
See what resolution \emph{would} do & \Code{ppkg resolve -{}-check} \\
Rebuild only the autoloader & \Code{ppkg autoload} \\
\bottomrule\end{longtable}

\subsection{It refuses rather than guessing}

A lock that cannot answer the manifest is the case most tools get wrong by being
helpful. ppkg does what Composer does: it stops, names the requirement, and
exits non-zero --- on both the PHP and the Zig surface. It does not quietly
resolve the missing package behind the lock's back, because that would hand you
a tree nobody locked.

The same instinct runs through the tool. An option a command cannot honour is
refused rather than ignored; a dependency in \texttt{build.zig.zon} that
\texttt{ppkg.json} does not name is named rather than dropped. Silence about
something it could not do is treated as the worst outcome available.

\begin{trapbox}{\$PWD selects the project, not getcwd()}
ppkg resolves ``this project'' from the \Code{PWD} environment variable. In a
shell that is simply the directory you are in, and nothing surprising happens.
But a script that changes directory \emph{without} updating \Code{PWD} --- which
is what a bare \texttt{chdir()} in Python, PHP or C does --- will have ppkg act
on the directory the script started in. Pass \Code{-d, -{}-working-dir DIR}
when you want to be explicit; it is unambiguous and works from anywhere.
\end{trapbox}

\subsection{Working offline}

Set \Code{COMPOSER\_DISABLE\_NETWORK=1} and ppkg makes no request at all. It is
not ``fail everything'': the caches are consulted before the transport is, so a
resolve whose metadata is cached still writes a lock, and an install whose
archives are cached still builds \texttt{vendor/}. What the variable guarantees
is that nothing in the run came off the wire.

\begin{lstlisting}
# on a machine that has the network: fill the caches
ppkg update

# anywhere, afterwards, with no network at all
COMPOSER_DISABLE_NETWORK=1 ppkg install
\end{lstlisting}

The two caches are separate, and that catches people out: \texttt{ppkg update
-{}-no-install} leaves the \emph{metadata} cached and the \emph{archives} not,
so an \texttt{install} from that state is exactly the one that still needs the
network. Run a full \texttt{ppkg update} --- or \texttt{ppkg install} --- once
online before you rely on being offline.

Anything with nothing cached behind it is refused by name, and the message says
the network was switched off rather than that something could not be reached.
\texttt{ppkg search} is refused outright: it is a live query against the package
index and there is no cached answer to give. \texttt{ppkg diagnose} reports its
connectivity check as not run, rather than omitting it.

A resolve that fell back to a cached copy it could not re-confirm says so. The
lock is still written --- that is the point of offline mode --- but you are told
that the metadata behind it may be out of date.

\begin{trapbox}{COMPOSER\_DISABLE\_NETWORK=false turns offline mode ON}
The variable is read the way Composer reads it, which is PHP's \texttt{(bool)}
cast of a string. That has exactly two false values: the empty string, and the
single character \texttt{0}. \emph{Every} other spelling is true ---
\texttt{false}, \texttt{no}, \texttt{off}, \texttt{00} and even a single space
all switch the network off. To turn offline mode off, set it to \texttt{0} or
unset it.

The one value with a meaning of its own is \texttt{prime}: HTTP is still
refused, but a git mirror may still be synced, so a cache can be primed on a
machine that is meant to make no HTTP request.
\end{trapbox}

\subsection{Checking a manifest}

\Code{ppkg validate} runs the same checks \texttt{composer validate} runs, and
prints the same sentences. It answers in three groups, because each moves the
exit status differently:

\begin{itemize}
  \item \textbf{General errors} --- the manifest is wrong. Exit 2.
  \item \textbf{Publish errors} --- the manifest works, but Packagist would
        refuse it. Exit 2, unless you pass \Code{-{}-no-check-publish}.
  \item \textbf{General warnings} --- worth fixing, exit 0. Pass
        \Code{-{}-strict} to make them fail.
\end{itemize}

\begin{lstlisting}
ppkg validate                     # the project in the current directory
ppkg validate --strict            # warnings fail too
ppkg validate --no-check-publish  # ignore what only Packagist cares about
ppkg validate -A                  # every installed dependency's manifest too
ppkg validate path/to/composer.json
\end{lstlisting}

A fourth answer is not a group, and it surprises people: some faults make
Composer \emph{throw} instead of reporting, so the command ends at \textbf{exit
1} with no list at all. A malformed \texttt{homepage}, a \texttt{description}
that is not a string, an unparseable version constraint, a package requiring
itself and a malformed key under \texttt{require} are all in that set. ppkg
answers them the same way and names the property at fault.

\begin{trapbox}{Only three things are publish errors}
A missing \texttt{name}, a missing \texttt{description}, and a top-level key
that is not in the schema. Everything else the schema has an opinion about ends
the command at exit 1 as above --- so a CI step reading exit 2 as ``not
publishable'' and exit 1 as ``the tool crashed'' has it backwards.
\end{trapbox}

ppkg also reports a few things Composer does not: a \texttt{psr-4} prefix
pointing at a directory that is not there, an \texttt{autoload.files} entry that
does not exist, and a project with no lock file. Those are printed as notes and
counted in neither group, so they never change the exit status --- a script
written against \texttt{composer validate} keeps working.

\subsection{Options every command takes}

These are accepted by every command in the tool, and are not repeated in each
entry of the reference.
"""

QUICKSTART = r"""
\section{Getting started}
\markboth{Getting started}{}

\subsection{An existing Composer project}

Nothing needs converting. ppkg reads the \texttt{composer.json} and
\texttt{composer.lock} that are already there.

\begin{lstlisting}
ppkg compat .          # can this tool handle this project, or is composer still needed?
ppkg validate          # is the manifest sound?
ppkg install           # build vendor/ from the existing lock
\end{lstlisting}

\Code{compat} is the honest first move: it reports what this project uses and
whether any of it falls outside what ppkg models, so you find out before you
depend on the answer rather than after.

\subsection{A new PHP project}

\begin{lstlisting}
ppkg init                      # asks, the way `composer init` asks
ppkg require monolog/monolog   # adds the range, re-locks, installs
ppkg show -t                   # what came with it
\end{lstlisting}

\subsection{A Zig project}

The Zig surface is ppkg's own, and it exists because Zig's package manager has
no name-based install, no version constraint and no update. \texttt{ppkg.json}
holds the ranges and \texttt{ppkg.lock} the exact commits --- Composer's two
files --- and \texttt{build.zig.zon} is \emph{generated} from the lock.

\begin{lstlisting}
ppkg zig init                        # adopt a project `zig fetch --save` already set up
ppkg zig require mitchellh/libxev    # resolve the newest tag, write ^major.minor
ppkg zig install                     # install exactly what the lock says
ppkg zig list                        # what the files say, fetching nothing
\end{lstlisting}

Then \texttt{build.zig} needs one line, and never a \Code{b.dependency} call:

\begin{lstlisting}
@import("ppkg_deps.zig").addAll(b, exe.root_module, .{ .target = target, .optimize = optimize })
\end{lstlisting}

\begin{notebox}{Why build.zig.zon is still there}
ppkg does not replace Zig's manifest; it writes it. It replaces the
\Code{.dependencies} block and leaves \Code{.fingerprint}, \Code{.paths} and
every comment alone, so the file stays something the Zig toolchain --- and a
contributor not using ppkg --- can still read.
\end{notebox}
"""


def command_entry(name, c):
    out = ["\\needspace{6\\baselineskip}",
           "\\subsection{ppkg " + esc(name) + "}"]
    if c.get("description"):
        out.append("\\noindent " + code(c["description"]) + "\\par\\medskip")
    if c.get("usage"):
        out.append(listing("\n".join(c["usage"])))
    if c.get("aliases"):
        out.append("\\noindent\\textcolor{muted}{\\footnotesize Also spelled "
                   + ", ".join("\\Code{" + esc(a) + "}" for a in c["aliases"])
                   + ".}\\par\\medskip")
    if c.get("arguments"):
        out.append("\\subsubsection*{Arguments}")
        out.append(table(c["arguments"], "Argument", "Meaning", "0.25"))
    if c.get("options"):
        out.append("\\subsubsection*{Options}")
        out.append(table(c["options"], "Option", "Meaning", "0.38"))
    if c.get("notes"):
        out.append("\\subsubsection*{Notes}")
        out.append("\\begin{itemize}[leftmargin=1.1em,itemsep=2pt,topsep=2pt]")
        for n in c["notes"]:
            out.append("\\item " + code(n))
        out.append("\\end{itemize}")
    return "\n".join(out) + "\n"


def examples_section(ex):
    out = ["\\section{Worked examples}", "\\markboth{Worked examples}{}",
           r"""
Every transcript below is a command this manual's generator actually ran, in a
throwaway copy of a fixture built from \texttt{path} repositories so that no
step needs the network. The output and the exit status are what came back.

The only edit is to the decoration: ppkg draws its output with box-drawing and
status glyphs, and those appear here as their ASCII equivalents (\Code{!} for a
warning, \Code{+} for a tick). The wording, the figures and the exit status are
untouched.
"""]
    for surf, title in (("php", "The PHP surface"), ("zig", "The Zig surface")):
        out.append("\\subsection{" + title + "}")
        for e in ex[surf]:
            out.append("\\needspace{8\\baselineskip}")
            out.append("\\subsubsection*{" + code(e["title"]) + "}")
            if e.get("note"):
                out.append("\\noindent " + code(e["note"]) + "\\par\\medskip")
            out.append(listing("$ " + e["command"] + "\n" + e["output"]
                               + "\n\n[exit status " + str(e["exit"]) + "]"))
    return "\n".join(out) + "\n"


def exits_section(ex):
    seen = {}
    for surf in ("php", "zig"):
        for e in ex[surf]:
            seen.setdefault(e["exit"], []).append(e["command"])
    out = ["\\section{Exit status}", "\\markboth{Exit status}{}",
           r"""
On the PHP surface ppkg follows Composer's exit codes, because a script that
branches on them should not have to care which tool ran: a lock that cannot
answer the manifest exits \Code{4} in both tools, with the same sentence.

\Code{ppkg zig} is the one place that differs, and it does so on purpose. Its
refusals exit \Code{1}, not \Code{4}, because every other \Code{ppkg zig}
refusal exits 1 and a script watching for one code should not have to learn a
second --- and because there is no \Code{composer zig install} whose status
there would be anything to match.

The codes below are the ones the recorded examples in this manual actually
produced, listed with a command that produced each.
""",
           "\\begin{longtable}{@{}p{0.10\\linewidth}@{\\hspace{8pt}}"
           "p{0.82\\linewidth}@{}}",
           "\\toprule \\textbf{Code} & \\textbf{Produced by, in this manual} "
           "\\\\ \\midrule \\endhead"]
    for k in sorted(seen):
        cmds = sorted(set(seen[k]))
        out.append("\\Code{" + str(k) + "} & "
                   + ", ".join("\\Code{" + esc(c) + "}" for c in cmds[:4])
                   + (" \\ldots{}" if len(cmds) > 4 else "") + " \\\\\n")
    out.append("\\bottomrule\\end{longtable}")
    out.append(r"""
\begin{notebox}{Reading these in a script}
A non-zero status is the whole signal: \Code{0} means the command did what it
said. Branch on \emph{zero versus non-zero} unless you have measured the
specific code you care about, since a command can fail for more reasons than it
has dedicated codes.
\end{notebox}""")
    return "\n".join(out) + "\n"


def main():
    if not os.path.exists(DATA):
        sys.exit("run probe_ppkg.py first")
    d = json.load(open(DATA))
    cmds = d["commands"]
    n_opt = sum(len(c.get("options", [])) for c in cmds.values())

    body = [PREAMBLE, titlepage(d, len(cmds), n_opt), HOW_IT_WORKS]

    glob = {}
    for c in cmds.values():
        for o in c.get("global_options", []):
            glob.setdefault(o["name"], o["text"])
    body.append(table([{"name": k, "text": v} for k, v in glob.items()],
                      "Option", "Meaning", "0.30"))

    body.append(QUICKSTART)
    body.append("\\clearpage\n\\section{The command screen}\n"
                "\\markboth{The command screen}{}\n"
                "\\noindent What \\Code{ppkg list} prints, verbatim.\\par\\medskip\n")
    body.append(listing(d["list_screen"]))

    body.append("\\clearpage\n\\section{Command reference}\n"
                "\\markboth{Command reference}{}\n")
    done = set()
    for g in d["groups"]:
        body.append("\\subsection*{" + esc(g["name"]) + "}")
        if g["name"] in GROUP_BLURB:
            body.append("\\noindent " + GROUP_BLURB[g["name"]] + "\\par\\medskip")
        for name in g["commands"]:
            body.append(command_entry(name, cmds[name]))
            done.add(name)
    for name in cmds:
        if name not in done:
            body.append("\\clearpage\n\\section{The \\texttt{zig} surface}\n"
                        "\\markboth{The zig surface}{}\n")
            body.append(command_entry(name, cmds[name]))

    body.append("\\clearpage")
    body.append(examples_section(d["examples"]))
    body.append("\\clearpage")
    body.append(exits_section(d["examples"]))
    body.append("\n\\end{document}\n")

    open(TEX, "w").write("\n".join(body))
    pdf = TEX[:-4] + ".pdf"
    if os.path.exists(pdf):
        os.remove(pdf)
    # No -halt-on-error: a cold luaotfload cache reports the font as missing,
    # reloads its database and then finds it. Halting kills that recovery, so
    # the build is judged on whether a PDF came out and what the log says.
    for i in range(3):
        subprocess.run(["lualatex", "-interaction=nonstopmode",
                        os.path.basename(TEX)],
                       cwd=HERE, capture_output=True, text=True)
    log = open(TEX[:-4] + ".log", errors="replace").read()
    fatal = [l for l in log.splitlines() if l.startswith("!")]
    if not os.path.exists(pdf):
        print("\n".join(fatal[:10]))
        sys.exit("lualatex produced no PDF")
    # A missing font is not a warning here. fontspec substitutes and carries on,
    # so the PDF looks finished while every listing is set in the wrong face.
    if "fontspec Error" in log:
        for i, l in enumerate(log.splitlines()):
            if "not found" in l or "cannot be found" in l:
                print("font problem:", l.strip())
        sys.exit("a font was substituted; fix the preamble rather than shipping this")
    if fatal:
        print("note: %d LaTeX error line(s) in the log:" % len(fatal))
        print("\n".join(fatal[:6]))
    print("wrote %s (%.1f KiB)" % (pdf, os.path.getsize(pdf) / 1024))


if __name__ == "__main__":
    main()
