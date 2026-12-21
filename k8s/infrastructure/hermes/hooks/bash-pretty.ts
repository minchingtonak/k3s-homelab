/**
 * bash-pretty — pretty-print bash tool calls in the TUI transcript.
 *
 * Pure formatter, no pi imports: unit-testable with plain `node`.
 *
 * Rules:
 *  - Each top-level statement (separated by `;`, `&&`, `||`, `&`, or a
 *    newline) starts on its own line. The separator is shown dim at the
 *    end of the previous line.
 *  - Each pipe segment within a statement gets its own indented line,
 *    prefixed with a dim `|` (or `|&`).
 *  - `{ ... }` blocks are split into lines too; `{`/`}` (and function
 *    bodies) get their own lines or end the line that opens them.
 *  - Control flow (`if/then/elif/else/fi`, `for/while/until/do/done`,
 *    `case/in/esac`, brace groups and function bodies) is indented.
 *  - Case arms are laid out one pattern per line, with `;;` on its own
 *    line at the body indentation.
 *  - Heredoc bodies are kept verbatim (no splitting inside), indented as
 *    a continuation of the command that owns them.
 *  - Nothing inside quotes, $( ), ` `, ( ), ${ }, {a,b} or [[ ]] is split.
 *  - On any structural anomaly (unbalanced quotes/brackets, empty
 *    segment mid-statement) the formatter bails and the caller falls
 *    back to the default single-line rendering.
 */

export interface PrettySegment {
  text: string;
  /** Pipe operator that preceded this segment ("|" or "|&"); unused on the first segment. */
  pipeOp: string;
}

export interface PrettyStatement {
  segments: PrettySegment[];
  /** Trailing statement operator (";", "&&", "||", "&", ";;"); null when the statement ended at a newline or EOS. */
  suffix: string | null;
  /** Structural role of the statement, when the splitter knows it. */
  kind?: 'block-open' | 'block-close' | 'case-header' | 'case-pattern' | 'case-terminator';
}

/** Max rendered lines before truncating with an ellipsis note. */
export const MAX_RENDER_LINES = 16;

