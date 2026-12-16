/**
 * Shell guard: refuses commands that would print credential files, secret-manager values or keychain secrets to the
 * terminal, where the value would land in the transcript. Commands are tokenised (quotes, escapes, redirections,
 * pipelines, substitutions and heredocs), so quoted text or a heredoc that merely mentions a command is not refused.
 */
const KEYCHAIN_REFUSAL = "Reading secrets from the macOS keychain is blocked. Get the secret with `blindfold.get` (or `tools.blindfold.get` in Code Mode), or ask the user.";
const CREDENTIAL_REFUSAL = "Refused: printing a credential file or secret-manager value to the shell output is blocked because the value would land in the transcript. Check whether a file exists with `test -f`, query non-secret configuration such as `npm config get registry`, or pass the secret through blindfold: `tools.blindfold.get` returns it to your code, and shell commands receive it as an environment variable only when they name it.";
const SEPARATOR = new Set([";", "&", "|", "\n"]);
const ASSIGNMENT = /^[A-Za-z_][A-Za-z0-9_]*=/;
const VAR_SETTERS = new Set(["export", "local", "declare", "readonly", "typeset"]);
const WRAPPERS = new Set(["sudo", "env", "command", "nohup", "time", "exec", "builtin", "do", "then", "else", "elif", "if", "while", "until", "!"]);
const WRAPPER_VALUE_OPTIONS = new Set(["-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-T", "-U", "-R", "--user", "--group", "--chdir", "--host", "--prompt", "--role", "--type", "--command-timeout", "--other-user", "--unset"]);
const base = (word) => word.slice(word.lastIndexOf("/") + 1);
/** Skip the bodies of pending heredocs starting at `start` (just after the declaring newline). */
function skipHeredocs(source, start, heredocs) {
    let index = start;
    while (heredocs.length > 0) {
        const { delimiter, stripTabs } = heredocs.shift();
        while (index < source.length) {
            const newline = source.indexOf("\n", index);
            const lineEnd = newline === -1 ? source.length : newline;
            const raw = source.slice(index, lineEnd).replace(/\r$/, "");
            const line = stripTabs ? raw.replace(/^\t+/, "") : raw;
            index = newline === -1 ? source.length : newline + 1;
            if (line === delimiter)
                break;
        }
    }
    return index;
}
/** Recognise a heredoc operator (`<<`, `<<-`) at `open`, returning its delimiter and where the delimiter word ends. */
function heredocAt(source, open) {
    if (source[open] !== "<" || source[open + 1] !== "<" || source[open + 2] === "<")
        return undefined;
    const stripTabs = source[open + 2] === "-";
    let index = open + (stripTabs ? 3 : 2);
    while (source[index] === " " || source[index] === "\t")
        index++;
    let delimiter = "";
    while (index < source.length) {
        const char = source[index];
        if (char === "'") {
            const close = source.indexOf("'", index + 1);
            const end = close === -1 ? source.length : close;
            delimiter += source.slice(index + 1, end);
            index = close === -1 ? source.length : close + 1;
            continue;
        }
        if (char === '"') {
            index++;
            while (index < source.length && source[index] !== '"') {
                if (source[index] === "\\" && index + 1 < source.length && '"\\$`\n'.includes(source[index + 1])) {
                    if (source[index + 1] !== "\n")
                        delimiter += source[index + 1];
                    index += 2;
                    continue;
                }
                delimiter += source[index];
                index++;
            }
            if (index < source.length)
                index++;
            continue;
        }
        if (char === "\\" && index + 1 < source.length) {
            if (source[index + 1] !== "\n")
                delimiter += source[index + 1];
            index += 2;
            continue;
        }
        if (char === " " || char === "\t" || char === "\n" || char === "\r" || char === ";" || char === "&" || char === "|" || char === "(" || char === ")" || char === "<" || char === ">")
            break;
        delimiter += char;
        index++;
    }
    return { heredoc: { delimiter, stripTabs }, end: index };
}
/** Extract the balanced parenthesised text starting at `open` (the index of `(`). */
function extractParen(source, open) {
    let depth = 0;
    let index = open;
    let quote = null;
    const heredocs = [];
    while (index < source.length) {
        const char = source[index];
        if (quote === "'") {
            if (char === "'")
                quote = null;
            index++;
            continue;
        }
        if (quote === '"') {
            if (char === "\\" && index + 1 < source.length)
                index += 2;
            else {
                if (char === '"')
                    quote = null;
                index++;
            }
            continue;
        }
        if (char === "\\" && index + 1 < source.length) {
            index += 2;
            continue;
        }
        if (char === "'" || char === '"') {
            quote = char;
            index++;
            continue;
        }
        if (char === "`") {
            index = extractBacktick(source, index).end;
            continue;
        }
        if (char === "#" && (index === open + 1 || " \t\n;&|()".includes(source[index - 1]))) {
            const newline = source.indexOf("\n", index);
            index = newline === -1 ? source.length : newline;
            continue;
        }
        if (char === "<" && source[index + 1] === "<") {
            const heredoc = heredocAt(source, index);
            if (heredoc) {
                heredocs.push(heredoc.heredoc);
                index = heredoc.end;
                continue;
            }
        }
        if (char === "\n" && heredocs.length > 0) {
            index = skipHeredocs(source, index + 1, heredocs);
            continue;
        }
        if (char === "(") {
            depth++;
            index++;
            continue;
        }
        if (char === ")") {
            depth--;
            if (depth === 0)
                return { inner: source.slice(open + 1, index), end: index + 1 };
            index++;
            continue;
        }
        index++;
    }
    return { inner: source.slice(open + 1), end: source.length };
}
function extractBacktick(source, open) {
    let index = open + 1;
    let quote = null;
    const heredocs = [];
    while (index < source.length) {
        const char = source[index];
        if (quote === "'") {
            if (char === "'")
                quote = null;
            index++;
            continue;
        }
        if (quote === '"') {
            if (char === "\\" && index + 1 < source.length)
                index += 2;
            else {
                if (char === '"')
                    quote = null;
                index++;
            }
            continue;
        }
        if (char === "\\" && index + 1 < source.length) {
            index += 2;
            continue;
        }
        if (char === "'" || char === '"') {
            quote = char;
            index++;
            continue;
        }
        if (char === "`")
            return { inner: source.slice(open + 1, index), end: index + 1 };
        if (char === "#" && (index === open + 1 || " \t\n;&|()".includes(source[index - 1]))) {
            const newline = source.indexOf("\n", index);
            index = newline === -1 ? source.length : newline;
            continue;
        }
        if (char === "<" && source[index + 1] === "<") {
            const heredoc = heredocAt(source, index);
            if (heredoc) {
                heredocs.push(heredoc.heredoc);
                index = heredoc.end;
                continue;
            }
        }
        if (char === "\n" && heredocs.length > 0) {
            index = skipHeredocs(source, index + 1, heredocs);
            continue;
        }
        index++;
    }
    return { inner: source.slice(open + 1), end: source.length };
}
/**
 * Tokenise a command line loosely like the shell: simple commands of words with quotes and escapes resolved,
 * redirections pulled out as targets, heredoc bodies skipped, and command substitutions parsed recursively.
 */
