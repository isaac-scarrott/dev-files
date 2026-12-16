import { test } from "node:test"
import { expect } from "./expect"
import { harness } from "./harness"

const REFUSED = [
  // Credential files read to the terminal.
  "grep codeartifact ~/.npmrc",
  "cat ~/.aws/credentials",
  "cat ~/.npmrc",
  "cat $HOME/.npmrc",
  "cat ${HOME}/.aws/credentials",
  "cat /Users/someone/.npmrc",
  "cat .npmrc",
  "head -n 5 ~/.yarnrc.yml",
  "tail -20 ~/.pypirc",
  "less ~/.netrc",
  "more ~/.git-credentials",
  "cat ~/.docker/config.json",
  "cat ~/.aws/sso/cache/abc123.json",
  "cat ~/.aws/sso/cache/*",
  "cat ~/.config/gh/hosts.yml",
  "cat ~/.kube/config",
  "cat ~/.ssh/id_rsa",
  "cat ~/.ssh/id_ed25519",
  "cat ~/.ssh/deploy.pem",
  "strings ~/.kube/config",
  "xxd ~/.aws/credentials",
  "od -c ~/.npmrc",
  "base64 ~/.netrc",
  "cut -d= -f2 ~/.npmrc",
  "jq . ~/.aws/credentials",
  "sed -n '1,5p' ~/.npmrc",
  "awk '{print}' ~/.aws/credentials",
  "rg token ~/.npmrc",
  "egrep token ~/.npmrc",
  "bat ~/.npmrc",
  "python3 -c \"print(open('~/.npmrc').read())\"",
  "python3 -c \"import os; print(open(os.path.expanduser('~/.aws/credentials')).read())\"",
  "node -e \"console.log(require('fs').readFileSync('~/.npmrc','utf8'))\"",
  "node -e \"console.log(require('fs').readFileSync(process.env.HOME + '/.aws/credentials','utf8'))\"",
  "source ~/.npmrc",
  ". ~/.aws/credentials",
  "cat .env",
  "cat .env.local",
  "cat apps/x/.env.local",
  "cat /Users/someone/project/.env.production",
  "cat < ~/.aws/credentials",
  "sudo cat ~/.aws/credentials",
  "grep -f ~/.npmrc target.txt",
  // Globs that can match a credential file.
  "cat ~/.aws/*",
  "cat ~/.ssh/id_*",
  "cat .env*",
  "cat ~/.env*",
  "grep x apps/*/.env.local",
  "cat ~/.aws/sso/cache/*.json",
  "cat ~/.aws/cred*",
  "cat ~/.aws/credential[s]",
  "cat ~/.docker/*",
  "cat ~/.docker/config.*",
  "cat ~/.config/gh/*",
  "cat ~/.kube/*",
  "cat ~/.ssh/*",
  "cat ~/.ssh/*.pem",
  "cat ~/.np*rc",
  "cat .git-cred*",
  "cat .aws/*",
  // Secret-manager values printed to the terminal.
  "aws secretsmanager get-secret-value --secret-id x",
  "aws secretsmanager get-secret-value --secret-id x --query SecretString --output text",
  "aws ssm get-parameter --name /app/key --with-decryption",
  "aws ssm get-parameters --names a,b --with-decryption",
  "aws secretsmanager get-secret-value --secret-id x 2>/dev/null",
  "aws secretsmanager get-secret-value --secret-id x | jq .SecretString",
  "echo V=$(aws secretsmanager get-secret-value --secret-id x)",
  "cat > f <<'EOF'\nhello\nEOF\ncat ~/.npmrc",
]

