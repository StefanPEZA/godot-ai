# Pull updates from upstream (hi-godot/godot-ai main) into this fork's main,
# then push main to origin. Stops on conflicts and leaves them for you.
$ErrorActionPreference = 'Stop'

function Invoke-Git {
    & git @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed (exit $LASTEXITCODE)" }
}

Set-Location (& git rev-parse --show-toplevel)

foreach ($remote in 'origin', 'upstream') {
    & git remote get-url $remote *> $null
    if ($LASTEXITCODE -ne 0) { throw "Missing git remote '$remote'. See INSTALL.md." }
}

if (& git status --porcelain --untracked-files=no) {
    throw 'Uncommitted changes. Commit or stash them first.'
}

Invoke-Git fetch upstream --prune
Invoke-Git checkout main
Invoke-Git pull --ff-only origin main

& git merge-base --is-ancestor upstream/main main
if ($LASTEXITCODE -eq 0) {
    Write-Host 'Already up to date with upstream/main.'
} else {
    & git merge upstream/main -m 'Merge upstream/main into main'
    if ($LASTEXITCODE -ne 0) {
        Write-Host ''
        Write-Host "Merge conflict. Resolve the files, 'git add' them, run 'git commit',"
        Write-Host "then 'git push origin main'. Or undo with 'git merge --abort'."
        exit 1
    }
}

Invoke-Git push origin main
Write-Host 'main is synced with upstream/main and pushed to origin.'