const WORD_START = /[A-Za-z_]/;
const WORD_CHAR = /[A-Za-z0-9_]/;
const BOUNDARY = /[\s;&|(){}]/;
const HEREDOC_TAG_BOUNDARY = /[\s;&|<>()`,;]/;
const RESERVED_PREFIX = new Set([
  'if',
  'then',
  'elif',
  'else',
  'while',
  'until',
  'for',
  'select',
  'do',
  'time',
  'function',
]);

type Ctx =
  | { kind: 'brace'; }
  | { kind: 'braceExp'; }
  | { kind: 'paren'; }
  | { kind: 'arith'; }
  | { kind: 'dbracket'; }
  | { kind: 'backtick'; }
  | { kind: 'case'; header: boolean; inPattern: boolean; };

/**
 * Split a shell command into statements and pipe segments, shell-aware.
 * Returns null when the structure looks unbalanced or malformed.
 */
export function splitShellCommand(cmd: string): PrettyStatement[] | null {
  const stmts: PrettyStatement[] = [];
  let cur: PrettyStatement | null = null;
  let seg = '';

  const ctx: Ctx[] = [];
  let squote = false;
  let dquote = false;
  let atCommandStart = true;

  const pendingHeredocs: { tag: string; dash: boolean; }[] = [];
  let inHeredoc = false;
  let heredocBuf = '';
  let heredocOwner: PrettyStatement | null = null;

  /** Statement splitting is only allowed at top level, in brace blocks, and in case arms. */
  const canSplit = () => ctx.every((c) => c.kind === 'brace' || c.kind === 'case');

  const inCasePattern = () => {
    const top = ctx[ctx.length - 1];
    return top?.kind === 'case' && top.inPattern;
  };

  const appendHeredocBuf = () => {
    if (heredocBuf.trim() === '') {
      heredocBuf = '';
      return;
    }
    const body = heredocBuf.replace(/\n$/, '');
    heredocBuf = '';
    if (!heredocOwner) return;
    if (heredocOwner === cur && heredocOwner.segments.length === 0) {
      // first-line text still accumulating in seg — body follows it
      seg = seg.trim() === '' ? body : `${seg.replace(/\s+$/, '')}\n${body}`;
    } else {
      const first = heredocOwner.segments[0];
      if (first) first.text = first.text === '' ? body : `${first.text}\n${body}`;
    }
  };

  const pushSegment = (pipeOp = '|') => {
    cur ??= { segments: [], suffix: null };
    cur.segments.push({ text: seg.trim(), pipeOp });
    seg = '';
  };

  const pushStatement = (suffix: string | null, kind?: PrettyStatement['kind']) => {
    if (!cur && seg.trim() === '') {
      // An empty case arm (`a) ;;`) still needs its terminator line.
      if (suffix === ';;' || suffix === ';&' || suffix === ';;&') {
        stmts.push({
          segments: [{ text: suffix, pipeOp: '|' }],
          suffix: null,
          kind: 'case-terminator',
        });
      }
      return;
    }
    pushSegment();
    if (!cur) return;
    cur.suffix = suffix;
    if (kind) cur.kind = kind;
    stmts.push(cur);
    cur = null;
  };

  /** `{` after `foo()` / `function foo` opens a function body. */
  const looksLikeFunctionBody = () =>
    /(?:^|\s)(?:function\s+[^\s(){};|&]+|[^\s(){};|&]+\s*\(\))\s*$/.test(seg);

  const handleWord = (word: string, end: number) => {
    // `case=...` / `case[...]` are variables, not the keyword.
    if (cmd[end] === '=' || cmd[end] === '[') {
      atCommandStart = false;
      return;
    }
    const top = ctx[ctx.length - 1];
    if (word === 'case' && atCommandStart && !inCasePattern()) {
      ctx.push({ kind: 'case', header: true, inPattern: false });
      atCommandStart = false;
      return;
    }
    if (word === 'in' && top?.kind === 'case' && top.header) {
      top.header = false;
      top.inPattern = true;
      atCommandStart = false;
      // `case x in a)` — a pattern on the same line ends the header here.
      let k = end;
      while (k < cmd.length && (cmd[k] === ' ' || cmd[k] === '\t' || cmd[k] === '\r')) k++;
      if (k < cmd.length && !/[\n;&}]/.test(cmd[k])) {
        cur ??= { segments: [], suffix: null };
        cur.kind = 'case-header';
        pushStatement(null);
      } else {
        cur ??= { segments: [], suffix: null };
        cur.kind = 'case-header';
      }
      return;
    }
    if (word === 'esac' && top?.kind === 'case') {
      if (!top.inPattern) {
        if (atCommandStart) {
          ctx.pop();
          atCommandStart = true;
        }
        return;
      }
      // In pattern position `esac` is usually a pattern (`esac)`); it is the
      // terminator unless the next non-space char is `)` or `|`.
      let k = end;
      while (k < cmd.length && (cmd[k] === ' ' || cmd[k] === '\t')) k++;
      const next = cmd[k];
      if (next !== ')' && next !== '|') {
        ctx.pop();
        atCommandStart = true;
      }
      return;
    }
    if (atCommandStart && RESERVED_PREFIX.has(word)) {
      atCommandStart = true;
      return;
    }
    atCommandStart = false;
  };

  let i = 0;
  const n = cmd.length;
  while (i < n) {
    const c = cmd[i];

    // --- heredoc body: consume whole lines verbatim into a buffer ---
    if (inHeredoc) {
      const nl = cmd.indexOf('\n', i);
      const line = nl === -1 ? cmd.slice(i) : cmd.slice(i, nl);
      const hd = pendingHeredocs[0];
      const candidate = hd && hd.dash ? line.replace(/^\t+/, '') : line;
      heredocBuf += line;
      if (nl !== -1) heredocBuf += '\n';
      if (hd && candidate === hd.tag) {
        pendingHeredocs.shift();
        if (pendingHeredocs.length === 0) {
          inHeredoc = false;
          appendHeredocBuf();
          pushStatement(null); // content after the terminator line starts a new statement
          atCommandStart = true;
        }
      }
      if (nl === -1) {
        appendHeredocBuf();
        break;
      }
      i = nl + 1;
      continue;
    }

    // --- single quotes: everything is literal ---
    if (squote) {
      if (c === "'") squote = false;
      seg += c;
      i++;
      continue;
    }

    // --- double quotes: backslash escapes ---
    if (dquote) {
      if (c === '\\') {
        seg += c + (cmd[i + 1] ?? '');
        i += 2;
        continue;
      }
      if (c === '"') dquote = false;
      seg += c;
      i++;
      continue;
    }

    // --- quote starts (tracked everywhere, so a `)`/`}` inside a quote
    //     can never close a structural context) ---
    if (c === "'") {
      squote = true;
      atCommandStart = false;
      seg += c;
      i++;
      continue;
    }
    if (c === '"') {
      dquote = true;
      atCommandStart = false;
      seg += c;
      i++;
      continue;
    }

    // --- comments: consume to end of line so keywords/operators in them
    //     are never interpreted ---
    if (c === '#' && canSplit() && (i === 0 || BOUNDARY.test(cmd[i - 1] ?? ''))) {
      let j = i;
      while (j < n && cmd[j] !== '\n') j++;
      seg += cmd.slice(i, j);
      i = j;
      continue;
    }

    // --- backticks: toggling context, no splitting inside ---
    if (c === '`') {
      const top = ctx[ctx.length - 1];
      if (top?.kind === 'backtick') ctx.pop();
      else ctx.push({ kind: 'backtick' });
      atCommandStart = false;
      seg += c;
      i++;
      continue;
    }

    // --- arithmetic (( ... )) / $(( ... )) ---
    if (c === '(' && cmd[i + 1] === '(') {
      const prev = cmd[i - 1];
      if (i === 0 || BOUNDARY.test(prev ?? '') || prev === '$') {
        ctx.push({ kind: 'arith' });
        atCommandStart = false;
        seg += '((';
        i += 2;
        continue;
      }
    }

    // --- [[ ... ]] ---
    if (
      c === '['
      && cmd[i + 1] === '['
      && cmd[i + 2] !== '['
      && (i === 0 || BOUNDARY.test(cmd[i - 1] ?? ' '))
    ) {
      ctx.push({ kind: 'dbracket' });
      atCommandStart = false;
      seg += '[[';
      i += 2;
      continue;
    }
    if (c === ']' && cmd[i + 1] === ']' && ctx[ctx.length - 1]?.kind === 'dbracket') {
      ctx.pop();
      atCommandStart = false;
      seg += ']]';
      i += 2;
      continue;
    }

    // --- parentheses: subshells, command substitution, function params ---
    if (c === '(') {
      const top = ctx[ctx.length - 1];
      const casePattern = top?.kind === 'case' && top.inPattern;
      const prev = cmd[i - 1];
      const extglob = prev !== undefined && /[@+?*!]/.test(prev);
      if (casePattern && !extglob) {
        // Optional leading `(` of a case pattern: the closing `)` is the pattern terminator.
        seg += c;
        i++;
        continue;
      }
      ctx.push({ kind: 'paren' });
      atCommandStart = false;
      seg += c;
      i++;
      continue;
    }
    if (c === ')') {
      const top = ctx[ctx.length - 1];
      if (top?.kind === 'arith' && cmd[i + 1] === ')') {
        ctx.pop();
        atCommandStart = false;
        seg += '))';
        i += 2;
        continue;
      }
      if (top?.kind === 'paren') {
        ctx.pop();
        atCommandStart = false;
        seg += c;
        i++;
        continue;
      }
      if (top?.kind === 'case' && top.inPattern) {
        top.inPattern = false;
        seg += c;
        i++;
        pushStatement(null, 'case-pattern');
        atCommandStart = true;
        continue;
      }
      seg += c;
      i++;
      continue;
    }

    // --- braces: blocks vs. expansions ---
    if (c === '{') {
      const prev = cmd[i - 1];
      const nextCh = cmd[i + 1];
      const prevOk = i === 0 || BOUNDARY.test(prev ?? '');
      const nextOk = nextCh === undefined || /[\s;&|()}]/.test(nextCh);
      const block = canSplit()
        && prevOk
        && nextOk
        && nextCh !== '}'
        && (atCommandStart || looksLikeFunctionBody());
      if (block) {
        ctx.push({ kind: 'brace' });
        seg += c;
        pushStatement(null, 'block-open');
        atCommandStart = true;
        i++;
        continue;
      }
      ctx.push({ kind: 'braceExp' });
      atCommandStart = false;
      seg += c;
      i++;
      continue;
    }
    if (c === '}') {
      const top = ctx[ctx.length - 1];
      if (top?.kind === 'braceExp') {
        ctx.pop();
        atCommandStart = false;
        seg += c;
        i++;
        continue;
      }
      if (top?.kind === 'brace') {
        ctx.pop();
        if (seg.trim() === '') {
          cur ??= { segments: [], suffix: null };
          cur.kind = 'block-close';
        }
        atCommandStart = true;
        seg += c;
        i++;
        continue;
      }
      seg += c;
      i++;
      continue;
    }

    // --- backslash escape / line continuation ---
    if (c === '\\') {
      seg += c + (cmd[i + 1] ?? '');
      i += 2;
      continue;
    }

    // --- heredoc redirect detection ---
    // Skip inside ((...)) / $((...)) arithmetic and [[ ]]; allow inside $(...).
    if (c === '<' && cmd[i + 1] === '<' && cmd[i + 2] !== '<') {
      const top = ctx[ctx.length - 1];
      if (top?.kind === 'arith' || top?.kind === 'dbracket') {
        seg += c;
        i++;
        continue;
      }
      let j = i + 2;
      let dash = false;
      if (cmd[j] === '-' || cmd[j] === '~') {
        dash = true;
        j++;
      }
      while (cmd[j] === ' ' || cmd[j] === '\t') j++;
      let tag = '';
      if (cmd[j] === "'" || cmd[j] === '"') {
        const q = cmd[j];
        j++;
        while (j < n && cmd[j] !== q) tag += cmd[j++];
        j++;
      } else {
        while (j < n && !HEREDOC_TAG_BOUNDARY.test(cmd[j]) && cmd[j] !== '"' && cmd[j] !== "'") {
          tag += cmd[j++];
        }
      }
      if (tag !== '') {
        if (pendingHeredocs.length === 0) {
          heredocBuf = '';
          // anchor: the statement this heredoc's body belongs to
          cur ??= { segments: [], suffix: null };
          heredocOwner = cur;
        }
        pendingHeredocs.push({ tag, dash });
      }
      seg += cmd.slice(i, j);
      i = j;
      continue;
    }

    // --- words: reserved keywords are only meaningful at command start ---
    if (WORD_START.test(c)) {
      let j = i + 1;
      while (j < n && WORD_CHAR.test(cmd[j])) j++;
      const word = cmd.slice(i, j);
      seg += word;
      if (canSplit()) handleWord(word, j);
      i = j;
      continue;
    }

    // --- `!` negation prefix ---
    if (c === '!' && atCommandStart && canSplit()) {
      seg += c;
      i++;
      atCommandStart = true;
      continue;
    }

    // --- newline ---
    if (c === '\n') {
      if (pendingHeredocs.length > 0) {
        inHeredoc = true;
        i++;
        continue;
      }
      if (!canSplit()) {
        seg += c;
        i++;
        continue;
      }
      pushStatement(null);
      atCommandStart = !inCasePattern();
      i++;
      continue;
    }

    // --- separators (only where splitting is allowed) ---
    if (canSplit()) {
      if (c === ';') {
        let term: string | null = null;
        if (cmd[i + 1] === ';' && cmd[i + 2] === '&') term = ';;&';
        else if (cmd[i + 1] === ';') term = ';;';
        else if (cmd[i + 1] === '&') term = ';&';
        if (term) {
          pushStatement(term);
          const top = ctx[ctx.length - 1];
          if (top?.kind === 'case') top.inPattern = true;
          atCommandStart = false;
          i += term.length;
        } else {
          pushStatement(';');
          atCommandStart = !inCasePattern();
          i++;
        }
        continue;
      }
      if (c === '&') {
        const prev = cmd[i - 1];
        if (prev === '>' || prev === '<' || cmd[i + 1] === '>') {
          // part of a redirect like 2>&1 / &>file — not a separator
          seg += c;
          i++;
          continue;
        }
        if (cmd[i + 1] === '&') {
          pushStatement('&&');
          i += 2;
        } else {
          pushStatement('&');
          i++;
        }
        atCommandStart = !inCasePattern();
        continue;
      }
      if (c === '|') {
        if (inCasePattern()) {
          // `a|b)` — pattern alternation, not a pipe
          seg += c;
          i++;
          continue;
        }
        if (cmd[i + 1] === '|') {
          pushStatement('||');
          i += 2;
        } else if (cmd[i + 1] === '&') {
          pushSegment('|&');
          i += 2;
        } else {
          pushSegment('|');
          i++;
        }
        atCommandStart = true;
        continue;
      }
    }

    seg += c;
    i++;
  }

  // unterminated constructs — fall back to single line
  if (squote || dquote || ctx.length > 0) {
    return null;
  }

  pushStatement(null);

  // any empty segment inside a kept statement means something odd — bail
  for (const st of stmts) {
    if (st.segments.some((s) => s.text === '')) return null;
  }
  return stmts;
}

