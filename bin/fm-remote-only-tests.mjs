import { closeSync, existsSync, openSync, readFileSync, readSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  Lexer, commandPosition, evalPayload, shellHeredocPayloads,
  shellHereStringPayloads, shellInvocation,
} from "./fm-arm-command-policy.mjs";
import { projectSources } from "./fm-remote-only-sources.mjs";

const packageManagers = new Set(["bun", "npm", "pnpm", "yarn"]);
const executors = new Set(["bunx", "npx", "pnpx"]);
const commandPrefixes = new Set(["!", "time", "if", "then", "elif", "else", "while", "until", "do"]);
const testService = /(?:^|[-_:])tests?(?:$|[-_:])/;
const heavyScript = /^(?:test|build|typecheck|type-check|check-types)(?:$|[:-])/i;
const testScript = /^(?:tests?|e2e|spec|pixel|browser|mutation)(?:$|[:_-])/i;
const buildScript = /^(?:build)(?:$|[:-])/i;
const typecheckScript = /^(?:typecheck|type-check|check-types)(?:$|[:-])/i;
const makeTestGoal = /^(?:tests?|e2e|spec|check)(?:$|[:_-])/i;
const testRunners = new Set([
  "vitest", "jest", "playwright-test", "ava", "mocha", "jasmine", "karma", "bats",
  "pytest", "py.test", "tox", "nox", "rspec", "phpunit", "ctest", "stryker",
]);
const testSubcommandRunners = new Set(["go", "cargo", "deno", "swift", "dotnet", "mix", "flutter", "dart", "bazel", "bazelisk", "zig"]);
const testFolders = new Set(["test", "tests", "__tests__", "spec", "specs", "e2e"]);
const testFileName = /[._](?:test|spec)\.[^/]+$|^tests?(?:_[^/]*)?\.[^/.]+$/i;
const testToolName = /(?:^|[._-])tests?(?:[._-]|$)/i;
const fileInterpreters = /^(?:node|nodejs|tsx|ts-node|bun|python(?:\d+(?:\.\d+)*)?|ruby|perl|php|dash|ksh)$/;
const pipeOrBackground = new Set(["|", "|&", "&"]);

function physical(file) {
  try { return realpathSync(file); }
  catch { return file; }
}

function readPolicy(file) {
  const buffer = Buffer.alloc(4097);
  const fd = openSync(file, "r");
  let total = 0;
  try {
    while (total < buffer.length) {
      const count = readSync(fd, buffer, total, buffer.length - total);
      if (!count) break;
      total += count;
    }
  } finally {
    closeSync(fd);
  }
  if (total > 4096) throw new Error("remote-only-tests exceeds 4096 bytes");
  return buffer.toString("utf8", 0, total);
}

function isPolicyText(text) {
  return Boolean(text.trim()) && !/[\p{Cc}\p{Zl}\p{Zp}]/u.test(text);
}

export function readScope(file, projects, project, tests = "1", task = null, stateDir = null) {
  if (tests !== "1" && tests !== "0") throw new Error("the local-tests switch must be 1 or 0");
  const names = new Set();
  const allow = new Map();
  const deny = new Set();
  let message = null;
  for (const line of (file ? readPolicy(file) : "").split(/\r?\n/).filter(Boolean)) {
    if (line.startsWith("message=")) {
      const text = line.slice("message=".length);
      if (message !== null || !isPolicyText(text)) {
        throw new Error("remote-only-tests accepts one nonempty message= line with no control characters");
      }
      message = text;
    } else if (line.startsWith("deny=")) {
      const text = line.slice("deny=".length);
      if (!isPolicyText(text)) throw new Error("remote-only-tests needs nonempty deny= text with no control characters");
      deny.add(text);
    } else {
      const match = /^([A-Za-z0-9_][A-Za-z0-9._-]*)(?:[ \t]+allow=([A-Za-z0-9_., \t]+))?$/.exec(line);
      const kinds = match && match[2] !== undefined ? match[2].split(",").map((kind) => kind.trim()).filter(Boolean) : null;
      const valid = match && (kinds === null || (kinds.length > 0 && [...new Set(kinds)].every((kind) => kind === "build" || kind === "typecheck")));
      if (!valid) {
        throw new Error("remote-only-tests needs one project name per line, with an optional allow=build,typecheck token");
      }
      names.add(match[1]);
      if (kinds) allow.set(match[1], [...new Set([...(allow.get(match[1]) || []), ...kinds])]);
    }
  }
  return {
    tests: tests === "1",
    project: names.has(project) ? project : null,
    message,
    deny: [...deny],
    allow: Object.fromEntries(allow),
    grantFile: task && stateDir ? path.resolve(stateDir, String(task).replace(/^fm-/, '') + '.grants.json') : null,
    roots: Array.from(names, (name) => {
      const root = path.resolve(projects, name);
      return { name, paths: [...new Set([root, physical(root)])] };
    }),
  };
}