function parse(command, capturedContext) {
    const allChains = [];
    let index = 0;
    let words = [];
    let redirects = [];
    let chainSegments = [];
    let wordText = "";
    let wordDynamic = false;
    let wordQuoted = false;
    let wordStarted = false;
    let pendingRedirect = null;
    const heredocs = [];
    const endWord = () => {
        if (!wordStarted)
            return;
        const word = { text: wordText, dynamic: wordDynamic, quoted: wordQuoted };
        wordText = "";
        wordDynamic = false;
        wordQuoted = false;
        wordStarted = false;
        if (pendingRedirect) {
            const { op, fd } = pendingRedirect;
            pendingRedirect = null;
            redirects.push({ op, ...(fd !== undefined ? { fd } : {}), target: word.text });
            if (op === "<<" || op === "<<-")
                heredocs.push({ delimiter: word.text, stripTabs: op === "<<-" });
            return;
        }
        words.push(word);
    };
    const endSegment = (piped) => {
        endWord();
        pendingRedirect = null;
        if (words.length > 0 || redirects.length > 0)
            chainSegments.push({ words, redirects, piped });
        words = [];
        redirects = [];
    };
    const endChain = () => {
        endSegment(false);
        if (chainSegments.length > 0) {
            allChains.push({ segments: chainSegments, captured: capturedContext });
            chainSegments = [];
        }
    };
    const consumeHeredocs = () => {
        index = skipHeredocs(command, index, heredocs);
    };
    const isCapturingAssignment = () => {
        if (capturedContext)
            return true;
        if (!ASSIGNMENT.test(wordText))
            return false;
        let setter = false;
        for (const word of words) {
            if (ASSIGNMENT.test(word.text))
                continue;
            if (!setter && VAR_SETTERS.has(base(word.text))) {
                setter = true;
                continue;
            }
            return false;
        }
        return true;
    };
    const readSubstitution = (openParenIndex, endOffset) => {
        if (command[openParenIndex + 1] === "(") {
            // Arithmetic expansion: not a command.
            const { inner, end } = extractParen(command, openParenIndex);
            wordDynamic = true;
            wordStarted = true;
            wordText += "$((" + inner + "))";
            index = end;
            return;
        }
        const { inner, end } = extractParen(command, openParenIndex);
        const capture = isCapturingAssignment();
        allChains.push(...parse(inner, capturedContext || capture));
        wordDynamic = true;
        wordStarted = true;
        wordText += "$()";
        index = end;
    };
    while (index < command.length) {
        const char = command[index];
        const next = command[index + 1];
        if (char === "'") {
            const close = command.indexOf("'", index + 1);
            const end = close === -1 ? command.length : close;
            wordText += command.slice(index + 1, end);
            wordQuoted = true;
            wordStarted = true;
            index = close === -1 ? command.length : close + 1;
            continue;
        }
        if (char === '"') {
            index++;
            wordQuoted = true;
            wordStarted = true;
            while (index < command.length && command[index] !== '"') {
                const inner = command[index];
                if (inner === "\\" && index + 1 < command.length) {
                    const escaped = command[index + 1];
                    if (escaped === '"' || escaped === "\\" || escaped === "$" || escaped === "`" || escaped === "\n") {
                        if (escaped !== "\n")
                            wordText += escaped;
                    }
                    else {
                        wordText += inner + escaped;
                    }
                    index += 2;
                    continue;
                }
                if (inner === "$" && command[index + 1] === "(") {
                    readSubstitution(index + 1, true);
                    continue;
                }
                if (inner === "$")
                    wordDynamic = true;
                if (inner === "`") {
                    const { inner: body, end } = extractBacktick(command, index);
                    const capture = isCapturingAssignment();
                    allChains.push(...parse(body, capturedContext || capture));
                    wordDynamic = true;
                    wordText += "``";
                    index = end;
                    continue;
                }
                wordText += inner;
                index++;
            }
            if (index < command.length)
                index++;
            continue;
        }
        if (char === "\\" && index + 1 < command.length) {
            wordText += command[index + 1];
            wordQuoted = true;
            wordStarted = true;
            index += 2;
            continue;
        }
        if (char === "$" && next === "(") {
            readSubstitution(index + 1, false);
            continue;
        }
        if (char === "`") {
            const { inner, end } = extractBacktick(command, index);
            const capture = isCapturingAssignment();
            allChains.push(...parse(inner, capturedContext || capture));
            wordDynamic = true;
            wordStarted = true;
            wordText += "``";
            index = end;
            continue;
        }
        if (char === "$") {
            wordDynamic = true;
            wordStarted = true;
            wordText += char;
            index++;
            continue;
        }
        // Process substitution `<(...)` / `>(...)` is a word, not a redirection.
        if ((char === "<" || char === ">") && next === "(") {
            const { inner, end } = extractParen(command, index + 1);
            allChains.push(...parse(inner, capturedContext));
            wordDynamic = true;
            wordStarted = true;
            wordText += "$()";
            index = end;
            continue;
        }
        // Redirections.
        const redirectStart = char === ">" || char === "<" || (char === "&" && next === ">");
        const descriptorStart = (char === ">" || char === "<") && wordStarted && !wordQuoted && /^\d+$/.test(wordText);
        if (redirectStart || descriptorStart) {
            if (pendingRedirect && wordStarted)
                endWord();
            let fd;
            if (descriptorStart) {
                if (pendingRedirect === null && /^\d+$/.test(wordText))
                    fd = Number(wordText);
                wordText = "";
                wordDynamic = false;
                wordQuoted = false;
                wordStarted = false;
            }
            else if (wordStarted) {
                endWord();
            }
            if (char === "&") {
                if (command[index + 2] === ">") {
                    pendingRedirect = { op: "&>>" };
                    index += 3;
                }
                else {
                    pendingRedirect = { op: "&>" };
                    index += 2;
                }
                continue;
            }
            if (char === ">") {
                if (next === ">") {
                    pendingRedirect = { op: ">>", ...(fd !== undefined ? { fd } : {}) };
                    index += 2;
                }
                else if (next === "|") {
                    pendingRedirect = { op: ">|", ...(fd !== undefined ? { fd } : {}) };
                    index += 2;
                }
                else if (next === "&") {
                    pendingRedirect = { op: ">&", ...(fd !== undefined ? { fd } : {}) };
                    index += 2;
                }
                else {
                    pendingRedirect = { op: ">", ...(fd !== undefined ? { fd } : {}) };
                    index++;
                }
                continue;
            }
            if (next === "<") {
                if (command[index + 2] === "<") {
                    pendingRedirect = { op: "<<<", ...(fd !== undefined ? { fd } : {}) };
                    index += 3;
                }
                else if (command[index + 2] === "-") {
                    pendingRedirect = { op: "<<-", ...(fd !== undefined ? { fd } : {}) };
                    index += 3;
                }
                else {
                    pendingRedirect = { op: "<<", ...(fd !== undefined ? { fd } : {}) };
                    index += 2;
                }
            }
            else if (next === ">") {
                pendingRedirect = { op: "<>", ...(fd !== undefined ? { fd } : {}) };
                index += 2;
            }
            else {
                pendingRedirect = { op: "<", ...(fd !== undefined ? { fd } : {}) };
                index++;
            }
            continue;
        }
        if (char === "|" && next === "|") {
            endChain();
            index += 2;
            continue;
        }
        if (char === "|") {
            endWord();
            endSegment(true);
            index++;
            continue;
        }
        if (char === "&" && next === "&") {
            endChain();
            index += 2;
            continue;
        }
        if (SEPARATOR.has(char) || char === "(" || char === ")") {
            const newline = char === "\n";
            endChain();
            index++;
            if (newline)
                consumeHeredocs();
            continue;
        }
        if (char === " " || char === "\t" || char === "\r") {
            endWord();
            index++;
            continue;
        }
        if (char === "#" && !wordStarted) {
            while (index < command.length && command[index] !== "\n")
                index++;
            continue;
        }
        wordText += char;
        wordStarted = true;
        index++;
    }
    endChain();
    return allChains;
}
/** Where the command word starts, past assignments, wrappers and wrapper options. */
function commandAt(words) {
    let index = 0;
    while (index < words.length) {
        const text = words[index].text;
        if (ASSIGNMENT.test(text)) {
            index++;
            continue;
        }
        if (text.startsWith("-")) {
            if (WRAPPER_VALUE_OPTIONS.has(text))
                index++;
            index++;
            continue;
        }
        if (WRAPPERS.has(base(text))) {
            index++;
            continue;
        }
        return index;
    }
    return -1;
}
function commandOf(segment) {
    const at = commandAt(segment.words);
    if (at === -1)
        return undefined;
    const first = segment.words[at];
    if (first.dynamic || first.text === "")
        return undefined;
    return {
        name: base(first.text),
        args: segment.words.slice(at + 1).map((word) => word.text),
        words: segment.words.slice(at + 1),
    };
}
// --- Credential file paths ---
const HOME_FILES = new Set([
    ".npmrc",
    ".yarnrc.yml",
    ".pypirc",
    ".netrc",
    ".git-credentials",
    ".docker/config.json",
    ".aws/credentials",
    ".config/gh/hosts.yml",
    ".kube/config",
]);
const ENV_ALLOWED_SUFFIXES = [".example", ".sample", ".template"];
const SSH_KEYS = new Set(["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"]);
const hasGlob = (path) => path.includes("*") || path.includes("?") || /\[[^\]]*\]/.test(path);
function normalizePath(raw) {
    let path = raw.trim();
    if (path === "")
        return "";
    path = path.replace(/^\$\{HOME\}(?=$|\/)/, "~").replace(/^\$HOME(?=$|\/)/, "~");
    path = path.replace(/^\/Users\/[^/]+(?=$|\/)/, "~").replace(/^\/home\/[^/]+(?=$|\/)/, "~").replace(/^\/root(?=$|\/)/, "~");
    path = path.replace(/\/{2,}/g, "/").replace(/\/\.\//g, "/");
    while (path.startsWith("./"))
        path = path.slice(2);
    if (path.length > 1)
        path = path.replace(/\/+$/, "");
    return path;
}
function globTokens(pattern) {
    const tokens = [];
    let index = 0;
    while (index < pattern.length) {
        const char = pattern[index];
        if (char === "*") {
            tokens.push({ kind: "star" });
            while (pattern[index + 1] === "*")
                index++;
            index++;
            continue;
        }
        if (char === "?") {
            tokens.push({ kind: "any" });
            index++;
            continue;
        }
        if (char === "[") {
            const close = pattern.indexOf("]", index + 1);
            if (close !== -1) {
                tokens.push({ kind: "class", source: pattern.slice(index + 1, close) });
                index = close + 1;
                continue;
            }
        }
        tokens.push({ kind: "literal", char });
        index++;
    }
    return tokens;
}
function classMatches(source, char) {
    const negated = source.startsWith("!") || source.startsWith("^");
    const body = negated ? source.slice(1) : source;
    let matched = false;
    for (let index = 0; index < body.length; index++) {
        if (index + 2 < body.length && body[index + 1] === "-") {
            if (char >= body[index] && char <= body[index + 2])
                matched = true;
            index += 2;
            continue;
        }
        if (body[index] === char)
            matched = true;
    }
    return negated ? !matched : matched;
}
function classRegex(source) {
    const negated = source.startsWith("!") || source.startsWith("^");
    const body = (negated ? source.slice(1) : source).replace(/\\/g, "\\\\").replace(/\]/g, "\\]");
    return `[${negated ? "^" : ""}${body}]`;
}
function globRegex(pattern) {
    const source = globTokens(pattern)
        .map((token) => {
        if (token.kind === "literal")
            return token.char.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        if (token.kind === "star")
            return ".*";
        if (token.kind === "any")
            return ".";
        return classRegex(token.source);
    })
        .join("");
    try {
        return new RegExp(`^${source}$`);
    }
    catch {
        return new RegExp(`^${pattern.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`);
    }
}
/** Shell globbing in one path component: wildcards and classes never match a leading dot unless the pattern starts with one. */
function componentMatches(pattern, value) {
    if (value.startsWith(".") && !pattern.startsWith("."))
        return false;
    return globRegex(pattern).test(value);
}
const CLASS_SAMPLE = ["a", "x", ".", "m", "e", "p", "s", "t", "r", "l", "0", "1", "c", "d", "n", "v", "h", "y"];
const STAR_SAMPLE = ["x", "a.pem", "", ".pem", "x."];
const ANY_SAMPLE = ["x", ".", "m", "e", "p", "a"];
function tokenChoices(token) {
    if (token.kind === "literal")
        return [token.char];
    if (token.kind === "star")
        return STAR_SAMPLE;
    if (token.kind === "any")
        return ANY_SAMPLE;
    const matched = CLASS_SAMPLE.filter((char) => classMatches(token.source, char));
    if (matched.length > 0)
        return matched;
    const first = token.source.replace(/^[!^]/, "")[0];
    return first && first !== "-" ? [first] : ["a"];
}
/** Whether a glob component can match any value accepted by `accepts`, under shell's leading-dot rule. */
function patternHasMatching(pattern, accepts) {
    const tokens = globTokens(pattern);
    if (tokens.length === 0)
        return accepts("") && componentMatches(pattern, "");
    const choices = tokens.map(tokenChoices);
    let budget = 4000;
    const walk = (index, value) => {
        if (budget-- <= 0)
            return false;
        if (index === tokens.length)
            return accepts(value) && componentMatches(pattern, value);
        for (const choice of choices[index])
            if (walk(index + 1, value + choice))
                return true;
        return false;
    };
    return walk(0, "");
}
function isEnvNameLiteral(name) {
    if (name === ".env")
        return true;
    if (!name.startsWith(".env."))
        return false;
    return !ENV_ALLOWED_SUFFIXES.some((suffix) => name.endsWith(suffix));
}
const ANY_FILE = Symbol("any-credential-file");
const ANY_PEM = Symbol("any-pem-key");
const CREDENTIAL_TEMPLATES = [
    [".npmrc"],
    [".yarnrc.yml"],
    [".pypirc"],
    [".netrc"],
    [".git-credentials"],
    [".docker", "config.json"],
    [".aws", "credentials"],
    [".aws", "sso", "cache", ANY_FILE],
    [".config", "gh", "hosts.yml"],
    [".kube", "config"],
    [".ssh", "id_rsa"],
    [".ssh", "id_ed25519"],
    [".ssh", "id_ecdsa"],
    [".ssh", "id_dsa"],
    [".ssh", ANY_PEM],
];
function templatePartMatches(pattern, target) {
    if (target === ANY_FILE)
        return patternHasMatching(pattern, (value) => value.length > 0);
    if (target === ANY_PEM)
        return patternHasMatching(pattern, (value) => value.endsWith(".pem"));
    return componentMatches(pattern, target);
}
function globMatchesCredentialPath(path) {
    const last = path.slice(path.lastIndexOf("/") + 1);
    if (patternHasMatching(last, isEnvNameLiteral))
        return true;
    let relative;
    if (path.startsWith("~/"))
        relative = path.slice(2);
    else if (path.startsWith("~") || path.startsWith("/"))
        return false;
    else
        relative = path;
    if (relative === "")
        return false;
    const components = relative.split("/");
    return CREDENTIAL_TEMPLATES.some((template) => template.length === components.length && template.every((part, index) => templatePartMatches(components[index], part)));
}
function isCredentialPath(raw) {
    const path = normalizePath(raw);
    if (path === "")
        return false;
    if (hasGlob(path))
        return globMatchesCredentialPath(path);
    const last = path.slice(path.lastIndexOf("/") + 1);
    if (isEnvNameLiteral(last))
        return true;
    let relative = path;
    if (relative.startsWith("~/"))
        relative = relative.slice(2);
    else if (relative.startsWith("~") || relative.startsWith("/"))
        return false;
    if (relative === "")
        return false;
    if (HOME_FILES.has(relative))
        return true;
    if (relative === ".aws/sso/cache" || relative.startsWith(".aws/sso/cache/"))
        return true;
    if (relative.startsWith(".ssh/")) {
        const rest = relative.slice(".ssh/".length);
        if (rest.includes("/"))
            return false;
        if (SSH_KEYS.has(rest) || rest.endsWith(".pem"))
            return true;
    }
    return false;
}
function credentialMentionedInCode(code) {
    const mention = /(?:~\/|\$HOME\/|\$\{HOME\}\/|\/Users\/[^/\s'"]+\/)?[A-Za-z0-9_.@*+${}?/-]*(?:\.npmrc|\.yarnrc\.yml|\.pypirc|\.netrc|\.git-credentials|\.docker\/config\.json|\.aws\/credentials|\.aws\/sso\/cache\/[^\s'"]*|\.config\/gh\/hosts\.yml|\.kube\/config|\.ssh\/(?:id_rsa|id_ed25519|id_ecdsa|id_dsa|[^\s'"]*\.pem)|\.env(?:\.[A-Za-z0-9_-]+)*)/g;
    for (const match of code.matchAll(mention)) {
        const text = match[0];
        if (isCredentialPath(text))
            return true;
        if (text.startsWith("/") && isCredentialPath(text.slice(1)))
            return true;
    }
    return false;
}
// --- Reading commands ---
const SIMPLE_READERS = new Set(["cat", "less", "more", "head", "tail", "bat", "batcat", "strings", "xxd", "od", "base64", "cut", "tac", "nl", "hexdump"]);
const GREP_READERS = new Set(["grep", "egrep", "fgrep", "rg"]);
const SCRIPT_READERS = new Set(["sed", "awk", "gawk", "mawk"]);
const NODE_NAMES = new Set(["node", "nodejs", "deno", "bun"]);
const PYTHON_NAME = /^python(?:\d+(?:\.\d+)?)?$/;
const VALUE_OPTIONS = {
    head: new Set(["-n", "-c", "--lines", "--bytes", "-w"]),
    tail: new Set(["-n", "-c", "--lines", "--bytes", "-s", "--sleep-interval", "--pid"]),
    cut: new Set(["-d", "-f", "-c", "-b", "--delimiter", "--fields", "--characters", "--bytes", "--output-delimiter"]),
    base64: new Set(["-w", "--wrap"]),
    strings: new Set(["-n", "-t", "-e", "--bytes", "--radix", "--encoding"]),
    xxd: new Set(["-s", "-l", "-c", "-g", "-o", "-n"]),
    od: new Set(["-j", "-N", "-t", "-w", "-A", "-S", "--skip-bytes", "--read-bytes", "--format", "--width", "--address-radix"]),
    bat: new Set(["-l", "-H", "-r", "-c", "--line-range", "--highlight-line", "--style", "--lang", "--theme", "--color", "--wrap", "--terminal-width", "--tabs", "--diff-context"]),
    less: new Set(["-x", "-y", "-z", "-b", "-h", "-j", "-k", "-O", "-P", "-T", "-D", "--tabs", "--shift"]),
    more: new Set(["-n", "-t"]),
    tac: new Set(["-s", "--separator"]),
    nl: new Set(["-b", "-d", "-f", "-h", "-i", "-l", "-n", "-s", "-v", "-w"]),
    hexdump: new Set(["-n", "-s", "-e", "-f"]),
    jq: new Set(["-L", "--indir", "--argfile"]),
};
const GREP_VALUE_OPTIONS = new Set(["-m", "-A", "-B", "-C", "-g", "-T", "--glob", "--include", "--exclude", "--exclude-dir", "--max-count", "--after-context", "--before-context", "--context", "--type", "--type-not", "--color", "--context-separator", "--field-match-separator", "--label", "--sort"]);
function simpleReaderReads(name, args) {
    const valueOptions = VALUE_OPTIONS[name] ?? new Set();
    const files = [];
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "--") {
            files.push(...args.slice(index + 1));
            break;
        }
        if (arg.startsWith("-") && arg !== "-") {
            if (valueOptions.has(arg))
                index++;
            continue;
        }
        files.push(arg);
    }
    return files.some(isCredentialPath);
}
function grepReads(args) {
    let patternGiven = false;
    const files = [];
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "--") {
            files.push(...args.slice(index + 1));
            break;
        }
        if (arg.startsWith("-") && arg !== "-") {
            let option = arg;
            let inline;
            if (arg.startsWith("--")) {
                const equals = arg.indexOf("=");
                if (equals !== -1) {
                    option = arg.slice(0, equals);
                    inline = arg.slice(equals + 1);
                }
            }
            if (option === "-e" || option === "--regexp") {
                patternGiven = true;
                if (inline === undefined)
                    index++;
                continue;
            }
            if (option === "-f" || option === "--file") {
                patternGiven = true;
                let value = inline;
                if (value === undefined)
                    value = args[++index];
                if (value && isCredentialPath(value))
                    return true;
                continue;
            }
            if (!arg.startsWith("--") && arg.length > 2) {
                if (arg.startsWith("-f")) {
                    patternGiven = true;
                    if (isCredentialPath(arg.slice(2)))
                        return true;
                    continue;
                }
                if (arg.startsWith("-e")) {
                    patternGiven = true;
                    continue;
                }
            }
            if (GREP_VALUE_OPTIONS.has(option) && inline === undefined)
                index++;
            continue;
        }
        if (!patternGiven) {
            patternGiven = true;
            continue;
        }
        files.push(arg);
    }
    return files.some(isCredentialPath);
}
function scriptReads(name, args) {
    const isSed = name === "sed";
    let scriptGiven = false;
    let inPlace = false;
    const files = [];
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "--") {
            files.push(...args.slice(index + 1));
            break;
        }
        if (arg.startsWith("-") && arg !== "-") {
            let option = arg;
            let inline;
            if (arg.startsWith("--")) {
                const equals = arg.indexOf("=");
                if (equals !== -1) {
                    option = arg.slice(0, equals);
                    inline = arg.slice(equals + 1);
                }
            }
            if (isSed && (option === "-i" || option === "--in-place" || (!arg.startsWith("--") && arg.startsWith("-i")))) {
                inPlace = true;
                continue;
            }
            if (option === "-e" || option === "--expression") {
                scriptGiven = true;
                if (inline === undefined)
                    index++;
                continue;
            }
            if (option === "-f" || option === "--file") {
                scriptGiven = true;
                let value = inline;
                if (value === undefined)
                    value = args[++index];
                if (value && isCredentialPath(value))
                    return true;
                continue;
            }
            if (!isSed && (option === "-v" || option === "--assign" || option === "-F" || option === "--field-separator")) {
                if (inline === undefined)
                    index++;
                continue;
            }
            if (!arg.startsWith("--") && arg.length > 2) {
                if (arg.startsWith("-f")) {
                    scriptGiven = true;
                    if (isCredentialPath(arg.slice(2)))
                        return true;
                    continue;
                }
                if (!isSed && arg.startsWith("-e")) {
                    scriptGiven = true;
                    continue;
                }
            }
            continue;
        }
        if (!scriptGiven) {
            scriptGiven = true;
            continue;
        }
        files.push(arg);
    }
    if (isSed && inPlace)
        return false;
    return files.some(isCredentialPath);
}
function jqReads(args) {
    let filterGiven = false;
    const files = [];
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "--") {
            files.push(...args.slice(index + 1));
            break;
        }
        if (arg.startsWith("-") && arg !== "-") {
            let option = arg;
            let inline;
            if (arg.startsWith("--")) {
                const equals = arg.indexOf("=");
                if (equals !== -1) {
                    option = arg.slice(0, equals);
                    inline = arg.slice(equals + 1);
                }
            }
            if (option === "-f" || option === "--from-file") {
                filterGiven = true;
                let value = inline;
                if (value === undefined)
                    value = args[++index];
                if (value && isCredentialPath(value))
                    return true;
                continue;
            }
            if (option === "--arg" || option === "--argjson") {
                index += 2;
                continue;
            }
            if (option === "--slurpfile" || option === "--rawfile") {
                const value = args[index + 2];
                if (value && isCredentialPath(value))
                    return true;
                index += 2;
                continue;
            }
            if (!arg.startsWith("--") && arg.length > 2 && arg.startsWith("-f")) {
                filterGiven = true;
                if (isCredentialPath(arg.slice(2)))
                    return true;
                continue;
            }
            if ((VALUE_OPTIONS.jq?.has(option) || option === "--indir") && inline === undefined)
                index++;
            continue;
        }
        if (!filterGiven) {
            filterGiven = true;
            continue;
        }
        files.push(arg);
    }
    return files.some(isCredentialPath);
}
function pythonInlineReads(args) {
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "-c") {
            const code = args[++index];
            if (code && credentialMentionedInCode(code))
                return true;
            continue;
        }
        if (!arg.startsWith("--") && arg.startsWith("-c") && arg.length > 2) {
            if (credentialMentionedInCode(arg.slice(2)))
                return true;
        }
    }
    return false;
}
function nodeInlineReads(args) {
    for (let index = 0; index < args.length; index++) {
        const arg = args[index];
        if (arg === "-e" || arg === "--eval" || arg === "-p" || arg === "--print") {
            const code = args[++index];
            if (code && credentialMentionedInCode(code))
                return true;
            continue;
        }
        if (arg.startsWith("--eval=") || arg.startsWith("--print=")) {
            if (credentialMentionedInCode(arg.slice(arg.indexOf("=") + 1)))
                return true;
        }
    }
    return false;
}
function credentialFileRefused(segment) {
    for (const redirect of segment.redirects) {
        if ((redirect.op === "<" || redirect.op === "<>") && (redirect.fd === undefined || redirect.fd === 0) && isCredentialPath(redirect.target))
            return true;
    }
    const command = commandOf(segment);
    if (!command)
        return false;
    const { name, args } = command;
    if (name === "source" || name === ".")
        return args.some((arg) => !arg.startsWith("-") && isCredentialPath(arg));
    if (PYTHON_NAME.test(name))
        return pythonInlineReads(args);
    if (NODE_NAMES.has(name))
        return nodeInlineReads(args);
    if (GREP_READERS.has(name))
        return grepReads(args);
    if (SCRIPT_READERS.has(name))
        return scriptReads(name, args);
    if (name === "jq")
        return jqReads(args);
    if (SIMPLE_READERS.has(name))
        return simpleReaderReads(name, args);
    return false;
}
// --- Keychain reads ---
const KEYCHAIN_SUBCOMMANDS = new Set(["find-generic-password", "find-internet-password", "dump-keychain"]);
function keychainRefused(segment) {
    const command = commandOf(segment);
    if (!command || command.name !== "security")
        return false;
    for (const word of command.words) {
        if (word.dynamic)
            continue;
        if (word.text.startsWith("-"))
            continue;
        return KEYCHAIN_SUBCOMMANDS.has(word.text);
    }
    return false;
}
// --- AWS secret-manager reads ---
const AWS_GLOBAL_VALUE_OPTIONS = new Set(["--profile", "--region", "--output", "--query", "--endpoint-url", "--color", "--cli-read-timeout", "--cli-connect-timeout", "--ca-bundle", "--cli-binary-format", "--cli-pager"]);
function awsSecretRead(segment) {
    const command = commandOf(segment);
    if (!command || command.name !== "aws")
        return false;
    const positionals = [];
    let withDecryption = false;
    for (let index = 0; index < command.args.length; index++) {
        const arg = command.args[index];
        if (arg === "--with-decryption" || arg.startsWith("--with-decryption="))
            withDecryption = true;
        if (arg.startsWith("-")) {
            if (AWS_GLOBAL_VALUE_OPTIONS.has(arg) && !arg.includes("="))
                index++;
            continue;
        }
        if (positionals.length < 2)
            positionals.push(arg);
    }
    const [service, operation] = positionals;
    if (service === "secretsmanager" && operation === "get-secret-value")
        return true;
    if (service === "ssm" && (operation === "get-parameter" || operation === "get-parameters" || operation === "get-parameters-by-path"))
        return withDecryption;
    return false;
}
function hasStdoutFileRedirect(segment) {
    for (const redirect of segment.redirects) {
        if (redirect.op === "&>" || redirect.op === "&>>")
            return true;
        if (redirect.op === ">" || redirect.op === ">>" || redirect.op === ">|") {
            if (redirect.fd === undefined || redirect.fd === 1)
                return true;
        }
        if (redirect.op === ">&" && (redirect.fd === undefined || redirect.fd === 1)) {
            if (!/^\d+$/.test(redirect.target) && redirect.target !== "-")
                return true;
        }
    }
    return false;
}
function awsPrintsToTerminal(chain, start) {
    let index = start;
    for (;;) {
        const segment = chain.segments[index];
        if (hasStdoutFileRedirect(segment))
            return false;
        if (!segment.piped)
            return true;
        index++;
        if (index >= chain.segments.length)
            return true;
    }
}
export function shellRefusal(command, options) {
    if (!options.blockKeychain && !options.blockCredentialFiles)
        return undefined;
    const chains = parse(command, false);
    const segments = chains.flatMap((chain) => chain.segments);
    if (options.blockKeychain) {
        for (const segment of segments)
            if (keychainRefused(segment))
                return KEYCHAIN_REFUSAL;
    }
    if (options.blockCredentialFiles) {
        for (const segment of segments)
            if (credentialFileRefused(segment))
                return CREDENTIAL_REFUSAL;
        for (const chain of chains) {
            if (chain.captured)
                continue;
            for (let index = 0; index < chain.segments.length; index++) {
                const segment = chain.segments[index];
                if (awsSecretRead(segment) && awsPrintsToTerminal(chain, index))
                    return CREDENTIAL_REFUSAL;
            }
        }
    }
    return undefined;
}