export interface ThemeLike {
  fg: (color: string, text: string) => string;
  bold: (text: string) => string;
}

interface RenderAtom {
  segments: PrettySegment[];
  suffix: string | null;
  /** Keyword appended after the statement's suffix, e.g. `then` / `do`. */
  trailing?: string;
  indent: number;
  kind?: PrettyStatement['kind'];
}

const CASE_TERMINATORS = new Set([';;', ';&', ';;&']);

function firstWord(text: string): string {
  const m = /^([A-Za-z_][A-Za-z0-9_]*)/.exec(text);
  return m ? m[1] : '';
}

/** Turn statements into display lines, splitting `then`/`do`/`else` off the following command. */
function buildAtoms(stmts: PrettyStatement[]): RenderAtom[] {
  const atoms: RenderAtom[] = [];

  const pushAtom = (atom: RenderAtom) => {
    if (atom.suffix && CASE_TERMINATORS.has(atom.suffix)) {
      const term = atom.suffix;
      atom.suffix = null;
      atoms.push(atom);
      atoms.push({
        segments: [{ text: term, pipeOp: '|' }],
        suffix: null,
        indent: 0,
        kind: 'case-terminator',
      });
    } else {
      atoms.push(atom);
    }
  };

  const isCommentAtom = (atom: RenderAtom) =>
    atom.segments.length === 1 && atom.segments[0].text.trimStart().startsWith('#');

  /** Previous non-comment atom: `then`/`in`/`{` may follow a comment line. */
  const prevCode = () => {
    for (let k = atoms.length - 1; k >= 0; k--) {
      if (!isCommentAtom(atoms[k])) return atoms[k];
    }
    return undefined;
  };

  for (const st of stmts) {
    const segments = st.segments.map((s) => ({ ...s }));
    const suffix = st.suffix;
    const kind = st.kind;
    const first = segments[0];
    const text = first.text;

    // Standalone `;;` statement produced for an empty case arm.
    if (kind === 'case-terminator') {
      atoms.push({ segments, suffix, indent: 0, kind });
      continue;
    }

    // `case x` + newline + `in` — join the header back together.
    if (kind === 'case-header' && text === 'in') {
      const prev = prevCode();
      if (prev && prev.segments.length === 1) {
        prev.segments[0].text += ' in';
        prev.kind = 'case-header';
        continue;
      }
    }

    // `{` on its own line after a function header — attach it.
    if (kind === 'block-open' && text === '{') {
      const prev = prevCode();
      if (
        prev
        && prev.segments.length === 1
        && /(?:^|\s)(?:function\s+[^\s(){};|&]+|[^\s(){};|&]+\s*\(\))\s*$/.test(
          prev.segments[0].text,
        )
      ) {
        prev.segments[0].text += ' {';
        prev.kind = 'block-open';
        continue;
      }
    }

    // `then`/`do`/`else` on the same line as the command that follows.
    // Case patterns are never keyword statements (`then )` is a pattern).
    const m = kind === 'case-pattern' ? null : /^(then|do|else)(?:\s+([\s\S]+))?$/.exec(text);
    if (m) {
      const keyword = m[1];
      const rest = m[2];
      const prev = prevCode();
      if ((keyword === 'then' || keyword === 'do') && prev) {
        prev.trailing = `${prev.trailing ?? ''} ${keyword}`;
        if (rest === undefined) {
          // keyword alone: its suffix (if any) would be an empty body
          continue;
        }
      } else {
        const keywordAtom: RenderAtom = {
          segments: [{ text: keyword, pipeOp: '|' }],
          suffix: rest === undefined ? suffix : null,
          indent: 0,
        };
        pushAtom(keywordAtom);
        if (rest === undefined) continue;
      }
      first.text = rest;
      pushAtom({ segments, suffix, indent: 0, kind });
      continue;
    }

    pushAtom({ segments, suffix, indent: 0, kind });
  }

  return atoms;
}