function projectAt(scope, cwd) {
  if (scope.project) return scope.project;
  const locations = [cwd, physical(cwd)];
  return scope.roots.find(({ paths }) => paths.some((root) =>
    locations.some((location) => location === root || location.startsWith(root + path.sep))))?.name;
}

function operandIndices(args, valuedOptions) {
  const indices = [];
  let optionsEnded = false;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (optionsEnded) indices.push(i);
    else if (arg === "--") optionsEnded = true;
    else if (valuedOptions?.has(arg)) i++;
    else if (!arg.startsWith("-")) indices.push(i);
  }
  return indices;
}

function operands(args, valuedOptions) {
  return operandIndices(args, valuedOptions).map((index) => args[index]);
}

const packageOptions = new Set(["-C", "--cwd", "--dir", "--prefix", "--filter", "-F", "--workspace", "-w"]);
const executorOptions = new Set(["-p", "--package", "-c", "--call"]);
const packageCommandOptions = new Set([...packageOptions, ...executorOptions]);
const composeOptions = new Set(["-f", "--file", "-p", "--project-name", "--project-directory", "--profile", "--env-file"]);
const dockerOptions = new Set(["--config", "-H", "--host", "-c", "--context", "-l", "--log-level"]);
const containerOptions = new Set([
  "-e", "--env", "--env-file", "--entrypoint", "--name", "-l", "--label", "--label-file",
  "-p", "--publish", "-v", "--volume", "--volumes-from", "--mount", "-w", "--workdir",
  "-u", "--user", "-h", "--hostname", "--platform", "--pull", "--network", "--network-alias",
  "--add-host", "--cpus", "--memory", "--gpus", "--group-add", "--device", "--security-opt",
]);

const scriptActions = new Set(["run", "run-script"]);
const bareScriptManagers = new Set(["pnpm", "yarn"]);
const packageBuiltinActions = new Set(["add", "audit", "cache", "config", "dlx", "exec", "help", "info", "init", "install", "link", "list", "publish", "recursive", "remove", "update", "upgrade", "why", "workspace", "workspaces", "x"]);
const packageDirectoryOptions = new Set(["-C", "--cwd", "--dir", "--prefix"]);
const maxDepth = 16;
const maxSourceVisits = 128;

function literal(word) {
  return word?.literal && !word.unquotedExpansion;
}

function packageScriptCall(name, words, args, cwd) {
  if (!packageManagers.has(name)) return null;
  const [actionIndex, scriptIndex] = operandIndices(args, packageCommandOptions);
  const action = args[actionIndex];
  const script = scriptActions.has(action) ? words[scriptIndex]
    : bareScriptManagers.has(name) && !packageBuiltinActions.has(action) ? words[actionIndex] : null;
  if (!literal(script)) return null;
  for (let i = 0; i < actionIndex; i++) {
    const [option, inline] = args[i].split(/=(.*)/s, 2);
    if (!packageDirectoryOptions.has(option)) continue;
    const value = inline === undefined ? words[++i] : words[i];
    if (!literal(value)) return null;
    cwd = path.resolve(cwd, inline ?? value.value);
  }
  return { cwd: physical(cwd), name: script.value };
}

const makeDirectories = new Set(["-C", "--directory"]);
const makeFiles = new Set(["-f", "--file", "--makefile"]);
const makeValuedOptions = new Set(["-I", "--include-dir", "-o", "--old-file", "-W", "--what-if", "--assume-new"]);

