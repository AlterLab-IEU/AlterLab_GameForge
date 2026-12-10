# GameForge -- what will a Bash command stage and commit? POSIX awk, no extensions.
#
# Reads the Bash tool's command on stdin and prints one line per fact about its `git add`,
# `git stage` and `git commit` invocations. validate-commit.sh runs before the command, so the
# index it can inspect does not yet hold what an `add` earlier in the same command, `commit -a`
# or a pathspec commit will stage; these lines say what to look at in the working tree.
#
#   COMMIT              the command runs git commit
#   NOVERIFY            a commit skips git hooks (-n, --no-verify)
#   UPD <pathspec>      tracked files under <pathspec> are staged from the working tree
#   ADD <pathspec>      tracked and untracked files under <pathspec> are staged
#
# Pathspecs are printed as written, relative to the current directory; ":/" is the whole repo.
# The tokenizer follows sh quoting, backslash escapes, $(...) and heredocs closely enough for
# commands written by people and agents. When unsure it reports more paths, never fewer.

BEGIN { RS = "\001" }
{ src = src $0 }
END { tokenize(src) }

function flush_tok() { if (have) toks[++nt] = cur; cur = ""; have = 0 }
function end_cmd() { flush_tok(); if (nt) handle(); nt = 0; split("", toks) }

function tokenize(s,    n, i, c, nx, j) {
  n = length(s); i = 1; nt = 0; cur = ""; have = 0; HD = ""
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (c == "\\") {
      if (nx != "\n") { cur = cur nx; have = 1 }
      i += 2; continue
    }
    if (c == "'") { i = squote(s, i + 1, n, 1); have = 1; continue }
    if (c == "\"") { i = dquote(s, i + 1, n, 1); have = 1; continue }
    if (c == "$" && nx == "(") { i = subst(s, i + 2, n); cur = cur "$()"; have = 1; continue }
    if (c == "`") { j = index(substr(s, i + 1), "`"); i = j ? i + j + 1 : n + 1; cur = cur "$()"; have = 1; continue }
    if (c == "<" && nx == "<" && substr(s, i + 2, 1) != "<") { flush_tok(); i = hdword(s, i + 2, n); continue }
    if (c == ">" || c == "<" || (c == "&" && nx == ">")) { i = redirect(s, i, n); continue }
    if (c == " " || c == "\t") { flush_tok(); i++; continue }
    if (c == "\n") {
      end_cmd(); i++
      if (HD != "") { i = skipbody(s, i, n); HD = "" }
      continue
    }
    if (c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "{" && !have || c == "}" && !have) { end_cmd(); i++; continue }
    cur = cur c; have = 1; i++
  }
  end_cmd()
}

# '...' : literal up to the next quote. keep=1 appends the text to the current token.
function squote(s, i, n, keep,    j) {
  j = index(substr(s, i), "'")
  if (!j) { if (keep) cur = cur substr(s, i); return n + 1 }
  if (keep) cur = cur substr(s, i, j - 1)
  return i + j
}

# "..." : backslash escapes and nested $(...) or `...`.
function dquote(s, i, n, keep,    c, nx, j) {
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (c == "\\") { if (keep) cur = cur nx; i += 2; continue }
    if (c == "\"") return i + 1
    if (c == "$" && nx == "(") { i = subst(s, i + 2, n); if (keep) cur = cur "$()"; continue }
    if (c == "`") { j = index(substr(s, i + 1), "`"); if (!j) return n + 1; i += j + 1; continue }
    if (keep) cur = cur c
    i++
  }
  return i
}

# $( ... ) : index just past the matching parenthesis. Heredoc bodies inside are skipped, so a
# commit message such as "feat: add parry :)" in cat <<'EOF' does not end the substitution early.
function subst(s, i, n,    depth, c, nx, savedHD) {
  depth = 1; savedHD = HD; HD = ""
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (c == "\\") { i += 2; continue }
    if (c == "'") { i = squote(s, i + 1, n, 0); continue }
    if (c == "\"") { i = dquote(s, i + 1, n, 0); continue }
    if (c == "<" && nx == "<" && substr(s, i + 2, 1) != "<") { i = hdword(s, i + 2, n); continue }
    if (c == "\n" && HD != "") { i = skipbody(s, i + 1, n); HD = ""; continue }
    if (c == "(") depth++
    else if (c == ")") { depth--; if (!depth) { HD = savedHD; return i + 1 } }
    i++
  }
  HD = savedHD
  return i
}