/** Assign one indentation level per atom, driven by shell block keywords. */
function assignIndent(atoms: RenderAtom[]) {
  let indent = 0;
  const caseStack: number[] = [];

  for (const atom of atoms) {
    const text = atom.segments[0].text;
    const word = firstWord(text);
    const isPattern = atom.kind === 'case-pattern';
    const isTerm = atom.kind === 'case-terminator';

    // --- dedent before printing ---
    if (atom.kind === 'block-close') {
      indent = Math.max(0, indent - 1);
    } else if (isPattern || isTerm || atom.kind === 'block-open') {
      // These lines keep the current indent.
    } else if (atom.kind === 'case-header') {
      // A case header can be the condition of `elif case ... in`.
      if (word === 'elif') indent = Math.max(0, indent - 1);
    } else if (word === 'fi' || word === 'done') {
      indent = Math.max(0, indent - 1);
    } else if (word === 'esac') {
      const base = caseStack.pop();
      indent = base ?? Math.max(0, indent - 1);
    } else if (word === 'else' || word === 'elif') {
      indent = Math.max(0, indent - 1);
    }

    atom.indent = indent;

    // --- indent after printing ---
    if (isTerm) {
      indent = Math.max(0, indent - 1);
      continue;
    }
    if (isPattern) {
      indent++;
      continue;
    }
    if (atom.kind === 'case-header') {
      caseStack.push(indent);
      indent++;
      continue;
    }
    if (atom.kind === 'block-open') {
      indent++;
      continue;
    }

    const trailing = atom.trailing?.trim();
    if (trailing === 'then' || trailing === 'do' || word === 'then' || word === 'do') {
      indent++;
    } else if (word === 'else') {
      indent++;
    }
  }
}