function makeCall(words, cwd) {
  const goals = [];
  let file;
  let optionsEnded = false;
  for (let i = 0; i < words.length; i++) {
    const value = words[i].value;
    if (!optionsEnded && value === "--") { optionsEnded = true; continue; }
    if (!optionsEnded && value.startsWith("-")) {
      const [option, inline] = value.split(/=(.*)/s, 2);
      if (makeDirectories.has(option) || makeFiles.has(option)) {
        const operand = inline === undefined ? words[++i] : words[i];
        if (!literal(operand)) return null;
        if (makeDirectories.has(option)) cwd = path.resolve(cwd, inline ?? operand.value);
        else file = inline ?? operand.value;
      } else if (inline === undefined && makeValuedOptions.has(option)) i++;
      continue;
    }
    if (literal(words[i]) && !value.includes("=")) goals.push(value);
  }
  return { cwd: physical(cwd), file, goals: goals.length ? goals : [null] };
}

const informationFlags = new Set(["--help", "--version", "-h", "-v"]);

// A build allow must not open typecheck, so the classifier names the lane it saw.
function heavyKind(name, args) {
  if (args.length === 1 && informationFlags.has(args[0])) return false;
  if (packageManagers.has(name)) {
    const [action, script, ...scriptArgs] = operands(args, packageCommandOptions);
    if (["run", "run-script", "recursive"].includes(action) && script) {
      if (buildScript.test(script)) return "build";
      if (typecheckScript.test(script)) return "typecheck";
      return heavyScript.test(script) ? "heavy" : false;
    }
    if (action === "exec" || action === "dlx" || action === "x") return launchedKind(args.slice(args.indexOf(action) + 1));
    if (action === "run" && name === "bun" && script) return heavyKind(path.basename(script), args.slice(args.indexOf(script) + 1));
    if (action === "recursive") return heavyKind(name, [script, ...scriptArgs].filter(Boolean));
    if (action && heavyScript.test(action)) {
      if (buildScript.test(action)) return "build";
      if (typecheckScript.test(action)) return "typecheck";
      return "heavy";
    }
    return false;
  }
  if (executors.has(name)) return launchedKind(args);
  if (["vitest", "jest", "playwright-test", "ava", "mocha"].includes(name)) return "test";
  if (name === "electron-builder") return "build";
  if (name === "playwright") return operands(args)[0] === "test" ? "test" : false;
  if (name === "node") return args.includes("--test") ? "test" : false;
  if (name === "tsc" || name === "tsc.js" || name === "vue-tsc") {
    const configured = args.some((arg) => /^(?:-b|--build|-p|--project)(?:=|$)/i.test(arg));
    if (!configured && operands(args).some((arg) => /\.[cm]?[jt]sx?$/i.test(arg))) return false;
    return args.some((arg) => /^(?:-b|--build)(?:=|$)/i.test(arg)) ? "build" : "typecheck";
  }
  const action = operands(args)[0];
  if (name === "expo") {
    return ["export", "export:embed", "prebuild", "run:android", "run:ios", "build:android", "build:ios"].includes(action) ? "build" : false;
  }
  if (["eas", "next", "vite", "electron-vite", "turbo", "nx"].includes(name)) {
    if (action === "build") return "build";
    if (action === "typecheck") return "typecheck";
    return action === "test" ? "test" : false;
  }
  if (["webpack", "rollup", "tsup", "electron-packager"].includes(name)) return "build";
  if (name === "gradle" || name === "gradlew" || name === "gradlew.bat") {
    const goals = operands(args).map((arg) => arg.split(":").at(-1));
    if (goals.some((goal) => /^(?:test|check|connected)/i.test(goal))) return "test";
    if (goals.some((goal) => /^(?:assemble|bundle|build)/i.test(goal))) return "build";
    return goals.some((goal) => /^lint/i.test(goal)) ? "heavy" : false;
  }
  return false;
}

