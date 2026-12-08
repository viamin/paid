import assert from 'node:assert/strict';
import { Buffer } from 'node:buffer';
import { execFileSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const checker = fileURLToPath(new URL('../../bin/coherence-check.mjs', import.meta.url));
const gitEnv = { ...process.env, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
for (const name of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR']) delete gitEnv[name];

function write(root, name, content) {
  const path = join(root, name);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

function fixture(check) {
  const root = mkdtempSync(join(tmpdir(), 'paid-coherence-'));
  try {
    write(root, 'app/current.rb', '# @spec CURRENT-001\n');
    write(root, 'docs/intent/current/current-specs.md', '- [x] **CURRENT-001** — Current source.\n');
    check(root);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function git(root, ...args) {
  return execFileSync('git', ['-C', root, ...args], { env: gitEnv, encoding: 'utf8' });
}

function repository(root) {
  git(root, 'init', '--quiet');
  git(root, 'add', 'app/current.rb', 'docs/intent/current/current-specs.md');
  git(root, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '-m', 'fixture');
}

function report(root) {
  return execFileSync(process.execPath, [checker], {
    cwd: root, encoding: 'utf8', timeout: 15000, maxBuffer: 1024 * 1024,
    env: { ...process.env, GREP_OPTIONS: '--color=always' }
  });
}

test('retains tracked, ignored and untracked source in the current checkout', () => {
  fixture(root => {
    repository(root);
    write(root, '.gitignore', 'app/ignored.rb\n');
    write(root, 'app/ignored.rb', '\n# @spec IGNORED-001\n');
    write(root, 'app/local.rb', '\n# @spec LOCAL-001\n');
    write(root, 'app/build_component.rb', '# @spec BUILD-001\n');
    write(root, 'app/build/untagged.rb', 'class OwnedBuild\nend\n');
    write(root, 'docs/intent/build/build-specs.md', '- [x] **BUILD-001** — Owned intent.\n');
    const extensions = ['rb', 'ts', 'tsx', 'js', 'jsx', 'py', 'go', 'rs'];
    for (const extension of extensions) {
      write(root, `app/type.${extension}`, `# @spec TYPE-${extension.toUpperCase()}-001\n`);
    }

    const output = report(root);
    assert.match(output, /@spec annotations in code: 12 unique IDs/);
    assert.match(output, /Spec definitions: 2 across docs\/intent\//);
    assert.ok(output.includes('app/build/untagged.rb'));
    assert.match(output, /IGNORED-001\s+\(app\/ignored.rb:2\)/);
    assert.match(output, /LOCAL-001\s+\(app\/local.rb:2\)/);
    for (const extension of extensions) assert.ok(output.includes(`TYPE-${extension.toUpperCase()}-001`));
  });
});

test('excludes linked worktree code and intent without masking current missing references', () => {
  fixture(root => {
    repository(root);
    write(root, 'app/missing.rb', '\n# @spec MISSING-001\n');
    for (const path of ['docs/intent/foreign', '.worktrees/archive']) {
      const checkout = join(root, path);
      git(root, 'worktree', 'add', '--quiet', '--detach', checkout, 'HEAD');
      write(checkout, 'app/foreign.rb', '# @spec FOREIGN-001\n');
      write(checkout, 'foreign-specs.md', '- [x] **MISSING-001** — Foreign definition.\n');
    }

    const output = report(root);
    assert.match(output, /@spec annotations in code: 2 unique IDs/);
    assert.match(output, /Spec definitions: 1 across docs\/intent\//);
    assert.match(output, /MISSING-001\s+\(app\/missing.rb:2\)/);
    assert.ok(!output.includes('FOREIGN-001'));
  });
});

test('excludes nested repositories and source symlinks', () => {
  fixture(root => {
    const checkout = join(root, 'checkouts/independent');
    mkdirSync(checkout, { recursive: true });
    git(checkout, 'init', '--quiet');
    write(checkout, 'foreign.rb', '# @spec FOREIGN-002\n');
    write(root, 'vendor/linked.rb', '# @spec SYMLINK-001\n');
    mkdirSync(join(root, 'app'), { recursive: true });
    symlinkSync('../vendor/linked.rb', join(root, 'app/link.rb'));

    const output = report(root);
    assert.match(output, /@spec annotations in code: 1 unique IDs/);
    assert.ok(!output.includes('FOREIGN-002'));
    assert.ok(!output.includes('SYMLINK-001'));
  });
});

test('preserves generated-directory and binary exclusions without requiring Git', () => {
  fixture(root => {
    for (const name of ['node_modules', '.git', 'dist', 'build', 'target', 'cdk.out', 'coverage', '.next', '__pycache__', 'vendor', 'tmp', '.bundle', 'storage']) {
      write(root, `${name}/generated.rb`, '# @spec GENERATED-001\n');
    }
    write(root, 'app/binary.rb', Buffer.from('\0# @spec BINARY-001\n'));
    write(root, 'unreadable/current.rb', '# @spec CURRENT-001\n');
    chmodSync(join(root, 'unreadable'), 0o000);

    let output;
    try {
      output = report(root);
    } finally {
      chmodSync(join(root, 'unreadable'), 0o700);
    }
    assert.match(output, /@spec annotations in code: 1 unique IDs/);
    assert.ok(!output.includes('GENERATED-001'));
    assert.ok(!output.includes('BINARY-001'));
    assert.match(output, /No reverse orphans\./);
  });
});
