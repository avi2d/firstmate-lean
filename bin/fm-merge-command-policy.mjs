import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import {
  Lexer, commandPosition, splitProgram, shellInvocation, shellHeredocPayloads,
  shellHereStringPayloads, evalPayload,
} from "./fm-arm-command-policy.mjs";

const [config, state, cwd, workerProject, workerBase, command] = process.argv.slice(2);
const owners = new Set((process.env.FM_MERGE_POLICY_OWNERS || "").split("\n").filter(Boolean));
const workerDraftBase = (process.env.FM_MERGE_POLICY_DRAFT_BASE || "").split("\n").filter(Boolean);

function git(cwd, args) {
  const result = spawnSync("git", args, { cwd, encoding: "utf8", timeout: 2000 });
  return result.status === 0 ? result.stdout.trim() : "";
}

function gitConfig(readGit, key, all = false) {
  return readGit(["config", all ? "--get-all" : "--get", key]);
}

function repository(value) {
  let match = /^(?:https?|ssh|git):\/\/(?:[^/@]+@)?([^/]+)\/(.+)$/i.exec(value);
  if (!match) match = /^(?:[^/@]+@)?([^/:]+):([^/].*)$/.exec(value);
  if (!match) return null;
  const [owner, repo] = match[2].replace(/[?#].*$/, "").split("/");
  if (!repo || !/^[a-z\d._-]+$/i.test(owner)) return null;
  const identity = `${match[1]}/${owner}/${repo.replace(/\.git$/, "")}`.toLowerCase();
  return { identity, owner };
}

function githubOwner(value) {
  return /^(?:[^/]+\/)?([a-z\d-]+)\/[^/]+$/i.exec(value)?.[1];
}

function apiOwner(value) {
  let route;
  try {
    route = decodeURIComponent(value.split(/[?#]/, 1)[0]);
  } catch {
    return undefined;
  }
  return /^(?:(?:https?:\/\/[^/]+)?\/(?:[^/]+\/)*)?repos\/([a-z\d-]+|\{owner\})\/[^/]+\/pulls\/\d+\/merge\/?$/i.exec(route)?.[1];
}

function apiReadyOwner(value) {
  let route;
  try {
    route = decodeURIComponent(value.split(/[?#]/, 1)[0]);
  } catch {
    return undefined;
  }
  return /^(?:(?:https?:\/\/[^/]+)?\/(?:[^/]+\/)*)?repos\/([a-z\d-]+|\{owner\})\/[^/]+\/pulls\/\d+\/ready_for_review\/?$/i.exec(route)?.[1];
}

function ghDefaultOwner(cwd) {
  const readGit = (args) => git(cwd, args);
  const remotes = readGit(["remote"]).split("\n").filter(Boolean);
  for (const remote of remotes) {
    const chosen = gitConfig(readGit, `remote.${remote}.gh-resolved`);
    if (chosen === "base") return repository(git(cwd, ["remote", "get-url", remote]))?.owner;
    if (chosen) return githubOwner(chosen);
  }
  for (const remote of ["upstream", "github", "origin", ...remotes]) {
    if (!remotes.includes(remote)) continue;
    const owner = repository(git(cwd, ["remote", "get-url", remote]))?.owner;
    if (owner) return owner;
  }
}

function ownerDenied(owner, action) {
  return owner && owners.has(owner.toLowerCase()) &&
    `Firstmate merge policy: ${action} refused for owner ${owner} (denied by ${config}/merge-denied-owners).`;
}

function githubCommand(cwd, args, env) {
  let repo;
  let isMerge = false;
  let isReady = false;
  let isApi = false;
  const operands = [];
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "-R" || arg === "--repo") repo = args[++i];
    else if (arg.startsWith("--repo=")) repo = arg.slice("--repo=".length);
    else if (arg.startsWith("-R") && arg.length > 2) repo = arg.slice(2).replace(/^=/, "");
    else if (arg === "api" && operands.length === 0) isApi = true;
    else if (!isApi && arg === "merge" && operands[0] === "pr") isMerge = true;
    else if (!isApi && arg === "ready" && operands[0] === "pr") isReady = true;
    else if (["--hostname", "--method", "-X", "--header", "-H", "--field", "-F", "--raw-field", "-f", "--input",
      "--body", "-b", "--body-file", "--subject", "-t", "--match-head-commit"].includes(arg)) i += 1;
    else operands.push(arg);
  }
  if (!isMerge && !isReady && !isApi) return false;
  const explicitRepo = repo || env.GH_REPO;
  const configuredOwner = () => explicitRepo
    ? repository(explicitRepo)?.owner || githubOwner(explicitRepo)
    : ghDefaultOwner(cwd);
  if (isApi) {
    for (const operand of operands) {
      const owner = apiOwner(operand);
      const reason = ownerDenied(owner === "{owner}" ? configuredOwner() : owner, "request to the pull request merge endpoint");
      if (reason) return reason;
      const readyOwner = apiReadyOwner(operand);
      const readyReason = ownerDenied(readyOwner === "{owner}" ? configuredOwner() : readyOwner, "request to mark the pull request ready for review");
      if (readyReason) return readyReason;
    }
    return false;
  }
  // A ready mark undrafts the pull request, so it is refused like a merge.
  // The --undo form also flips draft state, and an agent must not flip it either way.
  const action = isMerge ? "pull request merge" : "marking the pull request ready for review";
  for (const operand of operands) {
    const owner = /^https?:\/\/[^/]+\/([a-z\d-]+)\/[^/]+\/pull\/\d+(?:[/?#]|$)/i.exec(operand)?.[1];
    const reason = ownerDenied(owner, action);
    if (reason) return reason;
  }
  const hasExplicitPullUrl = operands.some((operand) => /^https?:\/\/[^/]+\/[^/]+\/[^/]+\/pull\/\d+(?:[/?#]|$)/i.test(operand));
  return !repo && hasExplicitPullUrl ? false : ownerDenied(configuredOwner(), action);
}

function httpCommand(name, args) {
  const put = (value) => value?.toUpperCase() === "PUT";
  const writes = args.some((arg, i) => {
    if (["-X", "--request", "--method"].includes(arg)) return put(args[i + 1]);
    if (/^(?:-X=?|--(?:request|method)=)/.test(arg)) return put(arg.replace(/^(?:-X=?|--(?:request|method)=)/, ""));
    if (name === "curl") return arg === "--upload-file" || /^(?:-T|--upload-file=)/.test(arg);
    return ["http", "https", "xh", "xhs"].includes(name) && put(arg);
  });
  if (!writes) return false;
  for (const arg of args) {
    const reason = ownerDenied(apiOwner(arg.replace(/^--url=/, "")), "HTTP PUT to the pull request merge endpoint");
    if (reason) return reason;
  }
  return false;
}

function* taskBases(identity) {
  if (workerProject) {
    if (workerBase && repository(git(workerProject, ["remote", "get-url", "origin"]))?.identity === identity) yield workerBase;
    return;
  }
  let records;
  try {
    records = readdirSync(state, { withFileTypes: true });
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  for (const entry of records) {
    if (!entry.isFile() || !entry.name.endsWith(".meta")) continue;
    let record;
    try {
      record = readFileSync(path.join(state, entry.name), "utf8");
    } catch (error) {
      if (error.code === "ENOENT") continue;
      throw error;
    }
    const base = /^base_branch=(.+)$/m.exec(record)?.[1];
    const project = /^project=(.+)$/m.exec(record)?.[1];
    if (!base || !project || !path.isAbsolute(project)) continue;
    if (repository(git(project, ["remote", "get-url", "origin"]))?.identity === identity) yield base;
  }
}

function* draftPrHeads(identity) {
  if (workerProject) {
    if (workerBase && workerDraftBase.includes(workerBase) &&
      repository(git(workerProject, ["remote", "get-url", "origin"]))?.identity === identity) yield workerBase;
    return;
  }
  let records;
  try {
    records = readdirSync(state, { withFileTypes: true });
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  for (const entry of records) {
    if (!entry.isFile() || !entry.name.endsWith(".meta")) continue;
    let record;
    try {
      record = readFileSync(path.join(state, entry.name), "utf8");
    } catch (error) {
      if (error.code === "ENOENT") continue;
      throw error;
    }
    const base = /^base_branch=(.+)$/m.exec(record)?.[1];
    const draft = /^base_draft_pr_head=(.+)$/m.exec(record)?.[1];
    const project = /^project=(.+)$/m.exec(record)?.[1];
    if (!base || !draft || draft !== base || !project || !path.isAbsolute(project)) continue;
    if (repository(git(project, ["remote", "get-url", "origin"]))?.identity === identity) yield draft;
  }
}

function branchName(ref) {
  if (ref.startsWith("refs/") && !ref.startsWith("refs/heads/")) return "";
  return ref.replace(/^refs\/heads\//, "");
}

function pushCommand(start, args) {
  let cwd = start;
  let i = 0;
  const gitOptions = [];
  while (args[i] && args[i] !== "push") {
    const arg = args[i++];
    if (arg === "-C") {
      if (!args[i]) return false;
      cwd = path.resolve(cwd, args[i++]);
    } else if (arg.startsWith("-C") && arg.length > 2) {
      cwd = path.resolve(cwd, arg.slice(2));
    } else if (["-c", "--config-env", "--git-dir", "--work-tree"].includes(arg)) {
      if (!args[i]) return false;
      gitOptions.push(arg, args[i++]);
    } else if (/^(?:-c.+|--(?:config-env|git-dir|work-tree)=.+)$/.test(arg)) {
      gitOptions.push(arg);
    } else if (!/^(?:--no-pager|--paginate|-p|-P)$/.test(arg)) {
      return false;
    }
  }
  if (args[i++] !== "push") return false;
  let remote = "";
  let positionalOnly = false;
  let all = false;
  let tagsOnly = false;
  let deleteRefs = false;
  let forcePush = false;
  const operands = [];
  for (; i < args.length; i += 1) {
    const arg = args[i];
    if (positionalOnly || !arg.startsWith("-")) operands.push(arg);
    else if (arg === "--") positionalOnly = true;
    else if (arg === "--repo") remote = args[++i] || "";
    else if (arg.startsWith("--repo=")) remote = arg.slice("--repo=".length);
    else if (["--all", "--branches", "--mirror"].includes(arg)) all = true;
    else if (arg === "-f" || arg === "--force" || arg === "--force-with-lease" || arg === "--force-if-includes" ||
      arg.startsWith("--force-with-lease=") || arg.startsWith("--force-if-includes=")) forcePush = true;
    else if (arg === "--tags") tagsOnly = true;
    else if (arg === "--delete" || arg === "-d") deleteRefs = true;
    else if (["--receive-pack", "--exec", "--push-option", "-o"].includes(arg)) i += 1;
  }
  if (!remote) remote = operands.shift();
  const readGit = (args) => git(cwd, [...gitOptions, ...args]);
  const current = readGit(["symbolic-ref", "--quiet", "--short", "HEAD"]);
  remote ||= (current && gitConfig(readGit, `branch.${current}.pushRemote`)) ||
    gitConfig(readGit, "remote.pushDefault") || (current && gitConfig(readGit, `branch.${current}.remote`)) || "origin";
  const urls = readGit(["remote", "get-url", "--push", "--all", remote]) || remote;
  const project = repository(readGit(["remote", "get-url", "origin"]));
  for (const url of urls.split("\n")) {
    const target = repository(url);
    if (!target || !owners.has(target.owner.toLowerCase())) continue;
    const remoteHead = (name) => {
      const prefix = `refs/remotes/${name}/`;
      const ref = readGit(["symbolic-ref", "--quiet", `${prefix}HEAD`]);
      return ref.startsWith(prefix) ? ref.slice(prefix.length) : "";
    };
    const defaultBranch = remoteHead(remote) || (project?.identity === target.identity ? remoteHead("origin") : "");
    const protectedBranches = new Set(["main", defaultBranch || "master", ...taskBases(target.identity)]);
    const draftHeads = new Set(draftPrHeads(target.identity));
    const configured = gitConfig(readGit, `remote.${remote}.push`, true).split("\n").filter(Boolean);
    const refspecs = operands.length ? operands : configured;
    const pushDefault = gitConfig(readGit, "push.default") || "simple";
    if (all || (!operands.length && gitConfig(readGit, `remote.${remote}.mirror`) === "true")) {
      return ownerDenied(target.owner, "push of all branches");
    }
    if (!refspecs.length && !tagsOnly) {
      if (pushDefault === "matching") return ownerDenied(target.owner, "push of matching branches");
      if (pushDefault === "nothing") continue;
      const upstream = current && gitConfig(readGit, `branch.${current}.merge`);
      refspecs.push(pushDefault === "upstream" && upstream ? upstream : current);
    }
    for (let ref of refspecs) {
      const refForced = ref.startsWith("+");
      ref = ref.replace(/^\+/, "");
      const colon = ref.indexOf(":");
      const source = colon < 0 ? ref : ref.slice(0, colon);
      if (colon >= 0 && !source && colon === ref.length - 1) return ownerDenied(target.owner, "push of matching branches");
      const destination = colon < 0 ? (source === "HEAD" && !deleteRefs ? current : source) : ref.slice(colon + 1);
      const branch = branchName(destination);
      const refDeletes = deleteRefs || (colon >= 0 && !source);
      if (protectedBranches.has(branch) || branch.includes("*")) {
        // A fast forward push to the recorded head of an open draft pull request
        // is the way commits reach that pull request, so only it passes here.
        if (!branch.includes("*") && !forcePush && !refForced && !refDeletes &&
          branch !== "main" && branch !== (defaultBranch || "master") && draftHeads.has(branch)) continue;
        return ownerDenied(target.owner, `push to protected branch ${branch}`);
      }
    }
  }
  return false;
}

function mergeScriptCommand(name, args) {
  if (name !== "fm-pr-merge.sh") return false;
  const owner = /^https?:\/\/[^/]+\/([a-z\d._-]+)\//i.exec(args[1] || "")?.[1];
  return ownerDenied(owner, "pull request merge");
}

const httpClients = new Set(["curl", "wget", "wget2", "http", "https", "xh", "xhs"]);
const shellKeywords = /^(?:!|if|then|else|elif|do|while|until|time)$/;

function inspect(source, start, parentEnv, depth = 0) {
  if (depth > 12) return false;
  let directory = start;
  const env = { ...parentEnv };
  const { nodes } = splitProgram(new Lexer(source).tokenize().tokens);
  for (let tokens of nodes) {
    while (tokens[0]?.type === "word" && shellKeywords.test(tokens[0].value)) tokens = tokens.slice(1);
    const position = commandPosition(tokens);
    const localEnv = { ...env };
    for (const word of position.words.slice(0, position.index).filter((word) => word.literal)) {
      if (word.value.startsWith("GH_REPO=")) localEnv.GH_REPO = word.value.slice("GH_REPO=".length);
    }
    const name = path.basename(position.command?.value || "").replace(/\.exe$/i, "");
    const words = position.words.slice(position.index + 1);
    const args = words.map((word) => word.value);
    const shell = shellInvocation(position);
    const nested = [
      ...position.wrapperPayloads,
      ...tokens.flatMap((token) => token.type === "group" ? [token.content] : token.subs?.map((sub) => sub.content) || []),
      shell?.kind === "command" && shell.payload?.literal ? shell.payload.value : null,
      ...shellHeredocPayloads(tokens, position),
      ...shellHereStringPayloads(tokens, position),
      evalPayload(position),
    ];
    for (const payload of nested) {
      if (!payload) continue;
      const reason = inspect(payload, directory, localEnv, depth + 1);
      if (reason) return reason;
    }
    if (name === "cd" && words.at(-1)?.literal) directory = path.resolve(directory, args.at(-1));
    if (!name || name === "export") {
      for (const arg of [...args, ...position.words.slice(0, position.prefixAssignments).map((word) => word.value)]) {
        if (arg.startsWith("GH_REPO=")) env.GH_REPO = arg.slice("GH_REPO=".length);
      }
    }
    const reason = name === "gh" || name === "gh-axi" ? githubCommand(directory, args, localEnv)
      : name === "git" ? pushCommand(directory, args)
      : httpClients.has(name) ? httpCommand(name, args)
      : shell?.kind === "script" && shell.payload ? mergeScriptCommand(path.basename(shell.payload.value), args.slice(args.indexOf(shell.payload.value) + 1))
      : mergeScriptCommand(name, args);
    if (reason) return reason;
  }
  return false;
}

const reason = inspect(command, cwd, { GH_REPO: process.env.GH_REPO });
if (reason) {
  console.error(JSON.stringify({
    hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny" },
    systemMessage: reason,
  }));
  process.exitCode = 2;
}