function testCommand(name, args) {
  if (args.length === 1 && informationFlags.has(args[0])) return false;
  if (packageManagers.has(name)) {
    const [action, script, ...scriptArgs] = operands(args, packageCommandOptions);
    if (["run", "run-script", "recursive"].includes(action) && script && testScript.test(script)) return true;
    if (action === "exec" || action === "dlx" || action === "x") return launchedTest(args.slice(args.indexOf(action) + 1));
    if (action === "run" && name === "bun" && script) return testCommand(path.basename(script), args.slice(args.indexOf(script) + 1));
    if (action === "recursive") return testCommand(name, [script, ...scriptArgs].filter(Boolean));
    return Boolean(action && ((name === "npm" && action === "t") || testScript.test(action)));
  }
  if (executors.has(name)) return launchedTest(args);
  if (testRunners.has(name)) return true;
  const [first, second] = operands(args);
  if (name === "playwright") return first === "test";
  if (name === "node" || name === "nodejs") return args.some((arg) => /^--test(?:$|=|-)/.test(arg));
  if (testSubcommandRunners.has(name)) return first === "test" || (name === "cargo" && first === "nextest");
  if (/^python(?:\d+(?:\.\d+)*)?$/.test(name)) {
    const module = args.indexOf("-m");
    return module >= 0 && ["pytest", "unittest", "nose2", "tox"].includes(args[module + 1]);
  }
  if (name === "turbo" || name === "nx") return testScript.test(first ?? "") || (first === "run" && testScript.test((second ?? "").split(":").at(-1)));
  if (name === "gradle" || name === "gradlew" || name === "gradlew.bat") {
    return operands(args).some((arg) => /^(?:test|check|connected)/i.test(arg.split(":").at(-1)));
  }
  if (name === "mvn" || name === "mvnw") return operands(args).some((arg) => ["test", "verify", "integration-test"].includes(arg));
  if (name === "xcodebuild") return args.some((arg) => /^test(?:-without-building)?$/.test(arg));
  return false;
}

function launchedTest(args) {
  const nested = args.filter((_, index) => index === 0 || !executorOptions.has(args[index - 1]));
  const i = nested.findIndex((arg) => !arg.startsWith("-"));
  return i >= 0 && testCommand(path.basename(nested[i]), nested.slice(i + 1));
}

function repositoryRoot(file) {
  for (let dir = path.dirname(file), depth = 0; depth < 64; dir = path.dirname(dir), depth++) {
    if (existsSync(path.join(dir, ".git"))) return dir;
    if (path.dirname(dir) === dir) break;
  }
  return null;
}

// A file outside every git repository is a throwaway check, never the
// repository's own test. A tool name such as fm-test-run.sh counts only for a
// program the shell executes, so node bin/fm-remote-only-tests.mjs stays open.
function repositoryTest(cwd, word, executed) {
  if (!word?.literal) return false;
  const file = path.resolve(cwd, word.value);
  const root = repositoryRoot(physical(path.dirname(file)) + path.sep + path.basename(file));
  if (!root) return false;
  const parts = path.relative(root, physical(path.dirname(file))).split(path.sep).filter(Boolean);
  const name = path.basename(file);
  return parts.some((part) => testFolders.has(part.toLowerCase())) || testFileName.test(name)
    || (executed && testToolName.test(name.replace(/\.[^.]*$/, "")));
}

function interpretedFile(name, words) {
  if (!fileInterpreters.test(name)) return null;
  let index = name === "bun" && words[0]?.value === "run" ? 1 : 0;
  for (; index < words.length; index++) {
    const value = words[index].value;
    if (["-c", "-e", "--eval", "-p", "--print", "-m"].includes(value)) return null;
    if (value === "--") return words[index + 1] ?? null;
    if (!value.startsWith("-")) return words[index];
  }
  return null;
}

function syntaxOnly(position, shell) {
  if (shell?.kind !== "script") return false;
  const end = position.words.indexOf(shell.payload);
  return position.words.slice(position.index + 1, end).some((word) => /^-[A-Za-z]*n[A-Za-z]*$/.test(word.value));
}

