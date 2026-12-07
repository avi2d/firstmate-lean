import { closeSync, constants, existsSync, fstatSync, openSync, opendirSync, readSync, realpathSync } from "node:fs";
import path from "node:path";

const maxSourceBytes = 64 * 1024;
const maxSourceLookups = 64;
const maxDirectoryEntries = 256;
const shellExtension = /\.(?:sh|bash|zsh)$/;
const simpleGlob = /^[A-Za-z0-9_.+?-]*\*?[A-Za-z0-9_.+?-]*$/;

function inside(root, candidate) {
  const relative = path.relative(root, candidate);
  return relative !== ".." && !relative.startsWith(".." + path.sep) && !path.isAbsolute(relative);
}

function readRegularFile(file) {
  const fd = openSync(file, constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW);
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size > maxSourceBytes) return null;
    const buffer = Buffer.alloc(info.size + 1);
    let total = 0;
    while (total < buffer.length) {
      const count = readSync(fd, buffer, total, buffer.length - total);
      if (count === 0) return buffer.toString("utf8", 0, total);
      total += count;
    }
    return null;
  } finally {
    closeSync(fd);
  }
}

const makefileNames = ["GNUmakefile", "makefile", "Makefile"];
const makeTargetName = /^[A-Za-z0-9_./+-]+$/;

function makeRules(text) {
  const rules = new Map();
  let current = [];
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i];
    const isRecipe = line.startsWith("\t");
    while (line.endsWith("\\") && i + 1 < lines.length) {
      const next = lines[++i];
      line = isRecipe ? line + "\n" + next.replace(/^\t/, "") : line.slice(0, -1) + " " + next;
    }
    if (isRecipe) {
      for (const rule of current) rule.recipe.push(line.slice(1).replace(/^\s*[@+-]*/, ""));
      continue;
    }
    if (!line.trim() || line.trimStart().startsWith("#")) continue;
    const semicolon = line.indexOf(";");
    const comment = line.indexOf("#");
    const inlineRecipe = semicolon >= 0 && (comment < 0 || semicolon < comment);
    const header = inlineRecipe ? line.slice(0, semicolon) : comment < 0 ? line : line.slice(0, comment);
    const match = /^([^:=]+):{1,2}([^:=]*)$/.exec(header);
    current = [];
    if (!match) continue;
    const targets = match[1].trim().split(/\s+/).filter((name) => makeTargetName.test(name));
    const prerequisites = match[2].trim().split(/\s+/).filter((name) => makeTargetName.test(name));
    for (const target of targets) {
      const rule = rules.get(target) ?? { prerequisites: [], recipe: [] };
      rule.prerequisites.push(...prerequisites);
      if (inlineRecipe) rule.recipe.push(line.slice(semicolon + 1).replace(/^\s*[@+-]*/, ""));
      rules.set(target, rule);
      current.push(rule);
    }
  }
  return rules;
}

export function projectSources(scope) {
  const sources = new Map();
  const packages = new Map();
  const makefiles = new Map();
  const projectRoots = new Set(scope.roots.flatMap(({ paths }) => paths));

  function read(cwd, relative) {
    const candidate = path.resolve(cwd, relative);
    const key = JSON.stringify([cwd, candidate]);
    if (sources.has(key)) return sources.get(key);
    if (sources.size >= maxSourceLookups) return null;
    let source = null;
    try {
      const file = realpathSync(candidate);
      const root = realpathSync(cwd);
      if (file !== root && inside(root, file)) {
        const text = readRegularFile(file);
        if (text !== null && !text.includes("\0")) source = { file, text };
      }
    } catch {}
    sources.set(key, source);
    return source;
  }

  function packageManifest(cwd) {
    const dirs = [];
    for (let dir = cwd; dirs.length < 32; dir = path.dirname(dir)) {
      dirs.push(dir);
      if (projectRoots.has(dir) || existsSync(path.join(dir, ".git"))) {
        const manifestDir = dirs.find((parent) => existsSync(path.join(parent, "package.json")));
        return manifestDir ? read(manifestDir, "package.json") : null;
      }
      if (path.dirname(dir) === dir) break;
    }
    return read(cwd, "package.json");
  }

  function packageScript(cwd, name) {
    if (!packages.has(cwd)) {
      const source = packageManifest(cwd);
      let scripts;
      try { scripts = source ? JSON.parse(source.text)?.scripts : null; }
      catch { scripts = null; }
      packages.set(cwd, source && scripts ? { file: source.file, scripts } : null);
    }
    const pkg = packages.get(cwd);
    if (!pkg || typeof pkg.scripts !== "object" || Array.isArray(pkg.scripts)
      || !Object.hasOwn(pkg.scripts, name) || typeof pkg.scripts[name] !== "string") return null;
    return { key: JSON.stringify([pkg.file, name]), cwd: path.dirname(pkg.file), command: pkg.scripts[name] };
  }

  function makeRecipes(cwd, filename, goal) {
    const requested = filename ?? makefileNames.find((name) => existsSync(path.join(cwd, name)));
    if (!requested) return null;
    const source = read(cwd, requested);
    if (!source) return null;
    if (!makefiles.has(source.file)) makefiles.set(source.file, makeRules(source.text));
    const rules = makefiles.get(source.file);
    goal ??= [...rules.keys()].find((name) => !name.startsWith("."));
    if (!rules.has(goal)) return null;
    const pending = [goal];
    const visited = new Set();
    const bodies = [];
    while (pending.length) {
      const target = pending.pop();
      if (visited.has(target) || !rules.has(target)) continue;
      visited.add(target);
      const { prerequisites, recipe } = rules.get(target);
      pending.push(...prerequisites);
      for (const [index, command] of recipe.entries()) {
        bodies.push({ key: JSON.stringify([source.file, target, index]), cwd, command });
      }
    }
    return bodies;
  }

  function shellFiles(cwd, word, explicitInterpreter) {
    if (!explicitInterpreter && !shellExtension.test(word.value)) return [];
    let names = [word.value];
    if (word.unquotedExpansion) {
      const basename = path.basename(word.value);
      const parent = path.dirname(word.value);
      if (!simpleGlob.test(basename) || /[*?\[\]{}]/.test(parent)) return [];
      const pattern = new RegExp("^" + [...basename].map((char) => {
        if (char === "*") return ".*";
        if (char === "?") return ".";
        return char === "." || char === "+" ? "\\" + char : char;
      }).join("") + "$");
      names = [];
      try {
        const root = realpathSync(cwd);
        const parentDir = realpathSync(path.resolve(cwd, parent));
        if (!inside(root, parentDir)) return [];
        const dir = opendirSync(parentDir);
        try {
          for (let i = 0; i < maxDirectoryEntries; i++) {
            const entry = dir.readSync();
            if (!entry) break;
            if (entry.name.startsWith(".") && !basename.startsWith(".")) continue;
            if (pattern.test(entry.name)) names.push(path.join(parentDir, entry.name));
          }
        } finally {
          dir.closeSync();
        }
      } catch { return []; }
    }
    return names.sort().flatMap((name) => {
      const source = read(cwd, name);
      return source ? [{ key: source.file, cwd, command: source.text }] : [];
    });
  }

  return { packageScript, makeRecipes, shellFiles };
}