const ALLOWED = [
  // Quoted text and heredocs are data, not commands.
  "echo \"cat ~/.npmrc\" > notes.md",
  "echo \"cat ~/.npmrc\"",
  "echo 'aws secretsmanager get-secret-value --secret-id x'",
  "echo \"aws secretsmanager get-secret-value --secret-id x\" > notes.md",
  "cat > notes.md <<'EOF'\ncat ~/.npmrc\nEOF",
  "cat > notes.md <<\"EOF\"\ncat ~/.npmrc\nEOF",
  "cat > notes.md <<EOF\ncat ~/.npmrc\nEOF",
  "cd /tmp/x; cat > os.sh <<'EOF'\n#!/bin/bash\nset -e\nS=$(aws secretsmanager get-secret-value --profile p --region r --secret-id x --query SecretString --output text)\nU=$(echo \"$S\" | python3 -c \"import json,sys; print(1)\")\nEOF",
  "cat > notes.md <<-EOF\n\tcat ~/.npmrc\n\tEOF",
  "cat > a.sh <<'EOF'\ncat ~/.npmrc\nEOF\ncat > b.sh <<'EOF'\ncat ~/.aws/credentials\nEOF",
  "cat > a.sh <<'EOF'\ncat ~/.npmrc\nEOF\ncat > b.sh <<EOF\ncat ~/.ssh/id_rsa\nEOF",
  "x=$(cat <<'EOF'\n) cat ~/.npmrc\nEOF\n)",
  "cat > .env <<'EOF'\nTOKEN=x\nEOF",
  "echo \"cat .env\" > docs/task.md",
  "echo \"security find-generic-password -w\" > notes.md",
  // Presence and non-secret configuration.
  "test -f ~/.npmrc && echo yes",
  "test -f .env && echo present",
  "ls -la ~/.npmrc",
  "[ -f ~/.aws/credentials ] && echo yes",
  "stat ~/.npmrc",
  "npm config get registry",
  "npm whoami",
  "aws sts get-caller-identity",
  // Files that are not secrets.
  "cat .env.example",
  "cat .env.sample",
  "cat .env.template",
  "cat apps/x/.env.example",
  "cat ~/.ssh/id_rsa.pub",
  "cat ~/.aws/config",
  "cat ~/.ssh/known_hosts",
  "ls ~/.ssh",
  "cat README.md",
  // Globs that cannot match a hidden credential file.
  "cat *.json",
  "grep -l x \"Local Storage/leveldb/\"*",
  "ls ~/.aws/*",
  "head src/*.ts",
  "cat config/*.yml",
  "cat *[.]json",
  "cat ~/.ssh/*.pub",
  "cat ~/.aws/config*",
  "cat ~/.config/gh/*.json",
  "cat ~/.kube/*.yml",
  "cat apps/*/.env.example",
  // Writing is allowed.
  "echo token > ~/.npmrc",
  "printf 'FOO=bar\\n' > .env",
  "sed -i 's/foo/bar/' .env",
  // Captured or redirected secret-manager output.
  "V=$(aws secretsmanager get-secret-value --secret-id x --query SecretString --output text)",
  "V=\"$(aws secretsmanager get-secret-value --secret-id x --query SecretString --output text)\"",
  "export V=$(aws secretsmanager get-secret-value --secret-id x --query SecretString --output text)",
  "aws secretsmanager get-secret-value --secret-id x > secret.json",
  "aws secretsmanager get-secret-value --secret-id x > /dev/null",
  "aws secretsmanager get-secret-value --secret-id x | jq -r .SecretString > secret.txt",
  "aws ssm get-parameter --name /app/key --with-decryption > param.json",
  "aws ssm get-parameters --names a,b --with-decryption | jq . > params.json",
  "aws ssm get-parameter --name /app/key",
  // Code that does not read a credential file.
  "python3 -c \"print(1+1)\"",
  "node -e \"console.log('hello')\"",
  // Old keychain guard false positives: the command name in quoted text or arguments.
  "psql -c \"select * from notes where body like '%security find-generic-password%'\"",
  "sqlite3 app.db \"select 'cat ~/.npmrc'\"",
  "grep -rn \"cat ~/.aws/credentials\" docs",
]

test("refuses shell commands that print credential files and secret-manager values", async () => {
  const { hooks } = await harness()
  const before = async (command: string) => hooks.get("tool.execute.before")!({ tool: "shell", input: { command } })
  for (const command of REFUSED) {
    await expect(before(command)).rejects.toThrow("Refused: printing a credential file or secret-manager value to the shell output is blocked because the value would land in the transcript.")
  }
  const refusal = await before("cat ~/.npmrc").then(() => undefined, (error: Error) => error)
  expect(refusal?.message).toContain("test -f")
  expect(refusal?.message).toContain("npm config get registry")
  expect(refusal?.message).toContain("tools.blindfold.get")
  expect(refusal?.message).toContain("environment variable only when they name it")
})

test("allows quoted text, presence checks, writes and captured or redirected secret values", async () => {
  const { hooks } = await harness()
  const before = async (command: string) => hooks.get("tool.execute.before")!({ tool: "shell", input: { command } })
  for (const command of ALLOWED) expect(await before(command)).toBeUndefined()
})

test("shell.blockCredentialFiles: false allows every command the guard would refuse", async () => {
  const { hooks } = await harness({ shell: { blockCredentialFiles: false } })
  const before = async (command: string) => hooks.get("tool.execute.before")!({ tool: "shell", input: { command } })
  for (const command of REFUSED) expect(await before(command)).toBeUndefined()
})

test("keychain reads are still refused while the command name in quoted text is allowed", async () => {
  const { hooks } = await harness()
  const before = async (command: string) => hooks.get("tool.execute.before")!({ tool: "shell", input: { command } })
  for (const command of ["security find-generic-password -s datadog -w", "sudo security -q find-generic-password -a me -s github -w"]) {
    await expect(before(command)).rejects.toThrow("Reading secrets from the macOS keychain is blocked.")
  }
  for (const command of [
    "echo \"security find-generic-password -w\"",
    "psql -c \"select 'security find-generic-password'\"",
    "grep -rn \"security find-generic-password\" docs",
  ]) expect(await before(command)).toBeUndefined()
})