function containerOperation(name, args) {
  if (name !== "docker" && name !== "docker-compose") return null;
  const [index] = operandIndices(args, dockerOptions);
  const subcommand = args[index];
  const compose = name === "docker-compose" || subcommand === "compose";
  const module = ["compose", "buildx", "container", "image"].includes(subcommand);
  const start = name === "docker-compose" ? 0 : module ? index + 1 : index;
  const nested = args.slice(start);
  const [verbIndex] = operandIndices(nested, compose ? composeOptions : undefined);
  const verb = nested[verbIndex];
  const options = nested.slice(verbIndex + 1);
  if (options.length === 1 && options[0] === "--help") return null;
  if (verb === "build") return { heavy: "build" };
  if (verb !== "run" && verb !== "exec") return null;
  const [imageIndex] = operandIndices(options, containerOptions);
  if (imageIndex === undefined) return null;
  const command = options.slice(imageIndex + 1);
  const entrypoint = options.slice(0, imageIndex).findLastIndex((arg) => /^--entrypoint(?:=|$)/.test(arg));
  if (entrypoint >= 0) {
    const entry = options[entrypoint].startsWith("--entrypoint=") ? options[entrypoint].slice("--entrypoint=".length)
      : options[entrypoint + 1];
    if (entry) command.unshift(entry);
  }
  if (compose && (testService.test(options[imageIndex]) || command[0] === "test")) return { test: true };
  return { heavy: false, command: command.map(quote).join(" ") };
}

function launchedKind(args) {
  const nested = args.filter((_, index) => index === 0 || !executorOptions.has(args[index - 1]));
  const i = nested.findIndex((arg) => !arg.startsWith("-"));
  return i >= 0 && heavyKind(path.basename(nested[i]), nested.slice(i + 1));
}

function shellNodes(tokens) {
  const nodes = [];
  let node = [];
  for (const token of tokens) {
    if (token.type === "op") {
      if (node.length) nodes.push({ tokens: node, after: token.value, next: token.end });
      node = [];
    } else node.push(token);
  }
  if (node.length) nodes.push({ tokens: node });
  return nodes;
}

function sourceMatch(body, scan, project, depth) {
  if (scan.visiting.has(body.key) || scan.visits >= maxSourceVisits || depth > maxDepth) return null;
  scan.visits++;
  scan.visiting.add(body.key);
  try { return classify(body.command, scan, body.cwd, project, depth); }
  finally { scan.visiting.delete(body.key); }
}

function matchesDeny(text, { deny }) {
  return deny?.some((substring) => text.includes(substring));
}

const testHit = { kind: "test" };

