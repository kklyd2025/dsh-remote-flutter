import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, writeFile, rm, symlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Workspace } from "../apps/bridge/src/workspace.mjs";
import { spawnSync } from "node:child_process";

test("workspace browser lists, reads and searches inside its root", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-remote-workspace-"));
  try {
    await mkdir(join(root, "src"));
    await writeFile(join(root, "src", "hello.ts"), "export const greeting = 'hello remote';\n", "utf8");
    const workspace = new Workspace(root);
    const listed = await workspace.list("src");
    assert.equal(listed[0].path, "src/hello.ts");
    const preview = await workspace.read("src/hello.ts");
    assert.equal(preview.kind, "text");
    assert.match(preview.text, /hello remote/);
    const matches = await workspace.search("remote");
    assert.equal(matches[0].line, 1);
    assert.deepEqual(await workspace.search("remote", ".", 12, true), []);
    assert.equal((await workspace.search("src/hell", ".", 12, true))[0].path, "src/hello.ts");
    const bytes = Buffer.from([80, 75, 3, 4, 0, 11, 22]);
    await writeFile(join(root,"src","table.xlsx"), bytes);
    assert.equal((await workspace.read("src/table.xlsx")).data,undefined);
    const book = await workspace.read("src/table.xlsx",{includeBinary:true});
    assert.deepEqual(Buffer.from(book.data,"base64"),bytes);
    assert.match(book.mediaType,/spreadsheetml/);
    await writeFile(join(root,"src","example.lua"),"return 1");
    assert.equal((await workspace.read("src/example.lua")).language,"lua");
    const big = Buffer.alloc(440000,0x45);
    await writeFile(join(root,"src","table.xlsx"),big);
    const options={includeBinary:true,parts:true};
    const first = await workspace.read("src/table.xlsx",options);
    const next = {...options,offset:first.partBytes,revision:first.revision};
    const last = await workspace.read("src/table.xlsx",next);
    assert.equal(first.kind,"binary");
    assert.deepEqual(Buffer.from(first.data+last.data,"base64"),big);
    await writeFile(join(root,"src","table.xlsx"),big.subarray(0,400000));
    await assert.rejects(workspace.read("src/table.xlsx",next),{code:"file-changed"});
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("workspace browser rejects traversal", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-remote-workspace-"));
  try {
    const workspace = new Workspace(root);
    assert.throws(() => workspace.resolvePath("../secret.txt"), /outside the workspace/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("workspace root policy allows configured tree and controlled worktrees only", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-root-"));
  const worktreeRoot = `${root}-worktrees`;
  const workspace = new Workspace(root, { worktreeRoot });
  assert.equal(workspace.allowsRoot(join(root, "nested")), true);
  assert.equal(workspace.allowsRoot(join(worktreeRoot, "feature-a")), true);
  assert.equal(workspace.allowsRoot(dirname(root)), false);
  await rm(root, { recursive: true, force: true });
});

test("workspace refuses symbolic links that escape its real root", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-symlink-root-"));
  const outside = await mkdtemp(join(tmpdir(), "dsh-symlink-outside-"));
  try {
    await writeFile(join(outside, "secret.txt"), "must not leak", "utf8");
    try {
      await symlink(outside, join(root, "escape"), "junction");
    } catch (error) {
      if (["EPERM", "EACCES"].includes(error?.code)) return t.skip("当前 Windows 策略不允许创建测试 junction");
      throw error;
    }
    const workspace = new Workspace(root);
    await assert.rejects(workspace.read("escape/secret.txt"), (error) => error.code === "path-outside-workspace");
    assert.deepEqual(await workspace.search("must not leak"), []);
  } finally {
    await rm(root, { recursive: true, force: true });
    await rm(outside, { recursive: true, force: true });
  }
});

test("creates an isolated git worktree under a controlled sibling root", async () => {
  const parent = await mkdtemp(join(tmpdir(), "dsh-remote-worktree-"));
  const root = join(parent, "repo");
  await mkdir(root);
  const git = (...args) => {
    const result = spawnSync("git", ["-C", root, ...args], { encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
  };
  try {
    git("init");
    await writeFile(join(root, "README.md"), "seed\n", "utf8");
    git("add", "README.md");
    git("-c", "user.name=DSH Remote", "-c", "user.email=dsh@example.invalid", "commit", "-m", "seed");
    const workspace = new Workspace(root);
    const created = await workspace.createWorktree("feature-test", "HEAD");
    assert.equal(created.branch, "dsh-remote/feature-test");
    assert.equal(created.base, "HEAD");
    assert.match(created.path.replaceAll("\\", "/"), /repo-worktrees\/feature-test$/);
    await assert.rejects(workspace.createWorktree("bad-base", "--help"), (error) => error.code === "worktree-base-invalid");
    await assert.rejects(workspace.createWorktree("missing-base", "missing/ref"), (error) => error.code === "worktree-base-not-found");
  } finally {
    await rm(parent, { recursive: true, force: true, maxRetries: 8, retryDelay: 100 });
  }
});

test("git review diff includes staged, untracked and renamed files", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-remote-review-"));
  const git = (...args) => {
    const result = spawnSync("git", ["-C", root, ...args], { encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
  };
  try {
    git("init");
    await writeFile(join(root, "staged.txt"), "before\n", "utf8");
    await writeFile(join(root, "old-name.txt"), "rename me\n", "utf8");
    git("add", ".");
    git("-c", "user.name=DSH Remote", "-c", "user.email=dsh@example.invalid", "commit", "-m", "seed");

    await writeFile(join(root, "staged.txt"), "after staged\n", "utf8");
    git("add", "staged.txt");
    git("mv", "old-name.txt", "new-name.txt");
    await writeFile(join(root, "untracked.txt"), "brand new\n", "utf8");

    const workspace = new Workspace(root);
    const changes = await workspace.changes();
    assert.equal(changes.some((item) => item.path === "staged.txt"), true);
    assert.deepEqual(changes.find((item) => item.path === "new-name.txt"), {
      status: "R ", path: "new-name.txt", oldPath: "old-name.txt"
    });
    assert.equal(changes.some((item) => item.status === "??" && item.path === "untracked.txt"), true);

    const all = await workspace.diff();
    assert.match(all.text, /after staged/);
    assert.match(all.text, /old-name\.txt/);
    assert.match(all.text, /new-name\.txt/);
    assert.match(all.text, /brand new/);
    assert.equal(all.truncated, false);

    const untracked = await workspace.diff("untracked.txt");
    assert.match(untracked.text, /brand new/);
    const renamed = await workspace.diff("new-name.txt");
    assert.match(renamed.text, /rename from old-name\.txt/);
    assert.match(renamed.text, /rename to new-name\.txt/);
    assert.doesNotMatch(renamed.text, /new file mode|staged\.txt|untracked\.txt/);
  } finally {
    await rm(root, { recursive: true, force: true, maxRetries: 8, retryDelay: 100 });
  }
});