function formatSuffix(suffix: string): string {
  if (suffix === ';' || CASE_TERMINATORS.has(suffix)) return suffix;
  return ` ${suffix}`;
}

/**
 * Render a command as styled transcript lines (first line starts with "$ ").
 * Returns null when pretty-printing does not apply (single statement, no
 * pipes, or malformed input) — caller falls back to the default look.
 */
export function formatPrettyCommand(
  cmd: string,
  theme: ThemeLike,
  maxLines: number = MAX_RENDER_LINES,
): string[] | null {
  const stmts = splitShellCommand(cmd);
  if (!stmts) return null;
  const hasSplit = stmts.length > 1 || stmts.some((s) => s.segments.length > 1);
  if (!hasSplit) return null;

  const atoms = buildAtoms(stmts);
  if (atoms.length === 0) return null;
  assignIndent(atoms);

  const lines: string[] = [];
  let first = true;
  for (const atom of atoms) {
    const base = `  ${'  '.repeat(atom.indent)}`;
    for (let j = 0; j < atom.segments.length; j++) {
      const segment = atom.segments[j];
      const segLines = segment.text.split('\n');
      // Heredoc bodies are displayed one level deeper so they stay visually
      // distinct from a following statement at the same block depth.
      const heredocBody = segLines.length > 1
        && /<<[-~]?(?!<)\s*['"]?[A-Za-z0-9_\\$]/.test(segLines[0]);
      for (let k = 0; k < segLines.length; k++) {
        const body = segLines[k];
        if (j === 0 && k === 0) {
          const prefix = first ? '$ ' : base;
          if (atom.kind === 'case-terminator') {
            lines.push(theme.fg('dim', `${prefix}${body}`));
          } else {
            lines.push(theme.fg('toolTitle', theme.bold(`${prefix}${body}`)));
          }
          first = false;
        } else if (j === 0) {
          // heredoc body / line continuation
          lines.push(theme.fg('toolOutput', `${base}${heredocBody ? '  ' : ''}${body}`));
        } else if (k === 0) {
          lines.push(
            theme.fg('dim', `${base}${segment.pipeOp} `) + theme.fg('toolTitle', theme.bold(body)),
          );
        } else {
          lines.push(theme.fg('toolOutput', `${base}${body}`));
        }
      }
    }
    const last = lines.length - 1;
    if (atom.suffix) lines[last] += theme.fg('dim', formatSuffix(atom.suffix));
    if (atom.trailing) lines[last] += theme.fg('dim', atom.trailing);
  }

  if (lines.length > maxLines) {
    const extra = lines.length - maxLines;
    lines.length = maxLines;
    lines.push(theme.fg('muted', `… +${extra} lines`));
  }
  return lines;
}