function classify(command, scan, cwd, project = projectAt(scan.scope, cwd), depth = 0) {
  if (depth > maxDepth) return null;
  const { tests } = scan.scope;
  // A package script counts as an allowed lane only when every expanded step
  // stays in an allowed lane. Collect heavy lanes across the whole command so
  // an early build step cannot hide a later test step; a test anywhere denies
  // the whole command.
  let deferred = null;
  const note = (kind, owner) => {
    if (!owner) return;
    if (!deferred) deferred = { project: owner, lanes: new Set() };
    if (!deferred.project) deferred.project = owner;
    deferred.lanes.add(kind);
  };
  const absorb = (match) => {
    if (!match) return false;
    if (match.kind === "test") return true;
    for (const lane of match.lanes ?? [match.kind]) note(lane, match.project);
    return false;
  };
  const finish = () => {
    if (!deferred) return null;
    const lanes = [...deferred.lanes];
    if (lanes.length === 1 && (lanes[0] === "build" || lanes[0] === "typecheck")) {
      return { kind: lanes[0], project: deferred.project, lanes };
    }
    return { kind: "heavy", project: deferred.project, lanes };
  };
  if (project && matchesDeny(command, scan.scope)) note("heavy", project);
  const { tokens } = new Lexer(command).tokenize();
  let before;
  for (const { tokens: node, after, next } of shellNodes(tokens)) {
    let offset = 0;
    while (node[offset]?.type === "word" && !node[offset].quoted && commandPrefixes.has(node[offset].value)) offset++;
    const position = commandPosition(node.slice(offset));
    const name = path.basename(position.command?.value || "");
    const words = position.words.slice(position.index + 1);
    const args = words.map((word) => word.value);
    const query = position.wrappers.includes("command")
      && position.words.slice(position.prefixAssignments, position.index).some((word) => /^-[^-]*[vV]/.test(word.value));
    const shell = shellInvocation(position);
    const heavy = project ? { kind: "heavy", project } : null;
    if ((tests || project) && !query && !(args.length === 1 && informationFlags.has(args[0]))) {
      const call = packageScriptCall(name, words, args, cwd);
      if (tests && call && testScript.test(call.name)) return testHit;
      const body = call && scan.sources?.packageScript(call.cwd, call.name);
      if (body) {
        const match = sourceMatch(body, scan, project, depth + 1);
        if (absorb(match)) return testHit;
      } else {
        if (tests && testCommand(name, args)) return testHit;
        const lane = heavy && heavyKind(name, args);
        if (lane === "build" || lane === "typecheck") note(lane, project);
        else if (lane) note("heavy", project);
      }
      if (name === "make" || name === "gmake") {
        const make = makeCall(words, cwd);
        for (const goal of make?.goals ?? []) {
          if (tests && goal && makeTestGoal.test(goal)) return testHit;
          const recipe = scan.sources?.makeRecipes(make.cwd, make.file, goal);
          for (const entry of recipe ?? []) {
            const match = sourceMatch(entry, scan, project, depth + 1);
            if (absorb(match)) return testHit;
          }
          if (!recipe && heavy && goal && heavyScript.test(goal)) {
            if (buildScript.test(goal)) note("build", project);
            else if (typecheckScript.test(goal)) note("typecheck", project);
            else note("heavy", project);
          }
        }
      }
      const shellFile = shell?.kind === "script" ? shell.payload
        : position.command?.value.includes("/") ? position.command : null;
      const checkOnly = syntaxOnly(position, shell);
      if (tests && !checkOnly && repositoryTest(cwd, shellFile, true)) return testHit;
      if (tests && repositoryTest(cwd, interpretedFile(name, words), false)) return testHit;
      if (shellFile?.literal && !checkOnly && scan.sources) {
        for (const entry of scan.sources.shellFiles(cwd, shellFile, shell?.kind === "script")) {
          const match = sourceMatch(entry, scan, project, depth + 1);
          if (absorb(match)) return testHit;
        }
      }

      const container = containerOperation(name, args);
      if (container?.test) {
        if (tests) return testHit;
        if (heavy) note("heavy", project);
      }
      if (container?.heavy && heavy) {
        if (container.heavy === "build") note("build", project);
        else note("heavy", project);
      }
      if (container?.command) {
        const match = classify(container.command, { ...scan, sources: null }, cwd, project, depth + 1);
        if (absorb(match)) return testHit;
      }
    }

    const payloads = [
      ...position.wrapperPayloads,
      ...node.flatMap((token) => token.type === "group" ? [token.content] : (token.subs || []).map((sub) => sub.content)),
      ...(shell?.kind === "command" && shell.payload ? [shell.payload.value] : []),
      evalPayload(position),
      ...shellHeredocPayloads(node, position),
      ...shellHereStringPayloads(node, position),
    ];
    for (const payload of payloads) {
      if (!payload) continue;
      const match = classify(payload, scan, cwd, project, depth + 1);
      if (absorb(match)) return testHit;
    }
    if (["cd", "pushd"].includes(name) && !query && !pipeOrBackground.has(after) && !pipeOrBackground.has(before)) {
      const target = words.find((word) => !word.value.startsWith("-"));
      if (target?.literal && !target.unquotedExpansion) {
        cwd = physical(path.resolve(cwd, target.value));
        if (!project) {
          project = projectAt(scan.scope, cwd);
          if (project && next !== undefined && matchesDeny(command.slice(next), scan.scope)) note("heavy", project);
        }
      }
    }
    before = after;
  }
  return finish();
}

function projectAllows(scope, project, kind) {
  return ((scope.allow || {})[project] || []).includes(kind);
}