# After "<<": read the delimiter word into HD (quotes removed), HDDASH for <<-.
function hdword(s, i, n,    c, w, q) {
  HDDASH = 0
  if (substr(s, i, 1) == "-") { HDDASH = 1; i++ }
  while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
  w = ""
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "'" || c == "\"") { q = index(substr(s, i + 1), c); if (!q) { i = n + 1; break } w = w substr(s, i + 1, q - 1); i += q + 1; continue }
    if (c == "\\") { w = w substr(s, i + 1, 1); i += 2; continue }
    if (c ~ /[ \t\n;&|()<>]/) break
    w = w c; i++
  }
  HD = w
  return i
}

# Skip heredoc body lines, starting at a line start, up to and including the line equal to HD.
function skipbody(s, i, n,    j, line) {
  while (i <= n) {
    j = index(substr(s, i), "\n")
    line = j ? substr(s, i, j - 1) : substr(s, i)
    if (HDDASH) sub(/^\t+/, "", line)
    i = j ? i + j : n + 1
    if (line == HD) return i
  }
  return i
}

# Redirections (>, >>, <, 2>&1, &>file, >|): drop the fd number and the target word.
function redirect(s, i, n,    c) {
  if (cur ~ /^[0-9]+$/) { cur = ""; have = 0 } else flush_tok()
  while (i <= n && substr(s, i, 1) ~ /[<>&|]/) i++
  if (substr(s, i - 1, 1) == "&" && substr(s, i, 1) ~ /[0-9-]/) { i++; return i }
  while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
  while (i <= n) {
    c = substr(s, i, 1)
    if (c ~ /[ \t\n;&|()<>]/) break
    if (c == "'") { i = squote(s, i + 1, n, 0); continue }
    if (c == "\"") { i = dquote(s, i + 1, n, 0); continue }
    i++
  }
  return i
}

function handle(    k, t, sub_) {
  k = 1
  while (k <= nt && (toks[k] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || toks[k] == "env" || toks[k] == "command" || toks[k] == "exec" || toks[k] == "time")) k++
  t = toks[k]
  if (t != "git" && t !~ /\/git$/ && t !~ /(^|[\/\\])git\.exe$/) return
  k++
  while (k <= nt) {
    t = toks[k]
    if (t == "-C" || t == "-c" || t == "--git-dir" || t == "--work-tree" || t == "--namespace" || t == "--config-env") { k += 2; continue }
    if (t ~ /^-/) { k++; continue }
    break
  }
  sub_ = toks[k]
  if (sub_ == "add" || sub_ == "stage") add_intent(k + 1)
  else if (sub_ == "commit") commit_intent(k + 1)
}

function add_intent(k,    t, dd, all, upd, pff, npaths, j, ch) {
  dd = all = upd = pff = npaths = 0
  for (; k <= nt; k++) {
    t = toks[k]
    if (!dd && t == "--") { dd = 1; continue }
    if (!dd && t ~ /^--/) {
      if (t == "--all" || t == "--no-ignore-removal" || t == "-A") all = 1
      else if (t == "--update") upd = 1
      else if (t ~ /^--pathspec-from-file/) pff = 1
      continue
    }
    if (!dd && t ~ /^-./) {
      for (j = 2; j <= length(t); j++) { ch = substr(t, j, 1); if (ch == "A") all = 1; else if (ch == "u") upd = 1 }
      continue
    }
    npaths++
    print (upd && !all ? "UPD " : "ADD ") t
  }
  if (pff) print "ADD :/"
  else if (!npaths && all) print "ADD :/"
  else if (!npaths && upd) print "UPD :/"
}

function commit_intent(k,    t, dd, all, pff, j, ch) {
  print "COMMIT"
  dd = all = pff = 0
  for (; k <= nt; k++) {
    t = toks[k]
    if (!dd && t == "--") { dd = 1; continue }
    if (!dd && t ~ /^--/) {
      if (t == "--all") all = 1
      else if (t == "--no-verify") print "NOVERIFY"
      else if (t ~ /^--pathspec-from-file/) { pff = 1; if (t !~ /=/) k++ }
      else if (t ~ /^--(message|file|reuse-message|reedit-message|fixup|squash|author|date|template|cleanup|trailer)$/) k++
      continue
    }
    if (!dd && t ~ /^-./) {
      for (j = 2; j <= length(t); j++) {
        ch = substr(t, j, 1)
        if (ch == "a") all = 1
        else if (ch == "n") print "NOVERIFY"
        else if (ch ~ /[mFCct]/) { if (j == length(t)) k++; break }
        else if (ch ~ /[Su]/) break
      }
      continue
    }
    print "UPD " t
  }
  if (all || pff) print "UPD :/"
}