// A grant that cannot be consumed stays unspent, so the command stays refused.
function consumeGrant(scope, command, wantsTests) {
  if (!scope.grantFile) return false;
  let filed;
  try {
    filed = JSON.parse(readFileSync(scope.grantFile, "utf8"));
  } catch {
    return false;
  }
  if (!filed || !Array.isArray(filed.grants)) return false;
  const now = Math.floor(Date.now() / 1000);
  const entry = filed.grants.find((grant) => grant && typeof grant.pattern === "string"
    && command.includes(grant.pattern) && (wantsTests ? grant.tests === true : true)
    && (grant.uses === undefined || grant.uses === null || grant.uses > 0)
    && (grant.expires === undefined || grant.expires === null || grant.expires > now));
  if (!entry) return false;
  if ((entry.uses === undefined || entry.uses === null ? 1 : entry.uses) <= 1) {
    filed.grants = filed.grants.filter((grant) => grant !== entry);
  } else {
    entry.uses -= 1;
  }
  try {
    const tmp = scope.grantFile + ".tmp." + process.pid;
    writeFileSync(tmp, JSON.stringify(filed, null, 2) + "\n");
    renameSync(tmp, scope.grantFile);
  } catch {
    return false;
  }
  return true;
}
export function refusal(command, cwd, scope) {
  if (!scope.tests && !scope.project && scope.roots.length === 0) return;
  const scan = { scope, sources: projectSources(scope), visiting: new Set(), visits: 0 };
  const hit = classify(command, scan, physical(cwd));
  if (hit?.kind === "test") {
    if (consumeGrant(scope, command, true)) return;
    const guidance = scope.message ?? "Push your branch and read the pull request's checks.";
    return `Firstmate: The repository's own tests run only in CI, never on this machine. ${guidance}`;
  }
  if (hit) {
    const lanes = hit.lanes ?? [hit.kind];
    if (lanes.length > 0 && lanes.every((lane) => projectAllows(scope, hit.project, lane))) return;
    if (consumeGrant(scope, command, false)) return;
    const guidance = scope.message ?? "Use the remote runner or wait for the PR check.";
    return "Firstmate: Local tests, project typechecks, and builds are disabled for " + hit.project + ". " + guidance + " Ask firstmate for a one-time grant to run this command.";
  }
}

function quote(word) {
  return "'" + word.replaceAll("'", "'\\''") + "'";
}

function claudeSettings(scope) {
  const command = [process.execPath, fileURLToPath(import.meta.url), "claude-hook", JSON.stringify(scope)]
    .map(quote).join(" ");
  return { hooks: { PreToolUse: [{ matcher: "Bash", hooks: [{ type: "command", command }] }] } };
}

function claudeLaunch(raw, scope) {
  const { tokens, error } = new Lexer(raw).tokenize();
  if (error || tokens.some((token) => token.type !== "word" || !token.literal || token.unquotedExpansion)
    || path.basename(tokens[0]?.value || "") !== "claude"
    || tokens.slice(1).some((token) => /^--(?:bare|settings)(?:=|$)/.test(token.value))) {
    if (!scope.project) return raw;
    throw new Error("config/remote-only-tests requires the normal Pi launch or a literal Claude launch without --bare or --settings");
  }
  if (!scope.tests && scope.roots.length === 0) return raw;
  const [executable, ...args] = tokens.map((token) => token.value);
  return [executable, "--settings", JSON.stringify(claudeSettings(scope)), ...args].map(quote).join(" ");
}

function main([operation, ...args]) {
  switch (operation) {
    case "scope":
      console.log(JSON.stringify(readScope(...args)));
      break;
    case "claude-launch":
      console.log(claudeLaunch(args[0], JSON.parse(args[1])));
      break;
    case "claude-hook": {
      const { tool_name, tool_input, cwd } = JSON.parse(readFileSync(0, "utf8"));
      if (tool_name !== "Bash") break;
      if (typeof cwd !== "string" || typeof tool_input?.command !== "string") throw new Error("invalid Bash hook payload");
      const reason = refusal(tool_input.command, cwd, JSON.parse(args[0]));
      if (reason) {
        console.log(JSON.stringify({ hookSpecificOutput: {
          hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: reason,
        } }));
      }
      break;
    }
    default:
      throw new Error("expected scope, claude-launch, or claude-hook");
  }
}

if (process.argv[1] && physical(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(`Firstmate remote-only-tests: ${error.message}`);
    process.exitCode = 2;
  }
}
